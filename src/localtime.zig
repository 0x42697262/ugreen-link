// SPDX-License-Identifier: GPL-3.0-or-later
//! Local time for folder names (`files paste` / AutoPasteDir: `YYYYmmdd-HHMMSS` in the user's
//! time zone, as the hardware re-test asked). Pure Zig, no libc: the UTC offset comes from the
//! TZif file of `$TZ` (an `Area/City` name, optionally with a leading `:`), else /etc/localtime.
//! After the file's last transition (or with no transitions at all) the POSIX TZ footer of a
//! v2+ file decides (RFC 8536 3.3: slim zone files end their table at the last rule change, and
//! every file ends it by 2037). Anything unreadable gives UTC (offset 0).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

/// Zoneinfo folders searched for a `$TZ` name (NixOS keeps them under /etc/zoneinfo).
const zone_dirs = [_][]const u8{ "/etc/zoneinfo", "/usr/share/zoneinfo", "/usr/lib/zoneinfo" };
const max_tzif: usize = 256 * 1024;
/// `$TZ` may start with this before a zone name.
const tz_name_prefix = ':';
/// Longer `$TZ` names are not looked up.
const max_zone_name_len = 200;
/// A `$TZ` name holding this is not looked up.
const parent_dir = "..";

/// The TZif format (RFC 8536 3): a header, the data block, and for version 2+ a second header,
/// a 64-bit data block and the footer.
const tzif = struct {
    const magic = "TZif";
    const version_at = 4;
    /// The first version with the 64-bit block and the footer.
    const version_2 = '2';
    /// isutcnt, isstdcnt, leapcnt, timecnt, typecnt, charcnt: 4 bytes each.
    const counts_at = 20;
    const counts = 6;
    const count_len = 4;
    const header_len = 44;
    /// Larger counts are refused (a sanity bound, not from the RFC).
    const max_count: u32 = 1 << 20;
    /// Transition times: 4 bytes in the v1 block, 8 in the v2+ block.
    const time_len_v1 = 4;
    const time_len_v2 = 8;
    /// One type index per transition.
    const type_index_len = 1;
    /// ttinfo: a 4-byte UTC offset, isdst, the abbreviation index.
    const ttinfo_len = 6;
    /// A leap second record: a time (`time_len_*`) and a 4-byte correction.
    const leap_correction_len = 4;
    /// The std/wall and UT/local indicators: one byte each.
    const indicator_len = 1;
    /// The footer: the TZ string between two of these.
    const footer_delim = '\n';
    const min_footer_len = 2;
};

/// Where zone files are read from: the zoneinfo folders for a `$TZ` name, then the fallback file.
pub const ZoneSource = struct {
    dirs: []const []const u8 = &zone_dirs,
    localtime: []const u8 = "/etc/localtime",
};

/// Tests only: when set, `nowStamp` reads its zone from here instead of the system (gate 7
/// G7-M1 L-utc: the paste folder's local time is pinned end to end with a fixture zone).
pub var test_source: ?ZoneSource = null;

/// The UTC offset in seconds at `t` (Unix time) for this process's time zone.
pub fn utcOffset(t: i64, tz_env: ?[]const u8) i32 {
    return utcOffsetIn(t, tz_env, .{});
}

/// `utcOffset` with the zone files read from `src`.
pub fn utcOffsetIn(t: i64, tz_env: ?[]const u8, src: ZoneSource) i32 {
    var buf: [max_tzif]u8 = undefined;
    const data = readZone(&buf, tz_env, src) orelse return 0;
    return offsetAt(data, t) orelse 0;
}

fn readZone(buf: []u8, tz_env: ?[]const u8, src: ZoneSource) ?[]const u8 {
    if (tz_env) |raw| {
        const name = if (raw.len > 0 and raw[0] == tz_name_prefix) raw[1..] else raw;
        // Only plain zone names: no absolute paths, no `..` (a TZ value is not trusted with paths).
        if (name.len > 0 and name.len < max_zone_name_len and name[0] != std.fs.path.sep and std.mem.indexOf(u8, name, parent_dir) == null) {
            for (src.dirs) |d| {
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, name }) catch continue;
                if (std.fs.cwd().readFile(p, buf)) |b| return b else |_| {}
            }
        }
    }
    return std.fs.cwd().readFile(src.localtime, buf) catch null;
}

fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

