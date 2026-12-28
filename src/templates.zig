//! The notification models. Every notification ztask sends is built here, so
//! each kind always has the same shape: a title, then fixed fields with icons
//! (repository, worktree, branch, script, how often it runs...). Nothing here
//! is written by an agent, except the `text` of the two kinds a person or agent
//! writes on purpose: manager handoffs and attention notes ("needs you").
//!
//! Templates are pure: callers gather the facts (git state, run counts) and
//! pass them in, which keeps them easy to test.
const std = @import("std");
const Allocator = std.mem.Allocator;
const notify = @import("notify.zig");
const Message = notify.Message;
const Field = notify.Field;
const Event = notify.Event;

pub const icon = struct {
    pub const task = "\u{1F4CB}"; // 📋
    pub const project = "\u{1F5C2}\u{FE0F}"; // 🗂️
    pub const repo = "\u{1F4C1}"; // 📁
    pub const worktree = "\u{1F333}"; // 🌳
    pub const branch = "\u{1F33F}"; // 🌿
    pub const script = "\u{1F4DC}"; // 📜
    pub const runs = "\u{1F501}"; // 🔁
    pub const result = "\u{1F3C1}"; // 🏁
    pub const output = "\u{1F4AC}"; // 💬
    pub const log = "\u{1F4C4}"; // 📄
    pub const late = "\u{23F1}\u{FE0F}"; // ⏱️
    pub const reason = "\u{1F4DD}"; // 📝
    pub const by = "\u{1F464}"; // 👤
    pub const gap = "\u{1F4A4}"; // 💤
    pub const to = "\u{1F4E8}"; // 📨
};

/// Where something happens in git. Empty fields are left out of the message.
pub const Where = struct {
    /// repository name (the main working tree's folder)
    repo: []const u8 = "",
    /// working tree path (a linked worktree, or the main one)
    worktree: []const u8 = "",
    branch: []const u8 = "",
};

fn whereFields(list: *std.ArrayList(Field), arena: Allocator, w: Where) !void {
    try list.append(arena, .{ .icon = icon.repo, .label = "repository", .value = w.repo });
    try list.append(arena, .{ .icon = icon.worktree, .label = "worktree", .value = w.worktree });
    try list.append(arena, .{ .icon = icon.branch, .label = "branch", .value = w.branch });
}

/// First line, at most ~140 bytes (cut on a UTF-8 boundary).
pub fn short(arena: Allocator, s: []const u8) ![]const u8 {
    const line = std.mem.trim(u8, std.mem.sliceTo(s, '\n'), " \t\r");
    if (line.len <= 140) return line;
    var cut: usize = 137;
    while (cut > 0 and line[cut] & 0xC0 == 0x80) cut -= 1;
    return std.fmt.allocPrint(arena, "{s}...", .{line[0..cut]});
}

// ------------------------------------------------------------------ tasks

/// Who a change made on the lab's task board is logged as (`inbox.zig`). The user made it,
/// so its notification updates the task's thread without a sound.
pub const by_board = "lab";

/// Everything about one task is one notification, updated in place.
fn taskThread(arena: Allocator, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "task/{s}", .{id});
}

pub const TaskRef = struct { id: []const u8, title: []const u8, project: []const u8 };

/// A task changed status (started / done / blocked / cancelled) or the agent
/// needs the user (attention). Only the attention note is free text; a block
/// reason is shown as one line.
pub fn task(arena: Allocator, ev: Event, t: TaskRef, where: Where, note: []const u8, by: []const u8) !Message {
    var f: std.ArrayList(Field) = .empty;
    try f.append(arena, .{ .icon = icon.task, .label = "task", .value = t.title });
    if (ev == .blocked) try f.append(arena, .{ .icon = icon.reason, .label = "reason", .value = try short(arena, note) });
    try whereFields(&f, arena, where);
    try f.append(arena, .{ .icon = icon.by, .label = "by", .value = by });
    return .{
        .event = ev,
        .title = try std.fmt.allocPrint(arena, "{s} {s} \u{00B7} {s}", .{ t.id, ev.verb(), t.project }),
        .text = if (ev == .attention) std.mem.trim(u8, note, " \t\r\n") else "",
        .fields = f.items,
        .thread = try taskThread(arena, t.id),
        .alert = if (std.mem.eql(u8, by, by_board)) .never else if (ev == .blocked or ev == .attention) .always else .first,
    };
}

