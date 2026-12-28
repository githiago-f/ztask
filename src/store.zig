//! File-based storage inside the `.ztask/` folder. Everything is plain text so
//! the folder can be committed to git:
//!
//!   .ztask/config.json        accounts / teams / profiles (see config.zig)
//!   .ztask/state.json         current task per project + last scrape time
//!   .ztask/tasks/<id>.json    one file per task (optionally linked to a Monday item)
//!   .ztask/log.jsonl          append-only progress log (one JSON event per line)
//!   .ztask/checkpoints/<id>.json  handoffs: where a task stands and how to take off from there
//!   .ztask/schedules/<name>.json  scheduled jobs (`ztask schedule`)
//!   .ztask/handoffs/H-<n>.json  handoffs for a manager, sent to you when you are back (`ztask manager`)
//!   .ztask/run/               machine-local runtime state: schedule ticks, job output,
//!                             known repos + git scan state (git-ignored)
//!   .ztask/scripts/           Playwright scraper (TypeScript, read-only)
//!   .ztask/snapshots/         raw scraper output (git-ignored)
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const dir_name = ".ztask";

pub const Status = enum { todo, planned, in_progress, blocked, done, cancelled };

pub const Update = struct {
    id: []const u8 = "",
    author: []const u8 = "",
    created_at: []const u8 = "",
    text: []const u8 = "",
};

/// Read-only copy of the linked Monday item, refreshed by `ztask scrape`.
pub const Remote = struct {
    id: []const u8 = "",
    url: []const u8 = "",
    board: []const u8 = "",
    status: []const u8 = "",
    /// Monday priority, mapped by the layout file (low | medium | high | critical, or as shown)
    priority: []const u8 = "",
    /// Board columns named in the layout file's "fields" (assignee, timeline, ...)
    fields: std.json.ArrayHashMap([]const u8) = .{},
    description: []const u8 = "",
    updates: []const Update = &.{},
    fetched_at: []const u8 = "",
};

pub const Task = struct {
    id: []const u8,
    title: []const u8 = "",
    description: []const u8 = "",
    status: Status = .todo,
    /// low | medium | high | critical (free text accepted)
    priority: []const u8 = "",
    tags: []const []const u8 = &.{},
    created: []const u8 = "",
    updated: []const u8 = "",
    /// Project this task belongs to (git root folder name, or --project / ZTASK_PROJECT).
    project: []const u8 = "",
    /// Who keeps this task up to date when it was not an agent:
    /// "git:<worktree path>" = opened by `ztask scan` for uncommitted changes there.
    source: []const u8 = "",
    /// Stale reminders for this task, set by the user: "" (uncommitted-work tasks: daily,
    /// others: none) | daily (in the once-a-day reminder when stale) | urgent (also nagged
    /// every `urgent_every` while stale) | off (never).
    remind: []const u8 = "",
    monday: Remote = .{},
};

pub const Event = struct {
    ts: []const u8,
    task: []const u8 = "",
    /// create | update | status | note | plan | scrape | import
    kind: []const u8,
    msg: []const u8 = "",
    /// who did it: the MCP client name (claude-code, gemini-cli, codex...) or "cli"
    by: []const u8 = "",
};

pub const State = struct {
    /// project -> id of its current (in_progress) task
    current: std.json.ArrayHashMap([]const u8) = .{},
    last_scrape: []const u8 = "",
    /// task id -> when the user was last told it is unfinished (`ztask remind`)
    reminded: std.json.ArrayHashMap([]const u8) = .{},

    pub fn currentOf(st: State, project: []const u8) []const u8 {
        return st.current.map.get(project) orelse "";
    }
};

/// The working copy a checkpoint was taken in.
pub const Git = struct {
    /// folder the agent worked in (the project directory)
    dir: []const u8 = "",
    branch: []const u8 = "",
    commit: []const u8 = "",
    /// `git status --porcelain` lines at checkpoint time (uncommitted work)
    dirty: []const []const u8 = &.{},
};

/// A handoff: where a task stands and how the next agent takes off from here.
pub const Checkpoint = struct {
    id: []const u8,
    task: []const u8,
    project: []const u8 = "",
    created: []const u8 = "",
    by: []const u8 = "",
    /// what is done and where things stand
    summary: []const u8 = "",
    /// how to take off from here: next steps, commands to run, open questions
    next: []const u8 = "",
    /// files the next agent should read first
    files: []const []const u8 = &.{},
    git: Git = .{},
    /// written by ztask itself (session ended with the task still open)
    auto: bool = false,
};