/// The offset at `t` from TZif `data` (RFC 8536): the v2+ 64-bit block when present, else v1.
/// The type of the last transition at or before `t`; before the first one, the first type.
/// After the last transition (or with none) a v2+ file's footer TZ string wins when it parses;
/// otherwise the last transition's type stays. A truncated or inconsistent file gives null.
pub fn offsetAt(data: []const u8, t: i64) ?i32 {
    var d = data;
    var hdr = parseHeader(d) orelse return null;
    var tsize: usize = tzif.time_len_v1;
    if (hdr.version >= tzif.version_2) {
        // Skip the v1 block to the second header.
        const v1 = blockEnd(hdr, tsize);
        if (v1 > d.len) return null;
        d = d[v1..];
        hdr = parseHeader(d) orelse return null;
        tsize = tzif.time_len_v2;
    }
    if (hdr.typecnt == 0) return null;
    const times_at: usize = tzif.header_len;
    const idx_at = times_at + hdr.timecnt * tsize;
    const types_at = idx_at + hdr.timecnt * tzif.type_index_len;
    // The whole data block must be there (leap seconds: 4 + 4 bytes in v1, 8 + 4 in v2+).
    const end = blockEnd(hdr, tsize);
    if (end > d.len) return null;
    var ty: usize = 0;
    var last: i64 = 0;
    var i: usize = 0;
    while (i < hdr.timecnt) : (i += 1) {
        const at = times_at + i * tsize;
        const tt: i64 = if (tsize == tzif.time_len_v2) @bitCast(std.mem.readInt(u64, d[at..][0..tzif.time_len_v2], .big)) else @as(i32, @bitCast(be32(d[at..])));
        last = tt;
        if (tt > t) break;
        ty = d[idx_at + i * tzif.type_index_len];
    }
    if (ty >= hdr.typecnt) return null;
    if (tsize == tzif.time_len_v2 and (hdr.timecnt == 0 or t > last)) {
        if (footer(d[end..])) |s| if (parsePosix(s)) |z| if (z.offsetAt(t)) |o| return o;
    }
    return @bitCast(be32(d[types_at + ty * tzif.ttinfo_len ..]));
}

/// The end of the header and data block at the start of `d`, whose header is `hdr`, with
/// `tsize`-byte times: header, times, type indexes, ttinfos, abbreviations, leap second records,
/// std/wall and UT/local indicators.
fn blockEnd(hdr: Header, tsize: usize) usize {
    return tzif.header_len + hdr.timecnt * tsize + hdr.timecnt * tzif.type_index_len + hdr.typecnt * tzif.ttinfo_len +
        hdr.charcnt + hdr.leapcnt * (tsize + tzif.leap_correction_len) + hdr.isstdcnt * tzif.indicator_len + hdr.isutcnt * tzif.indicator_len;
}

/// The TZ string of a v2+ footer (`\n` TZ `\n` right after the v2 data block), or null.
fn footer(rest: []const u8) ?[]const u8 {
    if (rest.len < tzif.min_footer_len or rest[0] != tzif.footer_delim) return null;
    const n = std.mem.indexOfScalar(u8, rest[1..], tzif.footer_delim) orelse return null;
    return rest[1..][0..n];
}

const Header = struct { version: u8, isutcnt: usize, isstdcnt: usize, leapcnt: usize, timecnt: usize, typecnt: usize, charcnt: usize };

fn parseHeader(d: []const u8) ?Header {
    if (d.len < tzif.header_len or !std.mem.eql(u8, d[0..tzif.magic.len], tzif.magic)) return null;
    var v: [tzif.counts]u32 = undefined;
    for (&v, 0..) |*x, i| x.* = be32(d[tzif.counts_at + i * tzif.count_len ..]);
    for (v) |x| if (x > tzif.max_count) return null;
    return .{ .version = d[tzif.version_at], .isutcnt = v[0], .isstdcnt = v[1], .leapcnt = v[2], .timecnt = v[3], .typecnt = v[4], .charcnt = v[5] };
}

const s_per_min = std.time.s_per_min;
const s_per_hour = std.time.s_per_hour;
const s_per_day = std.time.s_per_day;
const days_per_week = 7;

/// The syntax and limits of a POSIX TZ string (RFC 8536 3.3, 3.3.1).
const posix_tz = struct {
    /// A name has at least this many characters.
    const min_name_len = 3;
    const quote_open = '<';
    const quote_close = '>';
    const plus = '+';
    const minus = '-';
    const hms_sep = ':';
    const rule_sep = ',';
    const time_sep = '/';
    const month_rule = 'M';
    const julian1_rule = 'J';
    const month_rule_sep = '.';
    /// Digits of the hours, of the minutes and seconds, and of the fields of a rule.
    const hour_digits = 3;
    const min_sec_digits = 2;
    const max_min_sec = 59;
    const month_digits = 2;
    const week_digits = 1;
    const wday_digits = 1;
    const day_digits = 3;
    /// Hours of an offset, and of a rule time (signed, up to 167).
    const max_offset_hours = 24;
    const max_rule_hours = 167;
    const first_month = 1;
    const last_month = 12;
    const first_week = 1;
    /// Week 5: the last such weekday of the month.
    const last_week = 5;
    /// Sunday = 0 .. Saturday = 6.
    const last_wday = 6;
    /// `Jn`: 1..365, February 29 never counted; `n`: 0..365.
    const first_julian1 = 1;
    const last_day = 365;
    /// `J60` is March 1: from here on a leap year's days are one later.
    const julian1_march1 = 60;
    /// The DST offset defaults to one hour ahead of standard time, rule times to 02:00.
    const default_dst_shift = s_per_hour;
    const default_rule_time = 2 * s_per_hour;
    /// Times farther out (about 34 800 years) are not computed.
    const max_abs_time: i64 = 1 << 40;
};

