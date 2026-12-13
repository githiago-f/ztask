//! Every ztask operation lives here and writes human/agent-readable text to a
//! writer, so the CLI and the MCP server behave identically.
//!
//! ztask is a LOCAL task manager: the agent creates and updates tasks to keep
//! the user informed of what it plans to do and what it is doing right now.
//! Monday.com is only read (item description + updates) by `scrape`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const assets = @import("assets.zig");
const config = @import("config.zig");
const notify = @import("notify.zig");
const templates = @import("templates.zig");
const sched = @import("schedule.zig");
const Task = store.Task;
const Event = store.Event;
const Status = store.Status;

pub const Error = error{Reported} || anyerror;

pub const App = struct {
    io: Io,
    arena: Allocator,
    st: store.Store,
    /// Whole config.json (accounts / teams / profiles).
    config_root: std.json.Value,
    /// The selected profile resolved to flat settings.
    cfg: config.Effective,
    /// Who is acting, recorded in the log ("cli", or the MCP client's name).
    by: []const u8 = "cli",
    /// Project the caller is working in; views are scoped to it.
    project: []const u8 = "default",
    /// Widen list/filter/search/now/history/scrape to every project.
    all_projects: bool = false,
    /// What this command logged, used as the git commit message.
    changes: std.ArrayList([]const u8) = .empty,
    /// Process environment, for notifier secrets (`*_env` config fields).
    env: ?notify.Env = null,
    /// Folder the caller works in (git branch/commit for checkpoints); "" = unknown.
    dir: []const u8 = "",
    /// Tasks this command logged something for (the MCP server tracks them per session).
    touched: std.ArrayList([]const u8) = .empty,

    /// `profile` overrides the config's active_profile ("" = use it).
    /// The store at `root` is created (and git-initialised) when missing.
    pub fn open(io: Io, arena: Allocator, root: []const u8, profile: []const u8, project: []const u8) !App {
        try ensureHome(io, arena, root);
        const dir = try Io.Dir.cwd().openDir(io, root, .{});
        const st: store.Store = .{ .io = io, .arena = arena, .root = root, .dir = dir };
        const cr = try config.load(io, arena, dir);
        const eff = config.effective(cr, profile) catch |err| switch (err) {
            // keep working (local tasks need no profile); Monday commands report it
            error.UnknownProfile => config.Effective{ .profile = profile },
        };
        return .{ .io = io, .arena = arena, .st = st, .config_root = cr, .cfg = eff, .project = if (project.len > 0) project else "default" };
    }

    pub fn close(app: *App) void {
        app.st.dir.close(app.io);
    }

    pub fn log(app: *App, task: []const u8, kind: []const u8, msg: []const u8) !void {
        try app.st.log(task, kind, msg, app.by);
        if (task.len > 0) try app.touched.append(app.arena, task);
        try app.changes.append(app.arena, try std.fmt.allocPrint(app.arena, "{s}{s}{s}: {s}", .{ task, if (task.len > 0) " " else "", kind, msg }));
    }

    pub fn inScope(app: *const App, t: Task) bool {
        return app.all_projects or std.mem.eql(u8, t.project, app.project);
    }

    /// Commit everything this command changed, if the store is a git repo.
    /// Failures (no git, lock held by another agent) only print a warning to stderr:
    /// the files are already saved and the next commit picks them up.
    pub fn commit(app: *App) void {
        if (app.changes.items.len == 0) return;
        const git_dir = std.fs.path.join(app.arena, &.{ app.st.root, ".git" }) catch return;
        Io.Dir.cwd().access(app.io, git_dir, .{}) catch return;
        var msg: Io.Writer.Allocating = .init(app.arena);
        const first = app.changes.items[0];
        msg.writer.print("[{s}] {s}", .{ app.project, first[0..@min(first.len, 72)] }) catch return;
        if (app.changes.items.len > 1) {
            msg.writer.writeAll("\n\n") catch return;
            for (app.changes.items) |c| msg.writer.print("- {s}\n", .{c}) catch return;
        }
        msg.writer.print("\nby: {s}\n", .{app.by}) catch return;
        if (!runGit(app.io, app.st.root, &.{ "add", "-A" })) return;
        if (!runGit(app.io, app.st.root, &.{ "commit", "-q", "--no-verify", "-m", msg.written() })) {
            // no user.name/email configured: commit as ztask instead of losing history
            _ = runGit(app.io, app.st.root, &.{ "-c", "user.name=ztask", "-c", "user.email=ztask@localhost", "commit", "-q", "--no-verify", "-m", msg.written() });
        }
        app.changes.clearRetainingCapacity();
    }
};

/// Run git in `cwd` with output on stderr; returns whether it succeeded.
fn runGit(io: Io, cwd: []const u8, args: []const []const u8) bool {
    var argv_buf: [16][]const u8 = undefined;
    argv_buf[0] = "git";
    @memcpy(argv_buf[1 .. args.len + 1], args);
    var child = std.process.spawn(io, .{
        .argv = argv_buf[0 .. args.len + 1],
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .{ .file = Io.File.stderr() },
        .stderr = .inherit,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return term.success();
}

/// Create the store layout (tasks/, scripts/, config, .gitignore, git repo) if missing.
pub fn ensureHome(io: Io, arena: Allocator, root: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, root);
    var dir = try cwd.openDir(io, root, .{});
    defer dir.close(io);
    for ([_][]const u8{ "tasks", "scripts", "scripts/selectors", "snapshots" }) |d| try dir.createDirPath(io, d);
    try writeIfMissing(io, dir, ".gitignore", assets.ztask_gitignore, false);
    try ignoreLine(io, arena, dir, "run/");
    try writeIfMissing(io, dir, "README.md", assets.ztask_readme, false);
    try writeIfMissing(io, dir, "log.jsonl", "", false);
    // scripts follow this binary's version
    try writeIfChanged(io, arena, dir, "scripts/monday-scrape.ts", assets.scraper_ts);
    try writeIfChanged(io, arena, dir, "scripts/package.json", assets.scraper_package_json);
    try writeIfChanged(io, arena, dir, "scripts/tsconfig.json", assets.scraper_tsconfig);
    try writeIfChanged(io, arena, dir, "scripts/selectors/monday.json", assets.scraper_layout);
    if (dir.access(io, config.file_name, .{})) |_| {} else |_| {
        try config.save(io, arena, dir, try config.load(io, arena, dir));
    }
    if (dir.access(io, ".git", .{})) |_| {} else |_| {
        if (runGit(io, root, &.{ "init", "-q" })) {
            _ = runGit(io, root, &.{ "add", "-A" });
            if (!runGit(io, root, &.{ "commit", "-q", "--no-verify", "-m", "ztask: initialise store" }))
                _ = runGit(io, root, &.{ "-c", "user.name=ztask", "-c", "user.email=ztask@localhost", "commit", "-q", "--no-verify", "-m", "ztask: initialise store" });
        }
    }
}

/// Add `line` to an existing store's .gitignore (stores made by older versions).
fn ignoreLine(io: Io, arena: Allocator, dir: Io.Dir, line: []const u8) !void {
    const old = dir.readFileAlloc(io, ".gitignore", arena, .limited(1 << 20)) catch return;
    var it = std.mem.tokenizeAny(u8, old, "\r\n");
    while (it.next()) |l| if (std.mem.eql(u8, std.mem.trim(u8, l, " "), line)) return;
    const sep = if (old.len > 0 and old[old.len - 1] != '\n') "\n" else "";
    try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = try std.mem.concat(arena, u8, &.{ old, sep, line, "\n" }) });
}

fn writeIfChanged(io: Io, arena: Allocator, dir: Io.Dir, sub: []const u8, data: []const u8) !void {
    if (dir.readFileAlloc(io, sub, arena, .limited(8 << 20))) |old| {
        if (std.mem.eql(u8, old, data)) return;
    } else |_| {}
    try dir.writeFile(io, .{ .sub_path = sub, .data = data });
}

/// Write a message for the user/agent and abort the command.
pub fn fail(w: *Io.Writer, comptime fmt: []const u8, args: anytype) error{Reported} {
    w.print("error: " ++ fmt ++ "\n", args) catch {};
    return error.Reported;
}

pub fn parseStatus(s: []const u8) ?Status {
    if (std.meta.stringToEnum(Status, s)) |v| return v;
    const aliases = [_]struct { []const u8, Status }{
        .{ "in-progress", .in_progress }, .{ "doing", .in_progress }, .{ "wip", .in_progress },
        .{ "now", .in_progress },         .{ "plan", .planned },      .{ "next", .planned },
        .{ "stuck", .blocked },           .{ "complete", .done },     .{ "closed", .done },
        .{ "canceled", .cancelled },      .{ "open", .todo },
    };
    for (aliases) |a| if (std.ascii.eqlIgnoreCase(a[0], s)) return a[1];
    return null;
}

fn isClosed(s: Status) bool {
    return s == .done or s == .cancelled;
}

// ------------------------------------------------------------------ init / setup

pub const InitOptions = struct {
    board_url: []const u8 = "",
    user: []const u8 = "",
    /// account / profile names to create from board_url + user (derived when empty)
    account: []const u8 = "",
    profile: []const u8 = "",
    force: bool = false,
};

