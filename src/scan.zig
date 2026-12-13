//! `ztask scan`: find uncommitted changes in every working tree (linked worktrees
//! included) of the repos ztask knows, keep one task per dirty tree, and remind
//! you about stale work, at most once a day.
//!
//! No agent is involved: the schedule tick runs a scan every `scan_every` minutes
//! (default 15; `config set scan off` stops it). Repos are learnt on their own:
//! every ztask command and MCP session remembers the repo it runs in, and
//! `scan_roots` (folders whose children are repos, e.g. ~/projects) adds the rest.
//!
//! A task opened here has `source: "git:<worktree path>"` and the `uncommitted` tag.
//! It closes itself (done) once the tree is clean. Closing it yourself while the
//! tree is still dirty means "leave this one alone" until it is clean again.
//!
//! Stale = idle for `scan_stale` (2h). One reminder per `remind_every` (24h) lists the
//! stale uncommitted trees nobody is on, plus tasks the user marked `remind: daily`.
//! Tasks marked `remind: urgent` are also nagged every `urgent_every` (1h); `off` mutes.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cmd = @import("commands.zig");
const store = @import("store.zig");
const config = @import("config.zig");
const templates = @import("templates.zig");
const App = cmd.App;
const Error = cmd.Error;
const Task = store.Task;

/// recorded as the author of what the scan does
pub const author = "ztask-scan";
pub const tag = "uncommitted";
pub const source_prefix = "git:";
const default_every_min = 15;
pub const default_stale_min = 120;
const max_files = 50;

fn nowSecs(app: *App) u64 {
    return @intCast(@max(0, Io.Clock.real.now(app.io).toSeconds()));
}

fn exists(app: *App, path: []const u8) bool {
    Io.Dir.cwd().access(app.io, path, .{}) catch return false;
    return true;
}

/// Minutes from a config key holding a number (minutes) or a duration ("2h").
pub fn configMinutes(app: *App, key: []const u8, default: u64) u64 {
    if (app.config_root != .object) return default;
    const v = app.config_root.object.get(key) orelse return default;
    return switch (v) {
        .integer => |i| if (i > 0) @intCast(i) else default,
        .string => |s| store.parseMinutes(s) orelse default,
        else => default,
    };
}

/// Folders listed in `scan_roots` (a JSON list, or one comma separated string), `~` expanded.
fn roots(app: *App) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (app.config_root != .object) return out.items;
    const v = app.config_root.object.get("scan_roots") orelse return out.items;
    var raw: std.ArrayList([]const u8) = .empty;
    switch (v) {
        .string => |s| {
            var it = std.mem.tokenizeAny(u8, s, ",");
            while (it.next()) |r| try raw.append(app.arena, std.mem.trim(u8, r, " "));
        },
        .array => |a| for (a.items) |e| if (e == .string) try raw.append(app.arena, e.string),
        else => {},
    }
    const home: []const u8 = if (app.env) |e| e.get("HOME") orelse e.get("USERPROFILE") orelse "" else "";
    for (raw.items) |r| {
        if (r.len == 0) continue;
        if (r[0] == '~' and home.len > 0) {
            try out.append(app.arena, try std.fs.path.join(app.arena, &.{ home, r[1..] }));
        } else try out.append(app.arena, r);
    }
    return out.items;
}

/// Remember the repo `dir` is in so scans cover it. Writes only when the repo is new.
/// The ztask store itself is never watched.
pub fn register(app: *App, dir: []const u8) void {
    registerRepo(app, dir) catch |err| std.log.warn("could not remember the repo of {s}: {t}", .{ dir, err });
}

