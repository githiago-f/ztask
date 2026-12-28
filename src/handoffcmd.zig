//! `ztask manager ...`: handoffs for a manager. You (or an agent) write the
//! message you want to send your manager about a task; ztask keeps it and,
//! when you are back at work, pushes it to you ready to forward.
//!
//! "Back at work" is decided by `ztask schedule tick`: the first tick after
//! the machine was away (no tick for `away_s`), or the first tick of a new day
//! at or after `handoff_at` (config, default 09:00).
//!
//! The message follows this shape (the fields are written in the user's language):
//!
//!   <to>, <intro>
//!
//!   Por que importa: <why>
//!
//!   Como pretendemos fazer:
//!   1. <how[0]>
//!   2. ...
//!
//!   Resultado esperado: <outcome>
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cmd = @import("commands.zig");
const store = @import("store.zig");
const config = @import("config.zig");
const templates = @import("templates.zig");
const sched = @import("schedule.zig");
const App = cmd.App;
const Error = cmd.Error;
const fail = cmd.fail;

/// No tick for this long = you were away; the next tick sends pending handoffs.
pub const away_s = 30 * 60;

/// Section labels. Config `handoff_labels.why|how|outcome` overrides them
/// (e.g. English: "Why it matters", "How we plan to do it", "Expected result").
const Labels = struct {
    why: []const u8 = "Por que importa",
    how: []const u8 = "Como pretendemos fazer",
    outcome: []const u8 = "Resultado esperado",

    fn load(app: *App) Labels {
        var l: Labels = .{};
        const sec = app.config_root.object.get("handoff_labels") orelse return l;
        if (config.str(sec, "why").len > 0) l.why = config.str(sec, "why");
        if (config.str(sec, "how").len > 0) l.how = config.str(sec, "how");
        if (config.str(sec, "outcome").len > 0) l.outcome = config.str(sec, "outcome");
        return l;
    }
};

/// The message as the manager will read it.
pub fn render(arena: Allocator, h: store.Handoff, l: Labels) ![]const u8 {
    if (h.text.len > 0) return h.text;
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (h.to.len > 0) try w.print("{s}, ", .{h.to});
    try w.writeAll(h.intro);
    if (h.why.len > 0) try w.print("\n\n{s}: {s}", .{ l.why, h.why });
    if (h.how.len > 0) {
        try w.print("\n\n{s}:", .{l.how});
        for (h.how, 1..) |step, i| try w.print("\n{d}. {s}", .{ i, step });
    }
    if (h.outcome.len > 0) try w.print("\n\n{s}: {s}", .{ l.outcome, h.outcome });
    return out.written();
}

pub const AddOptions = struct {
    task: []const u8 = "",
    to: []const u8 = "",
    intro: []const u8 = "",
    why: []const u8 = "",
    how: []const []const u8 = &.{},
    outcome: []const u8 = "",
    text: []const u8 = "",
};

/// Split "--how" text into steps: one per line, or separated by ';'.
pub fn splitSteps(arena: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const sep: []const u8 = if (std.mem.findScalar(u8, s, '\n') != null) "\n" else ";";
    var it = std.mem.tokenizeAny(u8, s, sep);
    while (it.next()) |raw| {
        var step = std.mem.trim(u8, raw, " \t\r");
        // drop a "1." / "2)" / "-" the writer already put there
        var i: usize = 0;
        while (i < step.len and std.ascii.isDigit(step[i])) i += 1;
        if (i > 0 and i < step.len and (step[i] == '.' or step[i] == ')')) step = std.mem.trimStart(u8, step[i + 1 ..], " ");
        if (std.mem.startsWith(u8, step, "- ")) step = step[2..];
        if (step.len > 0) try out.append(arena, step);
    }
    return out.items;
}