/// Initialise the global store at `root` and optionally seed an account + profile.
pub fn init(io: Io, arena: Allocator, root: []const u8, opts: InitOptions, w: *Io.Writer) Error!void {
    try ensureHome(io, arena, root);
    var dir = try Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);

    if (opts.force) dir.deleteFile(io, config.file_name) catch {};
    var cr = try config.load(io, arena, dir); // also migrates a v1 config
    if (opts.board_url.len > 0 or opts.user.len > 0) {
        const acct_url = config.accountUrlFromBoard(opts.board_url);
        const acct = if (opts.account.len > 0) opts.account else if (acct_url.len > 0) config.accountNameFromUrl(acct_url) else "default";
        const prof = if (opts.profile.len > 0) opts.profile else "default";
        const ap = try std.fmt.allocPrint(arena, "accounts.{s}", .{acct});
        if (acct_url.len > 0) try config.setPath(arena, &cr, try cat(arena, ap, ".url"), .{ .string = acct_url });
        if (opts.user.len > 0) try config.setPath(arena, &cr, try cat(arena, ap, ".user"), .{ .string = opts.user });
        if (config.getPath(cr, try cat(arena, ap, ".token_env")) == null)
            try config.setPath(arena, &cr, try cat(arena, ap, ".token_env"), .{ .string = "MONDAY_API_TOKEN" });
        const pp = try std.fmt.allocPrint(arena, "profiles.{s}", .{prof});
        try config.setPath(arena, &cr, try cat(arena, pp, ".account"), .{ .string = acct });
        if (opts.board_url.len > 0) try config.setPath(arena, &cr, try cat(arena, pp, ".board_url"), .{ .string = opts.board_url });
        if (config.getPath(cr, try cat(arena, pp, ".browser")) == null)
            try config.setPath(arena, &cr, try cat(arena, pp, ".browser"), try config.defaultBrowser(arena, prof));
        if (config.str(cr, "active_profile").len == 0) try cr.object.put(arena, "active_profile", .{ .string = prof });
    }
    try config.save(io, arena, dir, cr);
    _ = runGit(io, root, &.{ "add", "-A" });
    _ = runGit(io, root, &.{ "commit", "-q", "--no-verify", "-m", "ztask: init / configure" });

    const eff = config.effective(cr, "") catch config.Effective{};
    try w.print(
        \\Initialized {s}
        \\  profile: {s}   account: {s}   team: {s}
        \\  board:   {s}
        \\  user:    {s}
        \\Tasks are local; create them with `ztask create "<title>"`.
        \\Configure Monday access with `ztask account add`, `ztask team add`, `ztask profile add/use`.
        \\
    , .{
        root,
        orDash(eff.profile),
        orDash(eff.account),
        orDash(eff.team),
        orDash(eff.board_url),
        orDash(eff.user),
    });
}

pub fn orDash(s: []const u8) []const u8 {
    return if (s.len > 0) s else "-";
}

fn cat(arena: Allocator, a: []const u8, b: []const u8) ![]u8 {
    return std.mem.concat(arena, u8, &.{ a, b });
}

fn writeIfMissing(io: Io, dir: Io.Dir, sub: []const u8, data: []const u8, force: bool) !void {
    if (!force) {
        if (dir.access(io, sub, .{})) |_| return else |_| {}
    }
    try dir.writeFile(io, .{ .sub_path = sub, .data = data });
}

fn exeName(comptime base: []const u8) []const u8 {
    return if (builtin.os.tag == .windows) base ++ ".cmd" else base;
}

pub fn runChild(app: *App, w: *Io.Writer, argv: []const []const u8, cwd_path: []const u8) Error!void {
    // Child stdout must never reach our stdout (it is the MCP channel); send it to stderr.
    var child = std.process.spawn(app.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd_path },
        .stdin = .ignore,
        .stdout = .{ .file = Io.File.stderr() },
        .stderr = .inherit,
    }) catch |err| return fail(w, "could not start `{s}`: {t}. Is it installed and on PATH?", .{ argv[0], err });
    const term = child.wait(app.io) catch |err| return fail(w, "waiting for `{s}` failed: {t}", .{ argv[0], err });
    if (!term.success()) return fail(w, "`{s}` failed ({any}); see its stderr output", .{ argv[0], term });
}

pub fn setup(app: *App, w: *Io.Writer) Error!void {
    const scripts = try app.st.path("scripts");
    try runChild(app, w, &.{ exeName("npm"), "install", "--no-fund", "--no-audit" }, scripts);
    // with channel "chrome"/"msedge" Playwright drives your installed browser; this is the fallback
    try runChild(app, w, &.{ exeName("npx"), "playwright", "install", "chromium" }, scripts);
    try w.print("Scraper dependencies installed in {s}\n", .{scripts});
}

// ------------------------------------------------------------------ resolve / print

/// Resolve by id ("T-12", "t-12" or "12"), Monday item id, or unique title substring.
/// Empty query = current task.
pub fn resolve(app: *App, w: *Io.Writer, query: []const u8) Error!Task {
    var q = std.mem.trim(u8, query, " \t");
    if (q.len == 0) {
        const st = try app.st.loadState();
        q = st.currentOf(app.project);
        if (q.len == 0) return fail(w, "no task given and no current task in project \"{s}\" (set one with status in_progress)", .{app.project});
    }
    const tasks = try app.st.loadTasks();
    for (tasks) |t| if (std.ascii.eqlIgnoreCase(t.id, q)) return t;
    if (std.fmt.parseInt(u64, q, 10)) |n| {
        for (tasks) |t| if (store.idNumber(t.id) == n and std.ascii.startsWithIgnoreCase(t.id, "T-")) return t;
    } else |_| {}
    for (tasks) |t| if (t.monday.id.len > 0 and std.mem.eql(u8, t.monday.id, q)) return t;

    var hit: ?Task = null;
    var count: usize = 0;
    // a title match in the current project wins over matches elsewhere
    for (tasks) |t| if (std.mem.eql(u8, t.project, app.project) and std.ascii.findIgnoreCase(t.title, q) != null) {
        hit = t;
        count += 1;
    };
    if (count == 1) return hit.?;
    count = 0;
    for (tasks) |t| if (std.ascii.findIgnoreCase(t.title, q) != null) {
        hit = t;
        count += 1;
    };
    if (count == 1) return hit.?;
    if (count == 0) return fail(w, "no task matches \"{s}\" (try list or search)", .{q});
    try w.print("error: \"{s}\" matches {d} tasks, use the id:\n", .{ q, count });
    for (tasks) |t| if (std.ascii.findIgnoreCase(t.title, q) != null) try w.print("  {s}  {s}\n", .{ t.id, t.title });
    return error.Reported;
}

fn icon(s: Status) []const u8 {
    return switch (s) {
        .todo => "[ ]",
        .planned => "[~]",
        .in_progress => "[>]",
        .blocked => "[!]",
        .done => "[x]",
        .cancelled => "[-]",
    };
}

fn writeTaskLine(app: *const App, w: *Io.Writer, t: Task, st: store.State) !void {
    const star: []const u8 = if (std.mem.eql(u8, t.id, st.currentOf(t.project))) "*" else " ";
    try w.print("{s}{s} {s}  {s}", .{ star, icon(t.status), t.id, t.title });
    if (!std.mem.eql(u8, t.project, app.project)) try w.print("  @{s}", .{if (t.project.len > 0) t.project else "?"});
    if (t.priority.len > 0) try w.print("  ({s})", .{t.priority});
    for (t.tags) |tag| try w.print(" #{s}", .{tag});
    if (t.remind.len > 0) try w.print("  [remind: {s}]", .{t.remind});
    if (t.monday.url.len > 0 or t.monday.id.len > 0) {
        try w.writeAll("  [monday");
        if (t.monday.status.len > 0) try w.print(": {s}", .{t.monday.status});
        if (t.monday.updates.len > 0) try w.print(", {d} update(s)", .{t.monday.updates.len});
        try w.writeAll("]");
    }
    try w.writeByte('\n');
}

fn lastEvent(events: []const Event, task_id: []const u8, kinds: []const []const u8) ?Event {
    var i = events.len;
    while (i > 0) {
        i -= 1;
        const e = events[i];
        if (!std.mem.eql(u8, e.task, task_id)) continue;
        for (kinds) |k| if (std.mem.eql(u8, e.kind, k)) return e;
    }
    return null;
}

// ------------------------------------------------------------------ create / update

pub const CreateOptions = struct {
    title: []const u8,
    description: []const u8 = "",
    status: []const u8 = "",
    priority: []const u8 = "",
    tags: []const []const u8 = &.{},
    monday_url: []const u8 = "",
};

pub fn create(app: *App, w: *Io.Writer, opts: CreateOptions) Error!void {
    const title = std.mem.trim(u8, opts.title, " \t\r\n");
    if (title.len == 0) return fail(w, "a title is required", .{});
    const status: Status = if (opts.status.len == 0) .todo else parseStatus(opts.status) orelse
        return fail(w, "unknown status \"{s}\" (todo|planned|in_progress|blocked|done|cancelled)", .{opts.status});
    const ts_now = try store.nowIso(app.io, app.arena);
    var t: Task = .{
        .id = try store.nextId(app.arena, try app.st.loadTasks()),
        .title = title,
        .description = opts.description,
        .status = status,
        .priority = opts.priority,
        .tags = opts.tags,
        .created = ts_now,
        .updated = ts_now,
        .project = app.project,
    };
    if (opts.monday_url.len > 0) t.monday = linkRemote(opts.monday_url);
    try app.st.saveTask(t);
    try app.log(t.id, "create", try std.fmt.allocPrint(app.arena, "{s} [{t}]", .{ title, status }));
    if (status == .in_progress) try setCurrent(app, t.project, t.id);
    try w.print("Created {s}\n", .{t.id});
    try writeTaskLine(app, w, t, try app.st.loadState());
    if (notify.Event.fromStatus(status)) |ev| try push(app, w, t, ev, opts.description);
}

fn linkRemote(url: []const u8) store.Remote {
    var r: store.Remote = .{ .url = url };
    if (std.mem.find(u8, url, "/pulses/")) |i| {
        const rest = url[i + "/pulses/".len ..];
        var j: usize = 0;
        while (j < rest.len and std.ascii.isDigit(rest[j])) j += 1;
        r.id = rest[0..j];
    } else if (url.len > 0 and std.ascii.isDigit(url[0])) {
        r = .{ .id = url };
    }
    return r;
}

fn setCurrent(app: *App, project: []const u8, id: []const u8) !void {
    var st = try app.st.loadState();
    if (id.len == 0) {
        _ = st.current.map.orderedRemove(project);
    } else {
        try st.current.map.put(app.arena, project, id);
    }
    try app.st.saveState(st);
}

pub const UpdateOptions = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    status: ?[]const u8 = null,
    priority: ?[]const u8 = null,
    tags: ?[]const []const u8 = null,
    monday_url: ?[]const u8 = null,
    /// stale reminders: daily | urgent | off | "" (default)
    remind: ?[]const u8 = null,
    /// progress note appended to the log
    note: ?[]const u8 = null,
    /// planned next step appended to the log
    plan: ?[]const u8 = null,
    /// Push this note to the user even without a major status change
    /// ("attention": the user must do or decide something).
    notify: bool = false,
};