fn registerRepo(app: *App, dir: []const u8) !void {
    if (dir.len == 0) return;
    const r = (try store.findRepo(app.io, app.arena, dir)) orelse return;
    if (isStore(app, r.main)) return;
    var ss = try app.st.loadScan();
    if (ss.repos.map.get(r.main)) |p| if (std.mem.eql(u8, p, app.project)) return;
    // the project ztask uses there (--project / ZTASK_PROJECT win over the folder name)
    try ss.repos.map.put(app.arena, r.main, if (app.project.len > 0) app.project else r.project);
    try app.st.saveScan(ss);
}

/// `path` is the ztask store or inside it (the store is a git repo of its own).
fn isStore(app: *App, path: []const u8) bool {
    const root = app.st.root;
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or path[root.len] == '/' or path[root.len] == '\\';
}

/// Run git (without optional locks, so it never fights your own git) and return stdout, or null.
fn git(app: *App, cwd: []const u8, args: []const []const u8) ?[]const u8 {
    var argv: [12][]const u8 = undefined;
    argv[0] = "git";
    argv[1] = "--no-optional-locks";
    @memcpy(argv[2 .. args.len + 2], args);
    const r = std.process.run(app.arena, app.io, .{
        .argv = argv[0 .. args.len + 2],
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(4 << 20),
        .stderr_limit = .limited(1 << 16),
    }) catch return null;
    if (!r.term.success()) return null;
    return r.stdout;
}

pub const Worktree = struct {
    path: []const u8,
    /// branch name ("" = detached HEAD)
    branch: []const u8 = "",
};

/// `git worktree list --porcelain`: the main tree first, then linked ones.
/// Bare entries and worktrees whose folder is gone are left out.
pub fn parseWorktrees(arena: Allocator, out: []const u8) ![]Worktree {
    var list: std.ArrayList(Worktree) = .empty;
    var cur: ?Worktree = null;
    var skip = false;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (true) {
        const raw = lines.next();
        const line = if (raw) |l| std.mem.trimEnd(u8, l, "\r") else "";
        if (line.len == 0) {
            if (cur) |c| if (!skip) try list.append(arena, c);
            cur = null;
            skip = false;
            if (raw == null) break;
            continue;
        }
        if (std.mem.startsWith(u8, line, "worktree ")) {
            cur = .{ .path = line["worktree ".len..] };
        } else if (std.mem.startsWith(u8, line, "branch ")) {
            if (cur) |*c| {
                const ref = line["branch ".len..];
                c.branch = if (std.mem.startsWith(u8, ref, "refs/heads/")) ref["refs/heads/".len..] else ref;
            }
        } else if (std.mem.eql(u8, line, "bare") or std.mem.startsWith(u8, line, "prunable")) {
            skip = true;
        }
    }
    return list.items;
}

/// Path of a `git status --porcelain` line (the new name for renames), unquoted.
pub fn statusPath(line: []const u8) []const u8 {
    if (line.len < 4) return "";
    var p = line[3..];
    if (std.mem.find(u8, p, " -> ")) |i| p = p[i + 4 ..];
    if (p.len >= 2 and p[0] == '"' and p[p.len - 1] == '"') p = p[1 .. p.len - 1];
    return p;
}

/// Newest modification time among the changed files (null if none can be read, e.g. all deleted).
fn lastChange(app: *App, wt: []const u8, files: []const []const u8) ?u64 {
    var best: ?u64 = null;
    for (files) |l| {
        const p = statusPath(l);
        if (p.len == 0) continue;
        const full = std.fs.path.join(app.arena, &.{ wt, p }) catch continue;
        const st = Io.Dir.cwd().statFile(app.io, full, .{}) catch continue;
        const m: u64 = @intCast(@max(0, st.mtime.toSeconds()));
        if (best == null or m > best.?) best = m;
    }
    return best;
}

fn isClosed(s: store.Status) bool {
    return s == .done or s == .cancelled;
}

/// "45m", "3h", "2d"
pub fn ago(arena: Allocator, secs: u64) ![]const u8 {
    if (secs < 3600) return std.fmt.allocPrint(arena, "{d}m", .{secs / 60});
    if (secs < 2 * 86400) return std.fmt.allocPrint(arena, "{d}h", .{secs / 3600});
    return std.fmt.allocPrint(arena, "{d}d", .{secs / 86400});
}