pub fn add(app: *App, w: *Io.Writer, o: AddOptions) Error!void {
    var t: ?store.Task = null;
    if (o.task.len > 0) t = try cmd.resolve(app, w, o.task);
    if (o.text.len == 0 and o.intro.len == 0 and t == null)
        return fail(w, "a handoff needs --intro (what you propose / report, and where it came from) or the whole message in --text", .{});
    const all = try app.st.loadHandoffs();
    var max: u64 = 0;
    for (all) |h| max = @max(max, store.idNumber(h.id));
    const h: store.Handoff = .{
        .id = try std.fmt.allocPrint(app.arena, "H-{d}", .{max + 1}),
        .task = if (t) |x| x.id else "",
        .project = if (t) |x| x.project else app.project,
        .to = o.to,
        .intro = if (o.intro.len > 0) o.intro else if (t) |x| try std.fmt.allocPrint(app.arena, "{s}.", .{x.title}) else "",
        .why = o.why,
        .how = o.how,
        .outcome = o.outcome,
        .text = o.text,
        .created = try store.nowIso(app.io, app.arena),
        .by = app.by,
    };
    try app.st.saveHandoff(h);
    try app.log(h.task, "handoff", try std.fmt.allocPrint(app.arena, "{s} for {s}", .{ h.id, cmd.orDash(h.to) }));
    try w.print("Saved handoff {s}{s}{s}; it is sent to you when you are back at work (or now: ztask manager send {s}).\n\n{s}\n", .{
        h.id, if (h.to.len > 0) " for " else "", h.to, h.id, try render(app.arena, h, Labels.load(app)),
    });
}

fn headline(arena: Allocator, h: store.Handoff) ![]const u8 {
    const first = std.mem.sliceTo(if (h.text.len > 0) h.text else h.intro, '\n');
    var cut: usize = @min(first.len, 67);
    while (cut > 0 and cut < first.len and first[cut] & 0xC0 == 0x80) cut -= 1; // UTF-8 boundary
    const short = if (first.len > 70) try std.fmt.allocPrint(arena, "{s}...", .{first[0..cut]}) else first;
    return std.fmt.allocPrint(arena, "Handoff{s}{s}: {s}", .{ if (h.to.len > 0) " for " else "", h.to, short });
}

pub fn list(app: *App, w: *Io.Writer, all: bool) Error!void {
    const hs = try app.st.loadHandoffs();
    var n: usize = 0;
    for (hs) |h| {
        if (!all and h.delivered.len > 0) continue;
        if (!app.inScope(.{ .id = h.task, .project = h.project }) and !all) continue;
        n += 1;
        try w.print("  {s}  {s}{s}{s}\n", .{ h.id, try headline(app.arena, h), if (h.task.len > 0) try std.fmt.allocPrint(app.arena, "  ({s})", .{h.task}) else "", if (h.delivered.len > 0) "  sent" else "  pending" });
    }
    if (n == 0) try w.writeAll(if (all) "No handoffs.\n" else "No pending handoffs in this project (--all shows sent ones and every project).\n");
}

pub fn show(app: *App, w: *Io.Writer, id: []const u8) Error!void {
    const h = try find(app, w, id);
    try w.print("{s}\n", .{try render(app.arena, h, Labels.load(app))});
}

fn find(app: *App, w: *Io.Writer, id_in: []const u8) Error!store.Handoff {
    if (id_in.len == 0) return fail(w, "which handoff? (ztask manager list)", .{});
    const n = store.idNumber(id_in);
    for (try app.st.loadHandoffs()) |h| if (store.idNumber(h.id) == n) return h;
    return fail(w, "no handoff {s} (ztask manager list --all)", .{id_in});
}

pub const EditOptions = struct {
    task: ?[]const u8 = null,
    to: ?[]const u8 = null,
    intro: ?[]const u8 = null,
    why: ?[]const u8 = null,
    how: ?[]const []const u8 = null,
    outcome: ?[]const u8 = null,
    text: ?[]const u8 = null,
    /// send it again when you are back at work (after it was sent)
    pending: bool = false,
};

/// `ztask manager set <id> [--to ..] [--intro ..] ...`: change a handoff; only the given fields.
pub fn update(app: *App, w: *Io.Writer, id: []const u8, o: EditOptions) Error!void {
    var h = try find(app, w, id);
    var changed = false;
    if (o.task) |q| {
        if (q.len == 0) {
            h.task = "";
        } else {
            const t = try cmd.resolve(app, w, q);
            h.task = t.id;
            h.project = t.project;
        }
        changed = true;
    }
    inline for (.{ "to", "intro", "why", "outcome", "text" }) |f| if (@field(o, f)) |v| {
        @field(h, f) = v;
        changed = true;
    };
    if (o.how) |v| {
        h.how = v;
        changed = true;
    }
    if (o.pending and h.delivered.len > 0) {
        h.delivered = "";
        changed = true;
    }
    if (!changed) return fail(w, "nothing to change: give --to, --intro, --why, --how, --outcome, --text, -t <task> or --pending", .{});
    if (h.text.len == 0 and h.intro.len == 0) return fail(w, "a handoff needs --intro or --text", .{});
    try app.st.saveHandoff(h);
    try app.log(h.task, "handoff", try std.fmt.allocPrint(app.arena, "{s} edited", .{h.id}));
    try w.print("Updated handoff {s} ({s})\n\n{s}\n", .{ h.id, if (h.delivered.len > 0) "already sent; --pending sends it again" else "pending", try render(app.arena, h, Labels.load(app)) });
}

