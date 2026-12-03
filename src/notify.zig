//! Push notifications for MAJOR task changes, through adapters configured in
//! `config.json`:
//!
//!   "notifiers": {
//!     "phone": { "type": "ntfy",     "url": "https://ntfy.sh/<topic>", "token_env": "" },
//!     "me":    { "type": "telegram", "token_env": "ZTASK_TELEGRAM_TOKEN", "chat_id": "123456" },
//!     "team":  { "type": "slack",    "webhook_env": "ZTASK_SLACK_WEBHOOK" }
//!   }
//!
//! Optional on every entry: "events": ["started","done","blocked","cancelled","attention","unfinished","schedule","missed","handoff"]
//! (default: all but cancelled), "enabled": false, and "max_per_day": <n> (sends
//! a day; ntfy.sh limits requests per day, counted in run/notify.json).
//! Secrets (bot tokens, webhook URLs, ntfy access tokens) are never stored in
//! the config, only the name of the environment variable that holds them;
//! `url_env` / `webhook_env` / `token_env` are read at send time.
//!
//! Major (always pushed): status -> in_progress / done / blocked / cancelled.
//! Minor (logged only): notes, plans, title/description/priority/tag edits,
//! unless the agent asks for it (`notify=true`): the `attention` event, meant
//! for "the user has to do or decide something".
//! `unfinished`: work was left open: an agent session ended with tasks still
//! in progress, or `ztask remind` found stale in-progress/blocked tasks.
//! `schedule`: a scheduled job ran and asked to be pushed (the digest always; a
//! command only with `--notify failure|always`).
//! `missed`: scheduled runs came due while the machine was off.
//! `handoff`: a handoff for a manager, pushed to you when you are back at work.
//!
//! Every adapter only turns a `Message` into an HTTP `Request`; one shared
//! sender delivers them concurrently with a timeout. A failing notifier never
//! fails the command that triggered it.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const config = @import("config.zig");
const Status = @import("store.zig").Status;

pub const section = "notifiers";
pub const timeout_ms = 8000;

pub const Event = enum {
    started,
    done,
    blocked,
    cancelled,
    /// the agent needs the user to do or decide something
    attention,
    /// a session ended (or `ztask remind` ran) with work still open
    unfinished,
    /// a scheduled job ran (`ztask schedule`)
    schedule,
    /// scheduled runs came due while the machine was off
    missed,
    /// a handoff for a manager, ready to forward (`ztask manager`)
    handoff,

    pub const default_set = [_]Event{ .started, .done, .blocked, .attention, .unfinished, .schedule, .missed, .handoff };

    /// The event a status change raises, or null when it is minor.
    pub fn fromStatus(new: Status) ?Event {
        return switch (new) {
            .in_progress => .started,
            .done => .done,
            .blocked => .blocked,
            .cancelled => .cancelled,
            .todo, .planned => null,
        };
    }

    pub fn verb(e: Event) []const u8 {
        return switch (e) {
            .started => "started",
            .done => "done",
            .blocked => "BLOCKED",
            .cancelled => "cancelled",
            .attention => "needs you",
            .unfinished => "unfinished",
            .schedule => "ran",
            .missed => "missed",
            .handoff => "handoff",
        };
    }

    pub fn emoji(e: Event) []const u8 {
        return switch (e) {
            .started => "\u{25B6}\u{FE0F}",
            .done => "\u{2705}",
            .blocked => "\u{26D4}",
            .cancelled => "\u{2716}\u{FE0F}",
            .attention => "\u{1F440}",
            .unfinished => "\u{23F8}\u{FE0F}",
            .schedule => "\u{23F0}",
            .missed => "\u{26A0}\u{FE0F}",
            .handoff => "\u{1F4E8}",
        };
    }

    /// ntfy tag (shown as emoji by ntfy).
    fn ntfyTag(e: Event) []const u8 {
        return switch (e) {
            .started => "arrow_forward",
            .done => "white_check_mark",
            .blocked => "no_entry",
            .cancelled => "heavy_multiplication_x",
            .attention => "eyes",
            .unfinished => "pause_button",
            .schedule => "alarm_clock",
            .missed => "warning",
            .handoff => "incoming_envelope",
        };
    }

    /// 1..5, 3 = default.
    fn urgency(e: Event) u8 {
        return switch (e) {
            .blocked, .attention, .unfinished, .missed => 4,
            .cancelled => 2,
            else => 3,
        };
    }
};