pub fn update(app: *App, w: *Io.Writer, query: []const u8, opts: UpdateOptions) Error!void {
    var t = try resolve(app, w, query);
    var changed = false;
    var summary: Io.Writer.Allocating = .init(app.arena);
    const sw = &summary.writer;

    if (opts.title) |v| if (!std.mem.eql(u8, v, t.title)) {
        try sw.print("title: \"{s}\" -> \"{s}\"; ", .{ t.title, v });
        t.title = v;
        changed = true;
    };
    if (opts.description) |v| if (!std.mem.eql(u8, v, t.description)) {
        try sw.writeAll("description updated; ");
        t.description = v;
        changed = true;
    };
    if (opts.priority) |v| if (!std.mem.eql(u8, v, t.priority)) {
        try sw.print("priority: {s} -> {s}; ", .{ if (t.priority.len > 0) t.priority else "-", v });
        t.priority = v;
        changed = true;
    };
    if (opts.tags) |v| {
        try sw.writeAll("tags updated; ");
        t.tags = v;
        changed = true;
    }
    if (opts.monday_url) |v| {
        try sw.print("linked to monday {s}; ", .{v});
        t.monday = linkRemote(v);
        changed = true;
    }
    if (opts.remind) |v| {
        const ok = for ([_][]const u8{ "", "daily", "urgent", "off", "default" }) |r| {
            if (std.mem.eql(u8, r, v)) break true;
        } else false;
        if (!ok) return fail(w, "unknown remind \"{s}\" (daily|urgent|off|default)", .{v});
        const r = if (std.mem.eql(u8, v, "default")) "" else v;
        if (!std.mem.eql(u8, r, t.remind)) {
            try sw.print("remind: {s} -> {s}; ", .{ if (t.remind.len > 0) t.remind else "default", if (r.len > 0) r else "default" });
            t.remind = r;
            changed = true;
        }
    }
    var status_msg: []const u8 = "";
    if (opts.status) |v| {
        const s = parseStatus(v) orelse
            return fail(w, "unknown status \"{s}\" (todo|planned|in_progress|blocked|done|cancelled)", .{v});
        if (s != t.status) {
            status_msg = try std.fmt.allocPrint(app.arena, "{t} -> {t}", .{ t.status, s });
            t.status = s;
            changed = true;
        }
    }
    if (!changed and opts.note == null and opts.plan == null)
        return fail(w, "nothing to update (give status, title, description, priority, tags, remind, note or plan)", .{});

    if (changed) {
        t.updated = try store.nowIso(app.io, app.arena);
        try app.st.saveTask(t);
    }
    if (summary.written().len > 0) try app.log(t.id, "update", std.mem.trimEnd(u8, summary.written(), "; "));
    if (status_msg.len > 0) {
        try app.log(t.id, "status", status_msg);
        const st = try app.st.loadState();
        if (t.status == .in_progress) {
            try setCurrent(app, t.project, t.id);
        } else if (std.mem.eql(u8, st.currentOf(t.project), t.id)) {
            try setCurrent(app, t.project, "");
        }
    }
    if (opts.note) |n| if (std.mem.trim(u8, n, " \t\r\n").len > 0) try app.log(t.id, "note", try stampDecision(app, n));
    if (opts.plan) |p| if (std.mem.trim(u8, p, " \t\r\n").len > 0) try app.log(t.id, "plan", p);

    try w.print("Updated {s}", .{t.id});
    if (status_msg.len > 0) try w.print(" ({s})", .{status_msg});
    try w.writeByte('\n');
    try writeTaskLine(app, w, t, try app.st.loadState());

    // major change (status) is always pushed; anything else only when asked
    const major: ?notify.Event = if (status_msg.len > 0) notify.Event.fromStatus(t.status) else null;
    const ev = major orelse if (opts.notify) notify.Event.attention else null;
    if (ev) |e| try push(app, w, t, e, opts.note orelse opts.plan orelse "");
}

// ------------------------------------------------------------------ decisions

/// A note that records what the user decided: "Decisão: ..." or "Decision: ...",
/// optionally after its "[HH:MM:SS YYYY-MM-DD] " stamp.
pub fn isDecision(note: []const u8) bool {
    return decisionBody(note) != null;
}

/// The text after the stamp, starting at "Decisão:"/"Decision:"; null when not a decision.
fn decisionBody(note: []const u8) ?[]const u8 {
    var s = std.mem.trimStart(u8, note, " \t\r\n");
    if (s.len > 0 and s[0] == '[') {
        const close = std.mem.findScalar(u8, s, ']') orelse return null;
        s = std.mem.trimStart(u8, s[close + 1 ..], " \t");
    }
    // ASCII case-insensitive; the UTF-8 bytes of "ã" compare as they are
    for ([_][]const u8{ "decisão:", "decisao:", "decision:" }) |p| {
        if (s.len >= p.len and std.ascii.eqlIgnoreCase(s[0..p.len], p)) return s;
    }
    return null;
}

/// Decision notes are stamped "[HH:MM:SS YYYY-MM-DD] " in local time (config `timezone`,
/// $TZ or /etc/localtime) when the writer did not stamp them.
fn stampDecision(app: *App, note: []const u8) ![]const u8 {
    const trimmed = std.mem.trimStart(u8, note, " \t\r\n");
    if (decisionBody(trimmed) == null or trimmed[0] == '[') return note;
    const utc = Io.Clock.real.now(app.io).toSeconds();
    return try std.fmt.allocPrint(app.arena, "{s} {s}", .{ try decisionStamp(app.arena, sched.Zone.load(app.io, app.arena, config.str(app.config_root, "timezone"), app.env), utc), trimmed });
}

/// "[HH:MM:SS YYYY-MM-DD]" for a UTC instant, in `zone`.
pub fn decisionStamp(arena: std.mem.Allocator, zone: sched.Zone, utc: i64) ![]const u8 {
    const local = utc + zone.offsetAt(utc);
    const c = sched.civil(local);
    return std.fmt.allocPrint(arena, "[{d:0>2}:{d:0>2}:{d:0>2} {d:0>4}-{d:0>2}-{d:0>2}]", .{
        c.hour, c.minute, @as(u8, @intCast(@mod(local, 60))), @as(u64, @intCast(c.year)), c.month, c.day,
    });
}

/// Every decision note of the task, oldest first, one per line ("  none" when there is none).
fn writeDecisions(w: *Io.Writer, events: []const Event, task_id: []const u8) !usize {
    var n: usize = 0;
    for (events) |e| {
        if (!std.mem.eql(u8, e.task, task_id) or !std.mem.eql(u8, e.kind, "note") or !isDecision(e.msg)) continue;
        try w.print("  {s}\n", .{std.mem.trim(u8, e.msg, " \t\r\n")});
        n += 1;
    }
    return n;
}

/// Send a task event to the configured notifiers; only failures are reported.
fn push(app: *App, w: *Io.Writer, t: Task, ev: notify.Event, note: []const u8) !void {
    if (!notify.anyWants(app.arena, app.config_root, app.env, ev)) return;
    const m = try templates.task(app.arena, ev, .{ .id = t.id, .title = t.title, .project = t.project }, try gitWhere(app, app.dir), note, app.by);
    _ = try send(app, w, m);
}

/// Deliver a templated message to every notifier that wants it, within each
/// notifier's daily limit (`max_per_day`). Failures are written to `w`.
pub fn send(app: *App, w: *Io.Writer, m: notify.Message) ![]notify.Outcome {
    return sendTo(app, w, m, .{});
}

pub fn sendTo(app: *App, w: *Io.Writer, m: notify.Message, target: notify.Target) ![]notify.Outcome {
    var saved = try app.st.loadBudget();
    const now_s: u64 = @intCast(@max(0, Io.Clock.real.now(app.io).toSeconds()));
    const today = (try store.formatIso(app.arena, now_s))[0..10];
    var b: notify.Budget = .{ .day = today };
    if (std.mem.eql(u8, saved.day, today)) b.sent = saved.sent;
    var t = target;
    t.budget = &b;
    const outcomes = try notify.dispatch(app.io, app.arena, app.config_root, app.env, m, t);
    try notify.writeFailures(w, outcomes);
    var any = false;
    for (outcomes) |o| if (o.err == null) {
        any = true;
    };
    if (any) {
        saved = .{ .day = today, .sent = b.sent };
        app.st.saveBudget(saved) catch {};
    }
    return outcomes;
}

/// Repository, worktree and branch of `dir` (empty fields outside git).
pub fn gitWhere(app: *App, dir: []const u8) !templates.Where {
    if (dir.len == 0) return .{};
    const r = (store.findRepo(app.io, app.arena, dir) catch null) orelse return .{};
    return .{
        .repo = std.fs.path.basename(r.main),
        .worktree = r.worktree,
        .branch = gitOut(app, r.worktree, &.{ "rev-parse", "--abbrev-ref", "HEAD" }),
    };
}

// ------------------------------------------------------------------ notifiers

pub const NotifierOptions = struct {
    type: ?[]const u8 = null,
    url: ?[]const u8 = null,
    url_env: ?[]const u8 = null,
    token_env: ?[]const u8 = null,
    chat_id: ?[]const u8 = null,
    webhook_env: ?[]const u8 = null,
    /// gopush
    server: ?[]const u8 = null,
    topic: ?[]const u8 = null,
    identity_file: ?[]const u8 = null,
    ca_file: ?[]const u8 = null,
    events: ?[]const []const u8 = null,
    enabled: ?bool = null,
    /// sends a day at most ("0" = no limit)
    max_per_day: ?[]const u8 = null,
};

fn notifiersPtr(app: *App) !*std.json.Value {
    const gop = try app.config_root.object.getOrPut(app.arena, notify.section);
    if (!gop.found_existing or gop.value_ptr.* != .object) gop.value_ptr.* = config.emptyObject();
    return gop.value_ptr;
}

