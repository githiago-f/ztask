//! `.ztask/config.json`, organised by account, team and profile, and edited
//! entirely through the CLI (`ztask account|team|profile|config ...`).
//!
//! {
//!   "version": 2,
//!   "active_profile": "default",
//!   "node": "node",
//!   "accounts": { "<name>": { "url": "https://acme.monday.com", "user": "Your Name", "token_env": "MONDAY_API_TOKEN" } },
//!   "teams":    { "<name>": { "account": "<account>", "boards": ["https://acme.monday.com/boards/1"], "members": ["..."] } },
//!   "profiles": { "<name>": { "account": "<account>", "team": "<team>", "board_url": "", "user": "",
//!                             "browser": { "mode": "persistent", ... }, "selectors": {},
//!                             "selectors_file": "selectors/<profile>.json" } },
//!   "notifiers": { "<name>": { "type": "ntfy|telegram|slack", ... } }   (see notify.zig)
//! }
//!
//! A profile picks an account and a team; its own `board_url`/`user` override
//! the team's first board and the account's user.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const file_name = "config.json";
pub const sections = [_][]const u8{ "accounts", "teams", "profiles", "notifiers" };

pub const Effective = struct {
    profile: []const u8 = "",
    account: []const u8 = "",
    team: []const u8 = "",
    account_url: []const u8 = "",
    board_url: []const u8 = "",
    user: []const u8 = "",
    token_env: []const u8 = "MONDAY_API_TOKEN",
    node: []const u8 = "node",
    browser: Value = .null,
    selectors: Value = .null,
    /// Layout JSON merged over scripts/selectors/monday.json (relative to the store root).
    selectors_file: []const u8 = "",
};

pub fn emptyObject() Value {
    return .{ .object = .empty };
}

pub fn defaultBrowser(arena: Allocator, profile: []const u8) !Value {
    const text = try std.fmt.allocPrint(arena,
        \\{{"mode":"persistent","cdp_url":"http://127.0.0.1:9222","channel":"chrome","profile_dir":"browser-profile/{s}","headless":false,"login_timeout_sec":300}}
    , .{profile});
    return std.json.parseFromSliceLeaky(Value, arena, text, .{});
}

/// Load the config (migrating the v1 flat layout). Missing file → fresh v2 skeleton.
pub fn load(io: Io, arena: Allocator, dir: Io.Dir) !Value {
    const bytes = dir.readFileAlloc(io, file_name, arena, .limited(4 << 20)) catch |err| switch (err) {
        error.FileNotFound => return skeleton(arena),
        else => return err,
    };
    var v = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch return error.InvalidConfigJson;
    if (v != .object) return error.InvalidConfigJson;
    if (v.object.get("version") == null) v = try migrateV1(arena, v);
    for (sections) |s| if (v.object.get(s) == null) try v.object.put(arena, s, emptyObject());
    return v;
}

pub fn save(io: Io, arena: Allocator, dir: Io.Dir, v: Value) !void {
    const out = try std.json.Stringify.valueAlloc(arena, v, .{ .whitespace = .indent_2 });
    const data = try std.mem.concat(arena, u8, &.{ out, "\n" });
    try dir.writeFile(io, .{ .sub_path = file_name ++ ".tmp", .data = data });
    try dir.rename(file_name ++ ".tmp", dir, file_name, io);
}

fn skeleton(arena: Allocator) !Value {
    var v = emptyObject();
    try v.object.put(arena, "version", .{ .integer = 2 });
    try v.object.put(arena, "active_profile", .{ .string = "" });
    try v.object.put(arena, "node", .{ .string = "node" });
    for (sections) |s| try v.object.put(arena, s, emptyObject());
    return v;
}