// ------------------------------------------------------------------ schedules

pub const ScheduleRun = struct {
    job: []const u8,
    ok: bool,
    /// "exit 0", "exit 2", "folder ... not found"
    status: []const u8 = "",
    command: []const u8,
    where: Where = .{},
    /// "every 15 min (96×/day)", "daily at 18:00", "once"
    frequency: []const u8 = "",
    /// this run's number on this machine
    run_no: u64 = 0,
    /// last line the script printed
    output: []const u8 = "",
    log_path: []const u8 = "",
    /// "was due 09:00 (3 runs missed, made up once)"
    late: []const u8 = "",
};

pub fn scheduleRun(arena: Allocator, r: ScheduleRun) !Message {
    var f: std.ArrayList(Field) = .empty;
    try f.append(arena, .{ .icon = icon.result, .label = "result", .value = r.status });
    try f.append(arena, .{ .icon = icon.script, .label = "script", .value = try short(arena, r.command) });
    try whereFields(&f, arena, r.where);
    try f.append(arena, .{ .icon = icon.runs, .label = "runs", .value = try runsValue(arena, r.frequency, r.run_no) });
    try f.append(arena, .{ .icon = icon.late, .label = "late", .value = r.late });
    try f.append(arena, .{ .icon = icon.output, .label = "output", .value = try short(arena, lastLine(r.output)) });
    try f.append(arena, .{ .icon = icon.log, .label = "log", .value = r.log_path });
    return .{
        .event = .schedule,
        .title = try std.fmt.allocPrint(arena, "{s}: {s}", .{ r.job, if (r.ok) "done" else "FAILED" }),
        .fields = f.items,
        .thread = try std.fmt.allocPrint(arena, "job/{s}", .{r.job}),
        .alert = if (r.ok) .first else .always,
    };
}

fn runsValue(arena: Allocator, frequency: []const u8, run_no: u64) ![]const u8 {
    if (run_no == 0) return frequency;
    if (frequency.len == 0) return std.fmt.allocPrint(arena, "run #{d}", .{run_no});
    return std.fmt.allocPrint(arena, "{s} \u{00B7} run #{d}", .{ frequency, run_no });
}

fn lastLine(s: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, s, " \r\n\t");
    const i = std.mem.findScalarLast(u8, t, '\n') orelse return t;
    return t[i + 1 ..];
}

pub const Digest = struct {
    count: usize,
    titles: []const []const u8,
    /// more pending than titles listed
    more: usize = 0,
    /// "" = every project
    project: []const u8 = "",
    /// the schedule that sent it ("" = asked for now)
    job: []const u8 = "",
    frequency: []const u8 = "",
};

pub fn digest(arena: Allocator, d: Digest) !Message {
    var items: std.ArrayList([]const u8) = .empty;
    try items.appendSlice(arena, d.titles);
    if (d.more > 0) try items.append(arena, try std.fmt.allocPrint(arena, "... and {d} more", .{d.more}));
    var f: std.ArrayList(Field) = .empty;
    try f.append(arena, .{ .icon = icon.project, .label = "project", .value = if (d.project.len > 0) d.project else "all projects" });
    try f.append(arena, .{ .icon = icon.script, .label = "schedule", .value = d.job });
    try f.append(arena, .{ .icon = icon.runs, .label = "runs", .value = d.frequency });
    return .{
        .event = .schedule,
        .title = if (d.count == 0) "Nothing pending" else try std.fmt.allocPrint(arena, "{d} pending task{s}", .{ d.count, if (d.count == 1) "" else "s" }),
        .items = items.items,
        .fields = f.items,
        .thread = try std.fmt.allocPrint(arena, "digest/{s}", .{d.project}),
        .alert = .always, // asked for, or due at a time the user chose
    };
}