/// One line of a notification: an icon, a label and a value ("📁 repository: ztask").
pub const Field = struct {
    icon: []const u8,
    label: []const u8,
    value: []const u8,
};

/// What happened, independent of the channel. Every message is built by a
/// template in `templates.zig`, so each kind always has the same shape: a title,
/// list items, then labeled fields. `text` is the only free-form part and only
/// the kinds a person or agent writes carry it (handoffs, attention notes).
pub const Message = struct {
    event: Event,
    /// "T-14 BLOCKED · notes-mcp" (no emoji: adapters add the event's icon)
    title: []const u8,
    /// written by a person or an agent (handoff text, what to decide); "" for template-only kinds
    text: []const u8 = "",
    /// list entries (pending tasks, open work, missed runs); may span lines
    items: []const []const u8 = &.{},
    fields: []const Field = &.{},

    pub fn headline(m: Message, arena: Allocator) ![]const u8 {
        _ = arena;
        return m.title;
    }

    /// Text, then "• item" lines, then "<icon> <label>: <value>" lines.
    pub fn body(m: Message, arena: Allocator) ![]const u8 {
        var out: Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        var first = true;
        const sep = struct {
            fn put(wr: *Io.Writer, f: *bool) !void {
                if (!f.*) try wr.writeByte('\n');
                f.* = false;
            }
        };
        if (m.text.len > 0) {
            try sep.put(w, &first);
            try w.writeAll(m.text);
            if (m.items.len > 0 or m.fields.len > 0) try w.writeByte('\n');
        }
        for (m.items) |item| {
            try sep.put(w, &first);
            try w.writeAll("\u{2022} ");
            var lines = std.mem.splitScalar(u8, item, '\n');
            var k: usize = 0;
            while (lines.next()) |l| : (k += 1) {
                if (k > 0) try w.writeAll("\n   ");
                try w.writeAll(l);
            }
        }
        if (m.items.len > 0 and m.fields.len > 0) try w.writeByte('\n');
        for (m.fields) |f| {
            if (f.value.len == 0) continue;
            try sep.put(w, &first);
            try w.print("{s} {s}: {s}", .{ f.icon, f.label, f.value });
        }
        return out.written();
    }
};

/// One HTTP POST, built by an adapter.
pub const Request = struct {
    url: []const u8,
    payload: []const u8,
    content_type: []const u8 = "application/json",
    authorization: ?[]const u8 = null,
};

pub const Env = *const std.process.Environ.Map;

// ------------------------------------------------------------------ adapters

pub const Ntfy = struct {
    /// full topic URL: https://ntfy.sh/<topic> or https://ntfy.example.com/<topic>
    url: []const u8,
    /// optional access token (Bearer) for protected topics
    token: []const u8 = "",

    /// JSON publishing (POST to the server root) keeps UTF-8 out of headers.
    pub fn request(n: Ntfy, arena: Allocator, m: Message) !Request {
        const cut = std.mem.findScalarLast(u8, n.url, '/') orelse return error.InvalidNtfyUrl;
        const topic = n.url[cut + 1 ..];
        if (topic.len == 0 or cut < "https://x".len) return error.InvalidNtfyUrl;
        return .{
            .url = n.url[0..cut],
            .payload = try std.json.Stringify.valueAlloc(arena, .{
                .topic = topic,
                .title = try m.headline(arena),
                .message = try m.body(arena),
                .priority = m.event.urgency(),
                .tags = &[_][]const u8{m.event.ntfyTag()},
            }, .{}),
            .authorization = if (n.token.len > 0) try std.fmt.allocPrint(arena, "Bearer {s}", .{n.token}) else null,
        };
    }
};

