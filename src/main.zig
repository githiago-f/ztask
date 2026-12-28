const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const cmd = @import("commands.zig");
const mcp = @import("mcp.zig");
const cfgcmd = @import("cfgcmd.zig");
const schedcmd = @import("schedcmd.zig");
const handoffcmd = @import("handoffcmd.zig");
const scan = @import("scan.zig");
const worker = @import("worker.zig");

pub const version = @import("build_options").version;

const usage =
    \\ztask - local, git-friendly task manager for you and your coding agents (CLI + MCP server)
    \\
    \\Usage: ztask [--project <name>] [--dir <folder>] [--home <store>] [--profile <name>] <command> [args]
    \\
    \\Tasks live in one global store: --home, $ZTASK_HOME, or ~/.ztask (its own git repo, one commit
    \\per change). Each task belongs to a project: --project, $ZTASK_PROJECT, or the name of the git
    \\repo of --dir / the current folder (every worktree of a repo is the same project). Views show the current project; -A / --all-projects
    \\shows every project.
    \\
    \\Tasks       (<task> = T-3 / 3, Monday item id, or part of the title; omitted = current task)
    \\  create <title> [-d <desc>] [-s <status>] [-p <prio>] [--tags a,b] [--monday <url>]
    \\  update [<task>] [-s <status>] [--title ..] [-d ..] [-p ..] [--tags ..] [--monday <url>]
    \\                  [--note <what was done>] [--plan <what is next>]
    \\                  [--notify]       also push the note to your notifiers (user must act)
    \\                  [--remind daily|urgent|off|default]   stale reminders for this task (see scan)
    \\  note [-t <task>] <message>       shortcut: update --note
    \\  plan [-t <task>] <message>       shortcut: update --plan
    \\  start <task> | done [<task>] | block [<task>] <reason>   shortcuts for status changes
    \\  list [--all]                     open tasks
    \\  filter [-s todo,planned] [-p <prio>] [--tag <t>] [--linked|--unlinked] [--all]
    \\  search <words...> [--all]        titles, descriptions, notes, Monday updates
    \\  show [<task>]                    details + Monday info + log
    \\  now                              doing now / planned / blocked / recent activity
    \\  history [<task>] [-n <count>]
    \\
    \\Handoffs between agents
    \\  checkpoint [-t <task>] [<summary>] [--summary ..] [--next <how to take off>] [--files a,b]
    \\                                   record where the task stands + how to continue (git state too);
    \\                                   summary/next default to the last note/plan
    \\  resume [<task>]                  the handoff brief: latest checkpoint + what happened since
    \\  checkpoints [<task>]             list checkpoints
    \\  checkpoints show <CP-n> | rm <CP-n> | set <CP-n> [--summary ..] [--next ..] [--files a,b]
    \\  remind [--stale 2h] [--force] [--dry-run] [--no-checkpoint]
    \\                                   push open in_progress/blocked work to your notifiers
    \\                                   (once per task until it moves; for cron / agent hooks)
    \\
    \\Uncommitted work   (no agent needed: the schedule timer scans every 15 min)
    \\  scan [--push] [--stale 2h] [--dry-run] [--add <folder>]
    \\                                   git status of every worktree of the repos ztask was used in
    \\                                   (plus children of `config set scan_roots '["~/projects"]'`);
    \\                                   one task per dirty tree, closed once it is clean. Stale work
    \\                                   (idle past --stale / scan_stale, 2h) goes in ONE reminder a
    \\                                   day (remind_every, 24h): uncommitted trees, and tasks you
    \\                                   mark with `update <task> --remind daily`. `--remind urgent`
    \\                                   also nags every urgent_every (1h); `--remind off` silences.
    \\                                   --push sends now. scan_every (minutes) sets the timer's pace;
    \\                                   `config set scan off` stops automatic scans
    \\  scan repos | forget <folder>     the repos the scan watches / stop watching one
    \\
    \\  digest [--push]                  pending task titles (every project; --project to narrow);
    \\                                   --push also sends them to your notifiers
    \\
    \\Schedules  (a systemd user timer ticks every minute + at boot; runs missed while the machine
    \\            was off are made up once and reported)
    \\  schedule add <name> --at "<when>" (--digest | --run "<shell command>") [--dir <folder>]
    \\               [--once] [--no-catch-up] [--notify-on never|failure|always] [--replace]
    \\                                   --notify-on: when a run is pushed to you. Default: a digest
    \\                                   always (that is its point), a command NEVER (a script that
    \\                                   wants to tell you something sends its own message)
    \\                                   <when>: "09:00", "daily|weekdays|weekends|mon,wed 09:00",
    \\                                   "2026-12-01 09:00" (once), @hourly/@daily/@weekly, 5-field cron
    \\  schedule set <name> [--at ..] [--run ..] [--dir] [--notify-on ..] [--once|--repeat]
    \\               [--catch-up|--no-catch-up] [--enabled true|false]   change only what is given
    \\  schedule list | show <name> | rm <name> | enable <name> | disable <name> | run <name>
    \\  schedule install [--uninstall] [--dry-run]   set up the timer (once)
    \\  schedule tick [--dry-run]        what the timer runs
    \\
    \\Worker      (an always-on box that other computers push their stores to)
    \\  worker --stores <folder> [--once] [--dry-run]
    \\                                   while a computer is offline, notify about its due jobs and
    \\                                   stale work; never runs anything. <folder> holds <name>.git
    \\                                   and its checkout <name>/. `config set offline_after 15m`
    \\  config set heartbeat <git remote>   on each computer: its timer tells the box it is online
    \\  config set inbox <git remote>       on each computer: apply what you change on the lab's board
    \\
    \\Handoffs for managers   (pushed to you when you are back at work, ready to forward)
    \\  manager add [-t <task>] --to <name> --intro <opening> [--why ..] [--how "step; step"]
    \\              [--outcome ..] [--text <whole message>]
    \\  manager set <id> [--to ..] [--intro ..] [--why ..] [--how ..] [--outcome ..] [--text ..]
    \\              [-t <task>] [--pending]   change a handoff (--pending: send it again)
    \\  manager list [--all] | show <id> | send [<id>] | rm <id>
    \\
    \\Monday (read-only)
    \\  setup                            npm install + Playwright browser, once
    \\  scrape [<task>] [--import] [--url <board>] [--debug]
    \\                                   refresh description + updates of linked items
    \\  draft-update [<task>]            text for your next Monday update
    \\  ingest <snapshot.json> [--import]
    \\
    \\Configuration   (.ztask/config.json; --profile <name> or ZTASK_PROFILE selects one per command)
    \\  account add|set <name> --url <https://acct.monday.com> --user <your monday name> [--token-env VAR]
    \\  team    add|set <name> --account <acct> [--boards <url,url>] [--members <a,b>]
    \\  profile add|set <name> --account <acct> [--team <team>] [--board <url>] [--user <name>]
    \\                  [--mode persistent|cdp] [--cdp-url <url>] [--channel chrome|msedge|""]
    \\                  [--browser-dir <dir>] [--headless true|false] [--selectors <layout.json>] [--use]
    \\  profile use <name>
    \\  account|team|profile list | show <name> | rm <name> [--force]
    \\  config [show] | get <dotted.path> | set <dotted.path> <value> | unset <dotted.path> | path
    \\
    \\Notifications   (pushed on start / done / blocked / cancelled, --notify notes, and unfinished work
    \\                 when an MCP session ends; `config set session_end notify|checkpoint|off`)
    \\  notify add|set <name> --type ntfy     --url https://ntfy.sh/<topic> [--token-env VAR]
    \\  notify add|set <name> --type telegram --token-env VAR --chat <chat id>
    \\  notify add|set <name> --type slack    --webhook-env VAR
    \\  notify add|set <name> --type gopush   --server https://<host> --topic <topic>
    \\                       --identity-file ~/.gopush/topics/<topic>.json [--ca-file <lab CA .pem>]
    \\                  [--events started,done,blocked,cancelled,attention,unfinished,
    \\                           schedule,missed,handoff,offline] [--enabled true|false]
    \\                  [--max-per-day <n>]   cap sends a day (ntfy.sh limits requests; 0 = no cap)
    \\  notify list | show <name> | rm <name> | test [<name>]
    \\                                   every notification follows a fixed template: title, then
    \\                                   icon lines (task, repository, worktree, branch, script, runs);
    \\                                   only handoffs and --notify notes carry text an agent wrote
    \\                                   secrets stay in env vars; config stores only their names
    \\
    \\Projects
    \\  projects                         projects in the store, with counts and current task
    \\  migrate [<old .ztask folder>]    import a per-repo .ztask (default ./.ztask) into this project
    \\
    \\Setup / agents
    \\  init [--board <url>] [--user <monday name>] [--account <name>] [--force]
    \\  install-skill [<skills-dir>]     write ztask/SKILL.md (default .claude/skills)
    \\  mcp                              MCP server over stdio (JSON-RPC on stdin/stdout)
    \\  version | help
    \\
