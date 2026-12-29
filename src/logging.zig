// SPDX-License-Identifier: GPL-3.0-or-later
//! Log levels (`LogLevel` in `[ugreen-link]`, `daemon --log-level`; docs/cli-spec.md 3.1 and
//! section 4) and the callback the modules log through. Every line carries its level; the daemon
//! writes a line to stderr only at the effective level or below, the trace file gets every line.

const std = @import("std");

pub const Level = enum(u2) {
    err,
    warn,
    info,
    debug,

    /// The default level (quiet: only problems).
    pub const default: Level = .warn;

    /// The name in the config file, the flag and the logs.
    pub fn name(self: Level) []const u8 {
        return switch (self) {
            .err => "error",
            .warn => "warn",
            .info => "info",
            .debug => "debug",
        };
    }

    /// A name, case-insensitive; null for anything else.
    pub fn parse(s: []const u8) ?Level {
        inline for (@typeInfo(Level).@"enum".fields) |f| {
            const l: Level = @enumFromInt(f.value);
            if (std.ascii.eqlIgnoreCase(s, l.name())) return l;
        }
        return null;
    }

    /// A line at this level is written when the effective level is `max`.
    pub fn enabled(self: Level, max: Level) bool {
        return @intFromEnum(self) <= @intFromEnum(max);
    }
};

/// A module's log callback: one message (without a newline) at its level.
pub const Fn = *const fn (ctx: ?*anyopaque, level: Level, msg: []const u8) void;

test "Level: names, parse, enabled" {
    const testing = std.testing;
    try testing.expectEqual(Level.err, Level.parse("ERROR").?);
    try testing.expectEqual(Level.warn, Level.parse("warn").?);
    try testing.expectEqual(Level.debug, Level.parse("Debug").?);
    try testing.expect(Level.parse("warning") == null);
    try testing.expect(Level.parse("err") == null);
    try testing.expectEqualStrings("error", Level.err.name());
    try testing.expect(Level.err.enabled(.warn));
    try testing.expect(Level.warn.enabled(.warn));
    try testing.expect(!Level.info.enabled(.warn));
    try testing.expect(!Level.debug.enabled(.info));
    try testing.expect(Level.debug.enabled(.debug));
    try testing.expectEqual(Level.warn, Level.default);
}