/// A scheduled job (`ztask schedule add`), run by `ztask schedule tick`.
pub const Job = struct {
    name: []const u8,
    /// when-spec as given: "daily 09:00", "mon 09:00", "2026-12-01 09:00", 5-field cron
    when: []const u8,
    /// digest (pending task titles) | run (a shell command)
    kind: []const u8 = "run",
    command: []const u8 = "",
    /// folder the command runs in
    dir: []const u8 = "",
    /// digest: only this project ("" = every project)
    project: []const u8 = "",
    /// delete the job after its first run
    once: bool = false,
    /// a run missed while the machine was off is made up (once) when it is back;
    /// false = only report it
    catch_up: bool = true,
    /// when a run is pushed to the notifiers: never | failure | always.
    /// "" = the kind's default (digest: always, the digest is the point; run: never,
    /// a script that wants to tell you something sends its own message)
    notify: []const u8 = "",
    enabled: bool = true,
    created: []const u8 = "",
    by: []const u8 = "",
};

/// A handoff for a manager: the message you forward to them, kept until you are
/// back at work and then pushed to you (`ztask manager`).
pub const Handoff = struct {
    id: []const u8,
    /// task it is about ("" = none)
    task: []const u8 = "",
    project: []const u8 = "",
    /// who it is for, e.g. "Samuel"
    to: []const u8 = "",
    /// opening line after the name: what you propose / report and where it came from
    intro: []const u8 = "",
    why: []const u8 = "",
    /// steps of the plan, numbered when rendered
    how: []const []const u8 = &.{},
    outcome: []const u8 = "",
    /// the whole message as written (used instead of the fields above)
    text: []const u8 = "",
    created: []const u8 = "",
    by: []const u8 = "",
    /// when it was pushed to you ("" = pending)
    delivered: []const u8 = "",
};

/// Per-machine runtime state of the schedules (`run/schedule.json`, git-ignored).
pub const Runtime = struct {
    /// last time `schedule tick` ran (a long gap = the machine was off)
    last_tick: []const u8 = "",
    /// last time pending handoffs were pushed ("back at work")
    handoffs_sent: []const u8 = "",
    /// last heartbeat pushed for `ztask worker` (config `heartbeat`)
    last_heartbeat: []const u8 = "",
    /// last inbox handled (`inbox.zig`), and when its remote last could not be reached
    inbox_seen: []const u8 = "",
    inbox_failed: i64 = 0,
    jobs: std.json.ArrayHashMap(JobState) = .{},

    pub const JobState = struct {
        /// latest due time already handled (run, or skipped)
        last_due: []const u8 = "",
        /// when it last actually ran, and how that went
        last_run: []const u8 = "",
        last_result: []const u8 = "",
        /// how many times it has run on this machine
        runs: u64 = 0,
    };
};

/// Notifications sent today per notifier (`run/notify.json`, git-ignored), for
/// notifiers with `max_per_day` (ntfy.sh limits requests per day).
pub const NotifyBudget = struct {
    /// UTC date the counts are for, YYYY-MM-DD
    day: []const u8 = "",
    sent: std.json.ArrayHashMap(u32) = .{},
};

/// Git repos ztask has been used in, plus the git scan's state (`run/scan.json`, git-ignored:
/// paths are this machine's).
pub const ScanState = struct {
    /// last time `ztask scan` ran (the schedule tick scans every `scan_every` minutes)
    last_scan: []const u8 = "",
    /// last time the once-a-day stale reminder went out
    last_daily: []const u8 = "",
    /// task id -> last time it was nagged as urgent
    urgent_sent: std.json.ArrayHashMap([]const u8) = .{},
    /// main working tree path -> project name
    repos: std.json.ArrayHashMap([]const u8) = .{},
    /// worktree path -> what the scan knows about its uncommitted changes
    worktrees: std.json.ArrayHashMap(Dirty) = .{},

    pub const Dirty = struct {
        /// the task opened for it
        task: []const u8 = "",
        /// when the scan first saw it dirty
        first_seen: []const u8 = "",
        /// you cancelled its task: stay quiet until the tree is clean again
        ignored: bool = false,
    };
};