pub const Telegram = struct {
    token: []const u8,
    chat_id: []const u8,
    /// override for self-hosted Bot API servers / tests
    api_url: []const u8 = "https://api.telegram.org",

    pub fn request(t: Telegram, arena: Allocator, m: Message) !Request {
        // plain text: no parse_mode, so nothing needs escaping
        const text = try std.fmt.allocPrint(arena, "{s} {s}\n{s}", .{ m.event.emoji(), try m.headline(arena), try m.body(arena) });
        return .{
            .url = try std.fmt.allocPrint(arena, "{s}/bot{s}/sendMessage", .{ t.api_url, t.token }),
            .payload = try std.json.Stringify.valueAlloc(arena, .{
                .chat_id = t.chat_id,
                .text = text,
                .disable_notification = m.event.urgency() < 3,
            }, .{}),
        };
    }
};

pub const Slack = struct {
    /// incoming webhook URL (https://hooks.slack.com/services/...)
    webhook: []const u8,

    pub fn request(s: Slack, arena: Allocator, m: Message) !Request {
        const text = try std.fmt.allocPrint(arena, "{s} *{s}*\n{s}", .{
            m.event.emoji(), try slackEscape(arena, try m.headline(arena)), try slackEscape(arena, try m.body(arena)),
        });
        return .{ .url = s.webhook, .payload = try std.json.Stringify.valueAlloc(arena, .{ .text = text }, .{}) };
    }

    /// Slack mrkdwn control characters.
    fn slackEscape(arena: Allocator, s: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (s) |c| switch (c) {
            '&' => try out.appendSlice(arena, "&amp;"),
            '<' => try out.appendSlice(arena, "&lt;"),
            '>' => try out.appendSlice(arena, "&gt;"),
            else => try out.append(arena, c),
        };
        return out.items;
    }
};

pub const Kind = enum { ntfy, telegram, slack };

/// A configured channel. Add a service = add a variant + its `request`.
pub const Adapter = union(Kind) {
    ntfy: Ntfy,
    telegram: Telegram,
    slack: Slack,

    pub fn request(a: Adapter, arena: Allocator, m: Message) !Request {
        return switch (a) {
            inline else => |impl| impl.request(arena, m),
        };
    }
};

/// A config entry resolved against the environment.
pub const Notifier = struct {
    name: []const u8,
    adapter: Adapter,
    events: []const Event,
    enabled: bool = true,
    /// at most this many sends a day (0 = no limit), counted in `Budget`
    max_per_day: u32 = 0,

    pub fn wants(n: Notifier, e: Event) bool {
        return n.enabled and std.mem.findScalar(Event, n.events, e) != null;
    }
};

pub const ConfigError = error{
    UnknownNotifierType,
    MissingNotifierField,
    MissingSecret,
    UnknownEvent,
    InvalidNotifier,
};

/// Field value, or the content of the env var named by `<field>_env`.
fn fieldOrEnv(arena: Allocator, v: Value, env: ?Env, field: []const u8) ![]const u8 {
    const direct = config.str(v, field);
    if (direct.len > 0) return direct;
    const var_name = config.str(v, try std.fmt.allocPrint(arena, "{s}_env", .{field}));
    if (var_name.len == 0) return "";
    const e = env orelse return error.MissingSecret;
    const val = e.get(var_name) orelse return error.MissingSecret;
    if (val.len == 0) return error.MissingSecret;
    return val;
}

