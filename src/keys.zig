// SPDX-License-Identifier: GPL-3.0-or-later
//! The command line's keys (docs/cli-spec.md sections 2 and 3): commands, subcommands, flags and
//! the fixed words they take, as closed enums. `main` and `cli` parse an argument once, where it
//! comes in, and branch on the enum (guidelines 4.2).

const std = @import("std");

/// The top-level commands (`ugreen-link <command>`).
pub const Command = enum {
    daemon,
    status,
    @"switch",
    hotkey,
    config,
    arrangement,
    mouse,
    clipboard,
    files,
    watch,
    stop,
    version,
    debug,

    pub fn parse(text: []const u8) ?Command {
        return std.meta.stringToEnum(Command, text);
    }

    /// Sent to the daemon over the control socket (`cli.run`); `daemon` and `debug` are main's.
    pub fn isClient(self: Command) bool {
        return self != .daemon and self != .debug;
    }
};

/// `ugreen-link debug <command>`.
pub const DebugCommand = enum { find, probe, state, flush, @"switch", kmkey, keys, hid };

/// `config get KEY | set KEY VALUE | path`, and `hotkey set KEY`.
pub const ConfigAction = enum { get, set, path };

/// `files <command>`: `policy` and `limit` edit the config file, the others go to the daemon.
pub const FilesCommand = enum { status, send, paste, cancel, auto, policy, limit };

/// `clipboard <command>`: `share` edits the config file, the others go to the daemon.
pub const ClipboardCommand = enum { status, share, send, recv };

/// `mouse <command>`: `on` and `off` are other names for `enable` and `disable`.
pub const MouseCommand = enum { status, enable, disable, on, off, hotkey };

/// The word after `files auto`.
pub const OnOff = enum { on, off };

/// The value of `daemon --device`: only `auto` in this version.
pub const DeviceChoice = enum { auto };

/// Every flag of every command. The spellings are in `flag_spellings`.
pub const Flag = enum {
    json,
    quiet,
    verbose,
    socket,
    config,
    version,
    help,
    foreground,
    wait,
    no_reattach,
    trace,
    trace_payloads,
    log_level,
    device,
    require_link,
    extended,
    no_wait,
    policy,
    text,
    stdin,
    force,
    events,
    arg,
    multi_key,
    buttons,
    wheel,
    mod,

    pub fn parse(arg: []const u8) ?Flag {
        return flag_map.get(arg);
    }
};

/// How each flag is typed; some have a short or a bare spelling too.
pub const flag_spellings = [_]struct { []const u8, Flag }{
    .{ "--json", .json },
    .{ "-q", .quiet },
    .{ "--quiet", .quiet },
    .{ "-v", .verbose },
    .{ "--verbose", .verbose },
    .{ "--socket", .socket },
    .{ "--config", .config },
    .{ "--version", .version },
    .{ "-h", .help },
    .{ "--help", .help },
    .{ "help", .help },
    .{ "--foreground", .foreground },
    .{ "--wait", .wait },
    .{ "--no-reattach", .no_reattach },
    .{ "--trace", .trace },
    .{ "--trace-payloads", .trace_payloads },
    .{ "--log-level", .log_level },
    .{ "--device", .device },
    .{ "--require-link", .require_link },
    .{ "--extended", .extended },
    .{ "--no-wait", .no_wait },
    .{ "--policy", .policy },
    .{ "--text", .text },
    .{ "--stdin", .stdin },
    .{ "--force", .force },
    .{ "--events", .events },
    .{ "--arg", .arg },
    .{ "--multi-key", .multi_key },
    .{ "--buttons", .buttons },
    .{ "--wheel", .wheel },
    .{ "--mod", .mod },
};

const flag_map = std.StaticStringMap(Flag).initComptime(flag_spellings);

/// Starts like a flag (`-x`, `--name`): not a positional argument such as a key name or a path.
pub fn looksLikeFlag(arg: []const u8) bool {
    return arg.len > 0 and arg[0] == flag_prefix;
}

/// The first character of every flag but the bare `help`.
pub const flag_prefix = '-';

/// Whether `flag` is among `args`.
pub fn hasFlag(args: []const []const u8, flag: Flag) bool {
    for (args) |a| if (Flag.parse(a) == flag) return true;
    return false;
}

/// The argument after the first `flag` in `args`, or null.
pub fn flagValue(args: []const []const u8, flag: Flag) ?[]const u8 {
    for (args, 0..) |a, i| if (Flag.parse(a) == flag and i + 1 < args.len) return args[i + 1];
    return null;
}

const testing = std.testing;

test "every flag has a spelling, and each spelling parses to its flag" {
    for (std.enums.values(Flag)) |f| {
        var n: usize = 0;
        for (flag_spellings) |s| n += @intFromBool(s[1] == f);
        try testing.expect(n > 0);
    }
    for (flag_spellings) |s| try testing.expectEqual(s[1], Flag.parse(s[0]).?);
    try testing.expectEqual(@as(?Flag, null), Flag.parse("--jsonx"));
    try testing.expectEqual(@as(?Flag, null), Flag.parse("json"));
}

test "client commands are all but daemon and debug" {
    try testing.expect(Command.parse("switch").?.isClient());
    try testing.expect(!Command.parse("daemon").?.isClient());
    try testing.expect(!Command.parse("debug").?.isClient());
    try testing.expectEqual(@as(?Command, null), Command.parse("frobnicate"));
    try testing.expect(hasFlag(&.{ "a", "--extended" }, .extended));
    try testing.expect(!hasFlag(&.{ "a", "--extended" }, .force));
    try testing.expectEqualStrings("x", flagValue(&.{ "--text", "x" }, .text).?);
    try testing.expectEqual(@as(?[]const u8, null), flagValue(&.{"--text"}, .text));
    try testing.expect(looksLikeFlag("-1") and looksLikeFlag("--x"));
    try testing.expect(!looksLikeFlag("") and !looksLikeFlag("L_ALT"));
}