/// `ztask notify add|set <name> --type ntfy|telegram|slack|gopush ...`
pub fn notifierSet(app: *App, w: *Io.Writer, name: []const u8, o: NotifierOptions, creating: bool) Error!void {
    if (name.len == 0) return fail(w, "a notifier name is required", .{});
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_'))
        return fail(w, "name \"{s}\" may only contain letters, digits, '-' and '_'", .{name});
    const all = try notifiersPtr(app);
    const fresh = !all.object.contains(name);
    if (!creating and fresh) return fail(w, "no notifier \"{s}\" (use `ztask notify add`)", .{name});
    if (o.webhook_env) |v| if (std.mem.startsWith(u8, v, "http"))
        return fail(w, "--webhook-env takes the NAME of an environment variable holding the webhook URL, not the URL", .{});
    if (o.token_env) |v| if (std.mem.findScalar(u8, v, ':') != null)
        return fail(w, "--token-env takes the NAME of an environment variable holding the token, not the token", .{});
    const gop = try all.object.getOrPut(app.arena, name);
    if (!gop.found_existing or gop.value_ptr.* != .object) gop.value_ptr.* = config.emptyObject();
    const e = gop.value_ptr;
    const put = struct {
        fn s(a: *App, obj: *std.json.Value, key: []const u8, val: ?[]const u8) !void {
            if (val) |v| {
                if (v.len == 0) _ = obj.object.orderedRemove(key) else try obj.object.put(a.arena, key, .{ .string = v });
            }
        }
    };
    try put.s(app, e, "type", o.type);
    try put.s(app, e, "url", o.url);
    try put.s(app, e, "url_env", o.url_env);
    try put.s(app, e, "token_env", o.token_env);
    try put.s(app, e, "chat_id", o.chat_id);
    try put.s(app, e, "webhook_env", o.webhook_env);
    try put.s(app, e, "server", o.server);
    try put.s(app, e, "topic", o.topic);
    try put.s(app, e, "identity_file", o.identity_file);
    try put.s(app, e, "ca_file", o.ca_file);
    if (o.events) |evs| {
        var arr = std.json.Array.init(app.arena);
        for (evs) |ev| {
            if (std.meta.stringToEnum(notify.Event, ev) == null)
                return fail(w, "unknown event \"{s}\" (started|done|blocked|cancelled|attention|unfinished|schedule|missed|handoff|offline)", .{ev});
            try arr.append(.{ .string = ev });
        }
        try e.object.put(app.arena, "events", .{ .array = arr });
    }
    if (o.enabled) |b| try e.object.put(app.arena, "enabled", .{ .bool = b });
    if (o.max_per_day) |m| {
        const n = std.fmt.parseInt(u32, m, 10) catch return fail(w, "--max-per-day takes a number (0 = no limit)", .{});
        if (n == 0) _ = e.object.orderedRemove("max_per_day") else try e.object.put(app.arena, "max_per_day", .{ .integer = n });
    }
    // validate the shape (secrets may legitimately be missing in this shell)
    _ = notify.fromConfig(app.arena, name, e.*, app.env) catch |err| switch (err) {
        error.MissingSecret => try w.print("note: the secret's environment variable is not set in this shell; set it where ztask/the MCP server runs\n", .{}),
        error.UnknownNotifierType => return fail(w, "--type must be ntfy, telegram, slack or gopush", .{}),
        error.MissingNotifierField => return fail(w, "{s}", .{switch (std.meta.stringToEnum(notify.Kind, config.str(e.*, "type")).?) {
            .ntfy => "ntfy needs --url https://ntfy.sh/<topic> (or --url-env VAR)",
            .telegram => "telegram needs --token-env VAR and --chat <chat id>",
            .slack => "slack needs --webhook-env VAR",
            .gopush => "gopush needs --server https://<host> --topic <topic> --identity-file ~/.gopush/topics/<topic>.json",
        }}),
        else => return fail(w, "invalid notifier: {t}", .{err}),
    };
    try config.save(app.io, app.arena, app.st.dir, app.config_root);
    try w.print("{s} notifier {s}\n", .{ if (fresh) "Added" else "Updated", name });
    try notifierList(app, w, name);
}

pub fn notifierList(app: *App, w: *Io.Writer, only: []const u8) Error!void {
    const entries = config.section(app.config_root, notify.section) orelse return w.writeAll("No notifiers (ztask notify add <name> --type gopush|ntfy|telegram|slack ...)\n");
    if (entries.count() == 0) return w.writeAll("No notifiers (ztask notify add <name> --type gopush|ntfy|telegram|slack ...)\n");
    for (entries.keys(), entries.values()) |name, v| {
        if (only.len > 0 and !std.mem.eql(u8, name, only)) continue;
        const n = notify.fromConfig(app.arena, name, v, app.env);
        try w.print("  {s}  type={s}", .{ name, orDash(config.str(v, "type")) });
        if (n) |ok| {
            try w.writeAll("  events=");
            for (ok.events, 0..) |ev, i| try w.print("{s}{t}", .{ if (i > 0) "," else "", ev });
            if (ok.max_per_day > 0) {
                const b = try app.st.loadBudget();
                const now_s: u64 = @intCast(@max(0, Io.Clock.real.now(app.io).toSeconds()));
                const today = (try store.formatIso(app.arena, now_s))[0..10];
                const used: u32 = if (std.mem.eql(u8, b.day, today)) b.sent.map.get(name) orelse 0 else 0;
                try w.print("  limit={d}/day (sent today: {d})", .{ ok.max_per_day, used });
            }
            if (!ok.enabled) try w.writeAll("  (disabled)");
            try w.writeAll("  ready\n");
        } else |err| try w.print("  NOT READY: {t}\n", .{err});
    }
}

/// `ztask notify show <name>`: the stored entry (secrets are only env-var names).
pub fn notifierShow(app: *App, w: *Io.Writer, name: []const u8) Error!void {
    const entries = config.section(app.config_root, notify.section) orelse return fail(w, "no notifier \"{s}\"", .{name});
    const v = entries.get(name) orelse return fail(w, "no notifier \"{s}\" (ztask notify list)", .{name});
    try notifierList(app, w, name);
    try std.json.Stringify.value(v, .{ .whitespace = .indent_2 }, w);
    try w.writeByte('\n');
}

pub fn notifierRemove(app: *App, w: *Io.Writer, name: []const u8) Error!void {
    const all = try notifiersPtr(app);
    if (!all.object.orderedRemove(name)) return fail(w, "no notifier \"{s}\"", .{name});
    try config.save(app.io, app.arena, app.st.dir, app.config_root);
    try w.print("Removed notifier {s}\n", .{name});
}

/// Send a test message to one notifier (or all), reporting each result.
pub fn notifierTest(app: *App, w: *Io.Writer, name: []const u8) Error!void {
    var sink: Io.Writer.Allocating = .init(app.arena);
    const outcomes = try sendTo(app, &sink.writer, try templates.testMessage(app.arena, app.project, app.by), .{ .only = name, .force = true });
    if (outcomes.len == 0) return fail(w, "{s}", .{if (name.len > 0) "no such notifier" else "no notifiers configured"});
    for (outcomes) |o| if (o.err) |e| try w.print("  {s}: FAILED {s}\n", .{ o.name, e }) else try w.print("  {s}: sent\n", .{o.name});
}

// ------------------------------------------------------------------ list / filter / search

pub const Filter = struct {
    /// comma separated statuses, e.g. "todo,planned"
    status: []const u8 = "",
    priority: []const u8 = "",
    tag: []const u8 = "",
    /// only tasks linked (true) / not linked (false) to Monday
    linked: ?bool = null,
    /// include done and cancelled tasks
    all: bool = false,
};

fn matchesFilter(t: Task, f: Filter) bool {
    if (f.status.len > 0) {
        var ok = false;
        var it = std.mem.tokenizeAny(u8, f.status, ", ");
        while (it.next()) |s| if (parseStatus(s)) |st| {
            if (st == t.status) ok = true;
        };
        if (!ok) return false;
    } else if (!f.all and isClosed(t.status)) return false;
    if (f.priority.len > 0 and !std.ascii.eqlIgnoreCase(f.priority, t.priority)) return false;
    if (f.tag.len > 0) {
        const has = for (t.tags) |tag| {
            if (std.ascii.eqlIgnoreCase(tag, f.tag)) break true;
        } else false;
        if (!has) return false;
    }
    if (f.linked) |want| if (want != (t.monday.url.len > 0 or t.monday.id.len > 0)) return false;
    return true;
}

pub fn list(app: *App, w: *Io.Writer, f: Filter) Error!void {
    const tasks = try app.st.loadTasks();
    const st = try app.st.loadState();
    var shown: usize = 0;
    var hidden: usize = 0;
    for (tasks) |t| {
        if (!app.inScope(t)) continue;
        if (!matchesFilter(t, f)) {
            if (f.status.len == 0 and isClosed(t.status)) hidden += 1;
            continue;
        }
        try writeTaskLine(app, w, t, st);
        shown += 1;
    }
    if (shown == 0) try w.print("No matching tasks in project \"{s}\"{s}.\n", .{ app.project, if (app.all_projects) " or any other" else " (all_projects widens the view)" });
    if (hidden > 0 and !f.all) try w.print("({d} done/cancelled hidden; use all)\n", .{hidden});
}

/// Case-insensitive search over title, description, tags, log notes and the
/// scraped Monday description/updates. Every word must match somewhere.
pub fn search(app: *App, w: *Io.Writer, query: []const u8, all: bool) Error!void {
    const q = std.mem.trim(u8, query, " \t");
    if (q.len == 0) return fail(w, "search query is empty", .{});
    const tasks = try app.st.loadTasks();
    const events = try app.st.loadEvents();
    const st = try app.st.loadState();
    var hits: usize = 0;
    for (tasks) |t| {
        if (!app.inScope(t)) continue;
        if (!all and t.status == .cancelled) continue;
        var where: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeAny(u8, q, " \t");
        var every = true;
        while (words.next()) |word| {
            const found = try findIn(app, t, events, word, &where);
            if (!found) every = false;
        }
        if (!every) continue;
        hits += 1;
        try writeTaskLine(app, w, t, st);
        // show at most two matching snippets per task
        for (where.items[0..@min(2, where.items.len)]) |s| try w.print("      {s}\n", .{s});
    }
    if (hits == 0) try w.print("No task matches \"{s}\".\n", .{q});
}

fn findIn(app: *App, t: Task, events: []const Event, word: []const u8, where: *std.ArrayList([]const u8)) !bool {
    if (std.ascii.findIgnoreCase(t.title, word) != null or std.ascii.findIgnoreCase(t.id, word) != null) return true;
    for (t.tags) |tag| if (std.ascii.findIgnoreCase(tag, word) != null) return true;
    if (std.ascii.findIgnoreCase(t.description, word)) |i| {
        try where.append(app.arena, try snippet(app.arena, "description", t.description, i));
        return true;
    }
    for (events) |e| {
        if (!std.mem.eql(u8, e.task, t.id)) continue;
        if (std.ascii.findIgnoreCase(e.msg, word)) |i| {
            const sn = try snippet(app.arena, e.kind, e.msg, i);
            for (where.items) |x| if (std.mem.eql(u8, x, sn)) return true;
            try where.append(app.arena, sn);
            return true;
        }
    }
    if (std.ascii.findIgnoreCase(t.monday.description, word)) |i| {
        try where.append(app.arena, try snippet(app.arena, "monday description", t.monday.description, i));
        return true;
    }
    for (t.monday.updates) |u| if (std.ascii.findIgnoreCase(u.text, word)) |i| {
        try where.append(app.arena, try snippet(app.arena, "monday update", u.text, i));
        return true;
    };
    return false;
}

