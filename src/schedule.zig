//! Schedules for `ztask schedule`: when-specs ("daily 09:00", "mon 09:00",
//! "2026-12-01 09:00", 5-field cron), next-run maths in local time, and the
//! local time zone (TZif from $TZ / /etc/localtime, including its POSIX rule
//! for dates past the last transition).
//!
//! Jobs are not run by a daemon: `ztask schedule tick` runs every minute (and
//! at boot) from a systemd user timer. Each tick looks at what came due since
//! the job last ran, so runs missed while the machine was off are caught up
//! (once) and reported.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

// ------------------------------------------------------------------ calendar

/// Days since 1970-01-01 of a civil date (Howard Hinnant).
pub fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const Civil = struct {
    year: i64,
    /// 1..12
    month: u8,
    /// 1..31
    day: u8,
    hour: u8,
    minute: u8,
    /// 0 = Sunday
    weekday: u8,
};

/// Broken-down time of `secs` (already shifted to local time).
pub fn civil(secs: i64) Civil {
    const days = @divFloor(secs, 86400);
    const rem = @mod(secs, 86400);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0),
        .month = @intCast(m),
        .day = @intCast(d),
        .hour = @intCast(@divFloor(rem, 3600)),
        .minute = @intCast(@divFloor(@mod(rem, 3600), 60)),
        .weekday = @intCast(@mod(days + 4, 7)),
    };
}

fn daysInMonth(y: i64, m: i64) i64 {
    return daysFromCivil(if (m == 12) y + 1 else y, if (m == 12) 1 else m + 1, 1) - daysFromCivil(y, m, 1);
}

const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const month_names = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };

/// "Mon 2026-11-30 09:00" for a UTC timestamp, in `zone`.
pub fn formatLocal(arena: Allocator, zone: Zone, utc: i64) ![]const u8 {
    const c = civil(utc + zone.offsetAt(utc));
    return std.fmt.allocPrint(arena, "{s} {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        day_names[c.weekday], @as(u64, @intCast(c.year)), c.month, c.day, c.hour, c.minute,
    });
}

// ------------------------------------------------------------------ time zone

/// POSIX TZ rule ("EST5EDT,M3.2.0,M11.1.0"), offsets in seconds east of UTC.
pub const Rule = struct {
    std_off: i32,
    dst_off: ?i32 = null,
    start: Date = .{},
    end: Date = .{},

    /// Mm.w.d/time: day d (0 = Sun) of week w (5 = last) of month m, at `time` local seconds.
    pub const Date = struct { month: u8 = 3, week: u8 = 2, wday: u8 = 0, time: i32 = 7200 };

    fn dateSecs(d: Date, year: i64) i64 {
        const first = daysFromCivil(year, d.month, 1);
        const first_wd = @mod(first + 4, 7);
        var day: i64 = 1 + @mod(@as(i64, d.wday) - first_wd + 7, 7) + (@as(i64, d.week) - 1) * 7;
        while (day > daysInMonth(year, d.month)) day -= 7;
        return (first + day - 1) * 86400 + d.time;
    }

    pub fn offsetAt(r: Rule, utc: i64) i32 {
        const dst = r.dst_off orelse return r.std_off;
        const year = civil(utc + r.std_off).year;
        const start = dateSecs(r.start, year) - r.std_off; // given in standard time
        const end = dateSecs(r.end, year) - dst; // given in daylight time
        const in_dst = if (start < end) utc >= start and utc < end else utc < end or utc >= start;
        return if (in_dst) dst else r.std_off;
    }

    /// Parse a POSIX TZ string; null for forms this does not understand (Jn / n dates).
    pub fn parse(s: []const u8) ?Rule {
        var p: Parser = .{ .s = s };
        if (!p.name()) return null;
        const std_west = p.offset() orelse return null;
        var r: Rule = .{ .std_off = -std_west };
        if (p.i >= s.len) return r;
        if (!p.name()) return null;
        r.dst_off = r.std_off + 3600;
        if (p.i < s.len and s[p.i] != ',') r.dst_off = -(p.offset() orelse return null);
        if (p.i >= s.len) {
            // no rule given: the US default
            r.start = .{ .month = 3, .week = 2 };
            r.end = .{ .month = 11, .week = 1 };
            return r;
        }
        if (!p.eat(',')) return null;
        r.start = p.date() orelse return null;
        if (!p.eat(',')) return null;
        r.end = p.date() orelse return null;
        return if (p.i == s.len) r else null;
    }

    const Parser = struct {
        s: []const u8,
        i: usize = 0,

        fn eat(p: *Parser, c: u8) bool {
            if (p.i < p.s.len and p.s[p.i] == c) {
                p.i += 1;
                return true;
            }
            return false;
        }

        fn name(p: *Parser) bool {
            if (p.eat('<')) {
                const close = std.mem.findScalarPos(u8, p.s, p.i, '>') orelse return false;
                p.i = close + 1;
                return true;
            }
            const start = p.i;
            while (p.i < p.s.len and std.ascii.isAlphabetic(p.s[p.i])) p.i += 1;
            return p.i - start >= 3;
        }

        fn num(p: *Parser) ?i32 {
            const start = p.i;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
            return std.fmt.parseInt(i32, p.s[start..p.i], 10) catch null;
        }

        /// [+-]hh[:mm[:ss]] in seconds (POSIX sign: positive = west of UTC)
        fn offset(p: *Parser) ?i32 {
            var sign: i32 = 1;
            if (p.eat('-')) sign = -1 else _ = p.eat('+');
            var secs = (p.num() orelse return null) * 3600;
            if (p.eat(':')) {
                secs += (p.num() orelse return null) * 60;
                if (p.eat(':')) secs += p.num() orelse return null;
            }
            return sign * secs;
        }

        fn date(p: *Parser) ?Date {
            if (!p.eat('M')) return null;
            const m = p.num() orelse return null;
            if (!p.eat('.')) return null;
            const w = p.num() orelse return null;
            if (!p.eat('.')) return null;
            const d = p.num() orelse return null;
            if (m < 1 or m > 12 or w < 1 or w > 5 or d > 6) return null;
            var out: Date = .{ .month = @intCast(m), .week = @intCast(w), .wday = @intCast(d) };
            if (p.eat('/')) out.time = p.offset() orelse return null;
            return out;
        }
    };
};

