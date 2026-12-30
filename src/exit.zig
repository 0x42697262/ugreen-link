// SPDX-License-Identifier: GPL-3.0-or-later
//! The process exit codes. `ipc.ErrorCode`, `cli.Exit` and main's `ExitCode` take their numbers
//! from here.

pub const Code = enum(u8) {
    ok = 0,
    failed = 1,
    usage = 2,
    no_daemon = 3,
    no_device = 4,
    permission = 5,
    not_linked = 6,
    busy = 7,
    timeout = 8,
    refused = 9,
    canceled = 10,
    mismatch = 11,
    /// The config file cannot be used (a newer or broken version, invalid values).
    config = 12,
    /// The daemon took no connection or request, or sent no reply, within `timing.cli_reply_ms`.
    no_reply = 13,

    pub fn int(self: Code) u8 {
        return @intFromEnum(self);
    }
};

test "exit codes keep their numbers (docs/cli-spec.md)" {
    const std = @import("std");
    const want = [_]struct { Code, u8 }{
        .{ .ok, 0 },
        .{ .failed, 1 },
        .{ .usage, 2 },
        .{ .no_daemon, 3 },
        .{ .no_device, 4 },
        .{ .permission, 5 },
        .{ .not_linked, 6 },
        .{ .busy, 7 },
        .{ .timeout, 8 },
        .{ .refused, 9 },
        .{ .canceled, 10 },
        .{ .mismatch, 11 },
        .{ .config, 12 },
        .{ .no_reply, 13 },
    };
    for (want) |w| try std.testing.expectEqual(w[1], w[0].int());
    try std.testing.expectEqual(want.len, @typeInfo(Code).@"enum".fields.len);
}