/// What `ztask worker` knows about the computers it watches (`run/worker.json`,
/// git-ignored). Times are UTC seconds of the worker's own clock; 0 = never.
pub const WorkerState = struct {
    last_pass: i64 = 0,
    /// start of the current uninterrupted run of passes
    watching_since: i64 = 0,
    /// store name -> its computer
    stores: std.json.ArrayHashMap(Watched) = .{},

    pub const Watched = struct {
        /// heartbeat and main refs at the last pass; a change means the computer is up
        refs: []const u8 = "",
        /// when `refs` last changed
        seen: i64 = 0,
        offline: bool = false,
        /// last stale reminder, and last one that had only urgent tasks or more
        stale_sent: i64 = 0,
        urgent_sent: i64 = 0,
        /// job name -> latest due time already reported
        jobs: std.json.ArrayHashMap(i64) = .{},
    };
};

/// Scraper output (see scraper/monday-scrape.ts).
pub const Snapshot = struct {
    source: []const u8 = "",
    user: []const u8 = "",
    scraped_at: []const u8 = "",
    items: []const Item = &.{},

    pub const Item = struct {
        id: []const u8,
        name: []const u8 = "",
        url: []const u8 = "",
        board: []const u8 = "",
        status: []const u8 = "",
        priority: []const u8 = "",
        fields: std.json.ArrayHashMap([]const u8) = .{},
        description: []const u8 = "",
        updates: []const Update = &.{},
    };
};

const parse_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
const max_file = Io.Limit.limited(64 * 1024 * 1024);