pub const Zone = struct {
    name: []const u8 = "UTC",
    /// UTC instants at which the offset changes, ascending
    trans: []const i64 = &.{},
    /// offset (seconds east) from each transition on
    offs: []const i32 = &.{},
    /// offset before the first transition
    first_off: i32 = 0,
    /// applies after the last transition (TZif footer)
    rule: ?Rule = null,

    pub fn fixed(off: i32) Zone {
        return .{ .name = "fixed", .first_off = off };
    }

    pub fn offsetAt(z: Zone, utc: i64) i32 {
        if (z.trans.len == 0 or utc < z.trans[0]) {
            if (z.trans.len == 0) if (z.rule) |r| return r.offsetAt(utc);
            return z.first_off;
        }
        if (utc >= z.trans[z.trans.len - 1]) if (z.rule) |r| return r.offsetAt(utc);
        // last transition <= utc
        var lo: usize = 0;
        var hi: usize = z.trans.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (z.trans[mid] <= utc) lo = mid else hi = mid;
        }
        return z.offs[lo];
    }

    fn fromTzif(arena: Allocator, name: []const u8, bytes: []const u8) !Zone {
        var r: Io.Reader = .fixed(bytes);
        const tz = try std.tz.Tz.parse(arena, &r);
        const trans = try arena.alloc(i64, tz.transitions.len);
        const offs = try arena.alloc(i32, tz.transitions.len);
        for (tz.transitions, trans, offs) |t, *ts, *off| {
            ts.* = t.ts;
            off.* = t.timetype.offset;
        }
        var first: i32 = 0;
        for (tz.timetypes) |tt| if (!tt.isDst()) {
            first = tt.offset;
            break;
        };
        const footer = if (tz.footer) |f| std.mem.trim(u8, f, " \n") else "";
        return .{ .name = name, .trans = trans, .offs = offs, .first_off = first, .rule = if (footer.len > 0) Rule.parse(footer) else null };
    }

    /// The local zone: `name` (an IANA name or POSIX string, e.g. from config
    /// `timezone`), else $TZ, else /etc/localtime; UTC when none can be read.
    pub fn load(io: Io, arena: Allocator, name_in: []const u8, env: ?*const std.process.Environ.Map) Zone {
        var name = name_in;
        if (name.len == 0) if (env) |e| {
            name = e.get("TZ") orelse "";
        };
        if (name.len > 0 and name[0] == ':') name = name[1..];
        const path = if (name.len == 0)
            "/etc/localtime"
        else if (std.fs.path.isAbsolute(name))
            name
        else
            std.fmt.allocPrint(arena, "/usr/share/zoneinfo/{s}", .{name}) catch return .{};
        if (Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20))) |bytes| {
            return fromTzif(arena, if (name.len > 0) name else localName(io, arena), bytes) catch .{};
        } else |_| {}
        if (name.len > 0) if (Rule.parse(name)) |r| return .{ .name = name, .rule = r };
        return .{};
    }

    /// "America/Sao_Paulo" from the /etc/localtime symlink, else "local".
    fn localName(io: Io, arena: Allocator) []const u8 {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().readLink(io, "/etc/localtime", &buf) catch return "local";
        const target = buf[0..n];
        const marker = "zoneinfo/";
        const at = std.mem.find(u8, target, marker) orelse return "local";
        return arena.dupe(u8, target[at + marker.len ..]) catch "local";
    }
};

