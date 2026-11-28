//! CLI management of `.ztask/config.json`: accounts, teams, profiles, and a
//! generic dotted-path `config get/set/unset` for everything else.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const config = @import("config.zig");
const cmd = @import("commands.zig");
const assets = @import("assets.zig");
const App = cmd.App;
const fail = cmd.fail;
const Error = cmd.Error;

pub const Section = enum {
    account,
    team,
    profile,

    pub fn key(s: Section) []const u8 {
        return switch (s) {
            .account => "accounts",
            .team => "teams",
            .profile => "profiles",
        };
    }
};

fn save(app: *App, w: *Io.Writer) !void {
    try config.save(app.io, app.arena, app.st.dir, app.config_root);
    try warnings(app, w);
}

fn validName(w: *Io.Writer, name: []const u8) Error!void {
    if (name.len == 0) return fail(w, "a name is required", .{});
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_'))
        return fail(w, "name \"{s}\" may only contain letters, digits, '-' and '_'", .{name});
}

fn entry(app: *App, sec: Section, name: []const u8) !*Value {
    const s = app.config_root.object.getPtr(sec.key()).?;
    const gop = try s.object.getOrPut(app.arena, name);
    if (!gop.found_existing or gop.value_ptr.* != .object) gop.value_ptr.* = config.emptyObject();
    return gop.value_ptr;
}

fn exists(app: *App, sec: Section, name: []const u8) bool {
    const s = config.section(app.config_root, sec.key()) orelse return false;
    return s.contains(name);
}

fn putStr(app: *App, obj: *Value, key: []const u8, val: ?[]const u8) !void {
    if (val) |v| try obj.object.put(app.arena, key, .{ .string = v });
}

fn putList(app: *App, obj: *Value, key: []const u8, val: ?[]const []const u8) !void {
    const items = val orelse return;
    var arr = std.json.Array.init(app.arena);
    for (items) |i| try arr.append(.{ .string = i });
    try obj.object.put(app.arena, key, .{ .array = arr });
}

// ------------------------------------------------------------------ accounts

pub const AccountOptions = struct {
    url: ?[]const u8 = null,
    user: ?[]const u8 = null,
    token_env: ?[]const u8 = null,
};

pub fn accountSet(app: *App, w: *Io.Writer, name: []const u8, o: AccountOptions, creating: bool) Error!void {
    try validName(w, name);
    if (!creating and !exists(app, .account, name)) return fail(w, "no account \"{s}\" (use `ztask account add`)", .{name});
    const fresh = !exists(app, .account, name);
    const e = try entry(app, .account, name);
    if (o.url) |u| try e.object.put(app.arena, "url", .{ .string = config.accountUrlFromBoard(u) });
    try putStr(app, e, "user", o.user);
    try putStr(app, e, "token_env", o.token_env);
    if (e.object.get("token_env") == null) try e.object.put(app.arena, "token_env", .{ .string = "MONDAY_API_TOKEN" });
    try save(app, w);
    try w.print("{s} account {s}\n", .{ if (fresh) "Added" else "Updated", name });
    try printEntry(app, w, .account, name);
}

// ------------------------------------------------------------------ teams

pub const TeamOptions = struct {
    account: ?[]const u8 = null,
    boards: ?[]const []const u8 = null,
    members: ?[]const []const u8 = null,
};

pub fn teamSet(app: *App, w: *Io.Writer, name: []const u8, o: TeamOptions, creating: bool) Error!void {
    try validName(w, name);
    if (!creating and !exists(app, .team, name)) return fail(w, "no team \"{s}\" (use `ztask team add`)", .{name});
    if (o.account) |a| if (!exists(app, .account, a)) return fail(w, "no account \"{s}\"; add it first with `ztask account add {s} --url <url>`", .{ a, a });
    const fresh = !exists(app, .team, name);
    const e = try entry(app, .team, name);
    try putStr(app, e, "account", o.account);
    try putList(app, e, "boards", o.boards);
    try putList(app, e, "members", o.members);
    if (e.object.get("boards") == null) try putList(app, e, "boards", &.{});
    try save(app, w);
    try w.print("{s} team {s}\n", .{ if (fresh) "Added" else "Updated", name });
    try printEntry(app, w, .team, name);
}

// ------------------------------------------------------------------ profiles

pub const ProfileOptions = struct {
    account: ?[]const u8 = null,
    team: ?[]const u8 = null,
    board: ?[]const u8 = null,
    user: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    cdp_url: ?[]const u8 = null,
    channel: ?[]const u8 = null,
    browser_dir: ?[]const u8 = null,
    headless: ?bool = null,
    /// layout JSON (relative to the store root); created from the default layout when missing
    selectors_file: ?[]const u8 = null,
    use: bool = false,
};