/// A POSIX TZ string as a TZif footer has it (RFC 8536 3.3):
/// `std offset [dst [offset] ,start[/time],end[/time]]`. Names are 3+ letters or `<...>` quoted
/// (letters, digits, `+`, `-`); offsets are `[+-]hh[:mm[:ss]]`, positive west of Greenwich; the
/// DST offset defaults to one hour ahead of standard time and rule times to 02:00 (RFC 8536 3.3.1:
/// signed, hours up to 167). Rules are `Mm.w.d`, `Jn` (1..365, no Feb 29) or `n` (0..365).
/// A DST name without rules is not guessed (POSIX leaves it to the implementation): null.
const Posix = struct {
    /// UTC offsets in seconds (east positive).
    std_off: i32,
    dst: ?Dst = null,

    const Dst = struct { off: i32, start: Rule, end: Rule };

    /// The offset at `t`; null when `t` is too far out to compute safely.
    fn offsetAt(z: Posix, t: i64) ?i32 {
        const dst = z.dst orelse return z.std_off;
        const lim = posix_tz.max_abs_time; // about 34 800 years
        if (t < -lim or t > lim) return null;
        // The year of local standard time; transitions in UTC: start in standard time, end in DST.
        const year = yearOfDay(@divFloor(t + z.std_off, s_per_day));
        const start = dst.start.day(year) * s_per_day + dst.start.time - z.std_off;
        const end = dst.end.day(year) * s_per_day + dst.end.time - dst.off;
        // Southern hemisphere (start after end in the year): DST spans the new year.
        const in_dst = if (start < end) (t >= start and t < end) else (t < end or t >= start);
        return if (in_dst) dst.off else z.std_off;
    }
};

const Rule = struct {
    kind: enum { month, julian1, julian0 },
    /// month (1..12) for `Mm.w.d`; the day for `Jn` and `n`
    n: u16,
    week: u8 = 0,
    wday: u8 = 0,
    /// local seconds after midnight
    time: i32 = posix_tz.default_rule_time,

    /// The rule's day in `year` (days since 1970-01-01).
    fn day(r: Rule, year: i64) i64 {
        const jan1 = daysFromCivil(year, civil.january, civil.first_mday);
        switch (r.kind) {
            .julian0 => return jan1 + r.n,
            .julian1 => return jan1 + r.n - posix_tz.first_julian1 + @intFromBool(isLeap(year) and r.n >= posix_tz.julian1_march1),
            .month => {
                const first = daysFromCivil(year, r.n, civil.first_mday);
                const next = if (r.n == civil.december) daysFromCivil(year + 1, civil.january, civil.first_mday) else daysFromCivil(year, r.n + 1, civil.first_mday);
                const wd0 = @mod(first + civil.epoch_wday, days_per_week); // 1970-01-01 was a Thursday; Sunday = 0
                var d = first + @mod(@as(i64, r.wday) - wd0, days_per_week) + (@as(i64, r.week) - posix_tz.first_week) * days_per_week;
                while (d >= next) d -= days_per_week; // week 5: the last such weekday
                return d;
            },
        }
    }
};

fn parsePosix(s: []const u8) ?Posix {
    var p = PosixParser{ .s = s };
    if (!p.name()) return null;
    const std_off = -(p.hms(posix_tz.max_offset_hours) orelse return null);
    if (p.i == s.len) return .{ .std_off = std_off };
    if (!p.name()) return null;
    var dst_off = std_off + posix_tz.default_dst_shift;
    if (p.peek()) |c| {
        if (c != posix_tz.rule_sep) dst_off = -(p.hms(posix_tz.max_offset_hours) orelse return null);
    }
    if (!p.eat(posix_tz.rule_sep)) return null;
    const start = p.rule() orelse return null;
    if (!p.eat(posix_tz.rule_sep)) return null;
    const end = p.rule() orelse return null;
    if (p.i != s.len) return null;
    return .{ .std_off = std_off, .dst = .{ .off = dst_off, .start = start, .end = end } };
}

const PosixParser = struct {
    s: []const u8,
    i: usize = 0,

    fn peek(p: *PosixParser) ?u8 {
        return if (p.i < p.s.len) p.s[p.i] else null;
    }

    fn eat(p: *PosixParser, c: u8) bool {
        if (p.peek() != c) return false;
        p.i += 1;
        return true;
    }

    /// 1 to `digits` decimal digits.
    fn num(p: *PosixParser, digits: usize) ?u32 {
        var n: u32 = 0;
        var k: usize = 0;
        while (k < digits) : (k += 1) {
            const c = p.peek() orelse break;
            if (!std.ascii.isDigit(c)) break;
            n = n * decimal_base + (c - '0');
            p.i += 1;
        }
        return if (k == 0) null else n;
    }

    fn name(p: *PosixParser) bool {
        const quoted = p.eat(posix_tz.quote_open);
        const from = p.i;
        while (p.peek()) |c| {
            const ok = std.ascii.isAlphabetic(c) or (quoted and (std.ascii.isDigit(c) or c == posix_tz.plus or c == posix_tz.minus));
            if (!ok) break;
            p.i += 1;
        }
        if (p.i - from < posix_tz.min_name_len) return false;
        return !quoted or p.eat(posix_tz.quote_close);
    }

    /// `[+-]hh[:mm[:ss]]` in seconds, hours at most `max_h`.
    fn hms(p: *PosixParser, max_h: u32) ?i32 {
        const neg = p.eat(posix_tz.minus);
        if (!neg) _ = p.eat(posix_tz.plus);
        const hours = p.num(posix_tz.hour_digits) orelse return null;
        if (hours > max_h) return null;
        var secs: u32 = hours * s_per_hour;
        if (p.eat(posix_tz.hms_sep)) {
            const m = p.num(posix_tz.min_sec_digits) orelse return null;
            if (m > posix_tz.max_min_sec) return null;
            secs += m * s_per_min;
            if (p.eat(posix_tz.hms_sep)) {
                const sec = p.num(posix_tz.min_sec_digits) orelse return null;
                if (sec > posix_tz.max_min_sec) return null;
                secs += sec;
            }
        }
        const v: i32 = @intCast(secs);
        return if (neg) -v else v;
    }

    fn rule(p: *PosixParser) ?Rule {
        var r: Rule = undefined;
        if (p.eat(posix_tz.month_rule)) {
            const m = p.num(posix_tz.month_digits) orelse return null;
            if (!p.eat(posix_tz.month_rule_sep)) return null;
            const w = p.num(posix_tz.week_digits) orelse return null;
            if (!p.eat(posix_tz.month_rule_sep)) return null;
            const wd = p.num(posix_tz.wday_digits) orelse return null;
            if (m < posix_tz.first_month or m > posix_tz.last_month or w < posix_tz.first_week or w > posix_tz.last_week or wd > posix_tz.last_wday) return null;
            r = .{ .kind = .month, .n = @intCast(m), .week = @intCast(w), .wday = @intCast(wd) };
        } else if (p.eat(posix_tz.julian1_rule)) {
            const n = p.num(posix_tz.day_digits) orelse return null;
            if (n < posix_tz.first_julian1 or n > posix_tz.last_day) return null;
            r = .{ .kind = .julian1, .n = @intCast(n) };
        } else {
            const n = p.num(posix_tz.day_digits) orelse return null;
            if (n > posix_tz.last_day) return null;
            r = .{ .kind = .julian0, .n = @intCast(n) };
        }
        if (p.eat(posix_tz.time_sep)) r.time = p.hms(posix_tz.max_rule_hours) orelse return null;
        return r;
    }
};