// ------------------------------------------------------------------ cron

pub const Cron = struct {
    minute: std.StaticBitSet(60) = .empty,
    hour: std.StaticBitSet(24) = .empty,
    /// index 1..31
    dom: std.StaticBitSet(32) = .empty,
    /// index 1..12
    month: std.StaticBitSet(13) = .empty,
    /// 0 = Sunday
    dow: std.StaticBitSet(7) = .empty,
    dom_any: bool = true,
    dow_any: bool = true,

    fn dayMatches(c: Cron, t: Civil) bool {
        if (!c.month.isSet(t.month)) return false;
        const d = c.dom.isSet(t.day);
        const w = c.dow.isSet(t.weekday);
        // cron: when both day fields are restricted, either may match
        if (!c.dom_any and !c.dow_any) return d or w;
        return d and w;
    }

    /// The first matching minute strictly after `after` (UTC seconds), within ~4 years.
    pub fn next(c: Cron, zone: Zone, after: i64) ?i64 {
        var t = (@divFloor(after, 60) + 1) * 60;
        const limit = t + 4 * 366 * 86400;
        while (t < limit) {
            const local = t + zone.offsetAt(t);
            const lt = civil(local);
            if (!c.dayMatches(lt)) {
                t += 86400 - @mod(local, 86400);
                continue;
            }
            if (!c.hour.isSet(lt.hour)) {
                t += 3600 - @mod(local, 3600);
                continue;
            }
            if (!c.minute.isSet(lt.minute)) {
                t += 60;
                continue;
            }
            return t;
        }
        return null;
    }
};

pub const Spec = struct {
    cron: Cron,
    /// a single date was given ("2026-12-01 09:00"): run once, at this local time (seconds)
    once_local: ?i64 = null,
};

/// The first due time strictly after `after` (UTC seconds).
pub fn nextDue(spec: Spec, zone: Zone, after: i64) ?i64 {
    if (spec.once_local) |local| {
        const utc = local - zone.offsetAt(local - zone.offsetAt(local));
        return if (utc > after) utc else null;
    }
    return spec.cron.next(zone, after);
}

pub const SpecError = error{InvalidSchedule};

