//! `ztask worker`: the always-on box's half of ztask. It watches the stores other
//! computers push to it and, only while one of those computers is offline, tells
//! you what came due there and what is going stale. While a computer is online its
//! own schedule tick does that, so the worker stays quiet. It never runs a job and
//! never writes to a store it watches.
//!
//! Layout it reads (`--stores <folder>`): `<name>.git`, the bare repo a computer
//! pushes its store to, and `<name>/`, a checkout of its main branch.
//!
//! Online means a fresh heartbeat. With `config set heartbeat <git remote>`, a
//! computer's tick pushes a new blob to `refs/ztask/alive` of that remote every few
//! minutes, together with the store's `main`: no access beyond the push it already has. The worker only
//! looks at whether the ref changed since its last pass, by its own clock, so the
//! computers' clocks do not matter. A store that never sent one is not watched:
//! "no news" could just mean an idle computer.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cmd = @import("commands.zig");
const store = @import("store.zig");
const config = @import("config.zig");
const templates = @import("templates.zig");
const sched = @import("schedule.zig");
const schedcmd = @import("schedcmd.zig");
const scan = @import("scan.zig");
const App = cmd.App;
const Error = cmd.Error;

const alive_ref = "refs/ztask/alive";
const main_ref = "refs/heads/main";
const beat_every_s = 5 * 60;
const default_offline_min = 15;
/// A longer pause between passes means the worker itself was down.
const max_pass_gap_s = 5 * 60;
const pass_every_s = 60;
/// A job that runs more often than this (4 a day) is not worth a push per run.
const frequent_per_week = 4 * 7;
const max_stale = 10;

fn nowSecs(app: *App) i64 {
    return Io.Clock.real.now(app.io).toSeconds();
}

// ------------------------------------------------------------------ heartbeat (each computer)

/// Called by every schedule tick: push a heartbeat when one is due. Never fails the
/// tick; a failed push (box off, other network) is tried again at the next interval.
pub fn beat(app: *App, w: *Io.Writer, rt: *store.Runtime, now: i64) !void {
    const remote = config.str(app.config_root, "heartbeat");
    if (remote.len == 0 or std.mem.eql(u8, remote, "off")) return;
    if (store.parseIso(rt.last_heartbeat)) |last| {
        const since = now - @as(i64, @intCast(last));
        if (since >= 0 and since < beat_every_s) return;
    }
    rt.last_heartbeat = try store.formatIso(app.arena, @intCast(@max(0, now)));
    if (!sendBeat(app, remote, rt.last_heartbeat)) try w.print("heartbeat: could not push to git remote \"{s}\"\n", .{remote});
}

fn sendBeat(app: *App, remote: []const u8, ts: []const u8) bool {
    const file = "run/heartbeat";
    app.st.dir.writeFile(app.io, .{ .sub_path = file, .data = ts }) catch return false;
    const sha = git(app, &.{ "git", "hash-object", "-w", file }) orelse return false;
    const spec = std.fmt.allocPrint(app.arena, "+{s}:{s}", .{ std.mem.trim(u8, sha, " \r\n"), alive_ref }) catch return false;
    // the store's commits go along: a background push from a git hook is killed by systemd
    // when the tick ends, so what the tick itself logged would not reach the box.
    // Fast-forward only: if the box has commits this store lacks, only `main` is refused.
    return git(app, &.{ "git", "push", "-q", "--no-verify", remote, spec, "HEAD:" ++ main_ref }) != null;
}

/// Run git in the store; stdout, or null when it failed. ssh must never prompt or hang.
pub fn git(app: *App, argv: []const []const u8) ?[]const u8 {
    var env: std.process.Environ.Map = if (app.env) |e| (e.clone(app.arena) catch return null) else .init(app.arena);
    if (env.get("GIT_SSH_COMMAND") == null)
        env.put("GIT_SSH_COMMAND", "ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5") catch return null;
    env.put("GIT_TERMINAL_PROMPT", "0") catch return null;
    const r = std.process.run(app.arena, app.io, .{
        .argv = argv,
        .cwd = .{ .path = app.st.root },
        .environ_map = &env,
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
    }) catch return null;
    if (!r.term.success()) {
        std.log.warn("{s} {s}: {s}", .{ argv[0], argv[1], std.mem.trim(u8, r.stderr, " \r\n") });
        return null;
    }
    return r.stdout;
}

