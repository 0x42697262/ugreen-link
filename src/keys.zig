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

// ---- lint: no string-literal comparisons in the application logic (guidelines 4.2) ----------

/// The application-logic files the lint reads (every file of the 4.2 refactor; the external
/// wire-format codecs and the vendor tables are not in it).
pub const app_files = [_][]const u8{
    "capture.zig",      "cli.zig",          "clipboard.zig",    "config.zig",
    "constants.zig",    "daemon.zig",       "env.zig",          "events.zig",
    "evdev.zig",        "exit.zig",         "file_reader.zig",  "file_writer.zig",
    "files.zig",        "ipc.zig",          "keys.zig",         "limits.zig",
    "main.zig",         "paths.zig",        "portal.zig",       "session.zig",
    "throttle.zig",     "timing.zig",       "transport.zig",
};

/// The Wayland clients (wire-format codecs, guidelines exception D-1): their wire numbers are
/// named tables in the modules, and their log lines and comparisons follow the same rules.
pub const wayland_files = [_][]const u8{ "hoverguard.zig", "wayland_clip.zig" };

/// The other external wire-format codecs (exception D-1) and the vendor protocol modules (E2):
/// named tables for their wire values; no string-literal comparisons either.
pub const codec_files = [_][]const u8{ "dbus.zig", "eis.zig", "image.zig", "localtime.zig" };
pub const vendor_files = [_][]const u8{ "bot.zig", "device.zig", "gate.zig", "hidout.zig", "keymap.zig", "packet.zig", "protocol.zig", "usbfs.zig" };

/// Comparisons whose arguments must not be string literals.
const compare_calls = [_][]const u8{
    "mem.eql(u8,",                  "mem.startsWith(u8,",           "mem.endsWith(u8,",
    "mem.indexOf(u8,",              "mem.indexOfPos(u8,",           "mem.lastIndexOf(u8,",
    "ascii.eqlIgnoreCase(",         "ascii.startsWithIgnoreCase(",  "ascii.endsWithIgnoreCase(",
    "ascii.indexOfIgnoreCase(",
};

/// A production line the lint lets through, and why. Matched by file and the whole trimmed line.
const Allowed = struct { file: []const u8, line: []const u8, why: []const u8 };

/// None today: every comparison of a domain value goes through an enum or a named constant. A
/// new entry needs a reason that a name would not make clearer.
const allowed_comparisons = [_]Allowed{};

pub const Finding = struct { line_no: usize, text: []const u8 };

/// The production lines of a source file: every line outside the top-level `test` blocks, up to
/// the `const testing = std.testing;` line that starts a file's test section.
pub const ProductionLines = struct {
    it: std.mem.SplitIterator(u8, .scalar),
    line_no: usize = 0,
    in_test: bool = false,

    pub fn init(src: []const u8) ProductionLines {
        return .{ .it = std.mem.splitScalar(u8, src, '\n') };
    }

    pub fn next(self: *ProductionLines) ?[]const u8 {
        while (self.it.next()) |line| {
            self.line_no += 1;
            if (std.mem.startsWith(u8, line, "const testing = std.testing;")) return null;
            if (self.in_test) {
                if (std.mem.eql(u8, line, "}")) self.in_test = false;
                continue;
            }
            if (std.mem.startsWith(u8, line, "test \"") or std.mem.startsWith(u8, line, "test {")) {
                self.in_test = !std.mem.endsWith(u8, line, "}");
                continue;
            }
            return line;
        }
        return null;
    }
};

/// The first line of `src`'s production code (`ProductionLines`) that compares against a string
/// literal and is not in `allowed`, or null.
fn literalComparison(file: []const u8, src: []const u8, allowed: []const Allowed) ?Finding {
    var lines = ProductionLines.init(src);
    while (lines.next()) |line| {
        if (!comparesLiteral(line)) continue;
        const t = std.mem.trim(u8, line, " \t");
        for (allowed) |a| {
            if (std.mem.eql(u8, a.file, file) and std.mem.eql(u8, a.line, t)) break;
        } else return .{ .line_no = lines.line_no, .text = t };
    }
    return null;
}