/// Was there any ztask activity (not by the scan) on the project's tasks since `since`?
/// That means you or an agent are on it, so a reminder would only be noise.
fn projectBusy(tasks: []const Task, events: []const store.Event, project: []const u8, since: u64) bool {
    var i = events.len;
    while (i > 0) {
        i -= 1;
        const e = events[i];
        const ts = store.parseIso(e.ts) orelse continue;
        if (ts < since) return false;
        if (std.mem.eql(u8, e.by, author) or e.task.len == 0) continue;
        for (tasks) |t| if (std.mem.eql(u8, t.id, e.task)) {
            if (std.mem.eql(u8, t.project, project)) return true;
            break;
        };
    }
    return false;
}

pub const Options = struct {
    /// send the stale reminder now, whatever the once-a-day limit says
    push: bool = false,
    /// the schedule tick: send the once-a-day reminder when due, and urgent nags
    auto: bool = false,
    dry_run: bool = false,
    /// idle time before a reminder (default: config scan_stale, else 2h)
    stale_minutes: ?u64 = null,
    /// also watch the repo of this folder from now on
    add: []const u8 = "",
};

/// Stale work for the reminder: an uncommitted tree or a task you marked.
const Stale = struct {
    task: []const u8,
    project: []const u8,
    /// "app [feat]: 3 file(s)" or the task title
    what: []const u8,
    /// worktree path ("" for a task)
    path: []const u8 = "",
    idle: u64,
    urgent: bool,
};

pub const default_remind_every_min = 24 * 60;
pub const default_urgent_every_min = 60;

/// Last thing that happened to a task, leaving out the scan and reminders.
pub fn lastActivity(t: Task, events: []const store.Event) u64 {
    var last = store.parseIso(t.updated) orelse 0;
    for (events) |e| {
        if (!std.mem.eql(u8, e.task, t.id) or std.mem.eql(u8, e.by, author) or std.mem.eql(u8, e.kind, "remind")) continue;
        if (store.parseIso(e.ts)) |ts| last = @max(last, ts);
    }
    return last;
}

