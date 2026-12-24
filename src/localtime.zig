//! Local time for folder names (`files paste` / AutoPasteDir: `YYYYmmdd-HHMMSS` in the user's
//! time zone, as the hardware re-test asked). Pure Zig, no libc: the UTC offset comes from the
//! TZif file of `$TZ` (an `Area/City` name, optionally with a leading `:`), else /etc/localtime.
//! Anything unreadable gives UTC (offset 0).

const std = @import("std");
const linux = std.os.linux;

/// Zoneinfo folders searched for a `$TZ` name (NixOS keeps them under /etc/zoneinfo).
const zone_dirs = [_][]const u8{ "/etc/zoneinfo", "/usr/share/zoneinfo", "/usr/lib/zoneinfo" };
const max_tzif: usize = 256 * 1024;

/// The UTC offset in seconds at `t` (Unix time) for this process's time zone.
pub fn utcOffset(t: i64, tz_env: ?[]const u8) i32 {
    var buf: [max_tzif]u8 = undefined;
    const data = readZone(&buf, tz_env) orelse return 0;
    return offsetAt(data, t) orelse 0;
}

fn readZone(buf: []u8, tz_env: ?[]const u8) ?[]const u8 {
    if (tz_env) |raw| {
        const name = if (raw.len > 0 and raw[0] == ':') raw[1..] else raw;
        // Only plain zone names: no absolute paths, no `..` (a TZ value is not trusted with paths).
        if (name.len > 0 and name.len < 200 and name[0] != '/' and std.mem.indexOf(u8, name, "..") == null) {
            for (zone_dirs) |d| {
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, name }) catch continue;
                if (std.fs.cwd().readFile(p, buf)) |b| return b else |_| {}
            }
        }
    }
    return std.fs.cwd().readFile("/etc/localtime", buf) catch null;
}

fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

/// The offset at `t` from TZif `data` (RFC 8536): the v2+ 64-bit block when present, else v1.
/// The type of the last transition at or before `t`; before the first one, the first type.
pub fn offsetAt(data: []const u8, t: i64) ?i32 {
    var d = data;
    var hdr = parseHeader(d) orelse return null;
    var tsize: usize = 4;
    if (hdr.version >= '2') {
        // Skip the v1 block to the second header.
        const v1 = 44 + hdr.timecnt * 5 + hdr.typecnt * 6 + hdr.charcnt + hdr.leapcnt * 8 + hdr.isstdcnt + hdr.isutcnt;
        if (v1 > d.len) return null;
        d = d[v1..];
        hdr = parseHeader(d) orelse return null;
        tsize = 8;
    }
    if (hdr.typecnt == 0) return null;
    const times_at: usize = 44;
    const idx_at = times_at + hdr.timecnt * tsize;
    const types_at = idx_at + hdr.timecnt;
    if (types_at + hdr.typecnt * 6 > d.len) return null;
    var ty: usize = 0;
    var i: usize = 0;
    while (i < hdr.timecnt) : (i += 1) {
        const at = times_at + i * tsize;
        const tt: i64 = if (tsize == 8) @bitCast(std.mem.readInt(u64, d[at..][0..8], .big)) else @as(i32, @bitCast(be32(d[at..])));
        if (tt > t) break;
        ty = d[idx_at + i];
    }
    if (ty >= hdr.typecnt) return null;
    return @bitCast(be32(d[types_at + ty * 6 ..]));
}

const Header = struct { version: u8, isutcnt: usize, isstdcnt: usize, leapcnt: usize, timecnt: usize, typecnt: usize, charcnt: usize };

fn parseHeader(d: []const u8) ?Header {
    if (d.len < 44 or !std.mem.eql(u8, d[0..4], "TZif")) return null;
    const lim: u32 = 1 << 20;
    const v = [_]u32{ be32(d[20..]), be32(d[24..]), be32(d[28..]), be32(d[32..]), be32(d[36..]), be32(d[40..]) };
    for (v) |x| if (x > lim) return null;
    return .{ .version = d[4], .isutcnt = v[0], .isstdcnt = v[1], .leapcnt = v[2], .timecnt = v[3], .typecnt = v[4], .charcnt = v[5] };
}

