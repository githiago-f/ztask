//! Orders from the lab's task board (labctl). The board never writes to a store: each
//! computer is the only writer of its own, so their git histories cannot conflict. It leaves
//! orders in `refs/ztask/inbox` of the bare repo this computer already pushes to, and the
//! schedule tick applies them here with the same operations as the CLI, then pushes.
//!
//! `ztask config set inbox <git remote>` turns it on (off by default: it lets whoever can
//! write to that repo change this computer's tasks; never run anything).
//!
//! The ref is a blob:
//!   {"commands":[{"id":"ab12","op":"update","task":"T-3","status":"done","note":"..."},
//!                {"id":"cd34","op":"create","project":"app","title":"...","status":"planned"}]}
//! Every order handled is logged as an `inbox` event, "<id> ok" or "<id> refused: <why>":
//! that is what keeps it from being applied twice, and what tells the board it is done.
const std = @import("std");
const Io = std.Io;
const cmd = @import("commands.zig");
const store = @import("store.zig");
const config = @import("config.zig");
const templates = @import("templates.zig");
const worker = @import("worker.zig");
const App = cmd.App;

const ref = "refs/ztask/inbox";
pub const event_kind = "inbox";
/// After a failed look (box off, other network), wait this long: each try may take 10 s.
const retry_s = 5 * 60;

const Command = struct {
    id: []const u8 = "",
    op: []const u8 = "",
    task: []const u8 = "",
    project: []const u8 = "",
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    status: ?[]const u8 = null,
    priority: ?[]const u8 = null,
    note: ?[]const u8 = null,
    plan: ?[]const u8 = null,
};
const Inbox = struct { commands: []const Command = &.{} };

/// Called by every schedule tick. Never fails it.
pub fn poll(app: *App, w: *Io.Writer, rt: *store.Runtime, now: i64) !void {
    const remote = config.str(app.config_root, "inbox");
    if (remote.len == 0 or std.mem.eql(u8, remote, "off")) return;
    if (now >= rt.inbox_failed and now - rt.inbox_failed < retry_s) return;
    const listed = worker.git(app, &.{ "git", "ls-remote", remote, ref }) orelse {
        rt.inbox_failed = now;
        return w.print("inbox: cannot reach git remote \"{s}\"\n", .{remote});
    };
    rt.inbox_failed = 0;
    const sha = listed[0 .. std.mem.findScalar(u8, listed, '\t') orelse return]; // no such ref: no orders yet
    if (std.mem.eql(u8, sha, rt.inbox_seen)) return;
    if (worker.git(app, &.{ "git", "fetch", "-q", "--no-tags", remote, "+" ++ ref ++ ":" ++ ref }) == null) return;
    const bytes = worker.git(app, &.{ "git", "cat-file", "blob", ref }) orelse return;
    const applied = try apply(app, w, bytes);
    rt.inbox_seen = try app.arena.dupe(u8, sha);
    if (applied == 0) return;
    app.commit();
    // like the heartbeat, pushed here: a push from a git hook dies with the tick
    if (worker.git(app, &.{ "git", "push", "-q", "--no-verify", remote, "HEAD:refs/heads/main" }) == null)
        try w.writeAll("inbox: applied, but not pushed yet\n");
}

