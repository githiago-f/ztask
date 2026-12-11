//! Model Context Protocol server over stdio: newline-delimited JSON-RPC 2.0 on
//! stdin/stdout. Diagnostics go to stderr only, so stdout stays a clean channel.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cmd = @import("commands.zig");
const store = @import("store.zig");
const schedcmd = @import("schedcmd.zig");
const handoffcmd = @import("handoffcmd.zig");
const scan = @import("scan.zig");
const version = @import("build_options").version;

const known_versions = [_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25" };
const default_version = "2025-06-18";

const instructions =
    "ztask is the user's LOCAL task manager. Use it to keep the user up to date with what you plan to do and what you are doing right now. " ++
    "Tasks from all projects live in one store; every view is scoped to the current project unless all_projects=true. " ++
    "Before starting work: list_tasks/search_tasks to find an existing task, otherwise create_task. " ++
    "Use status=planned for things you intend to do, in_progress for what you are doing now (only one at a time), blocked with a note when stuck, done when finished. " ++
    "Call update_task with a short note after each meaningful step and with plan for the next step. " ++
    "Whenever the user decides something, log it at once as its own update_task note starting with \"Decisão:\" (or \"Decision:\"), in the user's language, saying what was decided, where it applies and why; ztask stamps it \"[HH:MM:SS YYYY-MM-DD] Decisão: ...\" in local time. resume_task lists every decision of the task first: they are binding for whoever continues (a later decision replaces an earlier one); do not ask the user again about something already decided. " ++
    "Status changes to in_progress/done/blocked/cancelled are pushed to the user's phone/chat automatically (if notifiers are configured); notes and plans are only logged. " ++
    "Set notify=true on update_task ONLY when the user must act or decide something (approve, answer, provide access); keep that note short and self-contained. " ++
    "Before you stop with work unfinished (end of session, context running out, handing over), call checkpoint_task with summary (where it stands) and next (exactly how to take off from here); another agent continues with resume_task. " ++
    "When a session ends with tasks still open, ztask writes an automatic checkpoint and tells the user (unfinished event). " ++
    "now_tasks shows the current picture. " ++
    "When the user asks where work was left unfinished or uncommitted (across repos and worktrees), use scan_repos; the schedule timer already runs it and sends one stale-work reminder a day, so do not schedule it. Set remind (daily/urgent/off) on update_task only when the user asks. " ++
    "When the user asks what is pending, for a digest, or to be sent one, use digest_tasks (push=true sends it). When the user wants something done at a set time (a daily digest, a weekly PR, a reminder), use add_schedule; runs missed while the machine was off are made up once and reported. A scheduled command is silent: its runs are not pushed unless the user asks (notify=failure|always); the digest is pushed. Never add notify=always to a job that runs more than a few times a day: the user's notifier has a daily limit. To change, pause or silence a job use update_schedule. " ++
    "Notifications are fixed templates built by ztask (title plus task, repository, worktree, branch, script, how often it runs); the only text you write that reaches the user's phone is a manager handoff and an update_task note with notify=true. Checkpoints and handoffs can be corrected (update_checkpoint, update_handoff) or removed; tasks cannot be deleted. " ++
    "When the user asks for a handoff, proposal or update for their manager, gather the facts from the task, its log and the code, then write it with manager_handoff in the user's language and their model (intro naming the origin, why it matters with a real example, numbered plan, expected result); ztask sends it to the user when they are back at work (send_handoff sends it now). " ++
    "scrape_remote only READS the linked Monday item's description and updates; it never writes to Monday.";

const status_enum = "\"enum\":[\"todo\",\"planned\",\"in_progress\",\"blocked\",\"done\",\"cancelled\"]";

const tools_json = "[" ++
    \\{"name":"list_tasks","description":"List local tasks (done/cancelled hidden unless all=true).","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"all":{"type":"boolean","description":"Include done and cancelled tasks"}}}},
    \\{"name":"filter_tasks","description":"List local tasks matching fields.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"status":{"type":"string","description":"One or more statuses, comma separated: todo,planned,in_progress,blocked,done,cancelled"},"priority":{"type":"string"},"tag":{"type":"string"},"linked":{"type":"boolean","description":"true = only tasks linked to Monday, false = only unlinked"},"all":{"type":"boolean","description":"Include done/cancelled when status is not given"}}}},
    \\{"name":"search_tasks","description":"Full-text search (every word must match) over local titles, descriptions, tags, progress notes and scraped Monday descriptions/updates.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"query":{"type":"string"},"all":{"type":"boolean","description":"Include cancelled tasks"}},"required":["query"]}},
    \\{"name":"get_task","description":"Full details of one task: fields, scraped Monday description/updates and its progress log.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"task":{"type":"string","description":"Task id (T-3 or 3), Monday item id, or part of the title. Empty = current task"}}}},
    \\{"name":"now_tasks","description":"What is being done now, what is planned, what is blocked, plus recent activity. Use this to brief the user.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"}}}},
    \\{"name":"create_task","description":"Create a local task. Link it to a Monday item with monday_url to be able to scrape its updates.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"title":{"type":"string"},"description":{"type":"string"},"status":{"type":"string",
++ status_enum ++
    \\,"default":"todo"},"priority":{"type":"string","enum":["low","medium","high","critical"]},"tags":{"type":"array","items":{"type":"string"}},"monday_url":{"type":"string","description":"Monday item URL (.../pulses/<id>) or item id"}},"required":["title"]}},
    \\{"name":"update_task","description":"Update a local task's fields and/or append a progress note or planned next step to its log. Setting status=in_progress makes it the current task.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"task":{"type":"string","description":"Task id or title fragment. Empty = current task"},"status":{"type":"string",
++ status_enum ++
    \\},"title":{"type":"string"},"description":{"type":"string"},"priority":{"type":"string"},"tags":{"type":"array","items":{"type":"string"}},"monday_url":{"type":"string"},"remind":{"type":"string","enum":["daily","urgent","off","default"],"description":"Stale reminders for this task. ONLY set it when the user explicitly asks: daily = in the once-a-day stale reminder; urgent = also nagged every hour while stale; off = never; default = uncommitted-work tasks daily, others none"},"note":{"type":"string","description":"What was just done. A user decision is its own note starting with 'Decisão:' (or 'Decision:'): what was decided, where it applies, why; ztask stamps it [HH:MM:SS YYYY-MM-DD]"},"plan":{"type":"string","description":"What you will do next"},"notify":{"type":"boolean","description":"Push this note to the user now. Only when they must act or decide; status changes are pushed automatically"}}}},
    \\{"name":"checkpoint_task","description":"Record a handoff for a task so another agent (or a later session) can take off from here: where it stands, how to continue, files to read first. The git branch, commit and uncommitted files are captured automatically. Call it before you stop with the task unfinished.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"task":{"type":"string","description":"Task id or title fragment. Empty = current task"},"summary":{"type":"string","description":"Where things stand: what is done, what is half done, decisions made (default: the last note)"},"next":{"type":"string","description":"How to take off from here: concrete next steps, commands to run, open questions (default: the last plan)"},"files":{"type":"array","items":{"type":"string"},"description":"Files the next agent should read first (default: the uncommitted files)"}}}},
    \\{"name":"resume_task","description":"Read the handoff for a task: its latest checkpoint (summary, next steps, files, git state compared to now) and everything logged since. Use it when picking up work another agent or session left.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"task":{"type":"string","description":"Task id or title fragment. Empty = current task"}}}},
    \\{"name":"list_checkpoints","description":"List checkpoints (handoffs) of the project, or of one task. With id, the whole checkpoint.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"task":{"type":"string","description":"Only this task"},"id":{"type":"string","description":"CP-3: show this checkpoint"}}}},
    \\{"name":"update_checkpoint","description":"Correct a checkpoint: only the fields given change.","inputSchema":{"type":"object","properties":{"id":{"type":"string","description":"CP-3"},"summary":{"type":"string"},"next":{"type":"string"},"files":{"type":"array","items":{"type":"string"}}},"required":["id"]}},
    \\{"name":"remove_checkpoint","description":"Delete a checkpoint (one that is wrong or obsolete). Tasks themselves cannot be deleted.","inputSchema":{"type":"object","properties":{"id":{"type":"string","description":"CP-3"}},"required":["id"]}},
    \\{"name":"scrape_remote","description":"READ-ONLY: open Monday with Playwright and refresh the description and updates of tasks linked to Monday items. May open a browser window. import=true also creates local tasks for board items assigned to the user.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"task":{"type":"string","description":"Only this task; empty = all open linked tasks"},"import":{"type":"boolean"},"url":{"type":"string","description":"Board URL for import (default: config board_url)"},"debug":{"type":"boolean"}}}},
    \\{"name":"draft_update","description":"Text for the next update on the linked Monday item: local progress and plans logged since the latest Monday update. Does not post anything.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"task":{"type":"string"}}}},
    \\{"name":"task_history","description":"Recent progress log events.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"task":{"type":"string","description":"Only this task"},"limit":{"type":"integer","default":30}}}},
    \\{"name":"add_schedule","description":"Schedule a job: the pending-task digest (titles only) or a shell command, at set local times. Runs come from a timer that ticks every minute and at boot (`ztask schedule install`); a run missed while the machine was off is made up once when it is back, and the user is told what was missed. Commands get ZTASK_SCHEDULE_DUE / _LATE / _MISSED in their environment. A command's runs are NOT pushed to the user unless notify says so; the digest always is.","inputSchema":{"type":"object","properties":{"name":{"type":"string","description":"Job name (letters, digits, - and _)"},"when":{"type":"string","description":"\"daily 09:00\", \"09:00\", \"weekdays 18:30\", \"mon 09:00\", \"mon,wed,fri 09:00\", \"2026-12-01 09:00\" (once), @hourly/@daily/@weekly, or 5-field cron"},"digest":{"type":"boolean","description":"Send the titles of pending tasks"},"command":{"type":"string","description":"Shell command to run instead (sh -c), e.g. a script or `claude -p ...`"},"dir":{"type":"string","description":"Folder the command runs in (default: the folder this server runs in)"},"digest_project":{"type":"string","description":"Digest only this project (default: every project)"},"once":{"type":"boolean","description":"Remove the job after its first run"},"catch_up":{"type":"boolean","default":true,"description":"Make up a run missed while the machine was off (false = only report it)"},"replace":{"type":"boolean","description":"Replace a job with the same name"},"notify":{"type":"string","enum":["never","failure","always"],"description":"When a run is pushed to the user. Default: digest always, command never. Leave it unset unless the user asks to be told; a script that has something to say sends its own message"}},"required":["name","when"]}},
    \\{"name":"update_schedule","description":"Change a scheduled job: only the fields given change (time, command, folder, notify, once, catch_up, enabled). Use it to silence a job (notify=never) or pause it (enabled=false) instead of removing it.","inputSchema":{"type":"object","properties":{"name":{"type":"string"},"when":{"type":"string"},"command":{"type":"string"},"dir":{"type":"string"},"digest_project":{"type":"string"},"notify":{"type":"string","enum":["never","failure","always"],"description":"When a run is pushed to the user. Default: digest always, command never. Leave it unset unless the user asks to be told; a script that has something to say sends its own message"},"once":{"type":"boolean"},"catch_up":{"type":"boolean"},"enabled":{"type":"boolean"}},"required":["name"]}},
    \\{"name":"list_schedules","description":"Scheduled jobs with how often they run, their notify setting, next and last run, the time zone and whether the timer is installed. With name, only that job.","inputSchema":{"type":"object","properties":{"name":{"type":"string"}}}},
    \\{"name":"remove_schedule","description":"Delete a scheduled job.","inputSchema":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}},
    \\{"name":"manager_handoff","description":"Save a handoff for the user's manager: the message the user will forward (a task to propose, where work stands). ztask pushes it to the user when they are back at work (after the machine was off, or at the start of the day). Write it in the user's language, plainly, with a concrete example. Rendered as '<to>, <intro>', then 'Por que importa: <why>', then 'Como pretendemos fazer:' with the numbered how steps, then 'Resultado esperado: <outcome>'.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"task":{"type":"string","description":"Task id or title fragment it is about (optional)"},"to":{"type":"string","description":"The manager's name, e.g. Samuel"},"intro":{"type":"string","description":"Opening after the name: what is proposed or reported and where it came from, e.g. 'queria propor uma tarefa que saiu da call X: ...'"},"why":{"type":"string","description":"Why it matters: the problem today, with a real example"},"how":{"type":"array","items":{"type":"string"},"description":"The plan, one step per item (numbered when rendered)"},"outcome":{"type":"string","description":"Expected result"},"text":{"type":"string","description":"The whole message, used instead of the fields above"}}}},
    \\{"name":"list_handoffs","description":"Handoffs for managers: pending ones (all=true: sent ones too). With id, the full text of one.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Project name (default: the project this server runs in)"},"all_projects":{"type":"boolean","description":"Look across every project in the store"},"all":{"type":"boolean"},"id":{"type":"string","description":"H-3: print this handoff's text"}}}},
    \\{"name":"update_handoff","description":"Change a manager handoff: only the fields given change. pending=true sends an already-sent one again when the user is back at work.","inputSchema":{"type":"object","properties":{"id":{"type":"string","description":"H-3"},"task":{"type":"string"},"to":{"type":"string"},"intro":{"type":"string"},"why":{"type":"string"},"how":{"type":"array","items":{"type":"string"}},"outcome":{"type":"string"},"text":{"type":"string"},"pending":{"type":"boolean"}},"required":["id"]}},
    \\{"name":"remove_handoff","description":"Delete a manager handoff.","inputSchema":{"type":"object","properties":{"id":{"type":"string","description":"H-3"}},"required":["id"]}},
    \\{"name":"digest_tasks","description":"The pending-task digest now: titles of every todo/planned/in-progress/blocked task (every project unless project is given). push=true also sends it to the user's notifiers. To send it at set times, use add_schedule with digest=true.","inputSchema":{"type":"object","properties":{"project":{"type":"string","description":"Only this project (default: every project)"},"push":{"type":"boolean","description":"Also send it to the user's phone/chat"}}}},
    \\{"name":"run_schedule","description":"Run a scheduled job now (its schedule is unchanged). Its result is pushed only as the job's notify setting says.","inputSchema":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}},
    \\{"name":"send_handoff","description":"Push a manager handoff to the user now instead of waiting until they are back at work. Empty id = every pending one.","inputSchema":{"type":"object","properties":{"id":{"type":"string","description":"H-3; empty = all pending"}}}},
    \\{"name":"scan_repos","description":"Find uncommitted git changes in every worktree of the repos ztask knows (every repo it was used in, plus config scan_roots) and keep one task per dirty tree (tag uncommitted; it closes itself once the tree is clean). Use it when the user asks where they left work unfinished or uncommitted. The schedule timer already runs it every 15 minutes without an agent and sends at most one stale-work reminder a day.","inputSchema":{"type":"object","properties":{"push":{"type":"boolean","description":"Send the stale-work reminder now instead of waiting for the daily one (only when the user asks)"},"stale":{"type":"string","description":"Idle time before a reminder, e.g. 90m, 2h (default: config scan_stale, else 2h)"},"dry_run":{"type":"boolean","description":"Report only: open, close and send nothing"},"add":{"type":"string","description":"Also watch the git repo of this folder from now on"}}}},
    \\{"name":"init_tasks","description":"Initialise the global ztask store (~/.ztask) and optionally a Monday account/profile. Normally not needed: the store is created on first use.","inputSchema":{"type":"object","properties":{"board_url":{"type":"string"},"user":{"type":"string","description":"The user's name as shown on Monday"}}}}
++ "]";

pub const Server = struct {
    io: Io,
    gpa: Allocator,
    /// Lives for the whole process (root path, client name).
    perm: Allocator,
    /// Directory where `.ztask` is searched for (and created by ztask_init).
    /// The global store (ZTASK_HOME / ~/.ztask).
    home: []const u8,
    /// Project the server was started for (git root name or --project); tools may override it.
    project: []const u8,
    client: []const u8 = "mcp",
    /// --profile / ZTASK_PROFILE given to `ztask mcp` ("" = config's active profile)
    profile: []const u8 = "",
    /// process environment (notifier secrets)
    env: ?*const std.process.Environ.Map = null,
    /// folder the server works in (git state for checkpoints)
    dir: []const u8 = "",
    /// tasks this session wrote to, checked for unfinished work when the session ends
    touched: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn run(srv: *Server) !void {
        var in_buf: [1 << 20]u8 = undefined;
        var in = Io.File.stdin().readerStreaming(srv.io, &in_buf);
        var out_buf: [16 * 1024]u8 = undefined;
        var out = Io.File.stdout().writerStreaming(srv.io, &out_buf);
        var arena_state: std.heap.ArenaAllocator = .init(srv.gpa);
        defer arena_state.deinit();

        std.log.info("ztask {s} MCP server on stdio (store: {s}, project: {s})", .{ version, srv.home, srv.project });
        // remember this repo for `ztask scan`: no setup per repo or worktree
        {
            var reg_arena: std.heap.ArenaAllocator = .init(srv.gpa);
            defer reg_arena.deinit();
            if (cmd.App.open(srv.io, reg_arena.allocator(), srv.home, srv.profile, srv.project)) |app_v| {
                var app = app_v;
                defer app.close();
                app.env = srv.env;
                scan.register(&app, srv.dir);
            } else |err| std.log.warn("could not open the store: {t}", .{err});
        }
        while (true) {
            _ = arena_state.reset(.retain_capacity);
            const line = in.interface.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    std.log.err("request larger than {d} bytes, dropped", .{in_buf.len});
                    _ = in.interface.discardDelimiterInclusive('\n') catch return;
                    continue;
                },
                else => return err,
            } orelse return srv.sessionEnd(); // EOF: client went away
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len == 0) continue;
            srv.handle(arena_state.allocator(), trimmed, &out.interface) catch |err| {
                std.log.err("failed to handle request: {t}", .{err});
            };
            try out.interface.flush();
        }
    }

    fn handle(srv: *Server, arena: Allocator, line: []const u8, out: *Io.Writer) !void {
        const req = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch {
            return writeError(out, .null, -32700, "parse error");
        };
        if (req != .object) return writeError(out, .null, -32600, "invalid request");
        const id = req.object.get("id");
        const method = str(req, "method");
        const params = req.object.get("params") orelse .null;

        // notifications (no id) never get a response
        if (id == null) return;

        if (eql(method, "initialize")) {
            const asked = str(params, "protocolVersion");
            if (params == .object) if (params.object.get("clientInfo")) |ci| {
                const n = str(ci, "name");
                if (n.len > 0) srv.client = try srv.perm.dupe(u8, n);
            };
            var ver: []const u8 = default_version;
            for (known_versions) |v| if (eql(v, asked)) {
                ver = v;
            };
            try begin(out, id.?);
            try out.print("{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"tools\":{{\"listChanged\":false}}}}," ++
                "\"serverInfo\":{{\"name\":\"ztask\",\"version\":\"{s}\"}},\"instructions\":", .{ ver, version });
            try std.json.Stringify.value(instructions, .{}, out);
            try out.writeAll("}");
            return end(out);
        }
        if (eql(method, "ping")) {
            try begin(out, id.?);
            try out.writeAll("{}");
            return end(out);
        }
        if (eql(method, "tools/list")) {
            try begin(out, id.?);
            try out.writeAll("{\"tools\":");
            try out.writeAll(tools_json_compact);
            try out.writeAll("}");
            return end(out);
        }
        if (eql(method, "resources/list")) {
            try begin(out, id.?);
            try out.writeAll("{\"resources\":[]}");
            return end(out);
        }
        if (eql(method, "prompts/list")) {
            try begin(out, id.?);
            try out.writeAll("{\"prompts\":[]}");
            return end(out);
        }
        if (eql(method, "tools/call")) {
            const name = str(params, "name");
            const args = if (params == .object) params.object.get("arguments") orelse .null else .null;
            var text: Io.Writer.Allocating = .init(arena);
            var is_error = false;
            srv.callTool(arena, name, args, &text.writer) catch |err| {
                is_error = true;
                if (err != error.Reported) text.writer.print("error: {t}\n", .{err}) catch {};
            };
            try begin(out, id.?);
            try out.writeAll("{\"content\":[{\"type\":\"text\",\"text\":");
            try std.json.Stringify.value(text.written(), .{}, out);
            try out.print("}}],\"isError\":{}}}", .{is_error});
            return end(out);
        }
        return writeError(out, id.?, -32601, "method not found");
    }

    fn callTool(srv: *Server, arena: Allocator, name: []const u8, args: std.json.Value, w: *Io.Writer) cmd.Error!void {
        if (eql(name, "init_tasks")) {
            return cmd.init(srv.io, arena, srv.home, .{ .board_url = str(args, "board_url"), .user = str(args, "user") }, w);
        }
        const project = if (str(args, "project").len > 0) str(args, "project") else srv.project;
        var app = try cmd.App.open(srv.io, arena, srv.home, srv.profile, project);
        defer app.close();
        app.by = srv.client;
        app.env = srv.env;
        app.dir = srv.dir;
        app.all_projects = boolean(args, "all_projects");
        try dispatchTool(&app, arena, name, args, w);
        for (app.touched.items) |id| if (!srv.touched.contains(id)) {
            try srv.touched.put(srv.perm, try srv.perm.dupe(u8, id), {});
        };
        app.commit();
    }

    /// The client went away: tasks this session left open get an automatic
    /// checkpoint (when there is progress since the last one) and an
    /// `unfinished` push. `config set session_end checkpoint|off` tones it down.
    fn sessionEnd(srv: *Server) void {
        if (srv.touched.count() == 0) return;
        var arena_state: std.heap.ArenaAllocator = .init(srv.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var app = cmd.App.open(srv.io, arena, srv.home, srv.profile, srv.project) catch return;
        defer app.close();
        const mode = @import("config.zig").str(app.config_root, "session_end");
        if (eql(mode, "off")) return;
        app.by = srv.client;
        app.env = srv.env;
        app.dir = srv.dir;
        var out: Io.Writer.Allocating = .init(arena);
        cmd.remind(&app, &out.writer, .{
            .tasks = srv.touched.keys(),
            .reason = "session ended",
            .auto_checkpoint = true,
            .push = !eql(mode, "checkpoint"),
        }) catch |err| std.log.warn("session end check failed: {t}", .{err});
        app.commit();
        std.log.info("session end: {s}", .{std.mem.trimEnd(u8, out.written(), "\n")});
    }

    fn dispatchTool(app_ptr: *cmd.App, arena: Allocator, name: []const u8, args: std.json.Value, w: *Io.Writer) cmd.Error!void {
        const app = app_ptr;
        const task = str(args, "task");
        if (eql(name, "list_tasks")) return cmd.list(app, w, .{ .all = boolean(args, "all") });
        if (eql(name, "filter_tasks")) return cmd.list(app, w, .{
            .status = str(args, "status"),
            .priority = str(args, "priority"),
            .tag = str(args, "tag"),
            .linked = optBool(args, "linked"),
            .all = boolean(args, "all"),
        });
        if (eql(name, "search_tasks")) return cmd.search(app, w, str(args, "query"), boolean(args, "all"));
        if (eql(name, "get_task")) return cmd.show(app, w, task);
        if (eql(name, "now_tasks")) return cmd.now(app, w);
        if (eql(name, "create_task")) return cmd.create(app, w, .{
            .title = str(args, "title"),
            .description = str(args, "description"),
            .status = str(args, "status"),
            .priority = str(args, "priority"),
            .tags = try strings(arena, args, "tags") orelse &.{},
            .monday_url = str(args, "monday_url"),
        });
        if (eql(name, "update_task")) return cmd.update(app, w, task, .{
            .title = optStr(args, "title"),
            .description = optStr(args, "description"),
            .status = optStr(args, "status"),
            .priority = optStr(args, "priority"),
            .tags = try strings(arena, args, "tags"),
            .monday_url = optStr(args, "monday_url"),
            .remind = optStr(args, "remind"),
            .note = optStr(args, "note"),
            .plan = optStr(args, "plan"),
            .notify = boolean(args, "notify"),
        });
        if (eql(name, "scrape_remote")) return cmd.scrape(app, w, .{
            .task = task,
            .import = boolean(args, "import"),
            .url = str(args, "url"),
            .debug = boolean(args, "debug"),
        });
        if (eql(name, "draft_update")) return cmd.draftUpdate(app, w, task);
        if (eql(name, "checkpoint_task")) return cmd.checkpoint(app, w, task, .{
            .summary = str(args, "summary"),
            .next = str(args, "next"),
            .files = try strings(arena, args, "files") orelse &.{},
        });
        if (eql(name, "resume_task")) return cmd.resumeTask(app, w, task);
        if (eql(name, "list_checkpoints")) {
            if (str(args, "id").len > 0) return cmd.showCheckpoint(app, w, str(args, "id"));
            return cmd.listCheckpoints(app, w, task);
        }
        if (eql(name, "update_checkpoint")) return cmd.updateCheckpoint(app, w, str(args, "id"), .{
            .summary = optStr(args, "summary"),
            .next = optStr(args, "next"),
            .files = try strings(arena, args, "files"),
        });
        if (eql(name, "remove_checkpoint")) return cmd.removeCheckpoint(app, w, str(args, "id"));
        if (eql(name, "add_schedule")) return schedcmd.add(app, w, str(args, "name"), .{
            .when = str(args, "when"),
            .command = str(args, "command"),
            .digest = boolean(args, "digest"),
            .dir = str(args, "dir"),
            .project = str(args, "digest_project"),
            .once = boolean(args, "once"),
            .catch_up = optBool(args, "catch_up") orelse true,
            .notify = str(args, "notify"),
            .replace = boolean(args, "replace"),
        });
        if (eql(name, "update_schedule")) return schedcmd.update(app, w, str(args, "name"), .{
            .when = optStr(args, "when"),
            .command = optStr(args, "command"),
            .dir = optStr(args, "dir"),
            .project = optStr(args, "digest_project"),
            .notify = optStr(args, "notify"),
            .once = optBool(args, "once"),
            .catch_up = optBool(args, "catch_up"),
            .enabled = optBool(args, "enabled"),
        });
        if (eql(name, "scan_repos")) {
            const stale = str(args, "stale");
            return scan.scan(app, w, .{
                .push = boolean(args, "push"),
                .dry_run = boolean(args, "dry_run"),
                .stale_minutes = if (stale.len > 0) store.parseMinutes(stale) orelse return cmd.fail(w, "stale takes minutes or a duration like 90m, 2h, 1d", .{}) else null,
                .add = str(args, "add"),
            });
        }
        if (eql(name, "list_schedules")) {
            if (str(args, "name").len > 0) return schedcmd.show(app, w, str(args, "name"));
            return schedcmd.list(app, w);
        }
        if (eql(name, "digest_tasks")) return schedcmd.digestNow(app, w, str(args, "project"), boolean(args, "push"));
        if (eql(name, "run_schedule")) return schedcmd.runNow(app, w, str(args, "name"));
        if (eql(name, "send_handoff")) {
            _ = try handoffcmd.send(app, w, str(args, "id"), "sent by an agent");
            return;
        }
        if (eql(name, "remove_schedule")) return schedcmd.remove(app, w, str(args, "name"));
        if (eql(name, "manager_handoff")) return handoffcmd.add(app, w, .{
            .task = task,
            .to = str(args, "to"),
            .intro = str(args, "intro"),
            .why = str(args, "why"),
            .how = if (args == .object and args.object.get("how") != null and args.object.get("how").? == .string)
                try handoffcmd.splitSteps(arena, str(args, "how"))
            else
                try strings(arena, args, "how") orelse &.{},
            .outcome = str(args, "outcome"),
            .text = str(args, "text"),
        });
        if (eql(name, "update_handoff")) return handoffcmd.update(app, w, str(args, "id"), .{
            .task = optStr(args, "task"),
            .to = optStr(args, "to"),
            .intro = optStr(args, "intro"),
            .why = optStr(args, "why"),
            .how = if (args == .object and args.object.get("how") != null and args.object.get("how").? == .string)
                try handoffcmd.splitSteps(arena, str(args, "how"))
            else
                try strings(arena, args, "how"),
            .outcome = optStr(args, "outcome"),
            .text = optStr(args, "text"),
            .pending = boolean(args, "pending"),
        });
        if (eql(name, "remove_handoff")) return handoffcmd.remove(app, w, str(args, "id"));
        if (eql(name, "list_handoffs")) {
            if (str(args, "id").len > 0) return handoffcmd.show(app, w, str(args, "id"));
            return handoffcmd.list(app, w, boolean(args, "all"));
        }
        if (eql(name, "task_history")) {
            const limit = integer(args, "limit") orelse 30;
            const id = if (task.len > 0) (try cmd.resolve(app, w, task)).id else "";
            return cmd.history(app, w, id, limit);
        }
        return cmd.fail(w, "unknown tool {s}", .{name});
    }
};