pub fn fromConfig(arena: Allocator, name: []const u8, v: Value, env: ?Env) (ConfigError || Allocator.Error)!Notifier {
    if (v != .object) return error.InvalidNotifier;
    const kind = std.meta.stringToEnum(Kind, config.str(v, "type")) orelse return error.UnknownNotifierType;
    const adapter: Adapter = switch (kind) {
        .ntfy => .{ .ntfy = .{
            .url = try required(try fieldOrEnv(arena, v, env, "url")),
            .token = try fieldOrEnv(arena, v, env, "token"),
        } },
        .telegram => .{ .telegram = .{
            .token = try required(try fieldOrEnv(arena, v, env, "token")),
            .chat_id = try required(try chatId(arena, v)),
            .api_url = if (config.str(v, "api_url").len > 0) config.str(v, "api_url") else "https://api.telegram.org",
        } },
        .slack => .{ .slack = .{ .webhook = try required(try fieldOrEnv(arena, v, env, "webhook")) } },
    };
    var events: []const Event = &Event.default_set;
    if (v.object.get("events")) |ev| if (ev == .array) {
        var list: std.ArrayList(Event) = .empty;
        for (ev.array.items) |item| {
            if (item != .string) return error.UnknownEvent;
            try list.append(arena, std.meta.stringToEnum(Event, item.string) orelse return error.UnknownEvent);
        }
        events = list.items;
    };
    const enabled = if (v.object.get("enabled")) |e| !(e == .bool and !e.bool) else true;
    const max: u32 = if (v.object.get("max_per_day")) |m| switch (m) {
        .integer => |i| if (i > 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        .string => |t| std.fmt.parseInt(u32, t, 10) catch 0,
        else => 0,
    } else 0;
    return .{ .name = name, .adapter = adapter, .events = events, .enabled = enabled, .max_per_day = max };
}

fn required(s: []const u8) ConfigError![]const u8 {
    return if (s.len == 0) error.MissingNotifierField else s;
}

/// chat_id may be stored as a number or a string ("-100123", "@channel").
fn chatId(arena: Allocator, v: Value) ![]const u8 {
    const f = v.object.get("chat_id") orelse return "";
    return switch (f) {
        .string => |s| s,
        .integer => |i| try std.fmt.allocPrint(arena, "{d}", .{i}),
        else => "",
    };
}

// ------------------------------------------------------------------ sending

pub const Outcome = struct {
    name: []const u8,
    /// null = delivered
    err: ?[]const u8 = null,
};

pub const Target = struct {
    /// only this notifier ("" = all)
    only: []const u8 = "",
    /// ignore "events" and "enabled" (tests)
    force: bool = false,
    /// today's send counts, for notifiers with max_per_day (null = no limits applied)
    budget: ?*Budget = null,
};

/// Sends today per notifier. The caller loads it, sets `day`, and saves it after.
pub const Budget = struct {
    day: []const u8 = "",
    sent: std.json.ArrayHashMap(u32) = .{},

    fn used(b: *const Budget, name: []const u8) u32 {
        return b.sent.map.get(name) orelse 0;
    }
};

/// Would `dispatch` send anything for this event? (Lets callers skip gathering
/// details, such as git state, for a message nobody receives.)
pub fn anyWants(arena: Allocator, root: Value, env: ?Env, e: Event) bool {
    const entries = config.section(root, section) orelse return false;
    for (entries.keys(), entries.values()) |name, v| {
        const n = fromConfig(arena, name, v, env) catch continue;
        if (n.wants(e)) return true;
    }
    return false;
}

/// Send `m` to every notifier in `root` that wants `m.event`.
/// Returns one outcome per notifier tried; never fails on delivery problems.
pub fn dispatch(io: Io, arena: Allocator, root: Value, env: ?Env, m: Message, target: Target) ![]Outcome {
    const entries = config.section(root, section) orelse return &.{};
    var reqs: std.ArrayList(Request) = .empty;
    var outcomes: std.ArrayList(Outcome) = .empty;
    for (entries.keys(), entries.values()) |name, v| {
        if (target.only.len > 0 and !std.mem.eql(u8, target.only, name)) continue;
        const n = fromConfig(arena, name, v, env) catch |err| {
            try outcomes.append(arena, .{ .name = name, .err = @errorName(err) });
            continue;
        };
        if (!target.force and !n.wants(m.event)) continue;
        if (target.budget) |b| if (n.max_per_day > 0 and b.used(name) >= n.max_per_day) {
            try outcomes.append(arena, .{ .name = name, .err = "DailyLimitReached" });
            continue;
        };
        const req = n.adapter.request(arena, m) catch |err| {
            try outcomes.append(arena, .{ .name = name, .err = @errorName(err) });
            continue;
        };
        try reqs.append(arena, req);
        try outcomes.append(arena, .{ .name = name });
    }
    if (reqs.items.len == 0) return outcomes.items;

    // outcomes with a request, in order
    var pending: std.ArrayList(*Outcome) = .empty;
    for (outcomes.items) |*o| if (o.err == null) try pending.append(arena, o);
    const results = try arena.alloc(?anyerror, reqs.items.len);
    @memset(results, error.Timeout);
    sendAll(io, reqs.items, results);
    for (pending.items, results) |o, r| if (r) |e| {
        o.err = @errorName(e);
    };
    if (target.budget) |b| for (pending.items) |o| if (o.err == null) {
        const gop = try b.sent.map.getOrPut(arena, o.name);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    };
    return outcomes.items;
}

const Sel = union(enum) { sent: void, timeout: void };

/// Deliver concurrently, giving up after `timeout_ms`; falls back to
/// sequential sends when the Io has no concurrency.
fn sendAll(io: Io, reqs: []const Request, results: []?anyerror) void {
    var finished: std.atomic.Value(usize) = .init(0);
    var buf: [2]Sel = undefined;
    var s: Io.Select(Sel) = .init(io, &buf);
    s.concurrent(.sent, sendEach, .{ io, reqs, results, &finished }) catch {
        sendEach(io, reqs, results, &finished);
        return;
    };
    s.concurrent(.timeout, sleepMs, .{ io, timeout_ms }) catch {
        _ = s.await() catch {};
        s.cancelDiscard();
        return;
    };
    const first = s.await() catch Sel{ .timeout = {} };
    // what had not finished when the timer fired timed out (not "ReadFailed" from the cancel)
    const done_in_time = if (first == .timeout) finished.load(.acquire) else reqs.len;
    s.cancelDiscard();
    for (results[done_in_time..]) |*r| r.* = error.Timeout;
}

fn sleepMs(io: Io, ms: i64) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn sendEach(io: Io, reqs: []const Request, results: []?anyerror, finished: *std.atomic.Value(usize)) void {
    // the http client may be used from another thread: give it its own allocator
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = io };
    defer client.deinit();
    for (reqs, results) |r, *res| {
        res.* = post(&client, r);
        _ = finished.fetchAdd(1, .release);
    }
}