/// Accepts:
///   "09:00" / "daily 09:00"       every day
///   "weekdays 09:00" / "weekends 10:30"
///   "mon 09:00" / "mon,wed,fri 18:30" / "monday 9:00"
///   "2026-12-01 09:00"            once, at that date
///   "hourly" / "@hourly" / "@daily" / "@weekly" / "@monthly"
///   "*/15 9-18 * * 1-5"           5-field cron (minute hour day-of-month month day-of-week)
pub fn parseSpec(spec_in: []const u8) SpecError!Spec {
    const spec = std.mem.trim(u8, spec_in, " \t");
    var words: [8][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, spec, " \t");
    while (it.next()) |word| {
        if (n == words.len) return error.InvalidSchedule;
        words[n] = word;
        n += 1;
    }
    if (n == 0) return error.InvalidSchedule;
    const aliases = [_]struct { []const u8, []const u8 }{
        .{ "@hourly", "0 * * * *" }, .{ "hourly", "0 * * * *" },
        .{ "@daily", "0 0 * * *" },  .{ "@midnight", "0 0 * * *" },
        .{ "@weekly", "0 0 * * 0" }, .{ "@monthly", "0 0 1 * *" },
    };
    if (n == 1) for (aliases) |a| if (std.ascii.eqlIgnoreCase(a[0], words[0])) return parseSpec(a[1]);
    if (n == 5 and std.mem.findScalar(u8, words[0], ':') == null) return .{ .cron = try parseCron(words[0..5]) };

    // [days] HH:MM
    if (n > 2) return error.InvalidSchedule;
    const hm = try parseClock(words[n - 1]);
    var c: Cron = .{};
    c.minute.set(hm[1]);
    c.hour.set(hm[0]);
    c.month = .full;
    c.dom = .full;
    c.dow = .full;
    if (n == 1) return .{ .cron = c };

    const days = words[0];
    if (parseDate(days)) |ymd| {
        c.dom = .empty;
        c.dom.set(ymd.d);
        c.month = .empty;
        c.month.set(ymd.m);
        c.dom_any = false;
        return .{ .cron = c, .once_local = daysFromCivil(ymd.y, ymd.m, ymd.d) * 86400 + @as(i64, hm[0]) * 3600 + @as(i64, hm[1]) * 60 };
    }
    const lower = std.ascii.eqlIgnoreCase;
    if (lower(days, "daily") or lower(days, "everyday") or lower(days, "every-day")) return .{ .cron = c };
    c.dow = .empty;
    c.dow_any = false;
    if (lower(days, "weekdays")) {
        for (1..6) |d| c.dow.set(d);
    } else if (lower(days, "weekends")) {
        c.dow.set(0);
        c.dow.set(6);
    } else {
        var di = std.mem.tokenizeScalar(u8, days, ',');
        while (di.next()) |d| c.dow.set(dayIndex(d) orelse return error.InvalidSchedule);
    }
    return .{ .cron = c };
}

fn parseClock(s: []const u8) SpecError![2]u8 {
    const colon = std.mem.findScalar(u8, s, ':') orelse return error.InvalidSchedule;
    const h = std.fmt.parseInt(u8, s[0..colon], 10) catch return error.InvalidSchedule;
    const m = std.fmt.parseInt(u8, s[colon + 1 ..], 10) catch return error.InvalidSchedule;
    if (h > 23 or m > 59 or s.len - colon - 1 != 2) return error.InvalidSchedule;
    return .{ h, m };
}

const Ymd = struct { y: u16, m: u8, d: u8 };

fn parseDate(s: []const u8) ?Ymd {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return null;
    const y = std.fmt.parseInt(u16, s[0..4], 10) catch return null;
    const m = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    if (m < 1 or m > 12 or d < 1 or d > daysInMonth(y, m)) return null;
    return .{ .y = y, .m = m, .d = d };
}

fn dayIndex(s: []const u8) ?usize {
    if (s.len < 3) return null;
    for (day_names, 0..) |d, i| if (std.ascii.eqlIgnoreCase(d, s[0..3])) return i;
    return null;
}