pub const MissedJob = struct {
    job: []const u8,
    /// "09:00, 09:15 (+4 more)"
    times: []const u8,
    count: usize,
    made_up: bool,
    frequency: []const u8 = "",
};

pub fn missed(arena: Allocator, jobs: []const MissedJob, gap: []const u8) !Message {
    var total: usize = 0;
    var items: std.ArrayList([]const u8) = .empty;
    for (jobs) |j| {
        total += j.count;
        try items.append(arena, try std.fmt.allocPrint(arena, "{s}: {s} \u{2192} {s}{s}{s}", .{
            j.job,                                                                                                       j.times,
            if (j.made_up) "ran now" else "skipped (catch-up off)",                                                      if (j.frequency.len > 0) "\n" else "",
            if (j.frequency.len > 0) try std.fmt.allocPrint(arena, "{s} runs {s}", .{ icon.runs, j.frequency }) else "",
        }));
    }
    var f: std.ArrayList(Field) = .empty;
    try f.append(arena, .{ .icon = icon.gap, .label = "no tick", .value = gap });
    return .{
        .event = .missed,
        .title = try std.fmt.allocPrint(arena, "Missed {d} scheduled run{s}", .{ total, if (total == 1) "" else "s" }),
        .items = items.items,
        .fields = f.items,
        .thread = "missed",
    };
}

// ------------------------------------------------------------------ open work

pub const OpenTask = struct {
    id: []const u8,
    status: []const u8,
    title: []const u8,
    /// shown when it is not the current project
    project: []const u8 = "",
    /// from the latest checkpoint, or the last plan
    next: []const u8 = "",
    /// why it is blocked
    why: []const u8 = "",
    /// checkpoint id to resume from
    checkpoint: []const u8 = "",
};

/// Work left open: a session ended (with automatic checkpoints) or `ztask remind` ran.
pub fn unfinished(arena: Allocator, reason: []const u8, tasks: []const OpenTask, more: usize, where: Where) !Message {
    var items: std.ArrayList([]const u8) = .empty;
    for (tasks) |t| {
        var b: std.Io.Writer.Allocating = .init(arena);
        const w = &b.writer;
        try w.print("{s} [{s}] {s}", .{ t.id, t.status, t.title });
        if (t.project.len > 0) try w.print(" @{s}", .{t.project});
        if (t.next.len > 0) try w.print("\n\u{21AA} next: {s}", .{try short(arena, t.next)});
        if (t.why.len > 0) try w.print("\n{s} why: {s}", .{ icon.reason, try short(arena, t.why) });
        if (t.checkpoint.len > 0) try w.print("\n\u{1F4BE} ztask resume {s} ({s})", .{ t.id, t.checkpoint });
        try items.append(arena, b.written());
    }
    if (more > 0) try items.append(arena, try std.fmt.allocPrint(arena, "... and {d} more (ztask now)", .{more}));
    var f: std.ArrayList(Field) = .empty;
    try whereFields(&f, arena, where);
    const n = tasks.len + more;
    return .{
        .event = .unfinished,
        .title = try std.fmt.allocPrint(arena, "{s}{s}{d} open task{s} left", .{ reason, if (reason.len > 0) ": " else "", n, if (n == 1) "" else "s" }),
        .items = items.items,
        .fields = f.items,
        // about a single task: the task's own notification says so
        .thread = if (n == 1 and tasks.len == 1) try taskThread(arena, tasks[0].id) else "open-work",
    };
}

pub const StaleItem = struct {
    /// "app [feat]: 3 file(s)" or a task title
    what: []const u8,
    idle: []const u8,
    urgent: bool = false,
    task: []const u8 = "",
    where: Where = .{},
};