const decimal_base = 10;

/// The proleptic Gregorian calendar as H. Hinnant's civil-date algorithms count it: years start
/// on March 1 (month index 0) and end with February (11); an era is 400 years.
const civil = struct {
    const january = 1;
    const february = 2;
    const march = 3;
    const december = 12;
    const months_per_year = 12;
    const first_mday = 1;
    /// 1970-01-01 was a Thursday (Sunday = 0).
    const epoch_wday = 4;
    /// The leap year rule: every 4th year, but not every 100th, but every 400th.
    const leap_cycle = 4;
    const century = 100;
    const years_per_era = 400;
    const days_per_year = 365;
    const days_per_era = 146097;
    /// Days from 0000-03-01 to 1970-01-01.
    const epoch_shift_days = 719468;
    /// The last day of the first 4-year, 100-year and 400-year cycle of an era.
    const last_day_4y = 1460;
    const last_day_100y = 36524;
    const last_day_era = 146096;
    /// The day of the year of a month index `mp`: (153 * mp + 2) / 5; back: (5 * doy + 2) / 153.
    const month_days_num = 153;
    const month_days_den = 5;
    const month_days_round = 2;
    /// The month index of January (and February after it): they belong to the next year.
    const mp_january = months_per_year - march + january;
};

fn isLeap(y: i64) bool {
    return @mod(y, civil.leap_cycle) == 0 and (@mod(y, civil.century) != 0 or @mod(y, civil.years_per_era) == 0);
}

/// Days since 1970-01-01 of a proleptic Gregorian date (H. Hinnant's `days_from_civil`).
fn daysFromCivil(year: i64, month: u32, mday: u32) i64 {
    const y = if (month <= civil.february) year - 1 else year;
    const era = @divFloor(y, civil.years_per_era);
    const yoe = y - era * civil.years_per_era;
    const mp: i64 = if (month > civil.february) month - civil.march else month + (civil.months_per_year - civil.march);
    const doy = @divFloor(civil.month_days_num * mp + civil.month_days_round, civil.month_days_den) + mday - civil.first_mday;
    const doe = yoe * civil.days_per_year + @divFloor(yoe, civil.leap_cycle) - @divFloor(yoe, civil.century) + doy;
    return era * civil.days_per_era + doe - civil.epoch_shift_days;
}

/// The year of a day since 1970-01-01 (`civil_from_days`).
fn yearOfDay(days: i64) i64 {
    const z = days + civil.epoch_shift_days;
    const era = @divFloor(z, civil.days_per_era);
    const doe = z - era * civil.days_per_era;
    const yoe = @divFloor(doe - @divFloor(doe, civil.last_day_4y) + @divFloor(doe, civil.last_day_100y) - @divFloor(doe, civil.last_day_era), civil.days_per_year);
    const doy = doe - (civil.days_per_year * yoe + @divFloor(yoe, civil.leap_cycle) - @divFloor(yoe, civil.century));
    const mp = @divFloor(civil.month_days_den * doy + civil.month_days_round, civil.month_days_num);
    return yoe + era * civil.years_per_era + @intFromBool(mp >= civil.mp_january); // mp 10, 11: January, February of the next year
}

/// The length of a `YYYYmmdd-HHMMSS` stamp.
pub const stamp_len = 15;

/// `YYYYmmdd-HHMMSS` of Unix time `t` shifted by `offset` seconds.
pub fn stamp(buf: *[stamp_len]u8, t: i64, offset: i32) []const u8 {
    const local: i64 = t + offset;
    const secs: u64 = if (local < 0) 0 else @intCast(local);
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
        day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch buf[0..0];
}