;

const Args = struct {
    positional: std.ArrayList([]const u8) = .empty,
    opts: std.StringHashMapUnmanaged([]const u8) = .empty,

    const with_value = [_][]const u8{
        "--board", "--user", "--url",    "-s",     "--status", "-t",   "--task", "-n",     "--dir",
        "-d",      "--description",      "-p",     "--priority", "--tags", "--tag", "--monday", "--title",
        "--note",  "--plan",  "--profile", "--home", "--project", "--account", "--team", "--boards", "--members", "--token-env",
        "--mode",  "--cdp-url", "--channel", "--browser-dir", "--headless", "--selectors",
        "--type",  "--url-env", "--chat", "--webhook-env", "--events", "--enabled",
        "--summary", "--next", "--files", "--stale", "--add", "--remind",
        "--at",    "--run", "--to", "--intro", "--why", "--how", "--outcome", "--text",
        "--notify-on", "--max-per-day", "--forget", "--server", "--topic", "--identity-file", "--ca-file", "--stores",
    };

    fn parse(arena: Allocator, raw: []const []const u8) !Args {
        var a: Args = .{};
        var i: usize = 0;
        var only_positional = false;
        while (i < raw.len) : (i += 1) {
            const s = raw[i];
            if (!only_positional and std.mem.eql(u8, s, "--")) {
                only_positional = true;
                continue;
            }
            if (!only_positional and s.len > 1 and s[0] == '-') {
                const takes_value = for (with_value) |o| {
                    if (std.mem.eql(u8, o, s)) break true;
                } else false;
                if (takes_value) {
                    if (i + 1 >= raw.len) return error.MissingOptionValue;
                    i += 1;
                    try a.opts.put(arena, s, raw[i]);
                } else try a.opts.put(arena, s, "true");
                continue;
            }
            try a.positional.append(arena, s);
        }
        return a;
    }

    fn get(a: Args, names: []const []const u8) []const u8 {
        for (names) |n| if (a.opts.get(n)) |v| return v;
        return "";
    }

    fn opt(a: Args, names: []const []const u8) ?[]const u8 {
        for (names) |n| if (a.opts.get(n)) |v| return v;
        return null;
    }

    fn tags(a: Args, arena: Allocator) !?[]const []const u8 {
        return a.list(arena, &.{"--tags"});
    }

    /// Comma separated option value as a list.
    fn list(a: Args, arena: Allocator, names: []const []const u8) !?[]const []const u8 {
        const raw = a.opt(names) orelse return null;
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, raw, ", ");
        while (it.next()) |t| try out.append(arena, t);
        return out.items;
    }

    fn flag(a: Args, name: []const u8) bool {
        return a.opts.contains(name);
    }

    fn pos(a: Args, i: usize) []const u8 {
        return if (i < a.positional.items.len) a.positional.items[i] else "";
    }

    /// Positional args from `from` joined with spaces (for messages).
    fn rest(a: Args, arena: Allocator, from: usize) ![]const u8 {
        if (from >= a.positional.items.len) return "";
        return std.mem.join(arena, " ", a.positional.items[from..]);
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);

    var stdout_buf: [8192]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &stdout_buf);
    var stderr_buf: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &stderr_buf);

    const raw_args: []const []const u8 = if (argv.len > 1) argv[1..] else &.{};
    // first non-option word is the command; global --dir may come before it
    var command: []const u8 = "help";
    var cmd_args: std.ArrayList([]const u8) = .empty;
    {
        var i: usize = 0;
        var found = false;
        while (i < raw_args.len) : (i += 1) {
            const is_global = for ([_][]const u8{ "--dir", "--profile", "--home", "--project" }) |g| {
                if (std.mem.eql(u8, raw_args[i], g)) break true;
            } else false;
            if (!found and is_global and i + 1 < raw_args.len) {
                // global options before the command; parsed with the rest below
                try cmd_args.appendSlice(arena, raw_args[i .. i + 2]);
                i += 1;
            } else if (!found and raw_args[i].len > 0 and raw_args[i][0] != '-') {
                command = raw_args[i];
                found = true;
            } else if (!found and (std.mem.eql(u8, raw_args[i], "-h") or std.mem.eql(u8, raw_args[i], "--help"))) {
                command = "help";
                found = true;
            } else if (!found and (std.mem.eql(u8, raw_args[i], "-V") or std.mem.eql(u8, raw_args[i], "--version"))) {
                command = "version";
                found = true;
            } else try cmd_args.append(arena, raw_args[i]);
        }
    }
    const args = Args.parse(arena, cmd_args.items) catch {
        try stderr.interface.writeAll("error: option is missing its value (see `ztask help`)\n");
        try stderr.interface.flush();
        std.process.exit(2);
    };
    const env = init.environ_map;
    const cwd = try std.process.currentPathAlloc(io, arena);
    // --dir: the project folder the caller works in (default: cwd)
    var dir_opt = args.get(&.{"--dir"});
    if (dir_opt.len == 0) dir_opt = env.get("ZTASK_DIR") orelse "";
    const project_dir = if (dir_opt.len > 0) try std.fs.path.resolve(arena, &.{ cwd, dir_opt }) else cwd;
    var profile_override = args.get(&.{"--profile"});
    if (profile_override.len == 0) profile_override = env.get("ZTASK_PROFILE") orelse "";
    // --project / ZTASK_PROJECT, else the git root folder name of the project dir
    var project = args.get(&.{"--project"});
    if (project.len == 0) project = env.get("ZTASK_PROJECT") orelse "";
    if (project.len == 0) project = try store.detectProject(io, arena, project_dir);
    const home = store.homeDir(arena, env, args.get(&.{"--home"}), cwd) catch {
        try stderr.interface.writeAll("error: cannot find a home directory; set ZTASK_HOME\n");
        try stderr.interface.flush();
        std.process.exit(2);
    };
    const ctx: Ctx = .{ .home = home, .project = project, .project_dir = project_dir, .profile = profile_override, .env = env };

    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const result = run(io, arena, init.gpa, ctx, command, args, w);
    if (result) |_| {
        try stdout.interface.writeAll(out.written());
        try stdout.interface.flush();
    } else |err| {
        try stderr.interface.writeAll(out.written());
        if (err != error.Reported) try stderr.interface.print("error: {t}\n", .{err});
        try stderr.interface.flush();
        std.process.exit(1);
    }
}