/// v1 had board_url/user/browser/api/selectors at the top level.
fn migrateV1(arena: Allocator, old: Value) !Value {
    var v = try skeleton(arena);
    const board = str(old, "board_url");
    const user = str(old, "user");
    if (board.len == 0 and user.len == 0) return v; // nothing worth carrying over
    if (str(old, "node").len > 0) try v.object.put(arena, "node", old.object.get("node").?);
    var acct = emptyObject();
    try acct.object.put(arena, "url", .{ .string = accountUrlFromBoard(board) });
    try acct.object.put(arena, "user", .{ .string = user });
    var token_env: []const u8 = "MONDAY_API_TOKEN";
    if (old.object.get("api")) |api| if (str(api, "token_env").len > 0) {
        token_env = str(api, "token_env");
    };
    try acct.object.put(arena, "token_env", .{ .string = token_env });
    try v.object.getPtr("accounts").?.object.put(arena, "default", acct);
    var prof = emptyObject();
    try prof.object.put(arena, "account", .{ .string = "default" });
    try prof.object.put(arena, "team", .{ .string = "" });
    try prof.object.put(arena, "board_url", .{ .string = board });
    try prof.object.put(arena, "browser", old.object.get("browser") orelse try defaultBrowser(arena, "default"));
    try prof.object.put(arena, "selectors", old.object.get("selectors") orelse emptyObject());
    try v.object.getPtr("profiles").?.object.put(arena, "default", prof);
    try v.object.put(arena, "active_profile", .{ .string = "default" });
    return v;
}

/// "https://acme.monday.com/boards/1/views/2" -> "https://acme.monday.com"
pub fn accountUrlFromBoard(board: []const u8) []const u8 {
    const scheme = std.mem.find(u8, board, "://") orelse return "";
    const rest = board[scheme + 3 ..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
    return board[0 .. scheme + 3 + slash];
}

/// "https://acme.monday.com" -> "acme"
pub fn accountNameFromUrl(url: []const u8) []const u8 {
    const scheme = std.mem.find(u8, url, "://") orelse return "default";
    const host = url[scheme + 3 ..];
    const dot = std.mem.findScalar(u8, host, '.') orelse return "default";
    return if (dot > 0) host[0..dot] else "default";
}

// ------------------------------------------------------------------ dotted paths

pub fn getPath(root: Value, path: []const u8) ?Value {
    var cur = root;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |key| {
        if (key.len == 0) continue;
        switch (cur) {
            .object => |o| cur = o.get(key) orelse return null,
            .array => |a| {
                const i = std.fmt.parseInt(usize, key, 10) catch return null;
                if (i >= a.items.len) return null;
                cur = a.items[i];
            },
            else => return null,
        }
    }
    return cur;
}

/// Set `path` (creating intermediate objects) to `value`.
pub fn setPath(arena: Allocator, root: *Value, path: []const u8, value: Value) !void {
    var cur = root;
    var it = std.mem.splitScalar(u8, path, '.');
    var key = it.next() orelse return error.EmptyPath;
    while (it.next()) |next_key| {
        if (cur.* != .object) return error.NotAnObject;
        const gop = try cur.object.getOrPut(arena, key);
        if (!gop.found_existing or gop.value_ptr.* != .object) gop.value_ptr.* = emptyObject();
        cur = gop.value_ptr;
        key = next_key;
    }
    if (cur.* != .object) return error.NotAnObject;
    try cur.object.put(arena, key, value);
}

pub fn unsetPath(root: *Value, path: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, path, '.');
    const parent_path = if (dot) |d| path[0..d] else "";
    const key = if (dot) |d| path[d + 1 ..] else path;
    var parent = root;
    if (parent_path.len > 0) {
        var it = std.mem.splitScalar(u8, parent_path, '.');
        while (it.next()) |k| {
            if (parent.* != .object) return false;
            parent = parent.object.getPtr(k) orelse return false;
        }
    }
    if (parent.* != .object) return false;
    return parent.object.orderedRemove(key);
}

/// CLI values: valid JSON (true, 3, ["a"], {"x":1}, "quoted") is parsed, anything else is a string.
pub fn parseCliValue(arena: Allocator, text: []const u8) Value {
    const t = std.mem.trim(u8, text, " \t");
    const looks_json = t.len > 0 and (t[0] == '{' or t[0] == '[' or t[0] == '"' or
        std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "false") or std.mem.eql(u8, t, "null") or
        (std.ascii.isDigit(t[0]) and std.mem.findScalar(u8, t, '/') == null) or t[0] == '-');
    if (looks_json) {
        if (std.json.parseFromSliceLeaky(Value, arena, t, .{})) |v| return v else |_| {}
    }
    return .{ .string = text };
}

// ------------------------------------------------------------------ effective view

