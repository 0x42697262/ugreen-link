//! ~/.config/ugreen-link/config.ini (or $XDG_CONFIG_HOME/ugreen-link/config.ini).
//!
//! Phase 1 reads one key: `[ugreen-link] AllowExtendedKmKeys` (0/1). The top-level app keys
//! (BoundaryMode, ClipboardMode, FileMode, KmKey) and unknown keys are ignored here.

const std = @import("std");

pub const Config = struct {
    /// Allow all 27 KM hotkeys, not only the 6 the macOS UI offers. Default off.
    allow_extended_km_keys: bool = false,
};

pub const Warning = struct {
    line: usize,
    message: []const u8,
};

pub const Parsed = struct {
    config: Config = .{},
    /// First problem found, if any (the key is then left at its default).
    warning: ?Warning = null,
};

fn parseBool(v: []const u8) ?bool {
    const t = [_][]const u8{ "1", "true", "yes", "on" };
    const f = [_][]const u8{ "0", "false", "no", "off" };
    for (t) |s| if (std.ascii.eqlIgnoreCase(v, s)) return true;
    for (f) |s| if (std.ascii.eqlIgnoreCase(v, s)) return false;
    return null;
}

pub fn parse(text: []const u8) Parsed {
    var out = Parsed{};
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| {
        n += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse {
                if (out.warning == null) out.warning = .{ .line = n, .message = "unterminated section header" };
                continue;
            };
            section = std.mem.trim(u8, line[1..end], " \t");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(section, "ugreen-link") and std.ascii.eqlIgnoreCase(key, "AllowExtendedKmKeys")) {
            if (parseBool(value)) |b| {
                out.config.allow_extended_km_keys = b;
            } else if (out.warning == null) {
                out.warning = .{ .line = n, .message = "AllowExtendedKmKeys must be 0 or 1; using 0" };
            }
        }
    }
    return out;
}

/// Path of the config file into `buf`, or null when neither XDG_CONFIG_HOME nor HOME is set.
pub fn path(buf: []u8) ?[]const u8 {
    if (std.posix.getenv("XDG_CONFIG_HOME")) |x| if (x.len > 0)
        return std.fmt.bufPrint(buf, "{s}/ugreen-link/config.ini", .{x}) catch null;
    const home = std.posix.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/ugreen-link/config.ini", .{home}) catch null;
}

/// Read and parse the config file. A missing file gives the defaults.
pub fn load(file_buf: []u8) Parsed {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const p = path(&pbuf) orelse return .{};
    const text = std.fs.cwd().readFile(p, file_buf) catch |e| return switch (e) {
        error.FileNotFound => .{},
        else => .{ .warning = .{ .line = 0, .message = "cannot read the config file; using defaults" } },
    };
    return parse(text);
}

const testing = std.testing;

test "AllowExtendedKmKeys: off by default, on only in [ugreen-link]" {
    try testing.expect(!parse("").config.allow_extended_km_keys);
    try testing.expect(!parse("BoundaryMode=0\nClipboardMode=1\nFileMode=1\nKmKey=1\n").config.allow_extended_km_keys);
    try testing.expect(parse("KmKey=1\n[ugreen-link]\nAllowExtendedKmKeys=1\n").config.allow_extended_km_keys);
    try testing.expect(parse("[ugreen-link]\r\n  allowextendedkmkeys = true \r\n").config.allow_extended_km_keys);
    // Top-level or other sections do not count.
    try testing.expect(!parse("AllowExtendedKmKeys=1\n").config.allow_extended_km_keys);
    try testing.expect(!parse("[other]\nAllowExtendedKmKeys=1\n").config.allow_extended_km_keys);
    // Comments and explicit 0.
    try testing.expect(!parse("[ugreen-link]\n# AllowExtendedKmKeys=1\nAllowExtendedKmKeys=0\n").config.allow_extended_km_keys);
}

test "bad values warn and stay off" {
    const p = parse("[ugreen-link]\nAllowExtendedKmKeys=maybe\n");
    try testing.expect(!p.config.allow_extended_km_keys);
    try testing.expectEqual(@as(usize, 2), p.warning.?.line);
}