/// The once-a-day stale-work reminder (uncommitted trees, tasks marked --remind).
pub fn stale(arena: Allocator, daily: bool, list: []const StaleItem, more: usize) !Message {
    var items: std.ArrayList([]const u8) = .empty;
    for (list) |x| {
        var b: std.Io.Writer.Allocating = .init(arena);
        const w = &b.writer;
        try w.print("{s}{s}, untouched for {s}", .{ if (x.urgent) "URGENT " else "", x.what, x.idle });
        if (x.task.len > 0) try w.print(" ({s})", .{x.task});
        if (x.where.repo.len > 0) try w.print("\n{s} {s}", .{ icon.repo, x.where.repo });
        if (x.where.branch.len > 0) try w.print("  {s} {s}", .{ icon.branch, x.where.branch });
        if (x.where.worktree.len > 0) try w.print("\n{s} {s}", .{ icon.worktree, x.where.worktree });
        try items.append(arena, b.written());
    }
    if (more > 0) try items.append(arena, try std.fmt.allocPrint(arena, "... and {d} more (ztask scan)", .{more}));
    const n = list.len + more;
    return .{
        .event = .unfinished,
        .title = if (daily)
            try std.fmt.allocPrint(arena, "Stale work: {d} item{s}", .{ n, if (n == 1) "" else "s" })
        else
            try std.fmt.allocPrint(arena, "Urgent and stale: {d} item{s}", .{ n, if (n == 1) "" else "s" }),
        .items = items.items,
        .thread = "stale-work",
        .alert = .always, // a reminder that makes no sound reminds nobody
    };
}

// ------------------------------------------------------------------ another computer is off

pub const OfflineJob = struct {
    job: []const u8,
    /// latest due time (UTC seconds), and the same in that computer's local time
    due: i64,
    when: []const u8,
    count: usize = 1,
    catch_up: bool = true,
};

pub const Offline = struct {
    computer: []const u8,
    last_seen: []const u8,
    jobs: []const OfflineJob = &.{},
    stale: []const StaleItem = &.{},
    more_stale: usize = 0,
};

/// From `ztask worker`: what waits on a computer that is off.
pub fn offline(arena: Allocator, o: Offline) !Message {
    var items: std.ArrayList([]const u8) = .empty;
    for (o.jobs) |j| try items.append(arena, try std.fmt.allocPrint(arena, "{s}: due {s}{s} \u{2192} {s}", .{
        j.job,                                                                                  j.when,
        if (j.count > 1) try std.fmt.allocPrint(arena, " ({d} times)", .{j.count}) else "", if (j.catch_up) "runs when it is back" else "skipped (catch-up off)",
    }));
    for (o.stale) |x| try items.append(arena, try std.fmt.allocPrint(arena, "{s}{s}, untouched for {s} ({s})", .{
        if (x.urgent) "URGENT " else "", try short(arena, x.what), x.idle, x.task,
    }));
    if (o.more_stale > 0) try items.append(arena, try std.fmt.allocPrint(arena, "... and {d} more", .{o.more_stale}));
    var f: std.ArrayList(Field) = .empty;
    try f.append(arena, .{ .icon = icon.gap, .label = "last seen", .value = o.last_seen });
    const n = o.stale.len + o.more_stale;
    return .{
        .event = .offline,
        .title = try std.fmt.allocPrint(arena, "{s} offline{s}{s}", .{
            o.computer,
            if (o.jobs.len > 0) try std.fmt.allocPrint(arena, " \u{00B7} {d} job{s} due", .{ o.jobs.len, if (o.jobs.len == 1) "" else "s" }) else "",
            if (n > 0) try std.fmt.allocPrint(arena, " \u{00B7} {d} stale", .{n}) else "",
        }),
        .items = items.items,
        .fields = f.items,
        .thread = try std.fmt.allocPrint(arena, "offline/{s}", .{o.computer}),
    };
}

// ------------------------------------------------------------------ written by people / agents