pub fn str(v: Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    return switch (v.object.get(key) orelse return "") {
        .string => |s| s,
        else => "",
    };
}

pub fn section(root: Value, name: []const u8) ?std.json.ObjectMap {
    const s = root.object.get(name) orelse return null;
    return if (s == .object) s.object else null;
}

/// Resolve the profile (override > active_profile > the only profile) into flat settings.
pub fn effective(root: Value, override: []const u8) !Effective {
    var e: Effective = .{};
    if (str(root, "node").len > 0) e.node = str(root, "node");
    const profiles = section(root, "profiles") orelse return e;
    var name = override;
    if (name.len == 0) name = str(root, "active_profile");
    if (name.len == 0 and profiles.count() == 1) name = profiles.keys()[0];
    if (name.len == 0) return e;
    const prof = profiles.get(name) orelse return error.UnknownProfile;
    e.profile = name;
    e.account = str(prof, "account");
    e.team = str(prof, "team");
    e.board_url = str(prof, "board_url");
    e.user = str(prof, "user");
    e.browser = prof.object.get("browser") orelse .null;
    e.selectors = prof.object.get("selectors") orelse .null;
    e.selectors_file = str(prof, "selectors_file");
    if (e.account.len > 0) if (section(root, "accounts")) |accts| if (accts.get(e.account)) |a| {
        e.account_url = str(a, "url");
        if (e.user.len == 0) e.user = str(a, "user");
        if (str(a, "token_env").len > 0) e.token_env = str(a, "token_env");
    };
    if (e.team.len > 0) if (section(root, "teams")) |teams| if (teams.get(e.team)) |t| {
        if (e.board_url.len == 0) if (t.object.get("boards")) |b| if (b == .array and b.array.items.len > 0 and b.array.items[0] == .string) {
            e.board_url = b.array.items[0].string;
        };
    };
    return e;
}

/// Flat JSON consumed by the scraper. Relative browser.profile_dir is made absolute against `root_dir`.
pub fn scraperConfig(arena: Allocator, e: Effective, root_dir: []const u8) ![]u8 {
    var browser = if (e.browser == .object) e.browser else try defaultBrowser(arena, if (e.profile.len > 0) e.profile else "default");
    const pd = str(browser, "profile_dir");
    if (pd.len == 0 or !std.fs.path.isAbsolute(pd)) {
        var copy = emptyObject();
        var it = browser.object.iterator();
        while (it.next()) |kv| try copy.object.put(arena, kv.key_ptr.*, kv.value_ptr.*);
        const rel = if (pd.len > 0) pd else try std.fmt.allocPrint(arena, "browser-profile/{s}", .{e.profile});
        try copy.object.put(arena, "profile_dir", .{ .string = try std.fs.path.join(arena, &.{ root_dir, rel }) });
        browser = copy;
    }
    const layout = if (e.selectors_file.len == 0 or std.fs.path.isAbsolute(e.selectors_file))
        e.selectors_file
    else
        try std.fs.path.join(arena, &.{ root_dir, e.selectors_file });
    return std.json.Stringify.valueAlloc(arena, .{
        .profile = e.profile,
        .selectors_file = layout,
        .board_url = e.board_url,
        .user = e.user,
        .browser = browser,
        .api = .{ .token_env = e.token_env },
        .selectors = if (e.selectors == .object) e.selectors else emptyObject(),
    }, .{ .whitespace = .indent_2 });
}

test "paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var root = try skeleton(a);
    try setPath(a, &root, "profiles.work.browser.mode", .{ .string = "cdp" });
    try std.testing.expectEqualStrings("cdp", getPath(root, "profiles.work.browser.mode").?.string);
    try std.testing.expect(unsetPath(&root, "profiles.work.browser.mode"));
    try std.testing.expect(getPath(root, "profiles.work.browser.mode") == null);
    try std.testing.expectEqualStrings("https://acme.monday.com", accountUrlFromBoard("https://acme.monday.com/boards/1"));
    try std.testing.expectEqualStrings("acme", accountNameFromUrl("https://acme.monday.com"));
    try std.testing.expect(parseCliValue(a, "true") == .bool);
    try std.testing.expect(parseCliValue(a, "https://x.monday.com/boards/1") == .string);
}