/// `YYYYmmdd-HHMMSS` of Unix time `t` shifted by `offset` seconds.
pub fn stamp(buf: *[15]u8, t: i64, offset: i32) []const u8 {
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

/// Local `YYYYmmdd-HHMMSS` now.
pub fn nowStamp(buf: *[15]u8) []const u8 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    const t: i64 = @intCast(ts.sec);
    return stamp(buf, t, utcOffset(t, std.posix.getenv("TZ")));
}

const testing = std.testing;

/// A TZif v2 file with one transition at `switch_at` from type 0 (`off0`) to type 1 (`off1`).
fn tzif(buf: []u8, switch_at: i64, off0: i32, off1: i32) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    const block = struct {
        fn f(wr: *std.Io.Writer, wide: bool, at: i64, o0: i32, o1: i32) !void {
            try wr.writeAll("TZif2");
            try wr.splatByteAll(0, 15);
            // isutcnt, isstdcnt, leapcnt, timecnt, typecnt, charcnt
            for ([_]u32{ 0, 0, 0, 1, 2, 4 }) |x| try wr.writeInt(u32, x, .big);
            if (wide) try wr.writeInt(i64, at, .big) else try wr.writeInt(i32, @intCast(at), .big);
            try wr.writeByte(1);
            try wr.writeInt(i32, o0, .big);
            try wr.writeAll(&.{ 0, 0 });
            try wr.writeInt(i32, o1, .big);
            try wr.writeAll(&.{ 0, 2 });
            try wr.writeAll("AB\x00\x00");
        }
    }.f;
    block(&w, false, switch_at, off0, off1) catch unreachable;
    block(&w, true, switch_at, off0, off1) catch unreachable;
    w.writeAll("\nJST-9\n") catch unreachable;
    return w.buffered();
}

test "TZif: the offset of the last transition at or before t (v2 block); bad data gives null" {
    var b: [512]u8 = undefined;
    const z = tzif(&b, 1_000_000, 3600, 9 * 3600);
    try testing.expectEqual(@as(?i32, 3600), offsetAt(z, 999_999));
    try testing.expectEqual(@as(?i32, 9 * 3600), offsetAt(z, 1_000_000));
    try testing.expectEqual(@as(?i32, 9 * 3600), offsetAt(z, 2_000_000_000));
    try testing.expect(offsetAt("nope", 0) == null);
    try testing.expect(offsetAt(z[0..50], 0) == null);
    var bad = b;
    std.mem.writeInt(u32, bad[36..40], 1 << 30, .big); // typecnt absurd
    try testing.expect(offsetAt(bad[0..z.len], 0) == null);
}

test "stamp: local time from UTC and the offset (the re-test: 00:30:44 UTC is 09:30:44 at +9)" {
    var b: [15]u8 = undefined;
    // 2026-12-24T00:30:44Z
    const t: i64 = 1_798_072_244;
    try testing.expectEqualStrings("20261224-003044", stamp(&b, t, 0));
    try testing.expectEqualStrings("20261224-093044", stamp(&b, t, 9 * 3600));
    try testing.expectEqualStrings("20261223-193044", stamp(&b, t, -5 * 3600));
}

test "a TZ name with a path or .. is not used as a path" {
    var buf: [max_tzif]u8 = undefined;
    // Falls back to /etc/localtime (whatever it is); never reads /etc/passwd as a zone.
    const d = readZone(&buf, "../../etc/passwd");
    if (d) |x| try testing.expect(!std.mem.startsWith(u8, x, "root:"));
    const e = readZone(&buf, "/etc/passwd");
    if (e) |x| try testing.expect(!std.mem.startsWith(u8, x, "root:"));
}