/// Apply the orders not handled before; returns how many.
fn apply(app: *App, w: *Io.Writer, bytes: []const u8) !usize {
    const inbox = std.json.parseFromSliceLeaky(Inbox, app.arena, bytes, .{ .ignore_unknown_fields = true }) catch {
        try w.writeAll("inbox: not readable, skipped\n");
        return 0;
    };
    var handled: std.StringHashMapUnmanaged(void) = .empty;
    for (try app.st.loadEvents()) |e| if (std.mem.eql(u8, e.kind, event_kind))
        try handled.put(app.arena, e.msg[0 .. std.mem.findScalar(u8, e.msg, ' ') orelse e.msg.len], {});

    var a = app.*;
    defer { // what it logged belongs to this command's commit
        app.changes = a.changes;
        app.touched = a.touched;
    }
    a.by = templates.by_board;
    a.dir = "";
    var n: usize = 0;
    for (inbox.commands) |c| {
        if (c.id.len == 0 or std.mem.findAny(u8, c.id, " \n") != null) continue;
        if ((try handled.getOrPut(app.arena, c.id)).found_existing) continue;
        var out: Io.Writer.Allocating = .init(app.arena);
        const ok = if (one(&a, &out.writer, c)) |_| true else |err| blk: {
            if (err != error.Reported) try out.writer.print("{t}", .{err});
            break :blk false;
        };
        const text = std.mem.trim(u8, out.written(), " \r\n");
        const said = if (std.mem.startsWith(u8, text, "error: ")) text["error: ".len..] else text;
        const result = if (ok) try std.fmt.allocPrint(app.arena, "{s} ok", .{c.id}) else try std.fmt.allocPrint(app.arena, "{s} refused: {s}", .{ c.id, said });
        try a.log(c.task, event_kind, result);
        try w.print("inbox: {s} {s}: {s}\n", .{ c.op, c.task, if (ok) "ok" else said });
        n += 1;
    }
    return n;
}

fn one(a: *App, w: *Io.Writer, c: Command) cmd.Error!void {
    if (std.mem.eql(u8, c.op, "create")) {
        if (c.project.len == 0) return cmd.fail(w, "a project is required", .{});
        const before = a.project;
        defer a.project = before;
        a.project = c.project;
        return cmd.create(a, w, .{
            .title = c.title orelse "",
            .description = c.description orelse "",
            .status = c.status orelse "",
            .priority = c.priority orelse "",
        });
    }
    if (!std.mem.eql(u8, c.op, "update")) return cmd.fail(w, "unknown order \"{s}\"", .{c.op});
    // exactly this task: `update` would also take a part of a title
    const known = for (try a.st.loadTasks()) |t| {
        if (std.mem.eql(u8, t.id, c.task)) break true;
    } else false;
    if (!known) return cmd.fail(w, "no task {s}", .{c.task});
    return cmd.update(a, w, c.task, .{
        .title = c.title,
        .description = c.description,
        .status = c.status,
        .priority = c.priority,
        .note = c.note,
        .plan = c.plan,
    });
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "orders: applied once, refused ones say why" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "tasks");
    var app: App = .{
        .io = testing.io,
        .arena = arena,
        .st = .{ .io = testing.io, .arena = arena, .root = "", .dir = tmp.dir },
        .config_root = .{ .object = .empty },
        .cfg = .{},
        .project = "elsewhere",
    };
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try cmd.create(&app, w, .{ .title = "Fix login" });
    const orders =
        \\{"commands":[
        \\ {"id":"a1","op":"update","task":"T-1","status":"done","note":"Decisão: ship it"},
        \\ {"id":"a2","op":"update","task":"login","status":"cancelled"},
        \\ {"id":"a3","op":"create","project":"app","title":"Write docs","status":"planned","priority":"high"},
        \\ {"id":"a4","op":"run","task":"T-1"}
        \\]}
    ;
    try testing.expectEqual(4, try apply(&app, w, orders));
    try testing.expectEqual(0, try apply(&app, w, orders));
    try testing.expectEqual(0, try apply(&app, w, "not json"));

    const tasks = try app.st.loadTasks();
    try testing.expectEqual(2, tasks.len);
    for (tasks) |t| if (std.mem.eql(u8, t.id, "T-1")) {
        try testing.expectEqual(.done, t.status);
    } else {
        try testing.expectEqualStrings("app", t.project);
        try testing.expectEqualStrings("high", t.priority);
    };
    var refused: usize = 0;
    for (try app.st.loadEvents()) |e| {
        if (std.mem.eql(u8, e.kind, "note")) {
            try testing.expect(cmd.isDecision(e.msg) and e.msg[0] == '[');
            try testing.expectEqualStrings("lab", e.by);
        }
        if (std.mem.find(u8, e.msg, "refused: ") != null) refused += 1;
    }
    try testing.expectEqual(2, refused);
    try testing.expectEqualStrings("elsewhere", app.project);
    try testing.expectEqualStrings("cli", app.by);
}