/// Local `YYYYmmdd-HHMMSS` of `t` in TZif `zone` (null or unreadable: UTC).
pub fn stampAt(buf: *[stamp_len]u8, t: i64, zone: ?[]const u8) []const u8 {
    const off = if (zone) |z| offsetAt(z, t) orelse 0 else 0;
    return stamp(buf, t, off);
}

fn nowSecs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

/// Local `YYYYmmdd-HHMMSS` now (the paste folder name); `tz` = the value of $TZ (`env.Env.tz`).
pub fn nowStamp(buf: *[stamp_len]u8, tz: ?[]const u8) []const u8 {
    const src: ZoneSource = if (builtin.is_test) test_source orelse .{} else .{};
    var zb: [max_tzif]u8 = undefined;
    const zone = readZone(&zb, tz, src);
    return stampAt(buf, nowSecs(), zone);
}

const testing = std.testing;

/// A TZif fixture: transitions `times` with type indexes `idx` into `offs`, one block for
/// version 0 files, else a v1 block (offsets `v1_offs`, default `offs`), the v2 block and
/// `footer` (written as `\n` footer `\n`; null: none).
const Fixture = struct {
    version: u8 = '2',
    times: []const i64 = &.{},
    idx: []const u8 = &.{},
    offs: []const i32 = &.{0},
    v1_offs: ?[]const i32 = null,
    footer: ?[]const u8 = null,
    /// leap second records (zeroes) and std/wall + UT/local indicators (one per type) after the
    /// abbreviations, so the block sizes are exercised
    leapcnt: u32 = 0,
    indicators: bool = false,

    fn build(f: Fixture, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        f.block(&w, false, f.v1_offs orelse f.offs) catch unreachable;
        if (f.version >= '2') {
            f.block(&w, true, f.offs) catch unreachable;
            if (f.footer) |s| w.print("\n{s}\n", .{s}) catch unreachable;
        }
        return w.buffered();
    }

    fn block(f: Fixture, w: *std.Io.Writer, wide: bool, offs: []const i32) !void {
        try w.writeAll("TZif");
        try w.writeByte(f.version);
        try w.splatByteAll(0, 15);
        // isutcnt, isstdcnt, leapcnt, timecnt, typecnt, charcnt
        const ind: u32 = if (f.indicators) @intCast(offs.len) else 0;
        for ([_]u32{ ind, ind, f.leapcnt, @intCast(f.times.len), @intCast(offs.len), 4 }) |x| try w.writeInt(u32, x, .big);
        for (f.times) |t| if (wide) try w.writeInt(i64, t, .big) else try w.writeInt(i32, @intCast(t), .big);
        try w.writeAll(f.idx);
        for (offs) |o| {
            try w.writeInt(i32, o, .big);
            try w.writeAll(&.{ 0, 0 }); // isdst, abbreviation index
        }
        try w.writeAll("AB\x00\x00");
        try w.splatByteAll(0, f.leapcnt * @as(usize, if (wide) 12 else 8));
        try w.splatByteAll(1, 2 * ind);
    }
};

const h: i32 = 3600;

/// One transition at 1 000 000 from +1 h to +9 h; the footer agrees with the last type.
const one_switch: Fixture = .{ .times = &.{1_000_000}, .idx = &.{1}, .offs = &.{ h, 9 * h }, .footer = "JST-9" };

test "TZif: the offset of the last transition at or before t (v2 block); bad data gives null" {
    var b: [512]u8 = undefined;
    const z = one_switch.build(&b);
    try testing.expectEqual(@as(?i32, h), offsetAt(z, 999_999));
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(z, 1_000_000));
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(z, 2_000_000_000));
    try testing.expect(offsetAt("nope", 0) == null);
    try testing.expect(offsetAt(z[0..50], 0) == null);
    var bad = b;
    std.mem.writeInt(u32, bad[36..40], 1 << 30, .big); // typecnt absurd
    try testing.expect(offsetAt(bad[0..z.len], 0) == null);
}

test "TZif: a v2+ file is read from its v2 block, a version 0 file from its only block (G7-M1 L-ver)" {
    var b: [512]u8 = undefined;
    const f: Fixture = .{ .times = &.{1_000_000}, .idx = &.{1}, .offs = &.{ h, 9 * h }, .v1_offs = &.{ 2 * h, 5 * h }, .leapcnt = 3, .indicators = true };
    const z = f.build(&b);
    try testing.expectEqual(@as(?i32, h), offsetAt(z, 0));
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(z, 2_000_000));
    var f3 = f;
    f3.version = '3';
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(f3.build(&b), 2_000_000));
    var f0 = f;
    f0.version = 0;
    try testing.expectEqual(@as(?i32, 5 * h), offsetAt(f0.build(&b), 2_000_000));
}

test "TZif: a file cut anywhere inside its data blocks gives null, never a read out of bounds (G7-M1 L-types)" {
    var b: [1024]u8 = undefined;
    const f: Fixture = .{ .times = &.{ 1_000, 2_000, 3_000 }, .idx = &.{ 1, 0, 1 }, .offs = &.{ h, 9 * h }, .footer = "<+05>-5", .leapcnt = 2, .indicators = true };
    const z = f.build(&b);
    const data_end = z.len - "\n<+05>-5\n".len;
    try testing.expectEqual(@as(?i32, 5 * h), offsetAt(z, 5_000));
    for (0..data_end) |n| {
        for ([_]i64{ 0, 1_500, 5_000 }) |t| try testing.expect(offsetAt(z[0..n], t) == null);
    }
    // Without the footer (or a cut one) the table's last type stays.
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(z[0..data_end], 5_000));
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(z[0 .. z.len - 1], 5_000));
    // Version 0: cut inside the times or the types.
    var f0 = f;
    f0.version = 0;
    const z0 = f0.build(&b);
    for (0..z0.len) |n| try testing.expect(offsetAt(z0[0..n], 5_000) == null);
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(z0, 5_000));
}

