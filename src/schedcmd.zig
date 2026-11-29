//! `ztask schedule ...`: jobs that run at set times (the pending-task digest,
//! or any shell command), made robust to the machine being off.
//!
//! Nothing stays resident: a systemd user timer (`ztask schedule install`)
//! runs `ztask schedule tick` every minute and when the user manager starts
//! (WSL boot). A tick runs every job that came due since it last handled one.
//! A run that is more than `grace_s` late (the machine was off or asleep) is
//! made up once, however many times it came due, and a `missed` notification
//! lists what came due while the machine was away.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cmd = @import("commands.zig");
const store = @import("store.zig");
const config = @import("config.zig");
const notify = @import("notify.zig");
const sched = @import("schedule.zig");
const handoffcmd = @import("handoffcmd.zig");
const scan = @import("scan.zig");
const App = cmd.App;
const Error = cmd.Error;
const fail = cmd.fail;

/// A due time older than this when the tick sees it counts as missed.
pub const grace_s = 5 * 60;
const unit_name = "ztask-schedule";

fn nowSecs(app: *App) i64 {
    return Io.Clock.real.now(app.io).toSeconds();
}

fn zone(app: *App) sched.Zone {
    return sched.Zone.load(app.io, app.arena, config.str(app.config_root, "timezone"), app.env);
}

fn isoOf(app: *App, secs: i64) ![]const u8 {
    return store.formatIso(app.arena, @intCast(@max(0, secs)));
}

fn secsOf(iso: []const u8) ?i64 {
    return if (store.parseIso(iso)) |s| @intCast(s) else null;
}

// ------------------------------------------------------------------ add / list / rm

pub const AddOptions = struct {
    when: []const u8 = "",
    /// shell command (kind=run)
    command: []const u8 = "",
    /// the pending-task digest instead of a command
    digest: bool = false,
    dir: []const u8 = "",
    project: []const u8 = "",
    once: bool = false,
    catch_up: bool = true,
    /// replace an existing job of that name
    replace: bool = false,
};

pub fn add(app: *App, w: *Io.Writer, name: []const u8, o: AddOptions) Error!void {
    if (name.len == 0) return fail(w, "a job name is required: ztask schedule add <name> --at \"<when>\" (--digest | --run \"<command>\")", .{});
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_'))
        return fail(w, "name \"{s}\" may only contain letters, digits, '-' and '_'", .{name});
    if (o.when.len == 0) return fail(w, "--at is required, e.g. --at \"daily 09:00\", \"mon 09:00\", \"weekdays 18:30\", \"2026-12-01 09:00\" or a cron line \"0 9 * * 1\"", .{});
    if (o.digest == (o.command.len > 0)) return fail(w, "give either --digest (pending task titles) or --run \"<shell command>\"", .{});
    const spec = sched.parseSpec(o.when) catch
        return fail(w, "cannot read --at \"{s}\": use \"HH:MM\", \"daily|weekdays|weekends|mon,wed HH:MM\", \"YYYY-MM-DD HH:MM\", @hourly/@daily/@weekly or 5-field cron", .{o.when});
    const z = zone(app);
    const now = nowSecs(app);
    if (spec.once_local != null and sched.nextDue(spec, z, now) == null) return fail(w, "{s} is in the past", .{o.when});
    if (!o.replace) if (try app.st.loadJob(name)) |_|
        return fail(w, "a job \"{s}\" exists (ztask schedule rm {s}, or add --replace)", .{ name, name });
    const job: store.Job = .{
        .name = name,
        .when = o.when,
        .kind = if (o.digest) "digest" else "run",
        .command = o.command,
        .dir = if (o.digest) "" else if (o.dir.len > 0) o.dir else app.dir,
        .project = o.project,
        .once = o.once or spec.once_local != null,
        .catch_up = o.catch_up,
        .created = try isoOf(app, now),
        .by = app.by,
    };
    try app.st.saveJob(job);
    // a new (or replaced) job starts counting from now
    var rt = try app.st.loadRuntime();
    _ = rt.jobs.map.orderedRemove(name);
    try app.st.saveRuntime(rt);
    try app.log("", "schedule", try std.fmt.allocPrint(app.arena, "added {s} ({s}): {s}", .{ name, o.when, if (o.digest) "pending-task digest" else o.command }));
    try w.print("Scheduled {s}: {s}\n", .{ name, o.when });
    try writeJob(app, w, job, rt, z, now);
    if (!timerInstalled(app)) try w.writeAll("note: the timer that runs schedules is not installed yet: run `ztask schedule install`\n");
}