// ------------------------------------------------------------------ worker (the box)

pub const Options = struct {
    /// folder with the pushed stores ("" = config `worker_stores`)
    stores: []const u8 = "",
    /// one pass, then exit (cron / a timer; run it every minute)
    once: bool = false,
    /// one pass that only prints: nothing sent or saved
    dry_run: bool = false,
};

pub fn run(app: *App, gpa: Allocator, w: *Io.Writer, o: Options) Error!void {
    if (o.once or o.dry_run) return pass(app, w, o, nowSecs(app), true);
    var buf: [1024]u8 = undefined;
    var log = Io.File.stderr().writerStreaming(app.io, &buf);
    var first = true;
    while (true) {
        // a fresh arena and config per pass: it runs for months, and config edits apply at once
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var a = app.*;
        a.arena = arena_state.allocator();
        a.st.arena = a.arena;
        var out: Io.Writer.Allocating = .init(a.arena);
        if (onePass(&a, &out.writer, o, first)) |_| {} else |err| {
            // a missing folder or bad option will not fix itself: stop at once
            if (first and err == error.Reported) {
                try w.writeAll(out.written());
                return err;
            }
            if (err != error.Reported) try out.writer.print("pass failed: {t}\n", .{err});
        }
        try log.interface.writeAll(out.written());
        try log.interface.flush();
        first = false;
        try app.io.sleep(.fromSeconds(pass_every_s), .awake);
    }
}

fn onePass(app: *App, w: *Io.Writer, o: Options, verbose: bool) Error!void {
    app.config_root = try config.load(app.io, app.arena, app.st.dir);
    try pass(app, w, o, nowSecs(app), verbose);
}

/// Look at every store once. `verbose` prints each store's state, not only changes.
pub fn pass(app: *App, w: *Io.Writer, o: Options, now: i64, verbose: bool) Error!void {
    const root = if (o.stores.len > 0) o.stores else config.str(app.config_root, "worker_stores");
    if (root.len == 0) return cmd.fail(w, "which folder holds the pushed stores? ztask worker --stores <folder>", .{});
    var dir = Io.Dir.cwd().openDir(app.io, root, .{ .iterate = true }) catch |err|
        return cmd.fail(w, "cannot open {s}: {t}", .{ root, err });
    defer dir.close(app.io);

    var ws = try app.st.loadWorker();
    if (ws.last_pass == 0 or now < ws.last_pass or now - ws.last_pass > max_pass_gap_s) ws.watching_since = now;
    ws.last_pass = now;

    var found = false;
    var it = dir.iterate();
    while (try it.next(app.io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".git")) continue;
        const name = try app.arena.dupe(u8, e.name[0 .. e.name.len - ".git".len]);
        if (name.len == 0) continue;
        dir.access(app.io, try std.fs.path.join(app.arena, &.{ name, "tasks" }), .{}) catch continue;
        found = true;
        const gop = try ws.stores.map.getOrPut(app.arena, name);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        // a push may be replacing files right now: that store waits for the next pass
        check(app, w, dir, root, name, gop.value_ptr, ws.watching_since, o, now, verbose) catch |err|
            try w.print("{s}: {t}, trying again next pass\n", .{ name, err });
    }
    if (!found and verbose) try w.print("No pushed store in {s} (<name>.git next to its checkout <name>/).\n", .{root});
    if (o.dry_run) return w.writeAll("(dry run: nothing saved or sent)\n");
    try app.st.saveWorker(ws);
}