fn parseCron(fields: []const []const u8) SpecError!Cron {
    var c: Cron = .{};
    setBits(60, &c.minute, try parseField(fields[0], 0, 59, null));
    setBits(24, &c.hour, try parseField(fields[1], 0, 23, null));
    setBits(32, &c.dom, try parseField(fields[2], 1, 31, null));
    setBits(13, &c.month, try parseField(fields[3], 1, 12, &month_names));
    var dow = try parseField(fields[4], 0, 7, &[_][]const u8{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" });
    if (dow & (1 << 7) != 0) dow |= 1; // 7 = Sunday
    setBits(7, &c.dow, dow);
    c.dom_any = fields[2][0] == '*';
    c.dow_any = fields[4][0] == '*';
    return c;
}

fn setBits(comptime n: usize, set: *std.StaticBitSet(n), mask: u64) void {
    for (0..n) |i| if (mask & (@as(u64, 1) << @intCast(i)) != 0) set.set(i);
}

/// One cron field as a bit mask: "*", "*/n", "a", "a-b", "a-b/n", names, comma lists.
fn parseField(s: []const u8, lo: u8, hi: u8, names: ?[]const []const u8) SpecError!u64 {
    var mask: u64 = 0;
    var items = std.mem.tokenizeScalar(u8, s, ',');
    while (items.next()) |item| {
        var range = item;
        var step: u8 = 1;
        if (std.mem.findScalar(u8, item, '/')) |slash| {
            range = item[0..slash];
            step = std.fmt.parseInt(u8, item[slash + 1 ..], 10) catch return error.InvalidSchedule;
            if (step == 0) return error.InvalidSchedule;
        }
        var a = lo;
        var b = hi;
        if (!std.mem.eql(u8, range, "*")) {
            if (std.mem.findScalar(u8, range, '-')) |dash| {
                a = try fieldValue(range[0..dash], lo, hi, names);
                b = try fieldValue(range[dash + 1 ..], lo, hi, names);
            } else {
                a = try fieldValue(range, lo, hi, names);
                b = if (step > 1) hi else a;
            }
        }
        if (a > b) return error.InvalidSchedule;
        var v = a;
        while (v <= b) : (v += step) mask |= @as(u64, 1) << @intCast(v);
    }
    if (mask == 0) return error.InvalidSchedule;
    return mask;
}

fn fieldValue(s: []const u8, lo: u8, hi: u8, names: ?[]const []const u8) SpecError!u8 {
    if (names) |ns| if (s.len >= 3) for (ns, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, s[0..3])) {
        return @intCast(i + (if (lo == 1) @as(usize, 1) else 0));
    };
    const v = std.fmt.parseInt(u8, s, 10) catch return error.InvalidSchedule;
    if (v < lo or v > hi) return error.InvalidSchedule;
    return v;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn utcOf(y: i64, m: i64, d: i64, hh: i64, mm: i64, off: i32) i64 {
    return daysFromCivil(y, m, d) * 86400 + hh * 3600 + mm * 60 - off;
}

test "civil round-trips daysFromCivil" {
    const c = civil(utcOf(2026, 11, 30, 9, 5, 0));
    try testing.expectEqual(@as(i64, 2026), c.year);
    try testing.expectEqual(@as(u8, 11), c.month);
    try testing.expectEqual(@as(u8, 30), c.day);
    try testing.expectEqual(@as(u8, 9), c.hour);
    try testing.expectEqual(@as(u8, 5), c.minute);
    try testing.expectEqual(@as(u8, 1), c.weekday); // Monday
    try testing.expectEqual(@as(u8, 2), civil(utcOf(2000, 2, 29, 0, 0, 0)).month);
}

test "daily and weekly specs in a fixed zone" {
    const brt = Zone.fixed(-3 * 3600);
    const daily = try parseSpec("daily 09:00");
    // Saturday 2026-11-28 10:00 local -> Sunday 09:00
    try testing.expectEqual(utcOf(2026, 11, 29, 9, 0, brt.first_off), daily.cron.next(brt, utcOf(2026, 11, 28, 10, 0, brt.first_off)).?);
    // exactly at 09:00 -> the next day ("strictly after")
    try testing.expectEqual(utcOf(2026, 11, 30, 9, 0, brt.first_off), daily.cron.next(brt, utcOf(2026, 11, 29, 9, 0, brt.first_off)).?);
    const mon = try parseSpec("mon 09:00");
    try testing.expectEqual(utcOf(2026, 11, 30, 9, 0, brt.first_off), mon.cron.next(brt, utcOf(2026, 11, 28, 10, 0, brt.first_off)).?);
    const wd = try parseSpec("weekdays 18:30");
    // Friday 19:00 -> Monday 18:30
    try testing.expectEqual(utcOf(2026, 11, 30, 18, 30, brt.first_off), wd.cron.next(brt, utcOf(2026, 11, 27, 19, 0, brt.first_off)).?);
    const plain = try parseSpec("7:05");
    try testing.expectEqual(utcOf(2026, 11, 29, 7, 5, brt.first_off), plain.cron.next(brt, utcOf(2026, 11, 28, 10, 0, brt.first_off)).?);
}

test "cron fields" {
    const z: Zone = .{};
    const c = (try parseSpec("*/15 9-10 * * mon-fri")).cron;
    try testing.expectEqual(utcOf(2026, 11, 30, 9, 0, 0), c.next(z, utcOf(2026, 11, 28, 12, 0, 0)).?);
    try testing.expectEqual(utcOf(2026, 11, 30, 9, 15, 0), c.next(z, utcOf(2026, 11, 30, 9, 0, 0)).?);
    try testing.expectEqual(utcOf(2026, 12, 1, 9, 0, 0), c.next(z, utcOf(2026, 11, 30, 10, 45, 0)).?);
    const sun7 = (try parseSpec("0 8 * * 7")).cron;
    try testing.expectEqual(utcOf(2026, 11, 29, 8, 0, 0), sun7.next(z, utcOf(2026, 11, 28, 0, 0, 0)).?);
    // both day fields restricted: either matches (1st of the month OR a Friday)
    const either = (try parseSpec("0 0 1 * fri")).cron;
    try testing.expectEqual(utcOf(2026, 12, 1, 0, 0, 0), either.next(z, utcOf(2026, 11, 28, 0, 0, 0)).?);
    try testing.expectEqual(utcOf(2026, 12, 4, 0, 0, 0), either.next(z, utcOf(2026, 12, 1, 0, 0, 0)).?);
    try testing.expectEqual(utcOf(2026, 12, 1, 0, 0, 0), (try parseSpec("@monthly")).cron.next(z, utcOf(2026, 11, 28, 0, 0, 0)).?);
}

test "one-off date" {
    const z: Zone = .{};
    const later = try parseSpec("2027-12-01 09:00");
    try testing.expectEqual(utcOf(2027, 12, 1, 9, 0, 0), nextDue(later, z, utcOf(2026, 11, 28, 0, 0, 0)).?);
    try testing.expect(nextDue(later, z, utcOf(2027, 12, 1, 9, 0, 0)) == null);
    const s = try parseSpec("2026-12-01 09:00");
    try testing.expectEqual(utcOf(2026, 12, 1, 9, 0, 0), s.once_local.?);
    try testing.expectEqual(utcOf(2026, 12, 1, 9, 0, 0), s.cron.next(z, utcOf(2026, 11, 28, 0, 0, 0)).?);
}

test "invalid specs" {
    for ([_][]const u8{ "", "25:00", "9:5", "funday 09:00", "* * *", "61 * * * *", "2026-02-30 09:00", "0 0 * * 9", "a b c" }) |s|
        try testing.expectError(error.InvalidSchedule, parseSpec(s));
}

test "POSIX rule (US DST)" {
    const r = Rule.parse("EST5EDT,M3.2.0,M11.1.0").?;
    try testing.expectEqual(@as(i32, -5 * 3600), r.offsetAt(utcOf(2026, 1, 15, 12, 0, 0)));
    try testing.expectEqual(@as(i32, -4 * 3600), r.offsetAt(utcOf(2026, 7, 15, 12, 0, 0)));
    // 2026-03-08 02:00 EST = 07:00 UTC
    try testing.expectEqual(@as(i32, -5 * 3600), r.offsetAt(utcOf(2026, 3, 8, 6, 59, 0)));
    try testing.expectEqual(@as(i32, -4 * 3600), r.offsetAt(utcOf(2026, 3, 8, 7, 0, 0)));
    // southern hemisphere: DST across the new year
    const nz = Rule.parse("NZST-12NZDT,M9.5.0,M4.1.0/3").?;
    try testing.expectEqual(@as(i32, 13 * 3600), nz.offsetAt(utcOf(2026, 1, 15, 0, 0, 0)));
    try testing.expectEqual(@as(i32, 12 * 3600), nz.offsetAt(utcOf(2026, 6, 15, 0, 0, 0)));
    const brt = Rule.parse("<-03>3").?;
    try testing.expectEqual(@as(i32, -3 * 3600), brt.offsetAt(0));
    try testing.expect(brt.dst_off == null);
}

test "daily run follows DST in local time" {
    const z: Zone = .{ .rule = Rule.parse("CET-1CEST,M3.5.0,M10.5.0/3").? };
    const c = (try parseSpec("daily 09:00")).cron;
    try testing.expectEqual(utcOf(2026, 1, 16, 8, 0, 0), c.next(z, utcOf(2026, 1, 15, 12, 0, 0)).?);
    try testing.expectEqual(utcOf(2026, 7, 16, 7, 0, 0), c.next(z, utcOf(2026, 7, 15, 12, 0, 0)).?);
}