fn describe(job: store.Job) []const u8 {
    return if (std.mem.eql(u8, job.kind, "digest")) "pending-task digest" else job.command;
}

fn writeJob(app: *App, w: *Io.Writer, job: store.Job, rt: store.Runtime, z: sched.Zone, now: i64) !void {
    try w.print("  {s}  [{s}]{s}{s}{s}\n    {s}", .{
        job.name,
        job.when,
        if (job.once) " once" else "",
        if (!job.catch_up) " no-catch-up" else "",
        if (!job.enabled) " DISABLED" else "",
        describe(job),
    });
    if (job.project.len > 0) try w.print("  (project {s})", .{job.project});
    if (job.dir.len > 0) try w.print("  in {s}", .{job.dir});
    try w.writeByte('\n');
    if (job.enabled) if (sched.parseSpec(job.when)) |spec| {
        if (sched.nextDue(spec, z, now)) |n| try w.print("    next: {s}\n", .{try sched.formatLocal(app.arena, z, n)});
    } else |_| try w.writeAll("    invalid schedule\n");
    if (rt.jobs.map.get(job.name)) |js| if (secsOf(js.last_run)) |lr|
        try w.print("    last: {s}  {s}\n", .{ try sched.formatLocal(app.arena, z, lr), js.last_result });
}

pub fn list(app: *App, w: *Io.Writer) Error!void {
    const jobs = try app.st.loadJobs();
    const rt = try app.st.loadRuntime();
    const z = zone(app);
    const now = nowSecs(app);
    if (jobs.len == 0) try w.writeAll("No scheduled jobs (ztask schedule add <name> --at \"daily 09:00\" --digest)\n");
    for (jobs) |j| try writeJob(app, w, j, rt, z, now);
    try w.print("time zone: {s}", .{z.name});
    if (secsOf(rt.last_tick)) |t| try w.print("; last tick {s}", .{try sched.formatLocal(app.arena, z, t)});
    try w.print("; timer {s}\n", .{if (timerInstalled(app)) "installed" else "NOT installed (ztask schedule install)"});
}

pub fn remove(app: *App, w: *Io.Writer, name: []const u8) Error!void {
    if ((try app.st.loadJob(name)) == null) return fail(w, "no scheduled job \"{s}\" (ztask schedule list)", .{name});
    try app.st.deleteJob(name);
    var rt = try app.st.loadRuntime();
    if (rt.jobs.map.orderedRemove(name)) try app.st.saveRuntime(rt);
    try app.log("", "schedule", try std.fmt.allocPrint(app.arena, "removed {s}", .{name}));
    try w.print("Removed scheduled job {s}\n", .{name});
}

pub fn setEnabled(app: *App, w: *Io.Writer, name: []const u8, enabled: bool) Error!void {
    var job = (try app.st.loadJob(name)) orelse return fail(w, "no scheduled job \"{s}\" (ztask schedule list)", .{name});
    job.enabled = enabled;
    try app.st.saveJob(job);
    // whatever came due while disabled is not "missed": count from now
    var rt = try app.st.loadRuntime();
    const gop = try rt.jobs.map.getOrPut(app.arena, name);
    if (!gop.found_existing) gop.value_ptr.* = .{};
    gop.value_ptr.last_due = try isoOf(app, nowSecs(app));
    try app.st.saveRuntime(rt);
    try app.log("", "schedule", try std.fmt.allocPrint(app.arena, "{s} {s}", .{ if (enabled) "enabled" else "disabled", name }));
    try w.print("{s} {s}\n", .{ if (enabled) "Enabled" else "Disabled", name });
}

// ------------------------------------------------------------------ running

const RunInfo = struct {
    /// the due time this run is for (UTC seconds; 0 = run by hand)
    due: i64 = 0,
    late: bool = false,
    /// how many due times this run stands for (>1 = several were missed)
    count: usize = 1,
};

const Result = struct { ok: bool, summary: []const u8 };