fn check(app: *App, w: *Io.Writer, dir: Io.Dir, root: []const u8, name: []const u8, s: *store.WorkerState.Watched, since: i64, o: Options, now: i64, verbose: bool) !void {
    const alive = try readRef(app, dir, name, alive_ref);
    if (alive.len == 0) {
        if (verbose) try w.print("{s}: not watched, no heartbeat yet (on that computer: ztask config set heartbeat <git remote>)\n", .{name});
        return;
    }
    // any push proves the computer is up, not only a heartbeat
    const sig = try std.mem.concat(app.arena, u8, &.{ alive, " ", try readRef(app, dir, name, main_ref) });
    if (!std.mem.eql(u8, sig, s.refs)) {
        s.refs = sig;
        s.seen = now;
    }
    const after: i64 = @intCast(scan.configMinutes(app, "offline_after", default_offline_min) * 60);
    // the worker must have been watching that long itself: after a reboot of the box
    // an old `seen` says nothing about the computer
    const offline = now - @max(s.seen, since) >= after;
    if (offline != s.offline or verbose)
        try w.print("{s}: {s}, last seen {s} ago\n", .{ name, if (offline) "offline" else "online", try scan.ago(app.arena, @intCast(@max(0, now - s.seen))) });
    s.offline = offline;
    if (!offline) return;

    // the computer's own store, read with its own settings
    var sdir = try dir.openDir(app.io, name, .{});
    defer sdir.close(app.io);
    var their = app.*;
    their.st = .{ .io = app.io, .arena = app.arena, .root = try std.fs.path.join(app.arena, &.{ root, name }), .dir = sdir };
    their.config_root = try config.load(app.io, app.arena, sdir);
    const own_tz = config.str(their.config_root, "timezone");
    const z = sched.Zone.load(app.io, app.arena, if (own_tz.len > 0) own_tz else config.str(app.config_root, "timezone"), app.env);

    const jobs = try dueJobs(&their, s.*, z, now);
    const st = try staleTasks(&their, s.*, now);
    if (jobs.len == 0 and st.items.len == 0) return;

    const msg = try templates.offline(app.arena, .{
        .computer = name,
        .last_seen = try std.fmt.allocPrint(app.arena, "{s} ({s} ago)", .{ try sched.formatLocal(app.arena, z, s.seen), try scan.ago(app.arena, @intCast(now - s.seen)) }),
        .jobs = jobs,
        .stale = st.items[0..@min(st.items.len, max_stale)],
        .more_stale = st.items.len -| max_stale,
    });
    try w.print("{s}\n{s}\n", .{ msg.title, try msg.body(app.arena) });
    if (o.dry_run) return;
    const outcomes = try cmd.send(app, w, msg);
    if (outcomes.len == 0) try w.writeAll("note: no notifier wants `offline` events (ztask notify add ...)\n");
    const sent = outcomes.len == 0 or for (outcomes) |oc| {
        if (oc.err == null) break true;
    } else false;
    if (!sent) return; // everything is reported again next pass
    for (jobs) |j| try s.jobs.map.put(app.arena, j.job, j.due);
    if (st.items.len > 0) s.urgent_sent = now;
    if (st.daily) s.stale_sent = now;
}

/// What a ref of `<name>.git` points at ("" = no such ref), loose or packed.
fn readRef(app: *App, dir: Io.Dir, name: []const u8, ref: []const u8) ![]const u8 {
    const loose = try std.fmt.allocPrint(app.arena, "{s}.git/{s}", .{ name, ref });
    if (dir.readFileAlloc(app.io, loose, app.arena, .limited(4096))) |b| return std.mem.trim(u8, b, " \r\n") else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const path = try std.fmt.allocPrint(app.arena, "{s}.git/packed-refs", .{name});
    const bytes = dir.readFileAlloc(app.io, path, app.arena, .limited(4 << 20)) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => return err,
    };
    return packedRef(bytes, ref);
}

fn packedRef(bytes: []const u8, ref: []const u8) []const u8 {
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |l| {
        const sp = std.mem.findScalar(u8, l, ' ') orelse continue;
        if (std.mem.eql(u8, l[sp + 1 ..], ref)) return l[0..sp];
    }
    return "";
}

/// Jobs that came due since the computer was last seen and were not reported yet.
/// Left out: jobs set to `--notify-on never`, and silent ones that run many times a day.
/// A frequent job that does push is reported once per absence.
fn dueJobs(their: *App, s: store.WorkerState.Watched, z: sched.Zone, now: i64) ![]const templates.OfflineJob {
    var out: std.ArrayList(templates.OfflineJob) = .empty;
    for (try their.st.loadJobs()) |job| {
        if (!job.enabled or std.mem.eql(u8, job.notify, "never")) continue;
        const spec = sched.parseSpec(job.when) catch continue;
        const reported = s.jobs.map.get(job.name) orelse 0;
        if (schedcmd.dueCount(job, z, now, 7 * 86400, frequent_per_week + 1) > frequent_per_week) {
            if (schedcmd.policy(job) == .never or reported > s.seen) continue;
        }
        var t = @max(s.seen, reported);
        var count: usize = 0;
        while (sched.nextDue(spec, z, t)) |n| {
            if (n > now or count > 10_000) break;
            count += 1;
            t = n;
        }
        if (count == 0) continue;
        try out.append(their.arena, .{
            .job = job.name,
            .due = t,
            .when = try sched.formatLocal(their.arena, z, t),
            .count = count,
            .catch_up = job.catch_up,
        });
    }
    return out.items;
}