pub fn scan(app: *App, w: *Io.Writer, o: Options) Error!void {
    const prev_by = app.by;
    app.by = author;
    defer app.by = prev_by;

    const now = nowSecs(app);
    const ts_now = try store.formatIso(app.arena, now);
    var ss = try app.st.loadScan();

    if (o.add.len > 0) {
        const r = (try store.findRepo(app.io, app.arena, o.add)) orelse return cmd.fail(w, "{s} is not inside a git repository", .{o.add});
        try ss.repos.map.put(app.arena, r.main, r.project);
        try w.print("Watching {s} (project {s})\n", .{ r.main, r.project });
    }

    // main tree -> project: the repos ztask was used in, then the ones under scan_roots
    var repos: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var gone: std.ArrayList([]const u8) = .empty;
    for (ss.repos.map.keys(), ss.repos.map.values()) |main, project| {
        if (!exists(app, main)) {
            try gone.append(app.arena, main);
            continue;
        }
        try repos.put(app.arena, main, project);
    }
    for (gone.items) |g| _ = ss.repos.map.orderedRemove(g);
    for (try roots(app)) |root| try addUnder(app, &repos, root);

    const stale = o.stale_minutes orelse configMinutes(app, "scan_stale", default_stale_min);
    var tasks = try app.st.loadTasks();
    const events = try app.st.loadEvents();
    // worktrees checked this time (dirty or clean): the only ones whose tasks may be closed
    var checked: std.StringHashMapUnmanaged(bool) = .empty;
    var stale_items: std.ArrayList(Stale) = .empty;
    var dirty_n: usize = 0;
    var opened: usize = 0;

    try w.print("Scanning {d} repo(s)\n", .{repos.count()});
    for (repos.keys(), repos.values()) |main, project| {
        const wt_out = git(app, main, &.{ "worktree", "list", "--porcelain" }) orelse {
            try w.print("  {s}: git worktree list failed, skipped\n", .{main});
            continue;
        };
        for (try parseWorktrees(app.arena, wt_out)) |wt| {
            if (isStore(app, wt.path)) continue;
            const st_out = git(app, wt.path, &.{ "status", "--porcelain" }) orelse continue;
            var files: std.ArrayList([]const u8) = .empty;
            var total: usize = 0;
            var it = std.mem.splitScalar(u8, st_out, '\n');
            while (it.next()) |l| if (std.mem.trim(u8, l, " \r").len > 0) {
                total += 1;
                if (files.items.len < max_files) try files.append(app.arena, std.mem.trimEnd(u8, l, "\r"));
            };
            try checked.put(app.arena, wt.path, total > 0);
            if (total == 0) continue;
            dirty_n += 1;

            const gop = try ss.worktrees.map.getOrPut(app.arena, wt.path);
            if (!gop.found_existing) gop.value_ptr.* = .{ .first_seen = ts_now };
            const d = gop.value_ptr;
            const branch = if (wt.branch.len > 0) wt.branch else "detached";
            const label = if (std.mem.eql(u8, wt.path, main)) branch else try std.fmt.allocPrint(app.arena, "{s}, worktree {s}", .{ branch, std.fs.path.basename(wt.path) });

            // the task kept for this tree
            const source = try std.mem.concat(app.arena, u8, &.{ source_prefix, wt.path });
            var existing: ?*Task = null;
            for (tasks) |*t| if (std.mem.eql(u8, t.source, source)) {
                if (existing == null or store.idNumber(t.id) > store.idNumber(existing.?.id)) existing = t;
            };
            if (existing) |t| if (isClosed(t.status) and std.mem.eql(u8, t.id, d.task)) {
                // you closed it while the tree is still dirty: leave it alone until it is clean
                d.ignored = true;
            };
            if (d.ignored) {
                try w.print("  {s} [{s}] {d} file(s): ignored until clean ({s} closed)\n", .{ project, label, total, d.task });
                continue;
            }

            var desc: Io.Writer.Allocating = .init(app.arena);
            try desc.writer.print("{d} uncommitted file(s) in {s} ({s}):\n", .{ total, wt.path, label });
            for (files.items) |f| try desc.writer.print("  {s}\n", .{f});
            if (total > files.items.len) try desc.writer.print("  ... and {d} more\n", .{total - files.items.len});
            try desc.writer.writeAll("\nOpened by `ztask scan`: it closes itself once the tree is clean. Close it yourself to stop reminders until then.");

            var id: []const u8 = "";
            if (existing != null and !isClosed(existing.?.status)) {
                const t = existing.?;
                id = t.id;
                if (!std.mem.eql(u8, t.description, desc.written())) {
                    const old_n = std.fmt.parseInt(usize, std.mem.sliceTo(t.description, ' '), 10) catch 0;
                    t.description = desc.written();
                    t.updated = ts_now;
                    if (!o.dry_run) {
                        try app.st.saveTask(t.*);
                        if (old_n != total) try app.log(t.id, "scan", try std.fmt.allocPrint(app.arena, "{d} uncommitted file(s) (was {d})", .{ total, old_n }));
                    }
                }
            } else if (!o.dry_run) {
                const t: Task = .{
                    .id = try store.nextId(app.arena, tasks),
                    .title = try std.fmt.allocPrint(app.arena, "Uncommitted changes in {s} ({s})", .{ project, label }),
                    .description = desc.written(),
                    .status = .todo,
                    .tags = &.{ tag, "auto" },
                    .created = ts_now,
                    .updated = ts_now,
                    .project = project,
                    .source = source,
                };
                try app.st.saveTask(t);
                try app.log(t.id, "create", try std.fmt.allocPrint(app.arena, "{s} [todo]", .{t.title}));
                const grown = try app.arena.alloc(Task, tasks.len + 1);
                @memcpy(grown[0..tasks.len], tasks);
                grown[tasks.len] = t;
                tasks = grown;
                id = t.id;
                opened += 1;
            }
            d.task = id;

            const changed = lastChange(app, wt.path, files.items) orelse store.parseIso(d.first_seen) orelse now;
            const idle_s = now -| changed;
            try w.print("  {s} [{s}] {d} file(s), last change {s} ago{s}{s}\n    {s}\n", .{
                project,                      label, total,   try ago(app.arena, idle_s),
                if (id.len > 0) "  " else "", id,    wt.path,
            });
            const remind = if (existing) |t| (if (isClosed(t.status)) "" else t.remind) else "";
            if (std.mem.eql(u8, remind, "off")) continue;
            if (idle_s < stale * 60) continue;
            // you or an agent did something in this project lately: somebody is on it
            if (projectBusy(tasks, events, project, now -| stale * 60)) continue;
            try stale_items.append(app.arena, .{
                .task = id,
                .project = project,
                .what = try std.fmt.allocPrint(app.arena, "{s} [{s}]: {d} uncommitted file(s)", .{ project, label, total }),
                .path = wt.path,
                .idle = idle_s,
                .urgent = std.mem.eql(u8, remind, "urgent"),
            });
        }
    }

    // tasks of trees that are clean now, or gone
    var closed: usize = 0;
    for (tasks) |*t| {
        if (isClosed(t.status) or !std.mem.startsWith(u8, t.source, source_prefix)) continue;
        const path = t.source[source_prefix.len..];
        const note: []const u8 = if (checked.get(path)) |is_dirty|
            (if (is_dirty) continue else "working tree is clean (committed or discarded)")
        else if (!exists(app, path)) "worktree removed" else continue;
        if (o.dry_run) {
            try w.print("  would close {s}: {s}\n", .{ t.id, note });
            continue;
        }
        const old = t.status;
        t.status = if (std.mem.eql(u8, note, "worktree removed")) .cancelled else .done;
        t.updated = ts_now;
        try app.st.saveTask(t.*);
        try app.log(t.id, "status", try std.fmt.allocPrint(app.arena, "{t} -> {t}", .{ old, t.status }));
        try app.log(t.id, "note", note);
        try w.print("  closed {s}: {s}\n", .{ t.id, note });
        closed += 1;
    }
    // forget trees that are clean now (this also lifts "ignored")
    var forget: std.ArrayList([]const u8) = .empty;
    for (ss.worktrees.map.keys()) |p| {
        if (checked.get(p)) |is_dirty| {
            if (!is_dirty) try forget.append(app.arena, p);
        } else if (!exists(app, p)) try forget.append(app.arena, p);
    }
    for (forget.items) |p| _ = ss.worktrees.map.orderedRemove(p);

    // tasks you marked for stale reminders (remind daily / urgent)
    for (tasks) |t| {
        if (isClosed(t.status) or std.mem.startsWith(u8, t.source, source_prefix)) continue;
        const urgent = std.mem.eql(u8, t.remind, "urgent");
        if (!urgent and !std.mem.eql(u8, t.remind, "daily")) continue;
        const idle_s = now -| lastActivity(t, events);
        if (idle_s < stale * 60) continue;
        try stale_items.append(app.arena, .{
            .task = t.id,
            .project = t.project,
            .what = try std.fmt.allocPrint(app.arena, "{s} [{t}] {s}", .{ t.project, t.status, t.title }),
            .idle = idle_s,
            .urgent = urgent,
        });
    }

    try w.print("{d} dirty working tree(s), {d} task(s) opened, {d} closed.\n", .{ dirty_n, opened, closed });
    if (stale_items.items.len > 0) try remindStale(app, w, &ss, stale_items.items, stale, o, now);
    if (o.dry_run) return w.writeAll("(dry run: nothing saved or sent)\n");
    ss.last_scan = ts_now;
    try app.st.saveScan(ss);
}