/// `line` calls one of `compare_calls` with a string literal as a direct argument. Text inside
/// string and character literals and after `//` is not code.
fn comparesLiteral(line: []const u8) bool {
    const t = std.mem.trimLeft(u8, line, " \t");
    if (std.mem.startsWith(u8, t, "\\\\")) return false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            '"', '\'' => i = literalEnd(line, i),
            '/' => if (i + 1 < line.len and line[i + 1] == '/') return false,
            else => for (compare_calls) |c| {
                if (std.mem.startsWith(u8, line[i..], c) and literalArgument(line, i + std.mem.indexOfScalar(u8, c, '(').?)) return true;
            },
        }
    }
    return false;
}

/// The index of the quote that closes the string or character literal opened at `start`.
pub fn literalEnd(line: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\') {
            i += 1;
        } else if (line[i] == line[start]) return i;
    }
    return line.len;
}

/// The call whose `(` is at `open` has a string literal among its direct arguments (on this line).
fn literalArgument(line: []const u8, open: usize) bool {
    var depth: usize = 0;
    var i = open;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return false;
            },
            '"' => {
                if (depth == 1) return true;
                i = literalEnd(line, i);
            },
            '\'' => i = literalEnd(line, i),
            else => {},
        }
    }
    return false;
}

test "the literal-comparison lint: what it catches and what it lets through" {
    const caught = [_][]const u8{
        "    if (std.mem.eql(u8, cmd, \"status\")) return;",
        "    if (std.mem.indexOf(u8, msg, \"sent no files\") != null) return 8;",
        "    return std.ascii.eqlIgnoreCase(n, \"KDE\") or x;",
        "    if (mem.startsWith(u8, a, \"-\") and b) {}",
        "    const x = f(y) and std.mem.eql(u8, z, \"a\\\"b\");",
    };
    for (caught) |l| try testing.expect(comparesLiteral(l));
    const fine = [_][]const u8{
        "    if (std.mem.eql(u8, cmd, name)) return;",
        "    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line, \" \\t\"), key)) {}",
        "    const needles = [_][]const u8{ \"mem.eql(u8,\", \"x\" };",
        "    // std.mem.eql(u8, a, \"b\") in a comment",
        "    \\\\ std.mem.eql(u8, a, \"b\") in a multiline string",
        "    if (std.mem.indexOfScalar(u8, s, '\"') != null and std.mem.eql(u8, a, b)) {}",
        "    log(\"see std.mem.eql(u8, a, \\\"b\\\")\");",
    };
    for (fine) |l| try testing.expect(!comparesLiteral(l));
    const src =
        \\fn f() void {
        \\    if (std.mem.eql(u8, a, "x")) {}
        \\}
        \\test "t" {
        \\    if (std.mem.eql(u8, a, "y")) {}
        \\}
        \\fn g() void {
        \\    if (std.mem.eql(u8, a, "z")) {}
        \\}
        \\const testing = std.testing;
        \\fn helper() void {
        \\    if (std.mem.eql(u8, a, "w")) {}
        \\}
    ;
    try testing.expectEqual(@as(usize, 2), literalComparison("a.zig", src, &.{}).?.line_no);
    const allow_x = [_]Allowed{.{ .file = "a.zig", .line = "if (std.mem.eql(u8, a, \"x\")) {}", .why = "test" }};
    try testing.expectEqual(@as(usize, 8), literalComparison("a.zig", src, &allow_x).?.line_no);
    try testing.expectEqual(@as(usize, 2), literalComparison("b.zig", src, &allow_x).?.line_no);
}

test "no string-literal comparisons in the application logic, the codecs and the vendor modules (guidelines 4.2; parse into an enum or name the value)" {
    const files = @import("lint_files").src_files;
    inline for (app_files ++ wayland_files ++ codec_files ++ vendor_files) |name| {
        // A file gone from src/ fails @embedFile; this also keeps the list in step with build.zig's.
        var found = false;
        for (files) |f| found = found or std.mem.eql(u8, f, name);
        try testing.expect(found);
        if (literalComparison(name, @embedFile(name), &allowed_comparisons)) |f| {
            std.debug.print("{s}:{d}: compares against a string literal (parse it into an enum, or name the value): {s}\n", .{ name, f.line_no, f.text });
            return error.TestUnexpectedResult;
        }
    }
    // Every allowed line is still there (a stale entry would hide nothing and mislead).
    inline for (allowed_comparisons) |a| try testing.expect(std.mem.indexOf(u8, @embedFile(a.file), a.line) != null);
}