const Ctx = struct {
    /// the global store (ZTASK_HOME / ~/.ztask)
    home: []const u8,
    project: []const u8,
    project_dir: []const u8,
    profile: []const u8,
    env: ?*const std.process.Environ.Map = null,
};

fn run(
    io: Io,
    arena: Allocator,
    gpa: Allocator,
    ctx: Ctx,
    command: []const u8,
    args: Args,
    w: *Io.Writer,
) cmd.Error!void {
    const eql = std.mem.eql;
    if (eql(u8, command, "help")) return w.writeAll(usage);
    if (eql(u8, command, "version")) return w.print("ztask {s}\n", .{version});
    if (eql(u8, command, "init")) {
        return cmd.init(io, arena, ctx.home, .{
            .board_url = args.get(&.{"--board"}),
            .user = args.get(&.{"--user"}),
            .account = args.get(&.{"--account"}),
            .profile = ctx.profile,
            .force = args.flag("--force"),
        }, w);
    }
    if (eql(u8, command, "install-skill")) {
        const target = if (args.pos(0).len > 0) args.pos(0) else try std.fs.path.join(arena, &.{ ctx.project_dir, ".claude", "skills" });
        return cmd.installSkill(io, arena, target, w);
    }
    if (eql(u8, command, "mcp")) {
        var srv: mcp.Server = .{
            .io = io,
            .gpa = gpa,
            .perm = arena,
            .home = ctx.home,
            .project = ctx.project,
            .profile = ctx.profile,
            .env = ctx.env,
            .dir = ctx.project_dir,
        };
        return srv.run();
    }

    var app = try cmd.App.open(io, arena, ctx.home, ctx.profile, ctx.project);
    defer app.close();
    app.env = ctx.env;
    app.dir = ctx.project_dir;
    app.all_projects = args.flag("--all-projects") or args.flag("-A");
    // the scan covers every repo ztask has been used in: no setup per repo or worktree
    scan.register(&app, ctx.project_dir);
    // resident: it needs its own allocator per pass, not this process-long arena
    if (eql(u8, command, "worker")) return worker.run(&app, gpa, w, .{
        .stores = args.get(&.{"--stores"}),
        .once = args.flag("--once"),
        .dry_run = args.flag("--dry-run"),
    });
    try dispatch(&app, arena, ctx, command, args, w);
    app.commit();
}