fn post(client: *std.http.Client, r: Request) ?anyerror {
    const result = client.fetch(.{
        .location = .{ .url = r.url },
        .method = .POST,
        .payload = r.payload,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = r.content_type },
            .authorization = if (r.authorization) |a| .{ .override = a } else .default,
            .user_agent = .{ .override = "ztask" },
        },
    }) catch |err| return err;
    const code = @intFromEnum(result.status);
    if (code < 200 or code >= 300) return httpError(code);
    return null;
}

fn httpError(code: u16) anyerror {
    return switch (code) {
        400 => error.HttpBadRequest,
        401 => error.HttpUnauthorized,
        403 => error.HttpForbidden,
        404 => error.HttpNotFound,
        429 => error.HttpRateLimited,
        else => if (code >= 500) error.HttpServerError else error.HttpUnexpectedStatus,
    };
}

/// One line per notifier that failed (nothing when all were delivered).
pub fn writeFailures(w: *Io.Writer, outcomes: []const Outcome) !void {
    for (outcomes) |o| if (o.err) |e| try w.print("warning: notifier {s} failed: {s}\n", .{ o.name, e });
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn testMsg(e: Event) Message {
    return .{
        .event = e,
        .title = if (e == .blocked) "T-14 BLOCKED · notes-mcp" else if (e == .attention) "T-14 needs you · notes-mcp" else "T-14 done · notes-mcp",
        .fields = &.{
            .{ .icon = "\u{1F4CB}", .label = "task", .value = "Notifications <via> Slack & co" },
            .{ .icon = "\u{1F4DD}", .label = "reason", .value = "need a token" },
            .{ .icon = "\u{1F33F}", .label = "branch", .value = "" },
        },
    };
}

test "message body: text, items, fields; empty fields dropped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m: Message = .{ .event = .schedule, .title = "x", .text = "Hello", .items = &.{ "one", "two\nmore" }, .fields = &.{
        .{ .icon = "A", .label = "repository", .value = "ztask" },
        .{ .icon = "B", .label = "branch", .value = "" },
    } };
    try testing.expectEqualStrings("Hello\n\n\u{2022} one\n\u{2022} two\n   more\n\nA repository: ztask", try m.body(a));
    const plain: Message = .{ .event = .done, .title = "x", .fields = &.{.{ .icon = "A", .label = "task", .value = "t" }} };
    try testing.expectEqualStrings("A task: t", try plain.body(a));
}