pub fn profileSet(app: *App, w: *Io.Writer, name: []const u8, o: ProfileOptions, creating: bool) Error!void {
    try validName(w, name);
    if (!creating and !exists(app, .profile, name)) return fail(w, "no profile \"{s}\" (use `ztask profile add`)", .{name});
    if (o.account) |a| if (a.len > 0 and !exists(app, .account, a))
        return fail(w, "no account \"{s}\"; add it first with `ztask account add {s} --url <url>`", .{ a, a });
    if (o.team) |t| if (t.len > 0 and !exists(app, .team, t))
        return fail(w, "no team \"{s}\"; add it first with `ztask team add {s} --account <account>`", .{ t, t });
    if (o.mode) |m| if (!std.mem.eql(u8, m, "persistent") and !std.mem.eql(u8, m, "cdp"))
        return fail(w, "browser mode must be \"persistent\" or \"cdp\"", .{});

    const fresh = !exists(app, .profile, name);
    const e = try entry(app, .profile, name);
    try putStr(app, e, "account", o.account);
    try putStr(app, e, "team", o.team);
    try putStr(app, e, "board_url", o.board);
    try putStr(app, e, "user", o.user);
    // a team's account is implied when the profile names only the team
    if (e.object.get("account") == null) if (o.team) |t| if (config.section(app.config_root, "teams")) |teams| if (teams.get(t)) |tv| {
        if (config.str(tv, "account").len > 0) try e.object.put(app.arena, "account", .{ .string = config.str(tv, "account") });
    };
    const bgop = try e.object.getOrPut(app.arena, "browser");
    if (!bgop.found_existing or bgop.value_ptr.* != .object) bgop.value_ptr.* = try config.defaultBrowser(app.arena, name);
    const b = bgop.value_ptr;
    try putStr(app, b, "mode", o.mode);
    try putStr(app, b, "cdp_url", o.cdp_url);
    try putStr(app, b, "channel", o.channel);
    try putStr(app, b, "profile_dir", o.browser_dir);
    if (o.headless) |h| try b.object.put(app.arena, "headless", .{ .bool = h });
    if (e.object.get("selectors") == null) try e.object.put(app.arena, "selectors", config.emptyObject());
    try putStr(app, e, "selectors_file", o.selectors_file);
    if (o.selectors_file) |sf| if (sf.len > 0) {
        const abs = if (std.fs.path.isAbsolute(sf)) sf else try std.fs.path.join(app.arena, &.{ app.st.root, sf });
        if (Io.Dir.cwd().access(app.io, abs, .{})) |_| {} else |_| {
            if (std.fs.path.dirname(abs)) |d| try Io.Dir.cwd().createDirPath(app.io, d);
            try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = abs, .data = assets.scraper_layout });
            try w.print("Created {s} from the default layout: edit what differs on your boards.\n", .{abs});
        }
    };

    const make_active = o.use or config.str(app.config_root, "active_profile").len == 0;
    if (make_active) try app.config_root.object.put(app.arena, "active_profile", .{ .string = name });
    try save(app, w);
    try w.print("{s} profile {s}{s}\n", .{ if (fresh) "Added" else "Updated", name, if (make_active) " (active)" else "" });
    try printEntry(app, w, .profile, name);
}

pub fn profileUse(app: *App, w: *Io.Writer, name: []const u8) Error!void {
    if (!exists(app, .profile, name)) return fail(w, "no profile \"{s}\" (see `ztask profile list`)", .{name});
    try app.config_root.object.put(app.arena, "active_profile", .{ .string = name });
    try save(app, w);
    try w.print("Active profile: {s}\n", .{name});
    try printEffective(app, w, name);
}

// ------------------------------------------------------------------ list / show / remove

pub fn list(app: *App, w: *Io.Writer, sec: Section) Error!void {
    const s = config.section(app.config_root, sec.key()) orelse return;
    if (s.count() == 0) return w.print("No {s} yet (ztask {t} add <name> ...)\n", .{ sec.key(), sec });
    for (s.keys()) |name| try printEntry(app, w, sec, name);
}

fn printEntry(app: *App, w: *Io.Writer, sec: Section, name: []const u8) !void {
    const v = (config.section(app.config_root, sec.key()) orelse return).get(name) orelse return;
    switch (sec) {
        .account => try w.print("  {s}  url={s}  user={s}  token_env={s}\n", .{
            name, cmd.orDash(config.str(v, "url")), cmd.orDash(config.str(v, "user")), cmd.orDash(config.str(v, "token_env")),
        }),
        .team => {
            try w.print("  {s}  account={s}  boards=", .{ name, cmd.orDash(config.str(v, "account")) });
            try writeList(w, v.object.get("boards"));
            try w.writeAll("  members=");
            try writeList(w, v.object.get("members"));
            try w.writeByte('\n');
        },
        .profile => {
            const active = std.mem.eql(u8, config.str(app.config_root, "active_profile"), name);
            const b = v.object.get("browser") orelse Value.null;
            try w.print("{s} {s}  account={s}  team={s}  board={s}  browser={s}\n", .{
                if (active) "*" else " ",
                name,
                cmd.orDash(config.str(v, "account")),
                cmd.orDash(config.str(v, "team")),
                cmd.orDash(config.str(v, "board_url")),
                cmd.orDash(config.str(b, "mode")),
            });
        },
    }
}