/// The root itself if it is a repo, and its direct children that are repos.
fn addUnder(app: *App, repos: *std.StringArrayHashMapUnmanaged([]const u8), root: []const u8) !void {
    const add = struct {
        fn f(a: *App, r: *std.StringArrayHashMapUnmanaged([]const u8), dir: []const u8) !void {
            // only real repo roots: findRepo would otherwise walk up to a parent repo
            if (!exists(a, try std.fs.path.join(a.arena, &.{ dir, ".git" }))) return;
            const repo = (try store.findRepo(a.io, a.arena, dir)) orelse return;
            if (isStore(a, repo.main) or r.contains(repo.main)) return;
            try r.put(a.arena, repo.main, repo.project);
        }
    }.f;
    try add(app, repos, root);
    var d = Io.Dir.cwd().openDir(app.io, root, .{ .iterate = true }) catch return;
    defer d.close(app.io);
    var it = d.iterate();
    while (try it.next(app.io)) |e| {
        if (e.kind != .directory or e.name.len == 0 or e.name[0] == '.') continue;
        try add(app, repos, try std.fs.path.join(app.arena, &.{ root, e.name }));
    }
}

/// At most one stale reminder a day (`remind_every`), with everything stale in it;
/// tasks you marked urgent are also nagged every `urgent_every` while stale.
fn remindStale(app: *App, w: *Io.Writer, ss: *store.ScanState, items: []const Stale, stale: u64, o: Options, now: u64) !void {
    const every_s = configMinutes(app, "remind_every", default_remind_every_min) * 60;
    const urgent_s = configMinutes(app, "urgent_every", default_urgent_every_min) * 60;
    const last_daily = store.parseIso(ss.last_daily);
    const daily_due = o.push or last_daily == null or now -| last_daily.? >= every_s;

    // what goes out now: everything when the daily one is due, else only urgent nags due
    var send: std.ArrayList(Stale) = .empty;
    for (items) |x| {
        if (daily_due) {
            try send.append(app.arena, x);
        } else if (x.urgent) {
            const last = if (ss.urgent_sent.map.get(x.task)) |v| store.parseIso(v) else null;
            if (last == null or now -| last.? >= urgent_s) try send.append(app.arena, x);
        }
    }

    try w.print("\nStale (idle over {s}, nobody on it):\n", .{try ago(app.arena, stale * 60)});
    for (items) |x| try w.print("  {s}{s}, untouched for {s}{s}{s}\n", .{
        if (x.urgent) "! " else "",       x.what, try ago(app.arena, x.idle),
        if (x.task.len > 0) "  " else "", x.task,
    });
    if (!daily_due) try w.print("Next daily reminder in {s}.\n", .{try ago(app.arena, every_s -| (now -| last_daily.?))});
    if (o.dry_run or !(o.push or o.auto) or send.items.len == 0) return;

    var list: std.ArrayList(templates.StaleItem) = .empty;
    for (send.items[0..@min(send.items.len, 10)]) |x| try list.append(app.arena, .{
        .what = x.what,
        .idle = try ago(app.arena, x.idle),
        .urgent = x.urgent,
        .task = x.task,
        .where = .{ .repo = if (x.path.len > 0) x.project else "", .worktree = x.path },
    });
    const msg = try templates.stale(app.arena, daily_due, list.items, send.items.len -| 10);
    const title = msg.title;
    const outcomes = try cmd.send(app, w, msg);
    if (outcomes.len == 0) return w.writeAll("No notifier wants `unfinished` events (ztask notify add ...).\n");
    var sent = false;
    for (outcomes) |oc| if (oc.err == null) {
        sent = true;
    };
    if (!sent) return;
    const ts_now = try store.formatIso(app.arena, now);
    if (daily_due) ss.last_daily = ts_now;
    for (send.items) |x| if (x.urgent and x.task.len > 0) try ss.urgent_sent.map.put(app.arena, x.task, ts_now);
    try w.print("Sent: {s}\n", .{title});
    try app.log("", "remind", try std.fmt.allocPrint(app.arena, "{s}{s}", .{ title, if (daily_due) " (daily)" else "" }));
}