const StaleTasks = struct { items: []const templates.StaleItem, daily: bool };

/// Stale work by the same rules as `ztask scan`: uncommitted trees and tasks you marked
/// daily / urgent. The computer sent its own reminder while it was up, so the worker's
/// starts `remind_every` after it was last seen (`urgent_every` for urgent tasks).
fn staleTasks(their: *App, s: store.WorkerState.Watched, now: i64) !StaleTasks {
    const daily = now - @max(s.seen, s.stale_sent) >= minutes(their, "remind_every", scan.default_remind_every_min);
    const urgent_due = now - @max(s.seen, s.urgent_sent) >= minutes(their, "urgent_every", scan.default_urgent_every_min);
    if (!daily and !urgent_due) return .{ .items = &.{}, .daily = false };
    const min_idle = minutes(their, "scan_stale", scan.default_stale_min);
    const events = try their.st.loadEvents();
    var out: std.ArrayList(templates.StaleItem) = .empty;
    for (try their.st.loadTasks()) |t| {
        if (t.status == .done or t.status == .cancelled or std.mem.eql(u8, t.remind, "off")) continue;
        const urgent = std.mem.eql(u8, t.remind, "urgent");
        const marked = std.mem.eql(u8, t.remind, "daily") or std.mem.startsWith(u8, t.source, scan.source_prefix);
        if (!urgent and !(daily and marked)) continue;
        const idle = now - @as(i64, @intCast(scan.lastActivity(t, events)));
        if (idle < min_idle) continue;
        try out.append(their.arena, .{
            .what = try std.fmt.allocPrint(their.arena, "{s} [{t}] {s}", .{ t.project, t.status, t.title }),
            .idle = try scan.ago(their.arena, @intCast(idle)),
            .urgent = urgent,
            .task = t.id,
        });
    }
    return .{ .items = out.items, .daily = daily and out.items.len > 0 };
}

fn minutes(app: *App, key: []const u8, default: u64) i64 {
    return @intCast(scan.configMinutes(app, key, default) * 60);
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "packedRef" {
    const bytes = "# pack-refs with: peeled fully-peeled sorted \naaa refs/heads/main\nbbb refs/ztask/alive\n";
    try testing.expectEqualStrings("bbb", packedRef(bytes, alive_ref));
    try testing.expectEqualStrings("aaa", packedRef(bytes, main_ref));
    try testing.expectEqualStrings("", packedRef(bytes, "refs/ztask"));
}

const t0: i64 = 1_700_000_000; // 2023-11-14 22:13:20 UTC, a Tuesday

/// A box with one pushed store, "work", and a worker home next to it.
const TestBox = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    app: App,
    root: []const u8,

    fn init(b: *TestBox) !void {
        b.tmp = testing.tmpDir(.{});
        b.arena = .init(testing.allocator);
        const a = b.arena.allocator();
        const d = b.tmp.dir;
        for ([_][]const u8{ "home", "stores/work/tasks", "stores/work/schedules", "stores/work.git/refs/ztask" }) |p| try d.createDirPath(testing.io, p);
        b.root = try d.realPathFileAlloc(testing.io, "stores", a);
        const home = try d.openDir(testing.io, "home", .{});
        b.app = .{
            .io = testing.io,
            .arena = a,
            .st = .{ .io = testing.io, .arena = a, .root = "home", .dir = home },
            .config_root = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"timezone\":\"UTC0\"}", .{}),
            .cfg = .{},
        };
        try b.put("stores/work/config.json", "{\"version\":2}");
    }

    fn deinit(b: *TestBox) void {
        b.app.close();
        b.arena.deinit();
        b.tmp.cleanup();
    }

    fn put(b: *TestBox, path: []const u8, data: []const u8) !void {
        try b.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn at(b: *TestBox, now: i64) ![]const u8 {
        var out: Io.Writer.Allocating = .init(b.app.arena);
        try pass(&b.app, &out.writer, .{ .stores = b.root }, now, false);
        return out.written();
    }

    /// Passes every minute in (from, to]; returns all output.
    fn minutesTo(b: *TestBox, from: i64, to: i64) ![]const u8 {
        var all: std.ArrayList(u8) = .empty;
        var t = from + 60;
        while (t <= to) : (t += 60) try all.appendSlice(b.app.arena, try b.at(t));
        return all.items;
    }
};