fn writeList(w: *Io.Writer, v: ?Value) !void {
    const val = v orelse return w.writeAll("-");
    if (val != .array or val.array.items.len == 0) return w.writeAll("-");
    for (val.array.items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        if (item == .string) try w.writeAll(item.string);
    }
}

pub fn remove(app: *App, w: *Io.Writer, sec: Section, name: []const u8, force: bool) Error!void {
    if (!exists(app, sec, name)) return fail(w, "no {t} \"{s}\"", .{ sec, name });
    if (!force and sec != .profile) {
        // refuse to orphan profiles/teams that point at this entry
        const field = if (sec == .account) "account" else "team";
        for ([_][]const u8{ "profiles", "teams" }) |other| {
            const s = config.section(app.config_root, other) orelse continue;
            for (s.keys(), s.values()) |k, v| if (std.mem.eql(u8, config.str(v, field), name))
                return fail(w, "{s} \"{s}\" uses {t} \"{s}\"; change it first or pass --force", .{ other, k, sec, name });
        }
    }
    _ = app.config_root.object.getPtr(sec.key()).?.object.orderedRemove(name);
    if (sec == .profile and std.mem.eql(u8, config.str(app.config_root, "active_profile"), name))
        try app.config_root.object.put(app.arena, "active_profile", .{ .string = "" });
    try save(app, w);
    try w.print("Removed {t} {s}\n", .{ sec, name });
}

pub fn show(app: *App, w: *Io.Writer, path: []const u8) Error!void {
    if (path.len > 0) {
        const v = config.getPath(app.config_root, path) orelse return fail(w, "{s} is not set", .{path});
        try std.json.Stringify.value(v, .{ .whitespace = .indent_2 }, w);
        return w.writeByte('\n');
    }
    try printEffective(app, w, app.cfg.profile);
    try w.print("\n{s}/config.json:\n", .{app.st.root});
    try std.json.Stringify.value(app.config_root, .{ .whitespace = .indent_2 }, w);
    try w.writeByte('\n');
}

fn printEffective(app: *App, w: *Io.Writer, profile: []const u8) !void {
    const e = config.effective(app.config_root, profile) catch return w.print("profile \"{s}\" does not exist\n", .{profile});
    try w.print(
        \\Profile in use: {s}
        \\  account: {s} ({s})
        \\  team:    {s}
        \\  board:   {s}
        \\  user:    {s}
        \\  token:   ${s}
        \\
    , .{ cmd.orDash(e.profile), cmd.orDash(e.account), cmd.orDash(e.account_url), cmd.orDash(e.team), cmd.orDash(e.board_url), cmd.orDash(e.user), e.token_env });
}

pub fn set(app: *App, w: *Io.Writer, path: []const u8, value_text: []const u8) Error!void {
    if (path.len == 0) return fail(w, "usage: ztask config set <dotted.path> <value>", .{});
    const v = config.parseCliValue(app.arena, value_text);
    config.setPath(app.arena, &app.config_root, path, v) catch |err|
        return fail(w, "cannot set {s}: {t}", .{ path, err });
    try save(app, w);
    try w.print("{s} = ", .{path});
    try std.json.Stringify.value(v, .{}, w);
    try w.writeByte('\n');
}

pub fn unset(app: *App, w: *Io.Writer, path: []const u8) Error!void {
    if (!config.unsetPath(&app.config_root, path)) return fail(w, "{s} is not set", .{path});
    try save(app, w);
    try w.print("Removed {s}\n", .{path});
}

/// Point out dangling references after an edit (never blocks the save).
fn warnings(app: *App, w: *Io.Writer) !void {
    const root = app.config_root;
    const active = config.str(root, "active_profile");
    if (active.len > 0 and !exists(app, .profile, active)) try w.print("warning: active_profile \"{s}\" does not exist\n", .{active});
    for ([_]Section{ .profile, .team }) |sec| {
        const s = config.section(root, sec.key()) orelse continue;
        for (s.keys(), s.values()) |k, v| {
            const a = config.str(v, "account");
            if (a.len > 0 and !exists(app, .account, a)) try w.print("warning: {t} \"{s}\" uses missing account \"{s}\"\n", .{ sec, k, a });
            const t = config.str(v, "team");
            if (sec == .profile and t.len > 0 and !exists(app, .team, t)) try w.print("warning: profile \"{s}\" uses missing team \"{s}\"\n", .{ k, t });
        }
    }
}