fn snippet(arena: Allocator, label: []const u8, text: []const u8, at: usize) ![]const u8 {
    const from = if (at > 40) at - 40 else 0;
    const to = @min(text.len, at + 60);
    const piece = try arena.dupe(u8, text[from..to]);
    for (piece) |*c| if (c.* == '\n' or c.* == '\r') {
        c.* = ' ';
    };
    return std.fmt.allocPrint(arena, "{s}: {s}{s}{s}", .{ label, if (from > 0) "..." else "", piece, if (to < text.len) "..." else "" });
}

// ------------------------------------------------------------------ show / now / history

pub fn show(app: *App, w: *Io.Writer, query: []const u8) Error!void {
    const t = try resolve(app, w, query);
    try w.print("{s} {s}  {s}\n", .{ icon(t.status), t.id, t.title });
    try w.print("  status:   {t}\n", .{t.status});
    if (t.priority.len > 0) try w.print("  priority: {s}\n", .{t.priority});
    if (t.tags.len > 0) {
        try w.writeAll("  tags:    ");
        for (t.tags) |tag| try w.print(" #{s}", .{tag});
        try w.writeByte('\n');
    }
    try w.print("  created:  {s}\n  updated:  {s}\n", .{ t.created, t.updated });
    if (t.description.len > 0) try w.print("\nDescription:\n{s}\n", .{t.description});

    if (t.monday.url.len > 0 or t.monday.id.len > 0) {
        try w.print("\nMonday item {s} {s}\n", .{ t.monday.id, t.monday.url });
        if (t.monday.fetched_at.len == 0) {
            try w.writeAll("  (not scraped yet: run scrape_remote)\n");
        } else {
            try w.print("  scraped:  {s}\n", .{t.monday.fetched_at});
            if (t.monday.status.len > 0) try w.print("  status:   {s}\n", .{t.monday.status});
            if (t.monday.priority.len > 0) try w.print("  priority: {s}\n", .{t.monday.priority});
            var fit = t.monday.fields.map.iterator();
            while (fit.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "status") or std.mem.eql(u8, kv.key_ptr.*, "priority")) continue;
                try w.print("  {s}: {s}\n", .{ kv.key_ptr.*, kv.value_ptr.* });
            }
            if (t.monday.description.len > 0) try w.print("  description:\n    {s}\n", .{t.monday.description});
            if (t.monday.updates.len > 0) try w.print("  updates ({d}, newest first):\n", .{t.monday.updates.len});
            for (t.monday.updates[0..@min(10, t.monday.updates.len)]) |u| {
                try w.print("    - {s} {s}:\n", .{ u.created_at, u.author });
                var lines = std.mem.splitScalar(u8, u.text, '\n');
                while (lines.next()) |line| try w.print("        {s}\n", .{line});
            }
        }
    }
    var cps_n: usize = 0;
    for (try app.st.loadCheckpoints()) |c| if (std.mem.eql(u8, c.task, t.id)) {
        if (cps_n == 0) try w.writeAll("\nCheckpoints (resume_task / `ztask resume` prints the latest handoff):\n");
        cps_n += 1;
        try w.print("  {s}  {s}  {s}{s}\n", .{ c.id, c.created, firstLine(c.summary), if (c.auto) "  (auto)" else "" });
    };
    try w.writeAll("\nLog:\n");
    try history(app, w, t.id, 50);
}

/// The "keep me up to date" view: what is being done now, what is planned,
/// what is blocked, and the latest activity.
pub fn now(app: *App, w: *Io.Writer) Error!void {
    const tasks = try app.st.loadTasks();
    const events = try app.st.loadEvents();
    const sections = [_]struct { Status, []const u8 }{
        .{ .in_progress, "Doing now" },
        .{ .planned, "Planned next" },
        .{ .blocked, "Blocked" },
    };
    const st = try app.st.loadState();
    const cps = try app.st.loadCheckpoints();
    try w.print("Project: {s}\n\n", .{if (app.all_projects) "(all projects)" else app.project});
    for (sections) |sec| {
        try w.print("{s}:\n", .{sec[1]});
        var n: usize = 0;
        for (tasks) |t| {
            if (t.status != sec[0] or !app.inScope(t)) continue;
            n += 1;
            try writeTaskLine(app, w, t, st);
            if (lastEvent(events, t.id, &.{"plan"})) |e| try w.print("      plan: {s}\n", .{e.msg});
            if (lastEvent(events, t.id, &.{"note"})) |e| try w.print("      last: {s} ({s})\n", .{ e.msg, e.ts });
            if (latestCheckpoint(cps, t.id)) |c| try w.print("      handoff: {s} ({s}), next: {s}\n", .{ c.id, c.created, firstLine(c.next) });
        }
        if (n == 0) try w.writeAll("  (none)\n");
        try w.writeByte('\n');
    }
    var todo: usize = 0;
    var done_n: usize = 0;
    for (tasks) |t| if (app.inScope(t)) switch (t.status) {
        .todo => todo += 1,
        .done => done_n += 1,
        else => {},
    };
    try w.print("Backlog: {d} todo, {d} done.\n\nRecent activity:\n", .{ todo, done_n });
    try history(app, w, "", 8);
}

pub fn history(app: *App, w: *Io.Writer, task_id: []const u8, limit: usize) Error!void {
    const events = try app.st.loadEvents();
    // without a task, keep the events of tasks in scope (plus global ones like sync)
    var scope: std.StringHashMapUnmanaged(void) = .empty;
    if (task_id.len == 0 and !app.all_projects) {
        for (try app.st.loadTasks()) |t| if (app.inScope(t)) try scope.put(app.arena, t.id, {});
    }
    var matching: std.ArrayList(Event) = .empty;
    for (events) |e| {
        if (task_id.len > 0 and !std.mem.eql(u8, e.task, task_id)) continue;
        if (task_id.len == 0 and !app.all_projects and e.task.len > 0 and !scope.contains(e.task)) continue;
        try matching.append(app.arena, e);
    }
    const items = matching.items;
    const first_i = if (limit > 0 and items.len > limit) items.len - limit else 0;
    if (items.len == 0) try w.writeAll("  (no events)\n");
    for (items[first_i..]) |e| {
        try w.print("  {s}  {s: <7}", .{ e.ts, e.kind });
        if (task_id.len == 0 and e.task.len > 0) try w.print(" {s}", .{e.task});
        try w.print("  {s}", .{e.msg});
        if (e.by.len > 0) try w.print("  ({s})", .{e.by});
        try w.writeByte('\n');
    }
}

// ------------------------------------------------------------------ checkpoints / handoffs

fn firstLine(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    const end = std.mem.findScalar(u8, t, '\n') orelse t.len;
    return std.mem.trimEnd(u8, t[0..@min(end, 120)], " \r");
}

fn latestCheckpoint(cps: []const store.Checkpoint, task_id: []const u8) ?store.Checkpoint {
    var i = cps.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, cps[i].task, task_id)) return cps[i];
    }
    return null;
}

/// Run git in `dir` and return its trimmed stdout ("" when git fails or is missing).
fn gitOut(app: *App, dir: []const u8, args: []const []const u8) []const u8 {
    var argv: [8][]const u8 = undefined;
    argv[0] = "git";
    @memcpy(argv[1 .. args.len + 1], args);
    const r = std.process.run(app.arena, app.io, .{
        .argv = argv[0 .. args.len + 1],
        .cwd = .{ .path = dir },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 16),
    }) catch return "";
    if (!r.term.success()) return "";
    return std.mem.trimEnd(u8, r.stdout, " \r\n");
}

/// Branch, commit and uncommitted files of the caller's working copy (empty outside git).
fn gitInfo(app: *App) !store.Git {
    if (app.dir.len == 0) return .{};
    const top = gitOut(app, app.dir, &.{ "rev-parse", "--show-toplevel" });
    if (top.len == 0) return .{ .dir = app.dir };
    var dirty: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, gitOut(app, app.dir, &.{ "status", "--porcelain" }), '\n');
    while (lines.next()) |l| if (std.mem.trim(u8, l, " ").len > 0) {
        if (dirty.items.len == 50) break;
        try dirty.append(app.arena, l);
    };
    return .{
        .dir = top,
        .branch = gitOut(app, app.dir, &.{ "rev-parse", "--abbrev-ref", "HEAD" }),
        .commit = gitOut(app, app.dir, &.{ "rev-parse", "--short", "HEAD" }),
        .dirty = dirty.items,
    };
}

pub const CheckpointOptions = struct {
    /// where things stand (default: the last note)
    summary: []const u8 = "",
    /// how to take off from here (default: the last plan)
    next: []const u8 = "",
    /// files to read first (default: the uncommitted files)
    files: []const []const u8 = &.{},
    auto: bool = false,
    /// print the full handoff afterwards
    quiet: bool = false,
};

/// Record a handoff for a task: summary, next steps, files and the git state.
pub fn checkpoint(app: *App, w: *Io.Writer, query: []const u8, opts: CheckpointOptions) Error!void {
    const t = try resolve(app, w, query);
    const events = try app.st.loadEvents();
    var summary = std.mem.trim(u8, opts.summary, " \t\r\n");
    var next = std.mem.trim(u8, opts.next, " \t\r\n");
    if (summary.len == 0) if (lastEvent(events, t.id, &.{"note"})) |e| {
        summary = e.msg;
    };
    if (next.len == 0) if (lastEvent(events, t.id, &.{"plan"})) |e| {
        next = e.msg;
    };
    if (summary.len == 0 and next.len == 0)
        return fail(w, "a checkpoint needs a summary (where things stand) and/or next (how to take off from here)", .{});
    const git = try gitInfo(app);
    var files = opts.files;
    if (files.len == 0 and git.dirty.len > 0) {
        var paths: std.ArrayList([]const u8) = .empty;
        // porcelain: "XY path" or "XY old -> new"
        for (git.dirty) |l| if (l.len > 3) {
            const p = l[3..];
            try paths.append(app.arena, if (std.mem.find(u8, p, " -> ")) |i| p[i + 4 ..] else p);
        };
        files = paths.items;
    }
    const c: store.Checkpoint = .{
        .id = try store.nextCheckpointId(app.arena, try app.st.loadCheckpoints()),
        .task = t.id,
        .project = t.project,
        .created = try store.nowIso(app.io, app.arena),
        .by = app.by,
        .summary = summary,
        .next = next,
        .files = files,
        .git = git,
        .auto = opts.auto,
    };
    try app.st.saveCheckpoint(c);
    try app.log(t.id, "checkpoint", try std.fmt.allocPrint(app.arena, "{s}{s}: {s}", .{ c.id, if (c.auto) " (auto)" else "", firstLine(if (summary.len > 0) summary else next) }));
    try w.print("Checkpoint {s} saved for {s}. Another agent can take off with `resume_task {s}` (CLI: ztask resume {s}).\n", .{ c.id, t.id, t.id, t.id });
    if (!opts.quiet) {
        try w.writeByte('\n');
        try writeCheckpoint(app, w, c, false);
    }
}