/// Run a job and push its result. Never fails on the job itself.
fn execute(app: *App, w: *Io.Writer, job: store.Job, info: RunInfo, z: sched.Zone) !Result {
    var late_line: []const u8 = "";
    if (info.late) {
        late_line = try std.fmt.allocPrint(app.arena, "late: was due {s}{s}", .{
            try sched.formatLocal(app.arena, z, info.due),
            if (info.count > 1) try std.fmt.allocPrint(app.arena, " ({d} runs missed, made up once)", .{info.count}) else "",
        });
    }
    var title: []const u8 = undefined;
    var body: Io.Writer.Allocating = .init(app.arena);
    const bw = &body.writer;
    var res: Result = undefined;
    if (std.mem.eql(u8, job.kind, "digest")) {
        const n = try digest(app, bw, job.project);
        title = try std.fmt.allocPrint(app.arena, "{d} pending task{s}", .{ n, if (n == 1) "" else "s" });
        res = .{ .ok = true, .summary = title };
    } else {
        const r = try runCommand(app, job, info);
        title = if (r.ok)
            try std.fmt.allocPrint(app.arena, "{s}: done", .{job.name})
        else
            try std.fmt.allocPrint(app.arena, "{s}: FAILED ({s})", .{ job.name, r.status });
        try bw.writeAll(job.command);
        if (r.tail.len > 0) try bw.print("\n{s}", .{r.tail});
        try bw.print("\nlog: {s}", .{r.log_path});
        res = .{ .ok = r.ok, .summary = if (r.ok) "ok" else r.status };
    }
    if (late_line.len > 0) try bw.print("\n({s})", .{late_line});
    const label = if (std.mem.startsWith(u8, title, job.name)) "" else try std.fmt.allocPrint(app.arena, "{s}: ", .{job.name});
    try w.print("{s}{s}{s}{s}\n", .{ label, title, if (late_line.len > 0) " - " else "", late_line });
    const outcomes = try notify.dispatch(app.io, app.arena, app.config_root, app.env, .{
        .event = .schedule,
        .project = if (job.project.len > 0) job.project else "ztask",
        .task_id = job.name,
        .task_title = body.written(),
        .title = title,
    }, .{});
    try notify.writeFailures(w, outcomes);
    if (outcomes.len == 0) try w.writeAll("note: no notifier wants `schedule` events (ztask notify add ...)\n");
    return res;
}

/// `ztask digest [--push]` / digest_tasks: the digest now, optionally pushed.
pub fn digestNow(app: *App, w: *Io.Writer, project: []const u8, push: bool) Error!void {
    if (!push) {
        var body: Io.Writer.Allocating = .init(app.arena);
        const n = try digest(app, &body.writer, project);
        return w.print("{d} pending task{s}\n{s}\n", .{ n, if (n == 1) "" else "s", body.written() });
    }
    _ = try execute(app, w, .{ .name = "digest", .when = "", .kind = "digest", .project = project }, .{}, zone(app));
    var body: Io.Writer.Allocating = .init(app.arena);
    _ = try digest(app, &body.writer, project);
    try w.print("{s}\n", .{body.written()});
}

/// Pending (todo / planned / in progress / blocked) task titles, doing-now first.
/// Returns how many there are.
fn digest(app: *App, w: *Io.Writer, project: []const u8) !usize {
    const tasks = try app.st.loadTasks();
    const order = [_]store.Status{ .in_progress, .blocked, .planned, .todo };
    const max_lines = 40;
    var n: usize = 0;
    for (order) |s| for (tasks) |t| {
        if (t.status != s) continue;
        if (project.len > 0 and !std.mem.eql(u8, t.project, project)) continue;
        if (n < max_lines) try w.print("{s}- {s}", .{ if (n > 0) "\n" else "", t.title });
        n += 1;
    };
    if (n > max_lines) try w.print("\n... and {d} more", .{n - max_lines});
    if (n == 0) try w.writeAll("Nothing pending.");
    return n;
}

const CommandResult = struct { ok: bool, status: []const u8, tail: []const u8, log_path: []const u8 };