fn dispatch(app_ptr: *cmd.App, arena: Allocator, ctx: Ctx, command: []const u8, args: Args, w: *Io.Writer) cmd.Error!void {
    const app = app_ptr;
    const task = args.get(&.{ "-t", "--task" });
    const C = struct {
        fn is(c: []const u8, names: []const []const u8) bool {
            for (names) |n| if (std.mem.eql(u8, c, n)) return true;
            return false;
        }
    };
    if (C.is(command, &.{ "create", "add", "new" })) return cmd.create(app, w, .{
        .title = try args.rest(arena, 0),
        .description = args.get(&.{ "-d", "--description" }),
        .status = args.get(&.{ "-s", "--status" }),
        .priority = args.get(&.{ "-p", "--priority" }),
        .tags = try args.tags(arena) orelse &.{},
        .monday_url = args.get(&.{"--monday"}),
    });
    if (C.is(command, &.{ "update", "set" })) return cmd.update(app, w, if (task.len > 0) task else args.pos(0), .{
        .title = args.opt(&.{"--title"}),
        .description = args.opt(&.{ "-d", "--description" }),
        .status = args.opt(&.{ "-s", "--status" }),
        .priority = args.opt(&.{ "-p", "--priority" }),
        .tags = try args.tags(arena),
        .monday_url = args.opt(&.{"--monday"}),
        .remind = args.opt(&.{"--remind"}),
        .note = args.opt(&.{"--note"}),
        .plan = args.opt(&.{"--plan"}),
        .notify = args.flag("--notify"),
    });
    if (C.is(command, &.{ "note", "log" })) return cmd.update(app, w, task, .{ .note = try args.rest(arena, 0), .notify = args.flag("--notify") });
    if (C.is(command, &.{"plan"})) return cmd.update(app, w, task, .{ .plan = try args.rest(arena, 0) });
    if (C.is(command, &.{"start"})) {
        if (args.pos(0).len == 0) return cmd.fail(w, "usage: ztask start <task>", .{});
        return cmd.update(app, w, args.pos(0), .{ .status = "in_progress", .note = if (args.pos(1).len > 0) try args.rest(arena, 1) else null });
    }
    if (C.is(command, &.{"done"})) return cmd.update(app, w, if (task.len > 0) task else args.pos(0), .{ .status = "done" });
    if (C.is(command, &.{"block"})) {
        const reason = try args.rest(arena, 0);
        if (reason.len == 0) return cmd.fail(w, "usage: ztask block [-t <task>] <reason>", .{});
        return cmd.update(app, w, task, .{ .status = "blocked", .note = reason });
    }
    if (C.is(command, &.{ "list", "ls" })) return cmd.list(app, w, .{ .all = args.flag("--all") });
    if (C.is(command, &.{"filter"})) return cmd.list(app, w, .{
        .status = args.get(&.{ "-s", "--status" }),
        .priority = args.get(&.{ "-p", "--priority" }),
        .tag = args.get(&.{"--tag"}),
        .linked = if (args.flag("--linked")) true else if (args.flag("--unlinked")) false else null,
        .all = args.flag("--all"),
    });
    if (C.is(command, &.{ "search", "find" })) return cmd.search(app, w, try args.rest(arena, 0), args.flag("--all"));
    if (C.is(command, &.{ "show", "get" })) return cmd.show(app, w, args.pos(0));
    if (C.is(command, &.{ "now", "status" })) return cmd.now(app, w);
    if (C.is(command, &.{"history"})) {
        const n = std.fmt.parseInt(usize, args.get(&.{"-n"}), 10) catch 30;
        const id = if (args.pos(0).len > 0) (try cmd.resolve(app, w, args.pos(0))).id else "";
        return cmd.history(app, w, id, n);
    }
    if (C.is(command, &.{ "checkpoint", "cp", "handoff" })) return cmd.checkpoint(app, w, task, .{
        .summary = if (args.opt(&.{"--summary"})) |v| v else try args.rest(arena, 0),
        .next = args.get(&.{"--next"}),
        .files = try args.list(arena, &.{"--files"}) orelse &.{},
    });
    if (C.is(command, &.{ "resume", "takeoff", "pickup" })) return cmd.resumeTask(app, w, if (task.len > 0) task else args.pos(0));
    if (C.is(command, &.{"checkpoints"})) {
        const sub = args.pos(0);
        if (C.is(sub, &.{"show"})) return cmd.showCheckpoint(app, w, args.pos(1));
        if (C.is(sub, &.{ "rm", "remove" })) return cmd.removeCheckpoint(app, w, args.pos(1));
        if (C.is(sub, &.{ "set", "edit" })) return cmd.updateCheckpoint(app, w, args.pos(1), .{
            .summary = args.opt(&.{"--summary"}),
            .next = args.opt(&.{"--next"}),
            .files = try args.list(arena, &.{"--files"}),
        });
        if (C.is(sub, &.{ "list", "ls" })) return cmd.listCheckpoints(app, w, if (task.len > 0) task else args.pos(1));
        return cmd.listCheckpoints(app, w, if (task.len > 0) task else sub);
    }
    if (C.is(command, &.{ "remind", "unfinished" })) {
        const stale = args.get(&.{"--stale"});
        return cmd.remind(app, w, .{
            .stale_minutes = if (stale.len > 0) store.parseMinutes(stale) orelse return cmd.fail(w, "--stale takes minutes or a duration like 90m, 2h, 1d", .{}) else 0,
            .force = args.flag("--force"),
            .dry_run = args.flag("--dry-run"),
            .auto_checkpoint = !args.flag("--no-checkpoint"),
        });
    }
    if (C.is(command, &.{"scan"})) {
        if (C.is(args.pos(0), &.{"repos"})) return scan.listRepos(app, w);
        if (C.is(args.pos(0), &.{"forget"})) return scan.forgetRepo(app, w, if (args.pos(1).len > 0) try std.fs.path.resolve(arena, &.{ ctx.project_dir, args.pos(1) }) else "");
        const stale = args.get(&.{"--stale"});
        return scan.scan(app, w, .{
            .push = args.flag("--push"),
            .dry_run = args.flag("--dry-run"),
            .stale_minutes = if (stale.len > 0) store.parseMinutes(stale) orelse return cmd.fail(w, "--stale takes minutes or a duration like 90m, 2h, 1d", .{}) else null,
            .add = if (args.opt(&.{"--add"})) |a| try std.fs.path.resolve(arena, &.{ ctx.project_dir, a }) else "",
        });
    }
    if (C.is(command, &.{ "digest", "pending" })) return schedcmd.digestNow(app, w, if (args.opt(&.{"--project"}) != null) ctx.project else "", args.flag("--push"));
    if (C.is(command, &.{ "schedule", "schedules", "cron" })) {
        const sub = if (args.pos(0).len > 0) args.pos(0) else "list";
        const name = args.pos(1);
        if (C.is(sub, &.{ "list", "ls" })) return schedcmd.list(app, w);
        if (C.is(sub, &.{"show"})) return schedcmd.show(app, w, name);
        if (C.is(sub, &.{ "set", "edit" })) return schedcmd.update(app, w, name, .{
            .when = args.opt(&.{"--at"}),
            .command = args.opt(&.{"--run"}),
            .dir = if (args.opt(&.{"--dir"}) != null) ctx.project_dir else null,
            .project = args.opt(&.{"--project"}),
            .notify = args.opt(&.{"--notify-on"}),
            .once = if (args.flag("--once")) true else if (args.flag("--repeat")) false else null,
            .catch_up = if (args.flag("--catch-up")) true else if (args.flag("--no-catch-up")) false else null,
            .enabled = if (args.opt(&.{"--enabled"})) |e| std.mem.eql(u8, e, "true") else null,
        });
        if (C.is(sub, &.{"add"})) return schedcmd.add(app, w, name, .{
            .when = args.get(&.{"--at"}),
            .command = args.get(&.{"--run"}),
            .digest = args.flag("--digest"),
            .dir = if (args.opt(&.{"--dir"}) != null) ctx.project_dir else "",
            .project = args.get(&.{"--project"}),
            .once = args.flag("--once"),
            .catch_up = !args.flag("--no-catch-up"),
            .notify = args.get(&.{"--notify-on"}),
            .replace = args.flag("--replace"),
        });
        if (C.is(sub, &.{ "rm", "remove" })) return schedcmd.remove(app, w, name);
        if (C.is(sub, &.{"enable"})) return schedcmd.setEnabled(app, w, name, true);
        if (C.is(sub, &.{"disable"})) return schedcmd.setEnabled(app, w, name, false);
        if (C.is(sub, &.{"run"})) return schedcmd.runNow(app, w, name);
        if (C.is(sub, &.{"tick"})) return schedcmd.tick(app, w, .{ .dry_run = args.flag("--dry-run") });
        if (C.is(sub, &.{"install"})) return schedcmd.install(app, w, .{ .uninstall = args.flag("--uninstall"), .dry_run = args.flag("--dry-run") });
        return cmd.fail(w, "usage: ztask schedule <add|set|show|list|rm|enable|disable|run|tick|install> [name] [options] (see `ztask help`)", .{});
    }
    if (C.is(command, &.{ "manager", "managers", "mgr" })) {
        const sub = if (args.pos(0).len > 0) args.pos(0) else "list";
        if (C.is(sub, &.{ "list", "ls" })) return handoffcmd.list(app, w, args.flag("--all"));
        if (C.is(sub, &.{ "add", "new" })) return handoffcmd.add(app, w, .{
            .task = task,
            .to = args.get(&.{"--to"}),
            .intro = args.get(&.{"--intro"}),
            .why = args.get(&.{"--why"}),
            .how = try handoffcmd.splitSteps(arena, args.get(&.{"--how"})),
            .outcome = args.get(&.{"--outcome"}),
            .text = args.get(&.{"--text"}),
        });
        if (C.is(sub, &.{"show"})) return handoffcmd.show(app, w, args.pos(1));
        if (C.is(sub, &.{ "set", "edit" })) return handoffcmd.update(app, w, args.pos(1), .{
            .task = args.opt(&.{ "-t", "--task" }),
            .to = args.opt(&.{"--to"}),
            .intro = args.opt(&.{"--intro"}),
            .why = args.opt(&.{"--why"}),
            .how = if (args.opt(&.{"--how"})) |h| try handoffcmd.splitSteps(arena, h) else null,
            .outcome = args.opt(&.{"--outcome"}),
            .text = args.opt(&.{"--text"}),
            .pending = args.flag("--pending"),
        });
        if (C.is(sub, &.{ "rm", "remove" })) return handoffcmd.remove(app, w, args.pos(1));
        if (C.is(sub, &.{"send"})) {
            _ = try handoffcmd.send(app, w, args.pos(1), "sent by hand");
            return;
        }
        return cmd.fail(w, "usage: ztask manager <add|set|list|show|send|rm> [id] [options] (see `ztask help`)", .{});
    }
    if (C.is(command, &.{ "account", "team", "profile" })) return manage(app, w, arena, command, args);
    if (C.is(command, &.{"config"})) {
        const sub = args.pos(0);
        if (sub.len == 0 or std.mem.eql(u8, sub, "show")) return cfgcmd.show(app, w, args.pos(1));
        if (std.mem.eql(u8, sub, "get")) return cfgcmd.show(app, w, args.pos(1));
        if (std.mem.eql(u8, sub, "set")) return cfgcmd.set(app, w, args.pos(1), try args.rest(arena, 2));
        if (std.mem.eql(u8, sub, "unset")) return cfgcmd.unset(app, w, args.pos(1));
        if (std.mem.eql(u8, sub, "path")) return w.print("{s}/config.json\n", .{app.st.root});
        return cmd.fail(w, "usage: ztask config [show|get <path>|set <path> <value>|unset <path>|path]", .{});
    }
    if (C.is(command, &.{ "notify", "notifier", "notifiers" })) {
        const sub = if (args.pos(0).len > 0) args.pos(0) else "list";
        const name = args.pos(1);
        if (C.is(sub, &.{ "list", "ls" })) return cmd.notifierList(app, w, "");
        if (C.is(sub, &.{ "rm", "remove" })) return cmd.notifierRemove(app, w, name);
        if (C.is(sub, &.{"show"})) return cmd.notifierShow(app, w, name);
        if (C.is(sub, &.{"test"})) return cmd.notifierTest(app, w, name);
        if (C.is(sub, &.{ "add", "set" })) return cmd.notifierSet(app, w, name, .{
            .type = args.opt(&.{"--type"}),
            .url = args.opt(&.{"--url"}),
            .url_env = args.opt(&.{"--url-env"}),
            .token_env = args.opt(&.{"--token-env"}),
            .chat_id = args.opt(&.{"--chat"}),
            .webhook_env = args.opt(&.{"--webhook-env"}),
            .server = args.opt(&.{"--server"}),
            .topic = args.opt(&.{"--topic"}),
            .identity_file = args.opt(&.{"--identity-file"}),
            .ca_file = args.opt(&.{"--ca-file"}),
            .events = try args.list(arena, &.{"--events"}),
            .enabled = if (args.opt(&.{"--enabled"})) |e| std.mem.eql(u8, e, "true") else null,
            .max_per_day = args.opt(&.{"--max-per-day"}),
        }, std.mem.eql(u8, sub, "add"));
        return cmd.fail(w, "usage: ztask notify <add|set|show|list|rm|test> [name] [options] (see `ztask help`)", .{});
    }
    if (C.is(command, &.{"projects"})) return cmd.projects(app, w);
    if (C.is(command, &.{"migrate"})) {
        // default source: the .ztask folder of the project directory
        const src = if (args.pos(0).len > 0) args.pos(0) else try std.fs.path.join(arena, &.{ ctx.project_dir, store.dir_name });
        return cmd.migrate(app, w, src, ctx.project);
    }
    if (C.is(command, &.{"setup"})) return cmd.setup(app, w);
    if (C.is(command, &.{ "scrape", "sync" })) return cmd.scrape(app, w, .{
        .task = args.pos(0),
        .import = args.flag("--import"),
        .url = args.get(&.{"--url"}),
        .debug = args.flag("--debug"),
    });
    if (C.is(command, &.{"draft-update"})) return cmd.draftUpdate(app, w, args.pos(0));
    if (C.is(command, &.{"ingest"})) {
        if (args.pos(0).len == 0) return cmd.fail(w, "usage: ztask ingest <snapshot.json> [--import]", .{});
        return cmd.ingest(app, w, args.pos(0), args.flag("--import"));
    }
    return cmd.fail(w, "unknown command \"{s}\" (see `ztask help`)", .{command});
}