test "TZif: a type index equal to the type count gives null (G7-M1 L-ty)" {
    var b: [512]u8 = undefined;
    for ([_]u8{ 0, '2' }) |v| {
        var f = one_switch;
        f.version = v;
        f.idx = &.{2};
        const z = f.build(&b);
        try testing.expectEqual(@as(?i32, h), offsetAt(z, 0)); // before the transition: type 0
        try testing.expect(offsetAt(z, 1_000_000) == null);
        try testing.expect(offsetAt(z, 2_000_000) == null);
    }
}

test "TZif footer: used after the last transition only, and with an empty table (G7-L1)" {
    var b: [512]u8 = undefined;
    var f = one_switch;
    f.footer = "<+0545>-5:45";
    const z = f.build(&b);
    try testing.expectEqual(@as(?i32, h), offsetAt(z, 999_999));
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(z, 1_000_000));
    try testing.expectEqual(@as(?i32, 5 * h + 45 * 60), offsetAt(z, 1_000_001));
    // An empty table: the footer for all times (a slim file).
    const e = (Fixture{ .offs = &.{h}, .footer = "<-03>3" }).build(&b);
    try testing.expectEqual(@as(?i32, -3 * h), offsetAt(e, 0));
    try testing.expectEqual(@as(?i32, -3 * h), offsetAt(e, -5_000_000_000));
    // No footer, an unparsable one, one without its closing newline, or a version 0 file: the
    // table's type.
    const bad = [_][]const u8{ "", "CET", "CET-1CEST", "CET-1CEST,M3.5.0", "CET-1CEST,M3.5.0,M10.5.0x" };
    for (bad) |s| {
        try testing.expect(parsePosix(s) == null);
        f.footer = s;
        try testing.expectEqual(@as(?i32, 9 * h), offsetAt(f.build(&b), 2_000_000));
    }
    f.footer = "<+0545>-5:45";
    const zz = f.build(&b);
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(zz[0 .. zz.len - 1], 2_000_000));
    f.version = 0;
    try testing.expectEqual(@as(?i32, 9 * h), offsetAt(f.build(&b), 2_000_000));
}

test "TZif footer: Berlin's DST from the footer of a slim file, also after 2037 (G7-L1)" {
    var b: [512]u8 = undefined;
    // Slim Berlin: the table ends in 1996 (here: a single CET type), then the footer.
    const z = (Fixture{ .times = &.{846_118_800}, .idx = &.{0}, .offs = &.{h}, .footer = "CET-1CEST,M3.5.0,M10.5.0/3" }).build(&b);
    const start: i64 = 1_774_746_000; // 2026-03-29 01:00 UTC = 02:00 CET (default time)
    const end: i64 = 1_792_890_000; // 2026-10-25 01:00 UTC = 03:00 CEST
    try testing.expectEqual(@as(?i32, h), offsetAt(z, start - 1));
    try testing.expectEqual(@as(?i32, 2 * h), offsetAt(z, start));
    try testing.expectEqual(@as(?i32, 2 * h), offsetAt(z, end - 1));
    try testing.expectEqual(@as(?i32, h), offsetAt(z, end));
    try testing.expectEqual(@as(?i32, 2 * h), offsetAt(z, 2_224_713_600)); // 2040-07-01
    try testing.expectEqual(@as(?i32, h), offsetAt(z, 1_767_225_600)); // 2026-01-01 00:00 UTC
}