/// A manager handoff: the message itself is the agent's text; ztask adds only
/// where it came from.
pub fn handoff(arena: Allocator, id: []const u8, headline: []const u8, text: []const u8, task_id: []const u8, project: []const u8, where: Where) !Message {
    var f: std.ArrayList(Field) = .empty;
    try f.append(arena, .{ .icon = icon.task, .label = "task", .value = task_id });
    try f.append(arena, .{ .icon = icon.project, .label = "project", .value = project });
    try whereFields(&f, arena, where);
    return .{ .event = .handoff, .title = headline, .text = text, .fields = f.items, .thread = try std.fmt.allocPrint(arena, "handoff/{s}", .{id}) };
}

pub fn testMessage(arena: Allocator, project: []const u8, by: []const u8) !Message {
    var f: std.ArrayList(Field) = .empty;
    try f.append(arena, .{ .icon = icon.project, .label = "project", .value = project });
    try f.append(arena, .{ .icon = icon.by, .label = "by", .value = by });
    return .{ .event = .attention, .title = "ztask test notification", .items = &.{"If you can read this, ztask can reach you here."}, .fields = f.items };
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "task template: fixed fields, no agent text except attention" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t: TaskRef = .{ .id = "T-3", .title = "Fix login", .project = "app" };
    const where: Where = .{ .repo = "app", .worktree = "/src/app-feat", .branch = "feat" };
    const done = try task(a, .done, t, where, "merged it, also refactored half the codebase", "claude");
    try testing.expectEqualStrings("T-3 done \u{00B7} app", done.title);
    try testing.expectEqualStrings("", done.text);
    try testing.expectEqualStrings(
        "\u{1F4CB} task: Fix login\n\u{1F4C1} repository: app\n\u{1F333} worktree: /src/app-feat\n\u{1F33F} branch: feat\n\u{1F464} by: claude",
        try done.body(a),
    );
    const att = try task(a, .attention, t, .{}, "Approve the migration?", "claude");
    try testing.expectEqualStrings("Approve the migration?", att.text);
}

test "threads: one per task or job; only what needs the user makes a sound again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t: TaskRef = .{ .id = "T-3", .title = "Fix login", .project = "app" };
    const started = try task(a, .started, t, .{}, "", "claude");
    const blocked = try task(a, .blocked, t, .{}, "need a key", "claude");
    try testing.expectEqualStrings("task/T-3", started.thread);
    try testing.expectEqualStrings(started.thread, blocked.thread);
    try testing.expectEqual(Message.Alert.first, started.alert);
    try testing.expectEqual(Message.Alert.always, blocked.alert);
    try testing.expectEqual(Message.Alert.never, (try task(a, .done, t, .{}, "", by_board)).alert);

    const one: OpenTask = .{ .id = "T-3", .status = "in_progress", .title = "Fix login" };
    try testing.expectEqualStrings("task/T-3", (try unfinished(a, "session ended", &.{one}, 0, .{})).thread);
    try testing.expectEqualStrings("open-work", (try unfinished(a, "session ended", &.{ one, one }, 0, .{})).thread);
    const failed = try scheduleRun(a, .{ .job = "backup", .ok = false, .command = "x" });
    try testing.expectEqualStrings("job/backup", failed.thread);
    try testing.expectEqual(Message.Alert.always, failed.alert);
}

test "schedule template carries script, repo and how often it runs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try scheduleRun(a, .{
        .job = "guard",
        .ok = false,
        .status = "exit 1",
        .command = "./guard.sh --check",
        .where = .{ .repo = "dash", .worktree = "/src/dash", .branch = "main" },
        .frequency = "every 15 min (96\u{00D7}/day)",
        .run_no = 12,
        .output = "starting\nrollback needed",
    });
    try testing.expectEqualStrings("guard: FAILED", m.title);
    const body = try m.body(a);
    try testing.expect(std.mem.find(u8, body, "\u{1F4DC} script: ./guard.sh --check") != null);
    try testing.expect(std.mem.find(u8, body, "\u{1F501} runs: every 15 min (96\u{00D7}/day) \u{00B7} run #12") != null);
    try testing.expect(std.mem.find(u8, body, "\u{1F4AC} output: rollback needed") != null);
    try testing.expect(std.mem.find(u8, body, "late") == null);
}