/// `sh -c <command>` in the job's folder; stdout + stderr go to run/logs/<name>.log.
fn runCommand(app: *App, job: store.Job, info: RunInfo) !CommandResult {
    try app.st.dir.createDirPath(app.io, "run/logs");
    const rel = try std.fmt.allocPrint(app.arena, "run/logs/{s}.log", .{try store.safeId(app.arena, job.name)});
    const log_path = try app.st.path(rel);
    var file = try app.st.dir.createFile(app.io, rel, .{ .truncate = true });
    {
        defer file.close(app.io);
        var env: std.process.Environ.Map = if (app.env) |e| try e.clone(app.arena) else .init(app.arena);
        try env.put("ZTASK_HOME", app.st.root);
        try env.put("ZTASK_SCHEDULE", job.name);
        try env.put("ZTASK_SCHEDULE_DUE", if (info.due > 0) try isoOf(app, info.due) else "");
        try env.put("ZTASK_SCHEDULE_LATE", if (info.late) "1" else "0");
        try env.put("ZTASK_SCHEDULE_MISSED", try std.fmt.allocPrint(app.arena, "{d}", .{if (info.late) info.count else 0}));
        const dir_ok = job.dir.len > 0 and if (Io.Dir.cwd().access(app.io, job.dir, .{})) |_| true else |_| false;
        var child = std.process.spawn(app.io, .{
            .argv = &.{ "/bin/sh", "-c", job.command },
            .cwd = if (dir_ok) .{ .path = job.dir } else .{ .path = app.st.root },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .{ .file = file },
            .stderr = .{ .file = file },
        }) catch |err| return .{ .ok = false, .status = @errorName(err), .tail = "", .log_path = log_path };
        const term = child.wait(app.io) catch |err| return .{ .ok = false, .status = @errorName(err), .tail = "", .log_path = log_path };
        const status: []const u8 = switch (term) {
            .exited => |code| if (code == 0) "exit 0" else try std.fmt.allocPrint(app.arena, "exit {d}", .{code}),
            else => try std.fmt.allocPrint(app.arena, "{any}", .{term}),
        };
        if (!dir_ok and job.dir.len > 0) {
            return .{ .ok = false, .status = try std.fmt.allocPrint(app.arena, "folder {s} not found; {s}", .{ job.dir, status }), .tail = try tail(app, rel), .log_path = log_path };
        }
        return .{ .ok = term.success(), .status = status, .tail = try tail(app, rel), .log_path = log_path };
    }
}

/// The last few non-empty lines of a log, at most ~600 bytes.
fn tail(app: *App, rel: []const u8) ![]const u8 {
    const bytes = app.st.dir.readFileAlloc(app.io, rel, app.arena, .limited(16 << 20)) catch return "";
    const trimmed = std.mem.trimEnd(u8, bytes, " \r\n\t");
    var start = trimmed.len;
    var lines: usize = 0;
    while (start > 0 and lines < 6 and trimmed.len - start < 600) {
        start -= 1;
        if (trimmed[start] == '\n') lines += 1;
    }
    if (start > 0) start += 1;
    return trimmed[start..];
}

/// `ztask schedule run <name>`: run a job now, by hand (its schedule is unchanged).
pub fn runNow(app: *App, w: *Io.Writer, name: []const u8) Error!void {
    const job = (try app.st.loadJob(name)) orelse return fail(w, "no scheduled job \"{s}\" (ztask schedule list)", .{name});
    const r = try execute(app, w, job, .{}, zone(app));
    try app.log("", "schedule", try std.fmt.allocPrint(app.arena, "ran {s} by hand: {s}", .{ name, r.summary }));
    if (!r.ok) return error.Reported;
}

pub const TickOptions = struct {
    dry_run: bool = false,
    /// pretend it is this time (UTC seconds; tests)
    now: ?i64 = null,
};

const Missed = struct { job: []const u8, times: []const i64, count: usize, made_up: bool };