/// The tool list must be a single line: stdio framing is one JSON message per line.
const tools_json_compact = blk: {
    @setEvalBranchQuota(200_000);
    var buf: [tools_json.len]u8 = undefined;
    var n: usize = 0;
    for (tools_json) |c| {
        if (c == '\n') continue;
        buf[n] = c;
        n += 1;
    }
    const final = buf[0..n].*;
    break :blk &final;
};

fn begin(out: *Io.Writer, id: std.json.Value) !void {
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, out);
    try out.writeAll(",\"result\":");
}

fn end(out: *Io.Writer) !void {
    try out.writeAll("}\n");
}

fn writeError(out: *Io.Writer, id: std.json.Value, code: i32, msg: []const u8) !void {
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, out);
    try out.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try std.json.Stringify.value(msg, .{}, out);
    try out.writeAll("}}\n");
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn str(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const f = v.object.get(key) orelse return "";
    return switch (f) {
        .string => |s| s,
        else => "",
    };
}

fn boolean(v: std.json.Value, key: []const u8) bool {
    if (v != .object) return false;
    const f = v.object.get(key) orelse return false;
    return f == .bool and f.bool;
}

fn optStr(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return switch (f) {
        .string => |x| x,
        else => null,
    };
}

fn optBool(v: std.json.Value, key: []const u8) ?bool {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return if (f == .bool) f.bool else null;
}

/// Accepts a JSON array of strings or a comma separated string.
fn strings(arena: Allocator, v: std.json.Value, key: []const u8) !?[]const []const u8 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    switch (f) {
        .array => |arr| for (arr.items) |item| if (item == .string) try out.append(arena, item.string),
        .string => |x| {
            var it = std.mem.tokenizeAny(u8, x, ", ");
            while (it.next()) |t| try out.append(arena, t);
        },
        else => return null,
    }
    return out.items;
}

fn integer(v: std.json.Value, key: []const u8) ?usize {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return switch (f) {
        .integer => |i| if (i > 0) @intCast(i) else null,
        else => null,
    };
}