pub const Store = struct {
    io: Io,
    /// Per-operation arena; everything returned by the store lives here.
    arena: Allocator,
    /// Absolute path of the `.ztask` directory.
    root: []const u8,
    dir: Io.Dir,

    pub fn path(s: Store, sub: []const u8) ![]u8 {
        return std.fs.path.join(s.arena, &.{ s.root, sub });
    }

    fn readJson(s: Store, comptime T: type, sub: []const u8) !?T {
        const bytes = s.dir.readFileAlloc(s.io, sub, s.arena, max_file) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return try std.json.parseFromSliceLeaky(T, s.arena, bytes, parse_opts);
    }

    fn writeJson(s: Store, sub: []const u8, value: anytype) !void {
        const bytes = try std.json.Stringify.valueAlloc(s.arena, value, .{ .whitespace = .indent_2 });
        const with_nl = try std.mem.concat(s.arena, u8, &.{ bytes, "\n" });
        // write to a temp file and rename, so a crash never leaves a half-written task
        const tmp = try std.mem.concat(s.arena, u8, &.{ sub, ".tmp" });
        try s.dir.writeFile(s.io, .{ .sub_path = tmp, .data = with_nl });
        try s.dir.rename(tmp, s.dir, sub, s.io);
    }

    pub fn loadState(s: Store) !State {
        // an unreadable/old-format state only loses the "current task" pointers
        return (s.readJson(State, "state.json") catch return .{}) orelse .{};
    }

    pub fn saveState(s: Store, st: State) !void {
        try s.writeJson("state.json", st);
    }

    fn taskFile(s: Store, id: []const u8) ![]u8 {
        return std.fmt.allocPrint(s.arena, "tasks/{s}.json", .{try safeId(s.arena, id)});
    }

    pub fn loadTask(s: Store, id: []const u8) !?Task {
        return s.readJson(Task, try s.taskFile(id));
    }

    pub fn saveTask(s: Store, t: Task) !void {
        try s.dir.createDirPath(s.io, "tasks");
        try s.writeJson(try s.taskFile(t.id), t);
    }

    /// All tasks, sorted by id for stable output.
    pub fn loadTasks(s: Store) ![]Task {
        var list: std.ArrayList(Task) = .empty;
        var tasks_dir = s.dir.openDir(s.io, "tasks", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer tasks_dir.close(s.io);
        var it = tasks_dir.iterate();
        while (try it.next(s.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const bytes = try tasks_dir.readFileAlloc(s.io, entry.name, s.arena, max_file);
            const t = std.json.parseFromSliceLeaky(Task, s.arena, bytes, parse_opts) catch |err| {
                std.log.warn("skipping unreadable task file tasks/{s}: {t}", .{ entry.name, err });
                continue;
            };
            try list.append(s.arena, t);
        }
        std.mem.sort(Task, list.items, {}, struct {
            fn lt(_: void, a: Task, b: Task) bool {
                const an = idNumber(a.id);
                const bn = idNumber(b.id);
                if (an != bn) return an < bn;
                return std.mem.lessThan(u8, a.id, b.id);
            }
        }.lt);
        return list.items;
    }

    pub fn appendEvent(s: Store, ev: Event) !void {
        const line = try std.json.Stringify.valueAlloc(s.arena, ev, .{});
        var file = s.dir.openFile(s.io, "log.jsonl", .{ .mode = .write_only }) catch |err| switch (err) {
            error.FileNotFound => try s.dir.createFile(s.io, "log.jsonl", .{ .truncate = false }),
            else => return err,
        };
        defer file.close(s.io);
        const len = try file.length(s.io);
        var buf: [4096]u8 = undefined;
        var fw = file.writer(s.io, &buf);
        try fw.seekTo(len);
        try fw.interface.writeAll(line);
        try fw.interface.writeByte('\n');
        try fw.interface.flush();
    }

    pub fn log(s: Store, task: []const u8, kind: []const u8, msg: []const u8, by: []const u8) !void {
        try s.appendEvent(.{ .ts = try nowIso(s.io, s.arena), .task = task, .kind = kind, .msg = msg, .by = by });
    }

    /// Whole log in chronological order. Malformed lines (e.g. from a bad merge) are skipped.
    pub fn loadEvents(s: Store) ![]Event {
        const bytes = s.dir.readFileAlloc(s.io, "log.jsonl", s.arena, max_file) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        var list: std.ArrayList(Event) = .empty;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len == 0 or line[0] == '<' or line[0] == '=' or line[0] == '>') continue;
            const ev = std.json.parseFromSliceLeaky(Event, s.arena, line, parse_opts) catch continue;
            try list.append(s.arena, ev);
        }
        // git merges of log.jsonl may interleave lines; keep the log time-ordered
        std.mem.sort(Event, list.items, {}, struct {
            fn lt(_: void, a: Event, b: Event) bool {
                return std.mem.lessThan(u8, a.ts, b.ts);
            }
        }.lt);
        return list.items;
    }

    pub fn saveCheckpoint(s: Store, c: Checkpoint) !void {
        try s.dir.createDirPath(s.io, "checkpoints");
        try s.writeJson(try std.fmt.allocPrint(s.arena, "checkpoints/{s}.json", .{try safeId(s.arena, c.id)}), c);
    }

    pub fn deleteCheckpoint(s: Store, id: []const u8) !void {
        try s.dir.deleteFile(s.io, try std.fmt.allocPrint(s.arena, "checkpoints/{s}.json", .{try safeId(s.arena, id)}));
    }

    /// All checkpoints, oldest first.
    pub fn loadCheckpoints(s: Store) ![]Checkpoint {
        var list: std.ArrayList(Checkpoint) = .empty;
        var cp_dir = s.dir.openDir(s.io, "checkpoints", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer cp_dir.close(s.io);
        var it = cp_dir.iterate();
        while (try it.next(s.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const bytes = try cp_dir.readFileAlloc(s.io, entry.name, s.arena, max_file);
            const c = std.json.parseFromSliceLeaky(Checkpoint, s.arena, bytes, parse_opts) catch |err| {
                std.log.warn("skipping unreadable checkpoint checkpoints/{s}: {t}", .{ entry.name, err });
                continue;
            };
            try list.append(s.arena, c);
        }
        std.mem.sort(Checkpoint, list.items, {}, struct {
            fn lt(_: void, a: Checkpoint, b: Checkpoint) bool {
                const an = idNumber(a.id);
                const bn = idNumber(b.id);
                if (an != bn) return an < bn;
                return std.mem.lessThan(u8, a.id, b.id);
            }
        }.lt);
        return list.items;
    }

    fn jobFile(s: Store, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(s.arena, "schedules/{s}.json", .{try safeId(s.arena, name)});
    }

    pub fn loadJob(s: Store, name: []const u8) !?Job {
        return s.readJson(Job, try s.jobFile(name));
    }

    pub fn saveJob(s: Store, j: Job) !void {
        try s.dir.createDirPath(s.io, "schedules");
        try s.writeJson(try s.jobFile(j.name), j);
    }

    pub fn deleteJob(s: Store, name: []const u8) !void {
        try s.dir.deleteFile(s.io, try s.jobFile(name));
    }

    /// All scheduled jobs, by name.
    pub fn loadJobs(s: Store) ![]Job {
        var list: std.ArrayList(Job) = .empty;
        var jobs_dir = s.dir.openDir(s.io, "schedules", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer jobs_dir.close(s.io);
        var it = jobs_dir.iterate();
        while (try it.next(s.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const bytes = try jobs_dir.readFileAlloc(s.io, entry.name, s.arena, max_file);
            const j = std.json.parseFromSliceLeaky(Job, s.arena, bytes, parse_opts) catch |err| {
                std.log.warn("skipping unreadable schedule schedules/{s}: {t}", .{ entry.name, err });
                continue;
            };
            try list.append(s.arena, j);
        }
        std.mem.sort(Job, list.items, {}, struct {
            fn lt(_: void, a: Job, b: Job) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt);
        return list.items;
    }

    pub fn saveHandoff(s: Store, h: Handoff) !void {
        try s.dir.createDirPath(s.io, "handoffs");
        try s.writeJson(try std.fmt.allocPrint(s.arena, "handoffs/{s}.json", .{try safeId(s.arena, h.id)}), h);
    }

    pub fn deleteHandoff(s: Store, id: []const u8) !void {
        try s.dir.deleteFile(s.io, try std.fmt.allocPrint(s.arena, "handoffs/{s}.json", .{try safeId(s.arena, id)}));
    }

    /// All handoffs, oldest first.
    pub fn loadHandoffs(s: Store) ![]Handoff {
        var list: std.ArrayList(Handoff) = .empty;
        var hd = s.dir.openDir(s.io, "handoffs", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer hd.close(s.io);
        var it = hd.iterate();
        while (try it.next(s.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const bytes = try hd.readFileAlloc(s.io, entry.name, s.arena, max_file);
            const h = std.json.parseFromSliceLeaky(Handoff, s.arena, bytes, parse_opts) catch |err| {
                std.log.warn("skipping unreadable handoff handoffs/{s}: {t}", .{ entry.name, err });
                continue;
            };
            try list.append(s.arena, h);
        }
        std.mem.sort(Handoff, list.items, {}, struct {
            fn lt(_: void, a: Handoff, b: Handoff) bool {
                return idNumber(a.id) < idNumber(b.id);
            }
        }.lt);
        return list.items;
    }

    pub fn loadRuntime(s: Store) !Runtime {
        return (s.readJson(Runtime, "run/schedule.json") catch return .{}) orelse .{};
    }

    pub fn saveRuntime(s: Store, r: Runtime) !void {
        try s.dir.createDirPath(s.io, "run");
        try s.writeJson("run/schedule.json", r);
    }

    pub fn loadBudget(s: Store) !NotifyBudget {
        return (s.readJson(NotifyBudget, "run/notify.json") catch return .{}) orelse .{};
    }

    pub fn saveBudget(s: Store, b: NotifyBudget) !void {
        try s.dir.createDirPath(s.io, "run");
        try s.writeJson("run/notify.json", b);
    }

    pub fn loadScan(s: Store) !ScanState {
        return (s.readJson(ScanState, "run/scan.json") catch return .{}) orelse .{};
    }

    pub fn saveScan(s: Store, st: ScanState) !void {
        try s.dir.createDirPath(s.io, "run");
        try s.writeJson("run/scan.json", st);
    }

    pub fn loadWorker(s: Store) !WorkerState {
        return (s.readJson(WorkerState, "run/worker.json") catch return .{}) orelse .{};
    }

    pub fn saveWorker(s: Store, st: WorkerState) !void {
        try s.dir.createDirPath(s.io, "run");
        try s.writeJson("run/worker.json", st);
    }

    pub fn loadSnapshot(s: Store, file_path: []const u8) !Snapshot {
        const bytes = try Io.Dir.cwd().readFileAlloc(s.io, file_path, s.arena, max_file);
        return std.json.parseFromSliceLeaky(Snapshot, s.arena, bytes, parse_opts);
    }
};

/// Numeric part of a "T-12" style id (0 if none).
pub fn idNumber(id: []const u8) u64 {
    var i: usize = 0;
    while (i < id.len and !std.ascii.isDigit(id[i])) i += 1;
    var j = i;
    while (j < id.len and std.ascii.isDigit(id[j])) j += 1;
    return std.fmt.parseInt(u64, id[i..j], 10) catch 0;
}

/// "90", "90m", "2h", "1d" -> minutes.
pub fn parseMinutes(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    const unit: u64 = switch (s[s.len - 1]) {
        'm' => 1,
        'h' => 60,
        'd' => 24 * 60,
        else => 0,
    };
    const digits = if (unit == 0) s else s[0 .. s.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    return n * (if (unit == 0) 1 else unit);
}

test "parseMinutes" {
    try std.testing.expectEqual(@as(?u64, 120), parseMinutes("2h"));
    try std.testing.expectEqual(@as(?u64, 45), parseMinutes("45"));
    try std.testing.expect(parseMinutes("soon") == null);
}

/// Ids are derived from existing files (not a counter) so branches merge cleanly.
pub fn nextId(gpa: Allocator, tasks: []const Task) ![]u8 {
    var max: u64 = 0;
    for (tasks) |t| max = @max(max, idNumber(t.id));
    return std.fmt.allocPrint(gpa, "T-{d}", .{max + 1});
}

/// Checkpoint ids ("CP-1", ...), also derived from existing files.
pub fn nextCheckpointId(gpa: Allocator, cps: []const Checkpoint) ![]u8 {
    var max: u64 = 0;
    for (cps) |c| max = @max(max, idNumber(c.id));
    return std.fmt.allocPrint(gpa, "CP-{d}", .{max + 1});
}

/// Restrict ids to filename-safe characters.
pub fn safeId(gpa: Allocator, id: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, id);
    for (out) |*c| {
        if (!(std.ascii.isAlphanumeric(c.*) or c.* == '-' or c.* == '_')) c.* = '_';
    }
    return out;
}

pub fn nowIso(io: Io, gpa: Allocator) ![]u8 {
    const secs: u64 = @intCast(@max(0, Io.Clock.real.now(io).toSeconds()));
    return formatIso(gpa, secs);
}

pub fn formatIso(gpa: Allocator, secs: u64) ![]u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(gpa, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,                  md.month.numeric(),         @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

/// Seconds since the epoch of a "YYYY-MM-DDTHH:MM:SS..." UTC timestamp (null if malformed).
pub fn parseIso(s: []const u8) ?u64 {
    if (s.len < 19 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':') return null;
    const num = struct {
        fn f(x: []const u8) ?i64 {
            return std.fmt.parseInt(i64, x, 10) catch null;
        }
    }.f;
    var y = num(s[0..4]) orelse return null;
    const m = num(s[5..7]) orelse return null;
    const d = num(s[8..10]) orelse return null;
    const hh = num(s[11..13]) orelse return null;
    const mm = num(s[14..16]) orelse return null;
    const ss = num(s[17..19]) orelse return null;
    if (m < 1 or m > 12 or d < 1 or d > 31) return null;
    // days from civil (Howard Hinnant)
    if (m <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    const secs = days * 86400 + hh * 3600 + mm * 60 + ss;
    return if (secs < 0) null else @intCast(secs);
}

/// The global store: ZTASK_HOME, else ~/.ztask (%USERPROFILE%\\.ztask on Windows).
pub fn homeDir(arena: Allocator, env: *const std.process.Environ.Map, override: []const u8, cwd: []const u8) ![]const u8 {
    if (override.len > 0) return std.fs.path.resolve(arena, &.{ cwd, override });
    if (env.get("ZTASK_HOME")) |h| if (h.len > 0) return std.fs.path.resolve(arena, &.{ cwd, h });
    const user_home = env.get("HOME") orelse env.get("USERPROFILE") orelse return error.NoHomeDirectory;
    return std.fs.path.join(arena, &.{ user_home, dir_name });
}

/// Where `dir` sits in git: the working tree holding it and the repo's main working tree.
pub const Repo = struct {
    /// the working tree `dir` is in (a linked worktree, or the main one)
    worktree: []const u8,
    /// the main working tree (the repo itself); same as `worktree` outside linked worktrees
    main: []const u8,
    /// project name: the main working tree's folder name
    project: []const u8,
};

/// The git working tree holding `dir` (null outside git). A linked worktree (`.git`
/// is a file: `gitdir: <repo>/.git/worktrees/<name>`) belongs to its main repo, so
/// every worktree of a repo is one project. Submodules keep their own name.
pub fn findRepo(io: Io, arena: Allocator, dir: []const u8) !?Repo {
    var cur: ?[]const u8 = dir;
    while (cur) |d| : (cur = std.fs.path.dirname(d)) {
        const git = try std.fs.path.join(arena, &.{ d, ".git" });
        const st = Io.Dir.cwd().statFile(io, git, .{}) catch continue;
        if (st.kind == .directory) return .{ .worktree = d, .main = d, .project = std.fs.path.basename(d) };
        const bytes = Io.Dir.cwd().readFileAlloc(io, git, arena, .limited(64 * 1024)) catch continue;
        const main = mainOfGitFile(arena, d, bytes) catch null;
        const m = main orelse d;
        return .{ .worktree = d, .main = m, .project = projectName(m) };
    }
    return null;
}

/// Main working tree of the linked worktree at `wt`, from its `.git` file (null = not a
/// linked worktree, e.g. a submodule).
fn mainOfGitFile(arena: Allocator, wt: []const u8, bytes: []const u8) !?[]const u8 {
    const line = std.mem.trim(u8, std.mem.sliceTo(bytes, '\n'), " \r\t");
    if (!std.mem.startsWith(u8, line, "gitdir:")) return null;
    const raw = std.mem.trim(u8, line["gitdir:".len..], " \t");
    const gitdir = try std.fs.path.resolve(arena, &.{ wt, raw });
    // <common>/worktrees/<name>; <common> is <main>/.git, or a bare repo
    const name_dir = std.fs.path.dirname(gitdir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(name_dir), "worktrees")) return null;
    const common = std.fs.path.dirname(name_dir) orelse return null;
    if (std.mem.eql(u8, std.fs.path.basename(common), ".git")) return std.fs.path.dirname(common);
    return common;
}

fn projectName(main: []const u8) []const u8 {
    const base = std.fs.path.basename(main);
    // bare repos are usually named <project>.git
    if (base.len > 4 and std.mem.endsWith(u8, base, ".git")) return base[0 .. base.len - 4];
    return base;
}

/// Project name for `dir`: the git repo's folder name (worktrees count as their main repo),
/// else `dir`'s own name.
pub fn detectProject(io: Io, arena: Allocator, dir: []const u8) ![]const u8 {
    if (try findRepo(io, arena, dir)) |r| if (r.project.len > 0) return r.project;
    const base = std.fs.path.basename(dir);
    return if (base.len > 0) base else "default";
}

/// Walk up from `start` looking for a `.ztask` directory. Returns its absolute path.
pub fn find(io: Io, gpa: Allocator, start: []const u8) !?[]u8 {
    var cur: ?[]const u8 = start;
    while (cur) |d| : (cur = std.fs.path.dirname(d)) {
        const candidate = try std.fs.path.join(gpa, &.{ d, dir_name });
        if (Io.Dir.cwd().access(io, candidate, .{})) |_| {
            return candidate;
        } else |_| {}
    }
    return null;
}

test "formatIso" {
    const s = try formatIso(std.testing.allocator, 1_764_270_000);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("2025-11-27T19:00:00Z", s);
}

test "parseIso round-trips formatIso" {
    const s = try formatIso(std.testing.allocator, 1_764_270_000);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqual(@as(?u64, 1_764_270_000), parseIso(s));
    try std.testing.expectEqual(@as(?u64, 951_782_400), parseIso("2000-02-29T00:00:00Z"));
    try std.testing.expect(parseIso("yesterday") == null);
}

test "mainOfGitFile" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // paths come back in the host's own form (\src\app on Windows)
    const native = struct {
        fn f(al: Allocator, p: []const u8) ![]const u8 {
            return std.fs.path.resolve(al, &.{p});
        }
    }.f;
    try std.testing.expectEqualStrings(try native(a, "/src/app"), (try mainOfGitFile(a, "/wt/feat", "gitdir: /src/app/.git/worktrees/feat\n")).?);
    try std.testing.expectEqualStrings(try native(a, "/src/app"), (try mainOfGitFile(a, "/src/app-feat", "gitdir: ../app/.git/worktrees/app-feat")).?);
    try std.testing.expectEqualStrings(try native(a, "/srv/app.git"), (try mainOfGitFile(a, "/wt/x", "gitdir: /srv/app.git/worktrees/x")).?);
    try std.testing.expectEqualStrings("app", projectName("/srv/app.git"));
    // submodule: not a worktree
    try std.testing.expect((try mainOfGitFile(a, "/src/app/lib", "gitdir: ../.git/modules/lib")) == null);
}

test "safeId" {
    const s = try safeId(std.testing.allocator, "12/../ab c");
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("12____ab_c", s);
}