/// What the timer runs every minute: run what came due, make up what was missed.
pub fn tick(app: *App, w: *Io.Writer, opts: TickOptions) Error!void {
    if (!opts.dry_run and !try lock(app, w)) return;
    defer if (!opts.dry_run) unlock(app);
    const now = opts.now orelse nowSecs(app);
    const z = zone(app);
    var rt = try app.st.loadRuntime();
    const prev_tick = secsOf(rt.last_tick);
    const jobs = try app.st.loadJobs();
    var missed: std.ArrayList(Missed) = .empty;
    var ran: usize = 0;

    for (jobs) |job| {
        const gop = try rt.jobs.map.getOrPut(app.arena, job.name);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const js = gop.value_ptr;
        if (!job.enabled) {
            js.last_due = try isoOf(app, now);
            continue;
        }
        const spec = sched.parseSpec(job.when) catch {
            try w.print("{s}: invalid schedule \"{s}\", skipped\n", .{ job.name, job.when });
            continue;
        };
        const base = secsOf(js.last_due) orelse secsOf(job.created) orelse now;
        // due times in (base, now]
        var times: std.ArrayList(i64) = .empty;
        var count: usize = 0;
        var latest: i64 = 0;
        var t = base;
        while (sched.nextDue(spec, z, t)) |n| {
            if (n > now) break;
            count += 1;
            latest = n;
            if (times.items.len < 8) try times.append(app.arena, n);
            t = n;
            if (count > 100_000) break;
        }
        if (count == 0) continue;
        const late = now - latest > grace_s;
        // with a single on-time run there is nothing missed; a late one, or several, is
        const n_missed: usize = if (late) count else count - 1;
        if (opts.dry_run) {
            try w.print("{s}: due {s}{s}\n", .{ job.name, try sched.formatLocal(app.arena, z, latest), if (n_missed > 0) try std.fmt.allocPrint(app.arena, " ({d} missed)", .{n_missed}) else "" });
            continue;
        }
        js.last_due = try isoOf(app, latest);
        const run_it = !late or job.catch_up;
        if (n_missed > 0) try missed.append(app.arena, .{ .job = job.name, .times = times.items, .count = n_missed, .made_up = run_it });
        if (run_it) {
            const r = try execute(app, w, job, .{ .due = latest, .late = late, .count = count }, z);
            js.last_run = try isoOf(app, now);
            js.last_result = r.summary;
            ran += 1;
            try app.log("", "schedule", try std.fmt.allocPrint(app.arena, "ran {s}{s}: {s}", .{ job.name, if (late) " (late)" else "", r.summary }));
        } else {
            try w.print("{s}: missed {d} run(s), not made up (catch-up off)\n", .{ job.name, n_missed });
            try app.log("", "schedule", try std.fmt.allocPrint(app.arena, "{s}: missed {d} run(s), skipped", .{ job.name, n_missed }));
        }
        if (job.once) {
            try app.st.deleteJob(job.name);
            _ = rt.jobs.map.orderedRemove(job.name);
            try app.log("", "schedule", try std.fmt.allocPrint(app.arena, "{s} was a one-off: removed", .{job.name}));
        }
    }
    if (opts.dry_run) return;
    // uncommitted work: scan the known repos every scan_every minutes, no agent needed
    var scanned = false;
    if (scan.due(app, now)) {
        var sink: Io.Writer.Allocating = .init(app.arena);
        scan.scan(app, &sink.writer, .{ .auto = true }) catch |err| try w.print("scan failed: {t}\n", .{err});
        try w.writeAll(sink.written());
        scanned = true;
    }
    if (missed.items.len > 0) try reportMissed(app, w, missed.items, prev_tick, now, z);
    // back at work: pending handoffs for your managers
    const handed = try handoffcmd.backAtWork(app, w, z, now, prev_tick, secsOf(rt.handoffs_sent));
    if (handed) rt.handoffs_sent = try isoOf(app, now);
    rt.last_tick = try isoOf(app, now);
    try app.st.saveRuntime(rt);
    if (ran == 0 and missed.items.len == 0 and !handed and !scanned) try w.writeAll("Nothing due.\n");
}