fn writeCheckpoint(app: *App, w: *Io.Writer, c: store.Checkpoint, compare_git: bool) !void {
    try w.print("Checkpoint {s}  {s}  by {s}{s}\n", .{ c.id, c.created, orDash(c.by), if (c.auto) "  (auto: written when the session ended)" else "" });
    if (c.summary.len > 0) try w.print("\nWhere it stands:\n{s}\n", .{c.summary});
    if (c.next.len > 0) try w.print("\nTake off from here:\n{s}\n", .{c.next});
    if (c.files.len > 0) {
        try w.writeAll("\nRead first:\n");
        for (c.files) |f| try w.print("  {s}\n", .{f});
    }
    if (c.git.commit.len > 0) {
        try w.print("\nGit: {s} @ {s} in {s}", .{ c.git.branch, c.git.commit, c.git.dir });
        if (c.git.dirty.len > 0) try w.print(", {d} uncommitted file(s) at checkpoint time", .{c.git.dirty.len});
        try w.writeByte('\n');
        if (compare_git and app.dir.len > 0) {
            const now_git = try gitInfo(app);
            if (now_git.commit.len == 0) {
                try w.print("  (you are not in that repository now: cd {s})\n", .{c.git.dir});
            } else if (!std.mem.eql(u8, now_git.dir, c.git.dir)) {
                try w.print("  (you are in {s}, the checkpoint was taken in {s})\n", .{ now_git.dir, c.git.dir });
            } else if (!std.mem.eql(u8, now_git.branch, c.git.branch) or !std.mem.eql(u8, now_git.commit, c.git.commit)) {
                try w.print("  now: {s} @ {s}: the working copy moved since; `git log {s}..HEAD` shows what changed\n", .{ now_git.branch, now_git.commit, c.git.commit });
            } else {
                try w.print("  now: same branch and commit, {d} uncommitted file(s)\n", .{now_git.dirty.len});
            }
        }
    }
}

/// The handoff brief for the next agent: task, latest checkpoint, what happened since.
pub fn resumeTask(app: *App, w: *Io.Writer, query: []const u8) Error!void {
    const t = try resolve(app, w, query);
    const events = try app.st.loadEvents();
    const cps = try app.st.loadCheckpoints();
    try w.print("Handoff for {s}  {s}\n  status: {t}   project: {s}", .{ t.id, t.title, t.status, orDash(t.project) });
    if (t.priority.len > 0) try w.print("   priority: {s}", .{t.priority});
    try w.writeByte('\n');
    if (t.monday.url.len > 0) try w.print("  monday: {s}\n", .{t.monday.url});
    if (t.description.len > 0) try w.print("\nDescription:\n{s}\n", .{t.description});

    // the user's decisions bind whoever continues: all of them, not only since the checkpoint
    try w.writeAll("\nDecisions (the user's, oldest first; follow them):\n");
    if (try writeDecisions(w, events, t.id) == 0) try w.writeAll("  (none recorded)\n");

    var since: []const u8 = "";
    if (latestCheckpoint(cps, t.id)) |c| {
        try w.writeByte('\n');
        try writeCheckpoint(app, w, c, true);
        since = c.created;
        var older: usize = 0;
        for (cps) |o| if (std.mem.eql(u8, o.task, t.id)) {
            older += 1;
        };
        if (older > 1) try w.print("\n({d} earlier checkpoint(s); get_task lists them)\n", .{older - 1});
    } else {
        try w.writeAll("\nNo checkpoint yet; here is the latest logged progress.\n");
        if (lastEvent(events, t.id, &.{"note"})) |e| try w.print("  last note: {s} ({s})\n", .{ e.msg, e.ts });
        if (lastEvent(events, t.id, &.{"plan"})) |e| try w.print("  plan:      {s} ({s})\n", .{ e.msg, e.ts });
    }

    try w.writeAll(if (since.len > 0) "\nLogged since the checkpoint:\n" else "\nRecent log:\n");
    var n: usize = 0;
    // start after the checkpoint's own log line (the log is stably sorted by time,
    // so this also drops events from the same second that came before it)
    var start: usize = 0;
    if (latestCheckpoint(cps, t.id)) |c| {
        var i = events.len;
        while (i > 0) {
            i -= 1;
            const e = events[i];
            if (std.mem.eql(u8, e.task, t.id) and std.mem.eql(u8, e.kind, "checkpoint") and std.mem.startsWith(u8, e.msg, c.id)) {
                start = i + 1;
                break;
            }
        }
    }
    var tail: std.ArrayList(Event) = .empty;
    for (events[start..]) |e| {
        if (!std.mem.eql(u8, e.task, t.id)) continue;
        if (since.len > 0 and std.mem.order(u8, e.ts, since) == .lt) continue;
        if (std.mem.eql(u8, e.kind, "checkpoint") or std.mem.eql(u8, e.kind, "resume")) continue;
        try tail.append(app.arena, e);
    }
    const from = if (tail.items.len > 15) tail.items.len - 15 else 0;
    for (tail.items[from..]) |e| {
        try w.print("  {s}  {s: <7}  {s}", .{ e.ts, e.kind, e.msg });
        if (e.by.len > 0) try w.print("  ({s})", .{e.by});
        try w.writeByte('\n');
        n += 1;
    }
    if (n == 0) try w.writeAll("  (nothing)\n");
    try w.print(
        \\
        \\To take over: set {s} to in_progress (update_task / `ztask start {s}`), keep logging notes and plans,
        \\and checkpoint again (checkpoint_task / `ztask checkpoint`) before you stop.
        \\
    , .{ t.id, t.id });
    try app.log(t.id, "resume", try std.fmt.allocPrint(app.arena, "handoff read{s}{s}", .{ if (since.len > 0) " from checkpoint at " else "", since }));
}

/// `ztask checkpoints [<task>]`
fn findCheckpoint(app: *App, w: *Io.Writer, id: []const u8) Error!store.Checkpoint {
    if (id.len == 0) return fail(w, "which checkpoint? (ztask checkpoints)", .{});
    const digits = for (id) |ch| {
        if (!std.ascii.isDigit(ch)) break false;
    } else true;
    if (!std.ascii.startsWithIgnoreCase(id, "CP-") and !digits)
        return fail(w, "\"{s}\" is not a checkpoint id (CP-3)", .{id});
    const n = store.idNumber(id);
    for (try app.st.loadCheckpoints()) |c| if (store.idNumber(c.id) == n) return c;
    return fail(w, "no checkpoint {s} (ztask checkpoints -A)", .{id});
}

/// `ztask checkpoints show <CP-n>`
pub fn showCheckpoint(app: *App, w: *Io.Writer, id: []const u8) Error!void {
    const c = try findCheckpoint(app, w, id);
    try writeCheckpoint(app, w, c, false);
    try w.writeByte('\n');
}

pub const CheckpointEdit = struct {
    summary: ?[]const u8 = null,
    next: ?[]const u8 = null,
    files: ?[]const []const u8 = null,
};

/// `ztask checkpoints set <CP-n> [--summary ..] [--next ..] [--files a,b]`: correct a checkpoint.
pub fn updateCheckpoint(app: *App, w: *Io.Writer, id: []const u8, e: CheckpointEdit) Error!void {
    var c = try findCheckpoint(app, w, id);
    if (e.summary == null and e.next == null and e.files == null) return fail(w, "nothing to change: give --summary, --next and/or --files", .{});
    if (e.summary) |v| c.summary = v;
    if (e.next) |v| c.next = v;
    if (e.files) |v| c.files = v;
    try app.st.saveCheckpoint(c);
    try app.log(c.task, "checkpoint", try std.fmt.allocPrint(app.arena, "{s} edited", .{c.id}));
    try w.print("Updated checkpoint {s}\n\n", .{c.id});
    try writeCheckpoint(app, w, c, false);
    try w.writeByte('\n');
}

/// `ztask checkpoints rm <CP-n>`
pub fn removeCheckpoint(app: *App, w: *Io.Writer, id: []const u8) Error!void {
    const c = try findCheckpoint(app, w, id);
    try app.st.deleteCheckpoint(c.id);
    try app.log(c.task, "checkpoint", try std.fmt.allocPrint(app.arena, "{s} removed", .{c.id}));
    try w.print("Removed checkpoint {s} (of {s})\n", .{ c.id, c.task });
}

pub fn listCheckpoints(app: *App, w: *Io.Writer, query: []const u8) Error!void {
    const only: []const u8 = if (query.len > 0) (try resolve(app, w, query)).id else "";
    var n: usize = 0;
    for (try app.st.loadCheckpoints()) |c| {
        if (only.len > 0 and !std.mem.eql(u8, c.task, only)) continue;
        if (only.len == 0 and !app.all_projects and !std.mem.eql(u8, c.project, app.project)) continue;
        try w.print("{s}  {s}  {s}  {s}{s}\n", .{ c.id, c.task, c.created, firstLine(if (c.summary.len > 0) c.summary else c.next), if (c.auto) "  (auto)" else "" });
        if (c.next.len > 0 and c.summary.len > 0) try w.print("      next: {s}\n", .{firstLine(c.next)});
        n += 1;
    }
    if (n == 0) try w.writeAll("No checkpoints yet (checkpoint_task / `ztask checkpoint` records one).\n");
}

// ------------------------------------------------------------------ unfinished work