test "TZif footer: US default DST offset and rule times, southern hemisphere, explicit DST offset" {
    // EST5EDT: DST one hour ahead by default; 2026-03-08 02:00 EST and 2026-11-01 02:00 EDT.
    const us = parsePosix("EST5EDT,M3.2.0,M11.1.0").?;
    try testing.expectEqual(@as(?i32, -5 * h), us.offsetAt(1_772_953_200 - 1));
    try testing.expectEqual(@as(?i32, -4 * h), us.offsetAt(1_772_953_200));
    try testing.expectEqual(@as(?i32, -4 * h), us.offsetAt(1_793_512_800 - 1));
    try testing.expectEqual(@as(?i32, -5 * h), us.offsetAt(1_793_512_800));
    // Sydney: DST from the first Sunday of October to the first Sunday of April (03:00 AEDT).
    const syd = parsePosix("AEST-10AEDT,M10.1.0,M4.1.0/3").?;
    try testing.expectEqual(@as(?i32, 11 * h), syd.offsetAt(1_768_435_200)); // 2026-01-15
    try testing.expectEqual(@as(?i32, 11 * h), syd.offsetAt(1_775_318_400 - 1)); // 2026-04-05 02:59:59 AEDT
    try testing.expectEqual(@as(?i32, 10 * h), syd.offsetAt(1_775_318_400));
    try testing.expectEqual(@as(?i32, 10 * h), syd.offsetAt(1_784_073_600)); // 2026-07-15
    try testing.expectEqual(@as(?i32, 10 * h), syd.offsetAt(1_791_043_200 - 1)); // 2026-10-04 01:59:59 AEST
    try testing.expectEqual(@as(?i32, 11 * h), syd.offsetAt(1_791_043_200));
    try testing.expectEqual(@as(?i32, 11 * h), syd.offsetAt(1_798_761_600)); // 2027-01-01 00:00 UTC
    // Lord Howe: a half-hour DST offset given explicitly, in quoted names.
    const lh = parsePosix("<+1030>-10:30<+11>-11,M10.1.0,M4.1.0").?;
    const half: i32 = 10 * h + 1800;
    try testing.expectEqual(@as(?i32, 11 * h), lh.offsetAt(1_775_314_800 - 1)); // 2026-04-05 01:59:59 +11
    try testing.expectEqual(@as(?i32, half), lh.offsetAt(1_775_314_800));
    try testing.expectEqual(@as(?i32, half), lh.offsetAt(1_791_041_400 - 1)); // 2026-10-04 01:59:59 +1030
    try testing.expectEqual(@as(?i32, 11 * h), lh.offsetAt(1_791_041_400));
    // Week 5 = the last such weekday; seconds, signed rule times beyond 24 h (RFC 8536 3.3.1).
    const x = parsePosix("XXX-0:00:30YYY,M2.5.0/-1,M12.5.6/26:30:15").?;
    // 2026-02-22 is the last Sunday of February (-1 h: 2026-02-21 23:00 local = 22:59:30 UTC).
    try testing.expectEqual(@as(?i32, 30), x.offsetAt(1_771_714_770 - 1));
    try testing.expectEqual(@as(?i32, 30 + h), x.offsetAt(1_771_714_770));
    // 2026-12-26 is the last Saturday of December: + 26:30:15 = 2026-12-27 02:30:15 local DST.
    try testing.expectEqual(@as(?i32, 30 + h), x.offsetAt(1_798_338_615 - 3630 - 1));
    try testing.expectEqual(@as(?i32, 30), x.offsetAt(1_798_338_615 - 3630));
}

test "TZif footer: Julian day rules (Jn without and n with Feb 29)" {
    const j = parsePosix("AAA0BBB,J60/0,J300/0").?;
    try testing.expectEqual(@as(?i32, 0), j.offsetAt(1_709_251_200 - 1)); // 2024-03-01, leap year
    try testing.expectEqual(@as(?i32, h), j.offsetAt(1_709_251_200));
    try testing.expectEqual(@as(?i32, 0), j.offsetAt(1_740_787_200 - 1)); // 2025-03-01
    try testing.expectEqual(@as(?i32, h), j.offsetAt(1_740_787_200));
    const n = parsePosix("AAA0BBB,59/0,300/0").?;
    try testing.expectEqual(@as(?i32, 0), n.offsetAt(1_709_164_800 - 1)); // 2024-02-29
    try testing.expectEqual(@as(?i32, h), n.offsetAt(1_709_164_800));
    try testing.expectEqual(@as(?i32, 0), n.offsetAt(1_740_787_200 - 1)); // 2025-03-01
    try testing.expectEqual(@as(?i32, h), n.offsetAt(1_740_787_200));
    // DST all year (the RFC 8536 3.3.1 example): from January 1 00:00 to December 31 25:00.
    const all = parsePosix("EST5EDT4,0/0,J365/25").?;
    for ([_]i64{ 1_767_243_599, 1_767_243_600, 1_768_435_200, 1_784_073_600, 1_735_646_400 }) |t|
        try testing.expectEqual(@as(?i32, -4 * h), all.offsetAt(t)); // 2026-01-01 05:00 UTC ±1 s, 2026-01-15, 2026-07-15, 2024-12-31
    // Far out of range: no answer (the caller keeps the table's type).
    try testing.expect(j.offsetAt(std.math.maxInt(i64)) == null);
    try testing.expect(j.offsetAt(std.math.minInt(i64)) == null);
}

test "POSIX TZ strings: names, offsets and rules out of range are refused" {
    const ok = [_]struct { []const u8, i32 }{
        .{ "JST-9", 9 * h },               .{ "<+09>-9", 9 * h }, .{ "<-03>3", -3 * h },
        .{ "<+0330>-3:30", 3 * h + 1800 }, .{ "UTC0", 0 },        .{ "ABC+1:02:03", -3723 },
        .{ "<-12>+12", -12 * h },          .{ "XYZ-24", 24 * h },
    };
    for (ok) |c| {
        const z = parsePosix(c[0]) orelse return error.TestUnparsed;
        try testing.expectEqual(c[1], z.std_off);
        try testing.expect(z.dst == null);
    }
    const bad = [_][]const u8{
        "AB1",                      "<AB>1",                     "<+09-9",                       "J1T-9",
        "JST",                      "JST-25",                    "JST-9:60",                     "JST-9:00:60",
        "JST-",                     "JST-9x",                    "<+09>",                        "CET-1CEST,M3.5.0,",
        "CET-1CEST,M0.5.0,M10.5.0", "CET-1CEST,M13.5.0,M10.5.0", "CET-1CEST,M3.0.0,M10.5.0",     "CET-1CEST,M3.6.0,M10.5.0",
        "CET-1CEST,M3.5.7,M10.5.0", "CET-1CEST,M3.5,M10.5.0",    "CET-1CEST,M3.5.0/168,M10.5.0", "CET-1CEST,J0,J300",
        "CET-1CEST,J366,J300",      "CET-1CEST,366,300",         "CET-1CEST-25,M3.5.0,M10.5.0",  "CET-1CEST,M3.5.0/,M10.5.0",
        "CET-1CEST;M3.5.0,M10.5.0", "CET-1CE,M3.5.0,M10.5.0",    "CET-1CEST-2M3.5.0,M10.5.0",
    };
    for (bad) |s| {
        if (parsePosix(s) != null) {
            std.debug.print("parsed: {s}\n", .{s});
            return error.TestParsed;
        }
    }
    const ext = parsePosix("<-02>2<-01>,M3.5.0/-1,M10.5.0/167").?;
    try testing.expectEqual(@as(i32, -2 * h), ext.std_off);
    try testing.expectEqual(@as(i32, -h), ext.dst.?.off);
    try testing.expectEqual(@as(i32, -h), ext.dst.?.start.time);
    try testing.expectEqual(@as(i32, 167 * h), ext.dst.?.end.time);
    try testing.expectEqual(@as(i32, 2 * h), parsePosix("EST5EDT,M3.2.0,M11.1.0").?.dst.?.start.time);
}