/// One `missed` push listing what came due while the machine was away.
fn reportMissed(app: *App, w: *Io.Writer, missed: []const Missed, prev_tick: ?i64, now: i64, z: sched.Zone) !void {
    var total: usize = 0;
    for (missed) |m| total += m.count;
    var body: Io.Writer.Allocating = .init(app.arena);
    const bw = &body.writer;
    if (prev_tick) |p| if (now - p > grace_s) {
        try bw.print("No schedule tick between {s} and {s} (machine off or asleep).\n", .{
            try sched.formatLocal(app.arena, z, p), try sched.formatLocal(app.arena, z, now),
        });
    };
    for (missed, 0..) |m, i| {
        if (i > 0) try bw.writeByte('\n');
        try bw.print("- {s}: ", .{m.job});
        // the due times that did not run on time (all of them when late, else all but the last)
        const shown = m.times[0..@min(m.times.len, m.count)];
        for (shown, 0..) |t, k| try bw.print("{s}{s}", .{ if (k > 0) ", " else "", try sched.formatLocal(app.arena, z, t) });
        if (m.count > shown.len) try bw.print(" (+{d} more)", .{m.count - shown.len});
        try bw.writeAll(if (m.made_up) " -> ran now" else " -> skipped (catch-up off)");
    }
    const title = try std.fmt.allocPrint(app.arena, "Missed {d} scheduled run{s}", .{ total, if (total == 1) "" else "s" });
    try w.print("{s}\n{s}\n", .{ title, body.written() });
    const outcomes = try notify.dispatch(app.io, app.arena, app.config_root, app.env, .{
        .event = .missed,
        .project = "ztask",
        .task_id = "schedule",
        .task_title = body.written(),
        .title = title,
    }, .{});
    try notify.writeFailures(w, outcomes);
}

const lock_file = "run/tick.lock";

/// Only one tick at a time (a long job may outlast the minute). A lock older
/// than 6 hours is considered left over from a crash.
fn lock(app: *App, w: *Io.Writer) !bool {
    try app.st.dir.createDirPath(app.io, "run");
    const now = nowSecs(app);
    for (0..2) |_| {
        if (app.st.dir.createFile(app.io, lock_file, .{ .exclusive = true })) |f| {
            defer f.close(app.io);
            var buf: [64]u8 = undefined;
            var fw = f.writer(app.io, &buf);
            try fw.interface.writeAll(try isoOf(app, now));
            try fw.interface.flush();
            return true;
        } else |err| switch (err) {
            error.PathAlreadyExists => {
                const held = app.st.dir.readFileAlloc(app.io, lock_file, app.arena, .limited(256)) catch "";
                const since = secsOf(std.mem.trim(u8, held, " \n")) orelse 0;
                if (now - since < 6 * 3600) {
                    try w.print("Another tick is running (since {s}).\n", .{held});
                    return false;
                }
                app.st.dir.deleteFile(app.io, lock_file) catch {};
            },
            else => return err,
        }
    }
    return false;
}

fn unlock(app: *App) void {
    app.st.dir.deleteFile(app.io, lock_file) catch {};
}

// ------------------------------------------------------------------ systemd timer

fn unitDir(app: *App) ![]const u8 {
    const env = app.env orelse return error.NoHomeDirectory;
    if (env.get("XDG_CONFIG_HOME")) |x| if (x.len > 0) return std.fs.path.join(app.arena, &.{ x, "systemd", "user" });
    const home = env.get("HOME") orelse return error.NoHomeDirectory;
    return std.fs.path.join(app.arena, &.{ home, ".config", "systemd", "user" });
}

fn timerInstalled(app: *App) bool {
    const dir = unitDir(app) catch return false;
    const p = std.fs.path.join(app.arena, &.{ dir, unit_name ++ ".timer" }) catch return false;
    Io.Dir.cwd().access(app.io, p, .{}) catch return false;
    return true;
}

/// A value for a systemd `Environment="K=V"` / quoted ExecStart word.
fn quote(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (s) |c| switch (c) {
        '"', '\\' => {
            try out.append(arena, '\\');
            try out.append(arena, c);
        },
        '%' => try out.appendSlice(arena, "%%"),
        else => try out.append(arena, c),
    };
    try out.append(arena, '"');
    return out.items;
}

pub const InstallOptions = struct {
    uninstall: bool = false,
    /// print the units, change nothing
    dry_run: bool = false,
};