test "status classification" {
    try testing.expectEqual(Event.started, Event.fromStatus(.in_progress).?);
    try testing.expectEqual(Event.blocked, Event.fromStatus(.blocked).?);
    try testing.expect(Event.fromStatus(.planned) == null);
    try testing.expect(Event.fromStatus(.todo) == null);
}

test "ntfy adapter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try (Ntfy{ .url = "https://ntfy.sh/my-topic", .token = "tk" }).request(a, testMsg(.blocked));
    try testing.expectEqualStrings("https://ntfy.sh", r.url);
    try testing.expectEqualStrings("Bearer tk", r.authorization.?);
    const p = try std.json.parseFromSliceLeaky(Value, a, r.payload, .{});
    try testing.expectEqualStrings("my-topic", config.str(p, "topic"));
    try testing.expectEqualStrings("T-14 BLOCKED · notes-mcp", config.str(p, "title"));
    try testing.expectEqual(@as(i64, 4), p.object.get("priority").?.integer);
    try testing.expectError(error.InvalidNtfyUrl, (Ntfy{ .url = "https://ntfy.sh/" }).request(a, testMsg(.done)));
}

test "telegram adapter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try (Telegram{ .token = "123:abc", .chat_id = "42" }).request(a, testMsg(.done));
    try testing.expectEqualStrings("https://api.telegram.org/bot123:abc/sendMessage", r.url);
    const p = try std.json.parseFromSliceLeaky(Value, a, r.payload, .{});
    try testing.expectEqualStrings("42", config.str(p, "chat_id"));
    try testing.expect(std.mem.find(u8, config.str(p, "text"), "need a token") != null);
}

test "slack adapter escapes mrkdwn" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try (Slack{ .webhook = "https://hooks.slack.com/services/x" }).request(a, testMsg(.attention));
    const p = try std.json.parseFromSliceLeaky(Value, a, r.payload, .{});
    const text = config.str(p, "text");
    try testing.expect(std.mem.find(u8, text, "&lt;via&gt; Slack &amp; co") != null);
    try testing.expect(std.mem.find(u8, text, "*T-14 needs you · notes-mcp*") != null);
}

test "config resolution" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TG", "123:abc");
    const tg = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"telegram","token_env":"TG","chat_id":42,"events":["blocked"]}
    , .{});
    const n = try fromConfig(a, "me", tg, &env);
    try testing.expectEqualStrings("123:abc", n.adapter.telegram.token);
    try testing.expectEqualStrings("42", n.adapter.telegram.chat_id);
    try testing.expect(n.wants(.blocked) and !n.wants(.done));

    const missing = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"slack","webhook_env":"NOPE"}
    , .{});
    try testing.expectError(error.MissingSecret, fromConfig(a, "team", missing, &env));
    const bad = try std.json.parseFromSliceLeaky(Value, a, "{\"type\":\"pager\"}", .{});
    try testing.expectError(error.UnknownNotifierType, fromConfig(a, "x", bad, &env));
    const off = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"ntfy","url":"https://ntfy.sh/t","enabled":false}
    , .{});
    try testing.expect(!(try fromConfig(a, "p", off, &env)).wants(.done));
    const capped = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"ntfy","url":"https://ntfy.sh/t","max_per_day":3}
    , .{});
    try testing.expectEqual(@as(u32, 3), (try fromConfig(a, "p", capped, &env)).max_per_day);
}

test "daily limit skips a notifier without sending" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, a,
        \\{"notifiers":{"p":{"type":"ntfy","url":"https://ntfy.sh/t","max_per_day":2}}}
    , .{});
    var b: Budget = .{ .day = "2026-12-03" };
    try b.sent.map.put(a, "p", 2);
    const out = try dispatch(testing.io, a, root, null, testMsg(.done), .{ .budget = &b });
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqualStrings("DailyLimitReached", out[0].err.?);
}