pub fn remove(app: *App, w: *Io.Writer, id: []const u8) Error!void {
    const h = try find(app, w, id);
    try app.st.deleteHandoff(h.id);
    try app.log(h.task, "handoff", try std.fmt.allocPrint(app.arena, "{s} removed", .{h.id}));
    try w.print("Removed handoff {s}\n", .{h.id});
}

/// Push handoffs to you: one (`id`), or every pending one. Returns how many were sent.
pub fn send(app: *App, w: *Io.Writer, id: []const u8, reason: []const u8) Error!usize {
    const labels = Labels.load(app);
    var todo: std.ArrayList(store.Handoff) = .empty;
    if (id.len > 0) {
        try todo.append(app.arena, try find(app, w, id));
    } else for (try app.st.loadHandoffs()) |h| if (h.delivered.len == 0) try todo.append(app.arena, h);
    var sent: usize = 0;
    for (todo.items) |h| {
        const outcomes = try cmd.send(app, w, try templates.handoff(app.arena, h.id, try headline(app.arena, h), try render(app.arena, h, labels), h.task, h.project, .{}));
        var ok = false;
        for (outcomes) |o| if (o.err == null) {
            ok = true;
        };
        if (outcomes.len == 0) {
            try w.writeAll("note: no notifier wants `handoff` events (ztask notify add ...)\n");
            break;
        }
        if (!ok) continue;
        var upd = h;
        upd.delivered = try store.nowIso(app.io, app.arena);
        try app.st.saveHandoff(upd);
        try app.log(h.task, "handoff", try std.fmt.allocPrint(app.arena, "{s} sent to you{s}{s}", .{ h.id, if (reason.len > 0) ": " else "", reason }));
        try w.print("Sent handoff {s}{s}{s}\n", .{ h.id, if (h.to.len > 0) " for " else "", h.to });
        sent += 1;
    }
    if (todo.items.len == 0 and id.len == 0) try w.writeAll("No pending handoffs.\n");
    return sent;
}

/// Called by every schedule tick: send pending handoffs when you are back at
/// work. `prev_tick` / `last_sent` are UTC seconds (null = never).
pub fn backAtWork(app: *App, w: *Io.Writer, z: sched.Zone, now: i64, prev_tick: ?i64, last_sent: ?i64) Error!bool {
    var pending = false;
    for (try app.st.loadHandoffs()) |h| if (h.delivered.len == 0) {
        pending = true;
    };
    if (!pending) return false;
    const away = if (prev_tick) |p| now - p > away_s else true;
    var reason: []const u8 = "you are back";
    if (!away) {
        // a new day, from handoff_at on
        const at = config.str(app.config_root, "handoff_at");
        const spec = sched.parseSpec(if (at.len > 0) at else "09:00") catch try sched.parseSpec("09:00");
        const local_now = sched.civil(now + z.offsetAt(now));
        const minutes = @as(u32, local_now.hour) * 60 + local_now.minute;
        var start: u32 = 9 * 60;
        for (0..24 * 60) |m| if (spec.cron.hour.isSet(m / 60) and spec.cron.minute.isSet(m % 60)) {
            start = @intCast(m);
            break;
        };
        if (minutes < start) return false;
        if (last_sent) |ls| {
            const l = sched.civil(ls + z.offsetAt(ls));
            if (l.year == local_now.year and l.month == local_now.month and l.day == local_now.day) return false;
        }
        reason = "start of the day";
    }
    return (try send(app, w, "", reason)) > 0;
}

test "render follows the handoff model" {
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const steps = try splitSteps(arena.allocator(), "1. Um schema (zod) por evento; 2. Validar na entrada da fila; - Testes");
    const text = try render(arena.allocator(), .{
        .id = "H-1",
        .to = "Samuel",
        .intro = "queria propor uma tarefa.",
        .why = "hoje o manager aceita qualquer mensagem.",
        .how = steps,
        .outcome = "erros aparecem na hora.",
    }, .{});
    try std.testing.expectEqualStrings(
        \\Samuel, queria propor uma tarefa.
        \\
        \\Por que importa: hoje o manager aceita qualquer mensagem.
        \\
        \\Como pretendemos fazer:
        \\1. Um schema (zod) por evento
        \\2. Validar na entrada da fila
        \\3. Testes
        \\
        \\Resultado esperado: erros aparecem na hora.
    , text);
}