/// Write and enable a systemd user timer that runs `ztask schedule tick` every
/// minute and shortly after the user manager starts (WSL / machine boot).
pub fn install(app: *App, w: *Io.Writer, o: InstallOptions) Error!void {
    const dir = unitDir(app) catch return fail(w, "cannot find your home folder (HOME)", .{});
    const service_path = try std.fs.path.join(app.arena, &.{ dir, unit_name ++ ".service" });
    const timer_path = try std.fs.path.join(app.arena, &.{ dir, unit_name ++ ".timer" });
    const cwd = Io.Dir.cwd();
    if (o.uninstall) {
        cmd.runChild(app, w, &.{ "systemctl", "--user", "disable", "--now", unit_name ++ ".timer" }, app.st.root) catch {};
        cwd.deleteFile(app.io, timer_path) catch {};
        cwd.deleteFile(app.io, service_path) catch {};
        cmd.runChild(app, w, &.{ "systemctl", "--user", "daemon-reload" }, app.st.root) catch {};
        return w.print("Removed the {s} timer. Jobs stay in the store (ztask schedule list).\n", .{unit_name});
    }
    const exe = try std.process.executablePathAlloc(app.io, app.arena);
    if (std.mem.find(u8, exe, "/zig-out/") != null or std.mem.find(u8, exe, "/.zig-cache/") != null)
        try w.print("warning: the timer will run {s}, a build folder; install ztask on PATH and rerun `ztask schedule install` from there\n", .{exe});
    const path_env = if (app.env) |e| e.get("PATH") orelse "" else "";
    var service: Io.Writer.Allocating = .init(app.arena);
    try service.writer.print(
        \\# written by `ztask schedule install`; remove with `ztask schedule install --uninstall`
        \\[Unit]
        \\Description=ztask scheduled jobs (runs what came due, makes up what was missed)
        \\
        \\[Service]
        \\Type=oneshot
        \\Environment={s}
        \\Environment={s}
        \\# secrets for notifiers / jobs (KEY=value lines), e.g. ZTASK_TELEGRAM_TOKEN, GH_TOKEN
        \\EnvironmentFile=-%h/.config/ztask/env
        \\ExecStart={s} schedule tick
        \\
    , .{
        try quote(app.arena, try std.fmt.allocPrint(app.arena, "ZTASK_HOME={s}", .{app.st.root})),
        try quote(app.arena, try std.fmt.allocPrint(app.arena, "PATH={s}", .{path_env})),
        try quote(app.arena, exe),
    });
    const timer =
        \\# written by `ztask schedule install`
        \\[Unit]
        \\Description=Run ztask scheduled jobs every minute and after boot
        \\
        \\[Timer]
        \\OnCalendar=*-*-* *:*:00
        \\OnStartupSec=20s
        \\AccuracySec=1s
        \\Persistent=true
        \\
        \\[Install]
        \\WantedBy=timers.target
        \\
    ;
    if (o.dry_run) return w.print("# {s}\n{s}\n# {s}\n{s}", .{ service_path, service.written(), timer_path, timer });
    try cwd.createDirPath(app.io, dir);
    try cwd.writeFile(app.io, .{ .sub_path = service_path, .data = service.written() });
    try cwd.writeFile(app.io, .{ .sub_path = timer_path, .data = timer });
    try w.print("Wrote {s}\n  and {s}\n", .{ service_path, timer_path });
    const enabled = blk: {
        cmd.runChild(app, w, &.{ "systemctl", "--user", "daemon-reload" }, app.st.root) catch break :blk false;
        cmd.runChild(app, w, &.{ "systemctl", "--user", "enable", "--now", unit_name ++ ".timer" }, app.st.root) catch break :blk false;
        break :blk true;
    };
    if (!enabled) {
        try w.print(
            \\systemd (user) is not available here. Run the tick another way, e.g. in crontab -e:
            \\  * * * * * ZTASK_HOME={s} {s} schedule tick
            \\  @reboot   ZTASK_HOME={s} {s} schedule tick
            \\On WSL you can turn systemd on with [boot] systemd=true in /etc/wsl.conf.
            \\
        , .{ app.st.root, exe, app.st.root, exe });
        return;
    }
    try w.print("Timer enabled: `ztask schedule tick` runs every minute and ~20s after boot.\n", .{});
    try w.print("Logs: journalctl --user -u {s}.service\n", .{unit_name});
    try w.writeAll("Secrets your notifiers/jobs read from env vars go in ~/.config/ztask/env (KEY=value).\n");
    try w.writeAll("To keep it running with no terminal open: loginctl enable-linger $USER\n");
}