pub const RemindOptions = struct {
    /// Only these tasks (the MCP session's); null = every open task in scope.
    tasks: ?[]const []const u8 = null,
    /// Skip tasks with activity in the last N minutes (0 = no minimum).
    stale_minutes: u64 = 0,
    /// Headline context, e.g. "session ended".
    reason: []const u8 = "",
    /// Write an auto checkpoint for in-progress tasks with progress since their last one.
    auto_checkpoint: bool = false,
    /// Do not push (checkpoints are still written when asked).
    push: bool = true,
    /// Remind again even when nothing happened since the last reminder.
    force: bool = false,
    dry_run: bool = false,
};

fn lastActivity(t: Task, events: []const Event) []const u8 {
    var last = t.updated;
    for (events) |e| if (std.mem.eql(u8, e.task, t.id) and std.mem.order(u8, e.ts, last) == .gt and
        !std.mem.eql(u8, e.kind, "remind"))
    {
        last = e.ts;
    };
    return last;
}

/// Tell the user about work left open: in-progress and blocked tasks (plus planned
/// ones when a session's tasks are given). Each task is reminded once until it moves again.
pub fn remind(app: *App, w: *Io.Writer, opts: RemindOptions) Error!void {
    const tasks = try app.st.loadTasks();
    var events = try app.st.loadEvents();
    var st = try app.st.loadState();
    const now_s: u64 = @intCast(@max(0, Io.Clock.real.now(app.io).toSeconds()));
    const ts_now = try store.formatIso(app.arena, now_s);

    var open: std.ArrayList(Task) = .empty;
    for (tasks) |t| {
        if (opts.tasks) |ids| {
            const listed = for (ids) |id| {
                if (std.mem.eql(u8, id, t.id)) break true;
            } else false;
            if (!listed) continue;
            if (!(t.status == .in_progress or t.status == .blocked or t.status == .planned)) continue;
        } else {
            if (!app.inScope(t)) continue;
            if (!(t.status == .in_progress or t.status == .blocked)) continue;
        }
        const last = lastActivity(t, events);
        if (opts.stale_minutes > 0) if (store.parseIso(last)) |secs| {
            if (now_s -| secs < opts.stale_minutes * 60) continue;
        };
        if (!opts.force) if (st.reminded.map.get(t.id)) |r| {
            if (std.mem.order(u8, r, last) != .lt) continue;
        };
        try open.append(app.arena, t);
    }
    if (open.items.len == 0) return w.writeAll("No unfinished work to report.\n");

    if (opts.auto_checkpoint and !opts.dry_run) {
        const cps = try app.st.loadCheckpoints();
        for (open.items) |t| {
            if (t.status != .in_progress) continue;
            const last = lastActivity(t, events);
            if (latestCheckpoint(cps, t.id)) |c| if (std.mem.order(u8, c.created, last) != .lt) continue;
            var sink: Io.Writer.Allocating = .init(app.arena);
            checkpoint(app, &sink.writer, t.id, .{ .auto = true, .quiet = true }) catch continue;
            try w.print("Auto checkpoint for {s}.\n", .{t.id});
        }
        events = try app.st.loadEvents();
    }

    const cps = try app.st.loadCheckpoints();
    var open_items: std.ArrayList(templates.OpenTask) = .empty;
    for (open.items[0..@min(open.items.len, 10)]) |t| {
        var item: templates.OpenTask = .{ .id = t.id, .status = @tagName(t.status), .title = t.title };
        if (app.all_projects or opts.tasks != null) if (!std.mem.eql(u8, t.project, app.project)) {
            item.project = t.project;
        };
        if (latestCheckpoint(cps, t.id)) |c| {
            item.next = firstLine(c.next);
            item.checkpoint = c.id;
        } else if (lastEvent(events, t.id, &.{"plan"})) |e| {
            item.next = firstLine(e.msg);
        } else if (t.status == .blocked) if (lastEvent(events, t.id, &.{"note"})) |e| {
            item.why = firstLine(e.msg);
        };
        try open_items.append(app.arena, item);
    }
    const msg = try templates.unfinished(app.arena, opts.reason, open_items.items, open.items.len -| 10, if (opts.tasks != null) try gitWhere(app, app.dir) else .{});
    try w.print("{s}\n{s}\n", .{ msg.title, try msg.body(app.arena) });
    if (opts.dry_run) return w.writeAll("(dry run: nothing sent)\n");
    if (!opts.push) return;

    var sink: Io.Writer.Allocating = .init(app.arena);
    const outcomes = try send(app, &sink.writer, msg);
    if (outcomes.len == 0) return w.writeAll("No notifier wants `unfinished` events (ztask notify add ...).\n");
    var sent: usize = 0;
    for (outcomes) |o| if (o.err == null) {
        sent += 1;
    };
    try w.writeAll(sink.written());
    try w.print("Sent to {d} of {d} notifier(s).\n", .{ sent, outcomes.len });
    if (sent == 0) return;
    for (open.items) |t| try st.reminded.map.put(app.arena, t.id, ts_now);
    try app.st.saveState(st);
    var ids: std.ArrayList(u8) = .empty;
    for (open.items, 0..) |t, i| {
        if (i > 0) try ids.appendSlice(app.arena, ", ");
        try ids.appendSlice(app.arena, t.id);
    }
    try app.log("", "remind", try std.fmt.allocPrint(app.arena, "unfinished: {s}", .{ids.items}));
}

// ------------------------------------------------------------------ Monday (read-only)

pub const ScrapeOptions = struct {
    /// Only this task; empty = every task linked to Monday.
    task: []const u8 = "",
    /// Also read the board (config board_url or `url`) and create local tasks
    /// for items assigned to you that are not tracked yet.
    import: bool = false,
    url: []const u8 = "",
    debug: bool = false,
};

/// Read Monday item descriptions and updates for linked tasks. Never writes to Monday.
pub fn scrape(app: *App, w: *Io.Writer, opts: ScrapeOptions) Error!void {
    const scripts = try app.st.path("scripts");
    const nm = try std.fs.path.join(app.arena, &.{ scripts, "node_modules", "playwright" });
    Io.Dir.cwd().access(app.io, nm, .{}) catch
        return fail(w, "scraper dependencies missing; run `ztask setup` first", .{});

    // request file: which items to read
    var req: Io.Writer.Allocating = .init(app.arena);
    var js: std.json.Stringify = .{ .writer = &req.writer };
    try js.beginArray();
    var n: usize = 0;
    const targets: []const Task = if (opts.task.len > 0) &.{try resolve(app, w, opts.task)} else try app.st.loadTasks();
    for (targets) |t| {
        if (t.monday.url.len == 0 and t.monday.id.len == 0) continue;
        if (opts.task.len == 0 and (isClosed(t.status) or !app.inScope(t))) continue;
        try js.write(.{ .task = t.id, .id = t.monday.id, .url = t.monday.url });
        n += 1;
    }
    try js.endArray();
    if (n == 0 and !opts.import) {
        return fail(w, "no task is linked to a Monday item (set monday_url on a task, or scrape with import)", .{});
    }
    try app.st.dir.writeFile(app.io, .{ .sub_path = "snapshots/request.json", .data = req.written() });

    if (app.cfg.profile.len > 0) {
        const profiles = config.section(app.config_root, "profiles");
        if (profiles == null or !profiles.?.contains(app.cfg.profile))
            return fail(w, "profile \"{s}\" does not exist (see `ztask profile list`)", .{app.cfg.profile});
    }
    if (opts.import and app.cfg.profile.len == 0)
        return fail(w, "no Monday profile selected; create one with `ztask profile add` and `ztask profile use`", .{});
    if (opts.import and app.cfg.board_url.len == 0 and opts.url.len == 0)
        return fail(w, "profile \"{s}\" has no board; `ztask profile set {s} --board <url>` or give url", .{ app.cfg.profile, app.cfg.profile });
    // the scraper gets the resolved profile as a flat JSON file
    const scfg = try config.scraperConfig(app.arena, app.cfg, app.st.root);
    try app.st.dir.writeFile(app.io, .{ .sub_path = "snapshots/scraper-config.json", .data = scfg });

    const out_path = try app.st.path("snapshots/latest.json");
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(app.arena, &.{
        app.cfg.node,          "monday-scrape.ts",
        "--config",            try app.st.path("snapshots/scraper-config.json"),
        "--items",             try app.st.path("snapshots/request.json"),
        "--out",               out_path,
    });
    if (opts.import) try argv.append(app.arena, "--discover");
    if (opts.url.len > 0) try argv.appendSlice(app.arena, &.{ "--url", opts.url });
    if (opts.debug) try argv.append(app.arena, "--debug");
    try runChild(app, w, argv.items, scripts);
    try ingest(app, w, out_path, opts.import);
}