test "stamp: local time from UTC and the offset (the re-test: 00:30:44 UTC is 09:30:44 at +9)" {
    var b: [15]u8 = undefined;
    // 2026-12-24T00:30:44Z
    const t: i64 = 1_798_072_244;
    try testing.expectEqualStrings("20261224-003044", stamp(&b, t, 0));
    try testing.expectEqualStrings("20261224-093044", stamp(&b, t, 9 * h));
    try testing.expectEqualStrings("20261223-193044", stamp(&b, t, -5 * h));
}

test "stampAt: the zone file decides the folder name (G7-M1 L-utc)" {
    var b: [15]u8 = undefined;
    var zb: [512]u8 = undefined;
    const t: i64 = 1_798_072_244; // 2026-12-24T00:30:44Z
    const tokyo = (Fixture{ .times = &.{-577_962_000}, .idx = &.{0}, .offs = &.{9 * h}, .footer = "JST-9" }).build(&zb);
    try testing.expectEqualStrings("20261224-093044", stampAt(&b, t, tokyo));
    try testing.expectEqualStrings("20261224-003044", stampAt(&b, t, null));
    try testing.expectEqualStrings("20261224-003044", stampAt(&b, t, "garbage"));
}

test "utcOffsetIn and nowStamp: the zone of $TZ from the zone folders, else the localtime file (G7-M1 L-utc)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var zb: [512]u8 = undefined;
    try tmp.dir.makePath("Test");
    try tmp.dir.writeFile(.{ .sub_path = "Test/Zone", .data = (Fixture{ .offs = &.{0}, .footer = "<+0545>-5:45" }).build(&zb) });
    try tmp.dir.writeFile(.{ .sub_path = "localtime", .data = (Fixture{ .offs = &.{0}, .footer = "<-0930>9:30" }).build(&zb) });
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &db);
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    const dirs = [_][]const u8{ "/nonexistent-zoneinfo", dir };
    const src: ZoneSource = .{ .dirs = &dirs, .localtime = try std.fmt.bufPrint(&lb, "{s}/localtime", .{dir}) };
    const nepal: i32 = 5 * h + 45 * 60;
    const marquesas: i32 = -(9 * h + 1800);
    try testing.expectEqual(nepal, utcOffsetIn(0, "Test/Zone", src));
    try testing.expectEqual(nepal, utcOffsetIn(0, ":Test/Zone", src));
    try testing.expectEqual(marquesas, utcOffsetIn(0, "No/Zone", src));
    try testing.expectEqual(marquesas, utcOffsetIn(0, null, src));
    try testing.expectEqual(@as(i32, 0), utcOffsetIn(0, null, .{ .dirs = &dirs, .localtime = "/nonexistent-localtime" }));
    // nowStamp (the daemon's paste folder) goes through the same lookup: pinned here with the
    // fixture as /etc/localtime (a $TZ name not in the (empty) zone folder list falls back to it).
    test_source = .{ .dirs = &.{}, .localtime = src.localtime };
    defer test_source = null;
    var b: [15]u8 = undefined;
    var w0: [15]u8 = undefined;
    var w1: [15]u8 = undefined;
    const t0 = nowSecs();
    const got = nowStamp(&b, "No/Zone");
    const t1 = nowSecs();
    const ok = std.mem.eql(u8, got, stamp(&w0, t0, marquesas)) or std.mem.eql(u8, got, stamp(&w1, t1, marquesas));
    if (!ok) std.debug.print("nowStamp {s}, want {s} or {s}\n", .{ got, &w0, &w1 });
    try testing.expect(ok);
}

test "a TZ name with a path or .. is not used as a path" {
    var buf: [max_tzif]u8 = undefined;
    // Falls back to /etc/localtime (whatever it is); never reads /etc/passwd as a zone.
    const d = readZone(&buf, "../../etc/passwd", .{});
    if (d) |x| try testing.expect(!std.mem.startsWith(u8, x, "root:"));
    const e = readZone(&buf, "/etc/passwd", .{});
    if (e) |x| try testing.expect(!std.mem.startsWith(u8, x, "root:"));
}