/// For the schedule tick: is a scan due? (`scan` = "off" turns automatic scans off.)
pub fn due(app: *App, now: i64) bool {
    if (std.mem.eql(u8, config.str(app.config_root, "scan"), "off")) return false;
    // cheap even with no repos known, and it also covers the tasks you marked
    const ss = app.st.loadScan() catch return false;
    const last = store.parseIso(ss.last_scan) orelse return true;
    const every = configMinutes(app, "scan_every", default_every_min);
    return now - @as(i64, @intCast(last)) >= @as(i64, @intCast(every * 60));
}

test "parseWorktrees" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const out =
        \\worktree /src/app
        \\HEAD 1111
        \\branch refs/heads/main
        \\
        \\worktree /src/app-feat
        \\HEAD 2222
        \\branch refs/heads/feat/x
        \\
        \\worktree /src/app-old
        \\HEAD 3333
        \\detached
        \\prunable gitdir file points to non-existent location
        \\
        \\worktree /src/app-detached
        \\HEAD 4444
        \\detached
        \\
    ;
    const wts = try parseWorktrees(arena_state.allocator(), out);
    try std.testing.expectEqual(@as(usize, 3), wts.len);
    try std.testing.expectEqualStrings("main", wts[0].branch);
    try std.testing.expectEqualStrings("feat/x", wts[1].branch);
    try std.testing.expectEqualStrings("/src/app-detached", wts[2].path);
    try std.testing.expectEqualStrings("", wts[2].branch);
}