/// Apply a scraper snapshot to the linked tasks' read-only `monday` section.
pub fn ingest(app: *App, w: *Io.Writer, snapshot_path: []const u8, import: bool) Error!void {
    const snap = app.st.loadSnapshot(snapshot_path) catch |err|
        return fail(w, "cannot read snapshot {s}: {t}", .{ snapshot_path, err });
    const tasks = try app.st.loadTasks();
    const ts = try store.nowIso(app.io, app.arena);
    var refreshed: usize = 0;
    var imported: usize = 0;
    var all_tasks: std.ArrayList(Task) = .empty;
    try all_tasks.appendSlice(app.arena, tasks);

    for (snap.items) |item| {
        if (item.id.len == 0) continue;
        const idx = for (all_tasks.items, 0..) |t, i| {
            if (std.mem.eql(u8, t.monday.id, item.id)) break i;
            if (item.url.len > 0 and std.mem.eql(u8, t.monday.url, item.url)) break i;
        } else null;

        if (idx) |i| {
            var t = all_tasks.items[i];
            const old = t.monday;
            t.monday = .{
                .id = item.id,
                .url = if (item.url.len > 0) item.url else old.url,
                .board = if (item.board.len > 0) item.board else old.board,
                .status = if (item.status.len > 0) item.status else old.status,
                .priority = if (item.priority.len > 0) item.priority else old.priority,
                .fields = if (item.fields.map.count() > 0) item.fields else old.fields,
                .description = if (item.description.len > 0) item.description else old.description,
                .updates = if (item.updates.len > 0) item.updates else old.updates,
                .fetched_at = ts,
            };
            // the Monday priority fills in a missing local one; a local priority is never overwritten
            if (t.priority.len == 0 and t.monday.priority.len > 0) t.priority = t.monday.priority;
            try app.st.saveTask(t);
            all_tasks.items[i] = t;
            refreshed += 1;
            var msg: Io.Writer.Allocating = .init(app.arena);
            if (t.monday.updates.len > old.updates.len)
                try msg.writer.print("{d} new Monday update(s); ", .{t.monday.updates.len - old.updates.len});
            if (!std.mem.eql(u8, old.description, t.monday.description)) try msg.writer.writeAll("Monday description changed; ");
            if (old.status.len > 0 and !std.mem.eql(u8, old.status, t.monday.status))
                try msg.writer.print("Monday status {s} -> {s}; ", .{ old.status, t.monday.status });
            if (old.priority.len > 0 and !std.mem.eql(u8, old.priority, t.monday.priority))
                try msg.writer.print("Monday priority {s} -> {s}; ", .{ old.priority, t.monday.priority });
            if (msg.written().len > 0) try app.log(t.id, "scrape", std.mem.trimEnd(u8, msg.written(), "; "));
        } else if (import) {
            const t: Task = .{
                .id = try store.nextId(app.arena, all_tasks.items),
                .title = item.name,
                .priority = item.priority,
                .created = ts,
                .updated = ts,
                .project = app.project,
                .monday = .{ .id = item.id, .url = item.url, .board = item.board, .status = item.status, .priority = item.priority, .fields = item.fields, .description = item.description, .updates = item.updates, .fetched_at = ts },
            };
            try app.st.saveTask(t);
            try all_tasks.append(app.arena, t);
            try app.log(t.id, "import", try std.fmt.allocPrint(app.arena, "from Monday item {s}: {s}", .{ item.id, item.name }));
            imported += 1;
        }
    }
    var st = try app.st.loadState();
    st.last_scrape = ts;
    try app.st.saveState(st);
    try w.print("Scraped {d} Monday item(s): {d} task(s) refreshed, {d} imported.\n", .{ snap.items.len, refreshed, imported });
    for (all_tasks.items) |t| {
        if (!std.mem.eql(u8, t.monday.fetched_at, ts)) continue;
        try writeTaskLine(app, w, t, st);
        if (t.monday.updates.len > 0) {
            const u = t.monday.updates[0];
            try w.print("      latest update: {s} {s}: {s}\n", .{ u.created_at, u.author, u.text[0..@min(160, u.text.len)] });
        }
    }
}

/// What to post next on the linked Monday item: local progress logged since
/// the most recent scraped Monday update.
pub fn draftUpdate(app: *App, w: *Io.Writer, query: []const u8) Error!void {
    const t = try resolve(app, w, query);
    const events = try app.st.loadEvents();
    // newest Monday update we know about; fall back to the last scrape that saw new updates
    var since: []const u8 = "";
    if (t.monday.updates.len > 0 and isIso(t.monday.updates[0].created_at)) since = t.monday.updates[0].created_at;
    if (since.len == 0) if (lastEvent(events, t.id, &.{"scrape"})) |e| {
        since = e.ts;
    };

    try w.print("Next update for {s}  {s}\n", .{ t.id, t.title });
    if (t.monday.url.len > 0) try w.print("Monday: {s}\n", .{t.monday.url});
    if (since.len > 0) try w.print("(progress since {s})\n", .{since});
    try w.print("\nStatus: {t}\n", .{t.status});
    var progress: usize = 0;
    var plans: usize = 0;
    for (events) |e| {
        if (!std.mem.eql(u8, e.task, t.id) or std.mem.order(u8, e.ts, since) == .lt) continue;
        const is_status = std.mem.eql(u8, e.kind, "status");
        if (std.mem.eql(u8, e.kind, "note") or is_status) {
            if (progress == 0) try w.writeAll("Done so far:\n");
            try w.print("- {s}{s}\n", .{ if (is_status) "status: " else "", e.msg });
            progress += 1;
        }
    }
    for (events) |e| {
        if (!std.mem.eql(u8, e.task, t.id) or std.mem.order(u8, e.ts, since) == .lt) continue;
        if (std.mem.eql(u8, e.kind, "plan")) {
            if (plans == 0) try w.writeAll("Next:\n");
            try w.print("- {s}\n", .{e.msg});
            plans += 1;
        }
    }
    if (progress == 0 and plans == 0) try w.writeAll("Nothing new logged since the last Monday update.\n");
}

fn isIso(s: []const u8) bool {
    return s.len >= 10 and s[4] == '-' and s[7] == '-' and std.ascii.isDigit(s[0]);
}

// ------------------------------------------------------------------ projects / migrate

pub fn projects(app: *App, w: *Io.Writer) Error!void {
    const tasks = try app.st.loadTasks();
    const st = try app.st.loadState();
    var names: std.ArrayList([]const u8) = .empty;
    for (tasks) |t| {
        const has = for (names.items) |n| {
            if (std.mem.eql(u8, n, t.project)) break true;
        } else false;
        if (!has) try names.append(app.arena, t.project);
    }
    if (names.items.len == 0) return w.writeAll("No tasks in any project yet.\n");
    try w.print("Store: {s}\n", .{app.st.root});
    for (names.items) |n| {
        var open_n: usize = 0;
        var done_n: usize = 0;
        for (tasks) |t| if (std.mem.eql(u8, t.project, n)) {
            if (isClosed(t.status)) done_n += 1 else open_n += 1;
        };
        const marker: []const u8 = if (std.mem.eql(u8, n, app.project)) "*" else " ";
        try w.print("{s} {s}  {d} open, {d} closed", .{ marker, if (n.len > 0) n else "(none)", open_n, done_n });
        const cur = st.currentOf(n);
        if (cur.len > 0) try w.print("  current: {s}", .{cur});
        try w.writeByte('\n');
    }
}

/// Import a per-repo `.ztask` folder (older layout) into the global store as
/// project `project`. Ids that already exist are renumbered (log entries follow).
/// The source folder is left untouched.
pub fn migrate(app: *App, w: *Io.Writer, src_root: []const u8, project: []const u8) Error!void {
    if (std.mem.eql(u8, src_root, app.st.root)) return fail(w, "source is the store itself", .{});
    var src_dir = Io.Dir.cwd().openDir(app.io, src_root, .{}) catch |err|
        return fail(w, "cannot open {s}: {t}", .{ src_root, err });
    defer src_dir.close(app.io);
    const src: store.Store = .{ .io = app.io, .arena = app.arena, .root = src_root, .dir = src_dir };
    const src_tasks = try src.loadTasks();
    const src_events = try src.loadEvents();
    var dest = std.ArrayList(Task).empty;
    try dest.appendSlice(app.arena, try app.st.loadTasks());

    var remap: std.StringHashMapUnmanaged([]const u8) = .empty;
    var renumbered: usize = 0;
    for (src_tasks) |t0| {
        var t = t0;
        const clash = for (dest.items) |d| {
            if (std.ascii.eqlIgnoreCase(d.id, t.id)) break true;
        } else false;
        if (clash) {
            const new_id = try store.nextId(app.arena, dest.items);
            try remap.put(app.arena, t.id, new_id);
            t.id = new_id;
            renumbered += 1;
        }
        if (t.project.len == 0) t.project = project;
        try app.st.saveTask(t);
        try dest.append(app.arena, t);
    }
    for (src_events) |e0| {
        var e = e0;
        if (remap.get(e.task)) |n| e.task = n;
        try app.st.appendEvent(e);
    }
    // carry over the current task and any Monday configuration the store does not have yet
    const src_state = try src.loadState();
    if (src_state.currentOf(project).len == 0) {
        if (src_dir.readFileAlloc(app.io, "state.json", app.arena, .limited(1 << 20))) |bytes| {
            if (std.json.parseFromSliceLeaky(std.json.Value, app.arena, bytes, .{})) |v| {
                const old_cur = config.str(v, "current");
                if (old_cur.len > 0) try setCurrent(app, project, remap.get(old_cur) orelse old_cur);
            } else |_| {}
        } else |_| {}
    }
    const src_cfg = try config.load(app.io, app.arena, src_dir);
    var merged: usize = 0;
    for (config.sections) |sec| {
        const from = config.section(src_cfg, sec) orelse continue;
        const into = app.config_root.object.getPtr(sec).?;
        for (from.keys(), from.values()) |k, v| if (!into.object.contains(k)) {
            try into.object.put(app.arena, k, v);
            merged += 1;
        };
    }
    if (merged > 0) try config.save(app.io, app.arena, app.st.dir, app.config_root);
    try app.log("", "migrate", try std.fmt.allocPrint(app.arena, "{d} task(s), {d} event(s) from {s} into project {s}", .{ src_tasks.len, src_events.len, src_root, project }));
    try w.print("Migrated {d} task(s) and {d} log event(s) from {s} into project \"{s}\" ({d} renumbered, {d} config entr(ies) added).\n", .{ src_tasks.len, src_events.len, src_root, project, renumbered, merged });
    var it = remap.iterator();
    while (it.next()) |kv| try w.print("  {s} -> {s}\n", .{ kv.key_ptr.*, kv.value_ptr.* });
    try w.print("The old folder was left as is; delete it once you are happy: {s}\n", .{src_root});
}

// ------------------------------------------------------------------ skill install

/// Write the agent skill into `<skills_dir>/ztask/SKILL.md`.
pub fn installSkill(io: Io, arena: Allocator, skills_dir: []const u8, w: *Io.Writer) Error!void {
    const dir_path = try std.fs.path.join(arena, &.{ skills_dir, "ztask" });
    try Io.Dir.cwd().createDirPath(io, dir_path);
    const file_path = try std.fs.path.join(arena, &.{ dir_path, "SKILL.md" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = assets.skill_md });
    try w.print("Installed skill at {s}\n", .{file_path});
}

test "decision notes are recognised and stamped" {
    try std.testing.expect(isDecision("Decisão: usar X como template de data"));
    try std.testing.expect(isDecision("[14:03:22 2026-12-11] Decisão: usar X"));
    try std.testing.expect(isDecision("decision: keep the old API"));
    try std.testing.expect(isDecision("  DECISAO: ok"));
    try std.testing.expect(!isDecision("decided to wait"));
    try std.testing.expect(!isDecision("[note] fixed the build"));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const utc_zone: sched.Zone = .{};
    // 2026-12-11 14:03:22 UTC
    try std.testing.expectEqualStrings("[14:03:22 2026-12-11]", try decisionStamp(arena_state.allocator(), utc_zone, 1796997802));
}