fn has(s: []const u8, part: []const u8) bool {
    return std.mem.find(u8, s, part) != null;
}

test "quiet without a heartbeat, quiet while online, reports once when offline" {
    var b: TestBox = undefined;
    try b.init();
    defer b.deinit();
    // due at 22:20, about 7 minutes after t0
    try b.put("stores/work/schedules/pr.json", "{\"name\":\"pr\",\"when\":\"22:20\",\"kind\":\"run\"}");
    try b.put("stores/work/schedules/watch.json", "{\"name\":\"watch\",\"when\":\"*/5 * * * *\",\"kind\":\"run\"}");
    try b.put("stores/work/schedules/hush.json", "{\"name\":\"hush\",\"when\":\"22:20\",\"kind\":\"run\",\"notify\":\"never\"}");
    try testing.expectEqualStrings("", try b.minutesTo(t0 - 3600, t0));

    // online: heartbeats keep changing
    var t = t0;
    while (t < t0 + 1800) : (t += 300) {
        try b.put("stores/work.git/refs/ztask/alive", try std.fmt.allocPrint(b.app.arena, "{d}\n", .{t}));
        try testing.expect(!has(try b.minutesTo(t, t + 300), "offline"));
    }
    // last beat seen at t - 240; a whole day without another
    const out = try b.minutesTo(t, t + 86400);
    try testing.expect(has(out, "work offline \u{00B7} 1 job due"));
    try testing.expect(has(out, "pr: due Wed 2023-11-15 22:20"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "pr: due"));
    try testing.expect(!has(out, "watch"));
    try testing.expect(!has(out, "hush"));
    // back online
    try b.put("stores/work.git/refs/ztask/alive", "back\n");
    try testing.expect(has(try b.at(t + 86460), "work: online"));
}

test "stale work: urgent after an hour away, the daily reminder after a day" {
    var b: TestBox = undefined;
    try b.init();
    defer b.deinit();
    const old = "\"updated\":\"2023-11-14T10:00:00Z\"";
    try b.put("stores/work/tasks/T-1.json", "{\"id\":\"T-1\",\"title\":\"marked\",\"project\":\"app\",\"remind\":\"daily\"," ++ old ++ "}");
    try b.put("stores/work/tasks/T-2.json", "{\"id\":\"T-2\",\"title\":\"hot\",\"project\":\"app\",\"remind\":\"urgent\"," ++ old ++ "}");
    try b.put("stores/work/tasks/T-3.json", "{\"id\":\"T-3\",\"title\":\"plain\",\"project\":\"app\"," ++ old ++ "}");
    try b.put("stores/work/tasks/T-4.json", "{\"id\":\"T-4\",\"title\":\"tree\",\"project\":\"app\",\"source\":\"git:/src/app\"," ++ old ++ "}");
    try b.put("stores/work.git/refs/ztask/alive", "x\n");
    _ = try b.at(t0);
    const hour = try b.minutesTo(t0, t0 + 3600);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, hour, "URGENT app [todo] hot"));
    try testing.expect(!has(hour, "marked"));
    const day = try b.minutesTo(t0 + 3600, t0 + 86400);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, day, "marked"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, day, "tree"));
    try testing.expectEqual(@as(usize, 23), std.mem.count(u8, day, "hot"));
    try testing.expect(!has(day, "plain"));
}

test "after the worker itself was down it waits before calling a computer offline" {
    var b: TestBox = undefined;
    try b.init();
    defer b.deinit();
    try b.put("stores/work.git/refs/ztask/alive", "x\n");
    _ = try b.at(t0);
    const back = t0 + 6 * 3600;
    try testing.expectEqualStrings("", try b.at(back));
    try testing.expectEqualStrings("", try b.minutesTo(back, back + 14 * 60));
    try testing.expect(has(try b.minutesTo(back + 14 * 60, back + 15 * 60), "work: offline"));
}