test "statusPath" {
    try std.testing.expectEqualStrings("src/a.zig", statusPath(" M src/a.zig"));
    try std.testing.expectEqualStrings("new.zig", statusPath("R  old.zig -> new.zig"));
    try std.testing.expectEqualStrings("a b.txt", statusPath("?? \"a b.txt\""));
}

/// `ztask scan repos`: the repos the scan watches (registered + under scan_roots).
pub fn listRepos(app: *App, w: *Io.Writer) Error!void {
    const ss = try app.st.loadScan();
    if (ss.repos.map.count() == 0) try w.writeAll("No repos registered yet (ztask registers a repo when it is used there; ztask scan --add <folder>).\n");
    for (ss.repos.map.keys(), ss.repos.map.values()) |main, project| try w.print("  {s}  (project {s}){s}\n", .{ main, project, if (exists(app, main)) "" else "  MISSING" });
    const rs = try roots(app);
    if (rs.len > 0) {
        try w.writeAll("scan_roots (their child repos are scanned too):\n");
        for (rs) |r| try w.print("  {s}\n", .{r});
    }
}

/// `ztask scan forget <folder>`: stop watching a repo (until ztask is used there again).
pub fn forgetRepo(app: *App, w: *Io.Writer, dir: []const u8) Error!void {
    if (dir.len == 0) return cmd.fail(w, "usage: ztask scan forget <folder>", .{});
    var ss = try app.st.loadScan();
    const main = if (store.findRepo(app.io, app.arena, dir) catch null) |r| r.main else dir;
    if (!ss.repos.map.orderedRemove(main)) return cmd.fail(w, "{s} is not watched (ztask scan repos)", .{main});
    try app.st.saveScan(ss);
    try w.print("Stopped watching {s}. It comes back when ztask is used there again; a repo under scan_roots stays scanned.\n", .{main});
}