/// `ztask account|team|profile <add|set|list|rm|use|show> [name] [options]`
fn manage(app: *cmd.App, w: *Io.Writer, arena: Allocator, command: []const u8, args: Args) cmd.Error!void {
    const sec = std.meta.stringToEnum(cfgcmd.Section, command).?;
    const sub = if (args.pos(0).len > 0) args.pos(0) else "list";
    const name = args.pos(1);
    const eql = std.mem.eql;
    if (eql(u8, sub, "list") or eql(u8, sub, "ls")) return cfgcmd.list(app, w, sec);
    if (eql(u8, sub, "rm") or eql(u8, sub, "remove")) return cfgcmd.remove(app, w, sec, name, args.flag("--force"));
    if (eql(u8, sub, "show")) return cfgcmd.show(app, w, try std.fmt.allocPrint(arena, "{s}.{s}", .{ sec.key(), name }));
    if (sec == .profile and eql(u8, sub, "use")) return cfgcmd.profileUse(app, w, name);
    const creating = eql(u8, sub, "add");
    if (!creating and !eql(u8, sub, "set"))
        return cmd.fail(w, "usage: ztask {s} <add|set|list|rm|show{s}> <name> [options] (see `ztask help`)", .{ command, if (sec == .profile) "|use" else "" });
    switch (sec) {
        .account => return cfgcmd.accountSet(app, w, name, .{
            .url = args.opt(&.{"--url"}),
            .user = args.opt(&.{"--user"}),
            .token_env = args.opt(&.{"--token-env"}),
        }, creating),
        .team => return cfgcmd.teamSet(app, w, name, .{
            .account = args.opt(&.{"--account"}),
            .boards = try args.list(arena, &.{ "--boards", "--board" }),
            .members = try args.list(arena, &.{"--members"}),
        }, creating),
        .profile => {
            const headless: ?bool = if (args.opt(&.{"--headless"})) |h| std.mem.eql(u8, h, "true") else null;
            return cfgcmd.profileSet(app, w, name, .{
                .account = args.opt(&.{"--account"}),
                .team = args.opt(&.{"--team"}),
                .board = args.opt(&.{"--board"}),
                .user = args.opt(&.{"--user"}),
                .mode = args.opt(&.{"--mode"}),
                .cdp_url = args.opt(&.{"--cdp-url"}),
                .channel = args.opt(&.{"--channel"}),
                .browser_dir = args.opt(&.{"--browser-dir"}),
                .headless = headless,
                .selectors_file = args.opt(&.{"--selectors"}),
                .use = args.flag("--use"),
            }, creating);
        },
    }
}

test {
    _ = store;
    _ = cmd;
    _ = mcp;
    _ = @import("config.zig");
    _ = @import("notify.zig");
    _ = @import("inbox.zig");
    _ = @import("schedule.zig");
    _ = schedcmd;
    _ = handoffcmd;
    _ = scan;
    _ = worker;
    _ = @import("templates.zig");
}
