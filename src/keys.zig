// SPDX-License-Identifier: GPL-3.0-or-later
//! The command line's keys: commands, subcommands, flags and the fixed words they take, as closed
//! enums.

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

// ---- lint: no string-literal comparisons in the code (guidelines 4.2) -----------------------

/// A file of src/ the lints skip, and why.
pub const Exclusion = struct { file: []const u8, why: []const u8 };

/// Every other file of src/ is linted: by the string-literal comparison lint here and by the
/// log-event lint (`events.zig`). A new entry needs a reason.
pub const lint_exclusions = [_]Exclusion{
    .{ .file = "bridge_sim.zig", .why = "the bridge simulator: test-only code (the tests and the daemon's test SimProvider drive it), not part of the program" },
};

fn excluded(comptime file: []const u8) bool {
    for (lint_exclusions) |e| if (std.mem.eql(u8, e.file, file)) return true;
    return false;
}

/// The linted files: `@import("lint_files").src_files` without `lint_exclusions`.
pub const linted_files = blk: {
    @setEvalBranchQuota(100_000);
    const all = @import("lint_files").src_files;
    var n: usize = 0;
    for (all) |f| n += @intFromBool(!excluded(f));
    if (n + lint_exclusions.len != all.len) @compileError("lint_exclusions names a file that is not in src/");
    var out: [n][]const u8 = undefined;
    var i: usize = 0;
    for (all) |f| if (!excluded(f)) {
        out[i] = f;
        i += 1;
    };
    const final = out;
    break :blk final;
};

/// Comparisons whose arguments must not be string literals, as `module.function` of std.
const compare_calls = [_][]const u8{
    "mem.eql",                    "mem.startsWith",           "mem.endsWith",
    "mem.indexOf",                "mem.indexOfPos",           "mem.lastIndexOf",
    "mem.indexOfAny",             "mem.indexOfAnyPos",        "mem.lastIndexOfAny",
    "mem.indexOfNone",            "mem.indexOfNonePos",       "mem.lastIndexOfNone",
    "mem.indexOfDiff",            "mem.order",                "mem.lessThan",
    "mem.containsAtLeast",        "mem.count",                "ascii.eqlIgnoreCase",
    "ascii.startsWithIgnoreCase", "ascii.endsWithIgnoreCase", "ascii.indexOfIgnoreCase",
    "ascii.indexOfIgnoreCasePos", "ascii.orderIgnoreCase",    "ascii.lessThanIgnoreCase",
};

/// The std modules of `compare_calls`: a file names them by these names only (`const m =
/// std.mem;` would hide `m.eql(u8, a, "x")`).
const compare_modules = [_][]const u8{ "mem", "ascii" };

/// A production line the lint lets through, and why. Matched by file and the whole trimmed line.
const Allowed = struct { file: []const u8, line: []const u8, why: []const u8 };

/// None today: every comparison of a domain value goes through an enum or a named constant. A
/// new entry needs a reason that a name would not make clearer.
const allowed_comparisons = [_]Allowed{};

pub const Finding = struct { line_no: usize, text: []const u8 };

/// The line that starts a file's test section: everything after it is tests and test helpers.
pub const test_section_start = "const testing = std.testing;";

/// The production lines of a source file: every line outside the top-level `test` blocks, up to
/// the `test_section_start` line. `initTests`: the lines after it, outside the `test` blocks
/// (the test helpers).
pub const ProductionLines = struct {
    it: std.mem.SplitIterator(u8, .scalar),
    line_no: usize = 0,
    in_test: bool = false,
    tests: bool = false,
    in_tests: bool = false,

    pub fn init(src: []const u8) ProductionLines {
        return .{ .it = std.mem.splitScalar(u8, src, '\n') };
    }

    pub fn initTests(src: []const u8) ProductionLines {
        return .{ .it = std.mem.splitScalar(u8, src, '\n'), .tests = true };
    }

    pub fn next(self: *ProductionLines) ?[]const u8 {
        while (self.it.next()) |line| {
            self.line_no += 1;
            if (std.mem.startsWith(u8, line, test_section_start)) {
                if (!self.tests) return null;
                self.in_tests = true;
                continue;
            }
            if (self.in_test) {
                if (std.mem.eql(u8, line, "}")) self.in_test = false;
                continue;
            }
            if (std.mem.startsWith(u8, line, "test \"") or std.mem.startsWith(u8, line, "test {")) {
                self.in_test = !std.mem.endsWith(u8, line, "}");
                continue;
            }
            if (self.tests != self.in_tests) continue;
            return line;
        }
        return null;
    }
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The nesting of functions `Code` follows (a method of a struct returned by a function is 2).
const max_fn_depth = 8;

/// The production code of a source file (`ProductionLines`) as the lints read it: comments
/// dropped; the text of every string literal dropped (`""`; an `@import` path is kept); a
/// character literal read as `0`; a multiline string line read as `""`; whitespace dropped but
/// one space between two words. So a call reads the same however it is spaced or split across
/// lines.
pub const Code = struct {
    src: []const u8,
    text: []const u8,
    /// The source line (1-based) of each byte of `text`.
    line_of: []const u32,
    /// The function around each source line (index: line number - 1), or "".
    fn_of: []const []const u8,

    pub fn init(gpa: std.mem.Allocator, src: []const u8) !Code {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        var line_of: std.ArrayList(u32) = .empty;
        defer line_of.deinit(gpa);
        const fn_of = try gpa.alloc([]const u8, std.mem.count(u8, src, "\n") + 1);
        errdefer gpa.free(fn_of);
        @memset(fn_of, "");
        var stack: [max_fn_depth]struct { name: []const u8, indent: usize } = undefined;
        var depth: usize = 0;
        var space = false;
        var lines = ProductionLines.init(src);
        while (lines.next()) |raw| {
            const n: u32 = @intCast(lines.line_no);
            const t = std.mem.trimLeft(u8, raw, " \t");
            const indent = raw.len - t.len;
            const last = std.mem.trimRight(u8, t, " \t");
            if (fnName(t)) |name| if (!std.mem.endsWith(u8, last, ";") and !std.mem.endsWith(u8, last, "}") and depth < stack.len) {
                stack[depth] = .{ .name = name, .indent = indent };
                depth += 1;
            };
            if (depth > 0) fn_of[n - 1] = stack[depth - 1].name;
            if (depth > 0 and std.mem.eql(u8, last, "}") and stack[depth - 1].indent == indent) depth -= 1;
            const line = if (std.mem.startsWith(u8, t, "\\\\")) "\"\"" else raw;
            var i: usize = 0;
            while (i < line.len) : (i += 1) {
                const c = line[i];
                if (c == ' ' or c == '\t') {
                    space = true;
                    continue;
                }
                if (c == '/' and i + 1 < line.len and line[i + 1] == '/') break;
                var tok = line[i .. i + 1];
                if (c == '"' or c == '\'') {
                    const end = @min(literalEnd(line, i), line.len - 1);
                    tok = if (c == '\'') "0" else if (std.mem.endsWith(u8, text.items, "@import(")) line[i .. end + 1] else "\"\"";
                    i = end;
                }
                if (space and text.items.len > 0 and isWord(text.items[text.items.len - 1]) and isWord(tok[0])) {
                    try text.append(gpa, ' ');
                    try line_of.append(gpa, n);
                }
                space = false;
                try text.appendSlice(gpa, tok);
                try line_of.appendNTimes(gpa, n, tok.len);
            }
            space = true;
        }
        const text_owned = try text.toOwnedSlice(gpa);
        errdefer gpa.free(text_owned);
        return .{ .src = src, .text = text_owned, .line_of = try line_of.toOwnedSlice(gpa), .fn_of = fn_of };
    }

    pub fn deinit(self: Code, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.line_of);
        gpa.free(self.fn_of);
    }

    /// The finding at byte `at` of `text`: its source line, trimmed.
    pub fn finding(self: Code, at: usize) Finding {
        const n = self.line_of[at];
        var it = std.mem.splitScalar(u8, self.src, '\n');
        var i: usize = 1;
        while (i < n) : (i += 1) _ = it.next();
        return .{ .line_no = n, .text = std.mem.trim(u8, it.next() orelse "", " \t") };
    }

    /// The function around byte `at` of `text`, or "".
    pub fn fnAt(self: Code, at: usize) []const u8 {
        return self.fn_of[self.line_of[at] - 1];
    }
};

/// The name of the function a (trimmed) line declares, or null.
fn fnName(t: []const u8) ?[]const u8 {
    var s = t;
    for ([_][]const u8{ "pub ", "export ", "inline " }) |p| {
        if (std.mem.startsWith(u8, s, p)) s = s[p.len..];
    }
    if (!std.mem.startsWith(u8, s, "fn ")) return null;
    s = s["fn ".len..];
    const end = std.mem.indexOfScalar(u8, s, '(') orelse return null;
    return s[0..end];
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

/// `name` stands at byte `at` of `text` as a whole word (the bytes around it are no word bytes).
pub fn wordAt(text: []const u8, at: usize, name: []const u8) bool {
    if (!std.mem.startsWith(u8, text[at..], name)) return false;
    if (at > 0 and isWord(text[at - 1]) and isWord(name[0])) return false;
    const end = at + name.len;
    return end == text.len or !isWord(text[end]) or !isWord(name[name.len - 1]);
}

/// The call whose `(` is at `open` in `Code.text` has a string literal among its direct
/// arguments (`opens` raise the depth: `(` alone, or `([{` to skip literals inside tuples).
pub fn literalArgument(text: []const u8, open: usize, comptime opens: []const u8) bool {
    var depth: usize = 0;
    var i = open;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (std.mem.indexOfScalar(u8, opens, c) != null) {
            depth += 1;
        } else if (c == ')' or (opens.len > 1 and (c == ']' or c == '}'))) {
            depth -= 1;
            if (depth == 0) return false;
        } else if (c == '"') {
            if (depth == 1 and !std.mem.endsWith(u8, text[0..i], "@import(")) return true;
            i = literalEnd(text, i);
        }
    }
    return false;
}

/// The first place in `code` that compares against a string literal (a `compare_calls` call
/// with a literal argument), names a comparison without calling it (an alias, a function
/// pointer), or names a `compare_modules` module by another name; null if none, or if its line
/// is in `allowed`.
fn literalComparison(file: []const u8, code: Code, allowed: []const Allowed) ?Finding {
    const text = code.text;
    for (0..text.len) |i| {
        switch (text[i]) {
            'm', 'a', '=' => {},
            else => continue,
        }
        const hit = blk: {
            for (compare_calls) |c| {
                if (!wordAt(text, i, c)) continue;
                const end = i + c.len;
                if (end == text.len or text[end] != '(') break :blk true;
                if (literalArgument(text, end, "(")) break :blk true;
            }
            for (compare_modules) |m| {
                for ([_][]const u8{ "=std.", "=@import(\"std\")." }) |pre| {
                    if (!std.mem.startsWith(u8, text[i..], pre) or !std.mem.startsWith(u8, text[i + pre.len ..], m)) continue;
                    const end = i + pre.len + m.len;
                    if (end == text.len or text[end] != ';') continue;
                    var s = i;
                    while (s > 0 and isWord(text[s - 1])) s -= 1;
                    if (!std.mem.eql(u8, text[s..i], m)) break :blk true;
                }
            }
            break :blk false;
        };
        if (!hit) continue;
        const f = code.finding(i);
        for (allowed) |a| {
            if (std.mem.eql(u8, a.file, file) and std.mem.eql(u8, a.line, f.text)) break;
        } else return f;
    }
    return null;
}

fn expectComparison(want: ?usize, src: []const u8) !void {
    const code = try Code.init(testing.allocator, src);
    defer code.deinit(testing.allocator);
    const f = literalComparison("a.zig", code, &.{});
    if ((want == null) != (f == null) or (f != null and f.?.line_no != want.?)) {
        std.debug.print("want {?d}, got {?d} for:\n{s}\n", .{ want, if (f) |x| x.line_no else null, src });
        return error.TestUnexpectedResult;
    }
}

test "the literal-comparison lint: what it catches and what it lets through" {
    const caught = [_][]const u8{
        "    if (std.mem.eql(u8, cmd, \"status\")) return;",
        "    if (std.mem.indexOf(u8, msg, \"sent no files\") != null) return 8;",
        "    return std.ascii.eqlIgnoreCase(n, \"KDE\") or x;",
        "    if (mem.startsWith(u8, a, \"-\") and b) {}",
        "    const x = f(y) and std.mem.eql(u8, z, \"a\\\"b\");",
        // Spaced or split across lines.
        "    if (std.mem.eql (u8 , cmd , \"status\")) return;",
        "    if (std . mem . eql(u8, cmd, \"status\")) return;",
        "    if (std.mem.eql(\n        u8,\n        cmd,\n        \"status\",\n    )) return;",
        "    if (std.mem.eql(u8, cmd,\n        \\\\status\n    )) return;",
        "    if (std.mem.eql(u8, cmd, if (x) \"a\" else b)) return;",
        // The other comparisons.
        "    _ = std.mem.indexOfAny(u8, t, \"\\r\\n\");",
        "    _ = std.mem.order(u8, a, \"b\");",
        "    _ = std.mem.containsAtLeast(u8, a, 2, \"b\");",
        "    _ = std.mem.count(u8, a, \"b\");",
        "    _ = std.mem.lastIndexOfAny(u8, a, \"b\");",
        "    _ = std.ascii.orderIgnoreCase(a, \"b\");",
        // A comparison under another name, or as a value.
        "const eql = std.mem.eql;",
        "    const starts = mem.startsWith;",
        "    _ = f(std.mem.eql, a, b);",
        "const m = std.mem;",
        "const text = @import(\"std\").ascii;",
    };
    for (caught) |l| expectComparison(1, l) catch |e| return e;
    const fine = [_][]const u8{
        "    if (std.mem.eql(u8, cmd, name)) return;",
        "    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line, \" \\t\"), key)) {}",
        "    const needles = [_][]const u8{ \"mem.eql(u8,\", \"x\" };",
        "    // std.mem.eql(u8, a, \"b\") in a comment",
        "    \\\\ std.mem.eql(u8, a, \"b\") in a multiline string",
        "    if (std.mem.indexOfScalar(u8, s, '\"') != null and std.mem.eql(u8, a, b)) {}",
        "    log(\"see std.mem.eql(u8, a, \\\"b\\\")\");",
        "const mem = std.mem;",
        "const ascii = std.ascii;",
        "    _ = std.mem.eqlx(u8, a, \"b\");",
        "    _ = std.mem.orderZ(u8, a, \"b\");",
        "    _ = mymem.eql(u8, a, \"b\");",
        "const x = @import(\"x.zig\"); fn f() bool { return std.mem.eql(u8, a, @import(\"y.zig\").name); }",
    };
    for (fine) |l| expectComparison(null, l) catch |e| return e;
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
    const code = try Code.init(testing.allocator, src);
    defer code.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), literalComparison("a.zig", code, &.{}).?.line_no);
    const allow_x = [_]Allowed{.{ .file = "a.zig", .line = "if (std.mem.eql(u8, a, \"x\")) {}", .why = "test" }};
    try testing.expectEqual(@as(usize, 8), literalComparison("a.zig", code, &allow_x).?.line_no);
    try testing.expectEqual(@as(usize, 2), literalComparison("b.zig", code, &allow_x).?.line_no);
}

test "Code: the function around each line" {
    const src =
        \\const S = struct {
        \\    pub fn a(x: u8) void {
        \\        _ = x;
        \\    }
        \\    fn b(
        \\        y: u8,
        \\    ) void {
        \\        _ = y;
        \\    }
        \\    extern fn c() void;
        \\    fn d() void {}
        \\};
    ;
    const code = try Code.init(testing.allocator, src);
    defer code.deinit(testing.allocator);
    const want = [_][]const u8{ "", "a", "a", "a", "b", "b", "b", "b", "b", "", "", "" };
    for (want, code.fn_of) |w, got| try testing.expectEqualStrings(w, got);
}

test "lint_exclusions: every entry is a file of src/, with a reason" {
    const files = @import("lint_files").src_files;
    for (lint_exclusions) |e| {
        try testing.expect(e.why.len > 0);
        for (files) |f| {
            if (std.mem.eql(u8, f, e.file)) break;
        } else return error.TestUnexpectedResult;
    }
    try testing.expectEqual(files.len, linted_files.len + lint_exclusions.len);
}

test "no string-literal comparisons in any linted file (guidelines 4.2; parse into an enum or name the value)" {
    inline for (linted_files) |name| {
        const code = try Code.init(testing.allocator, @embedFile(name));
        defer code.deinit(testing.allocator);
        if (literalComparison(name, code, &allowed_comparisons)) |f| {
            std.debug.print("{s}:{d}: compares against a string literal (parse it into an enum, or name the value): {s}\n", .{ name, f.line_no, f.text });
            return error.TestUnexpectedResult;
        }
    }
    // Every allowed line is still there (a stale entry would hide nothing and mislead).
    inline for (allowed_comparisons) |a| try testing.expect(std.mem.indexOf(u8, @embedFile(a.file), a.line) != null);
}

// ---- lint: no production code in a test section -------------------------------------------

/// A source file: its name in src/ and its text.
pub const Source = struct { name: []const u8, src: []const u8 };

fn sources(comptime names: []const []const u8) [names.len]Source {
    var out: [names.len]Source = undefined;
    for (names, 0..) |n, i| out[i] = .{ .name = n, .src = @embedFile(n) };
    return out;
}

/// The name a top-level line declares (`fn`, `const`, `var`), or null.
fn declName(line: []const u8) ?[]const u8 {
    var s = line;
    for ([_][]const u8{ "pub ", "export ", "extern ", "inline ", "threadlocal " }) |p| {
        if (std.mem.startsWith(u8, s, p)) s = s[p.len..];
    }
    for ([_][]const u8{ "fn ", "const ", "var " }) |k| {
        if (!std.mem.startsWith(u8, s, k)) continue;
        s = s[k.len..];
        var e: usize = 0;
        while (e < s.len and isWord(s[e])) e += 1;
        return if (e > 0) s[0..e] else null;
    }
    return null;
}

fn stem(file: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, file, ".zig")) file[0 .. file.len - ".zig".len] else file;
}

/// The library root's import name (main.zig's `@import("ugreen")`) and its file.
const root_imports = [_][]const u8{ "ugreen", "root.zig" };

/// A name a file gives to another file of src/ (`const name = @import("file.zig");`, or
/// `const name = ugreen.file;` through the library root).
const Alias = struct { name: []const u8, file: []const u8, root: bool };

/// The aliases `text` (`Code.text`) declares.
fn aliases(gpa: std.mem.Allocator, text: []const u8) !std.ArrayList(Alias) {
    var out: std.ArrayList(Alias) = .empty;
    errdefer out.deinit(gpa);
    const import = "=@import(\"";
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, import)) |i| : (at = i + 1) {
        const path_start = i + import.len;
        const path_end = std.mem.indexOfScalarPos(u8, text, path_start, '"') orelse break;
        const path = text[path_start..path_end];
        var s = i;
        while (s > 0 and isWord(text[s - 1])) s -= 1;
        var root = false;
        for (root_imports) |r| root = root or std.mem.eql(u8, r, path);
        try out.append(gpa, .{ .name = text[s..i], .file = stem(path), .root = root });
    }
    // `const name = R.file;` with R a root alias.
    const n_imports = out.items.len;
    for (0..n_imports) |k| {
        const r = out.items[k];
        if (!r.root) continue;
        at = 0;
        while (std.mem.indexOfPos(u8, text, at, r.name)) |i| : (at = i + 1) {
            if (i == 0 or text[i - 1] != '=' or !wordAt(text, i, r.name)) continue;
            const dot = i + r.name.len;
            if (dot >= text.len or text[dot] != '.') continue;
            var e = dot + 1;
            while (e < text.len and isWord(text[e])) e += 1;
            if (e >= text.len or text[e] != ';') continue;
            var s = i - 1;
            while (s > 0 and isWord(text[s - 1])) s -= 1;
            try out.append(gpa, .{ .name = text[s .. i - 1], .file = text[dot + 1 .. e], .root = false });
        }
    }
    return out;
}

/// The file (stem) whose declaration the word at `text[start..end]` names: its own file
/// (`own`) when unqualified, another through an alias (`alias.name`, `ugreen.file.name`,
/// `@import("file.zig").name`); null for a field, an enum literal or a builtin.
fn declFile(text: []const u8, start: usize, end: usize, own: []const u8, as: []const Alias) ?[]const u8 {
    if (start > 0 and text[start - 1] == '@') return null;
    const range = start >= 2 and text[start - 1] == '.' and text[start - 2] == '.';
    if (start == 0 or text[start - 1] != '.' or range) {
        // `name:` declares a field (a parameter or a local could not shadow the declaration).
        if (end < text.len and text[end] == ':') return null;
        return own;
    }
    const q_end = start - 1;
    if (q_end > 0 and text[q_end - 1] == ')') {
        const close = "\")";
        if (!std.mem.endsWith(u8, text[0..q_end], close)) return null;
        const open = std.mem.lastIndexOf(u8, text[0 .. q_end - close.len], "@import(\"") orelse return null;
        return stem(text[open + "@import(\"".len .. q_end - close.len]);
    }
    var qs = q_end;
    while (qs > 0 and isWord(text[qs - 1])) qs -= 1;
    const q = text[qs..q_end];
    if (q.len == 0) return null;
    if (qs > 0 and text[qs - 1] == '.') {
        var rs = qs - 1;
        while (rs > 0 and isWord(text[rs - 1])) rs -= 1;
        if (rs > 0 and text[rs - 1] == '.') return null;
        for (as) |a| if (a.root and std.mem.eql(u8, a.name, text[rs .. qs - 1])) return q;
        return null;
    }
    for (as) |a| if (!a.root and std.mem.eql(u8, a.name, q)) return a.file;
    return null;
}

/// A top-level declaration of a test section (`file`, `decl`) that production code uses
/// (`user`, `at`).
pub const TestSectionUse = struct { file: []const u8, decl: []const u8, user: []const u8, at: Finding };

/// The first use, in the production code of a file of `users`, of a top-level declaration in
/// the test section of a file of `all` (after its `test_section_start` line, outside `test`
/// blocks), or null. Such a declaration is production code that both lints skip.
fn testSectionUse(gpa: std.mem.Allocator, all: []const Source, users: []const Source) !?TestSectionUse {
    const late = try gpa.alloc(std.StringHashMapUnmanaged(void), all.len);
    @memset(late, .empty);
    defer {
        for (late) |*m| m.deinit(gpa);
        gpa.free(late);
    }
    for (all, late) |f, *m| {
        var lines = ProductionLines.initTests(f.src);
        while (lines.next()) |l| if (declName(l)) |n| try m.put(gpa, n, {});
    }
    for (users) |u| {
        const code = try Code.init(gpa, u.src);
        defer code.deinit(gpa);
        var as = try aliases(gpa, code.text);
        defer as.deinit(gpa);
        const t = code.text;
        var i: usize = 0;
        while (i < t.len) {
            if (t[i] == '"') {
                i = literalEnd(t, i) + 1;
                continue;
            }
            if (!isWord(t[i]) or std.ascii.isDigit(t[i])) {
                i += 1;
                continue;
            }
            var e = i;
            while (e < t.len and isWord(t[e])) e += 1;
            defer i = e;
            const file = declFile(t, i, e, stem(u.name), as.items) orelse continue;
            for (all, late) |f, m| {
                if (!std.mem.eql(u8, stem(f.name), file) or !m.contains(t[i..e])) continue;
                return .{ .file = f.name, .decl = m.getKey(t[i..e]).?, .user = u.name, .at = code.finding(i) };
            }
        }
    }
    return null;
}

fn expectTestSectionUse(want: ?usize, user: []const u8) !void {
    const b =
        \\const std = @import("std");
        \\pub fn early() void {}
        \\const testing = std.testing;
        \\pub fn late() void {}
        \\test "t" {}
    ;
    const all = [_]Source{ .{ .name = "a.zig", .src = user }, .{ .name = "b.zig", .src = b } };
    const got = try testSectionUse(testing.allocator, &all, all[0..1]);
    if ((want == null) != (got == null) or (got != null and got.?.at.line_no != want.?)) {
        std.debug.print("want {?d}, got {?d} for:\n{s}\n", .{ want, if (got) |x| x.at.line_no else null, user });
        return error.TestUnexpectedResult;
    }
}

test "the test-section rule: production code may not use a declaration after `const testing`" {
    // A production function after the `const testing` line, used by production code: a hit.
    try expectTestSectionUse(3,
        \\const std = @import("std");
        \\pub fn run() void {
        \\    helper();
        \\}
        \\const testing = std.testing;
        \\fn helper() void {}
    );
    // The same function used by tests only: no hit.
    try expectTestSectionUse(null,
        \\const std = @import("std");
        \\pub fn run() void {}
        \\test "t" {
        \\    helper();
        \\}
        \\const testing = std.testing;
        \\fn helper() void {}
        \\test "u" {
        \\    helper();
        \\}
    );
    // Another file's test section, by every way of naming it.
    const caught = [_][]const u8{
        "const b = @import(\"b.zig\");\nfn f() void {\n    b.late();\n}",
        "const ugreen = @import(\"ugreen\");\nfn f() void {\n    ugreen.b.late();\n}",
        "const ugreen = @import(\"ugreen\");\nconst bb = ugreen.b;\nfn f() void {\n    bb.late();\n}",
        "const x = 1;\nfn f() void {\n    @import(\"b.zig\").late();\n}",
        "const b = @import(\"b.zig\");\nfn f() void {\n    b\n        .late();\n}",
    };
    for (caught, [_]usize{ 3, 3, 4, 3, 4 }) |src, line| try expectTestSectionUse(line, src);
    const fine = [_][]const u8{
        "const b = @import(\"b.zig\");\nfn f() void {\n    b.early();\n}",
        "const b = @import(\"b.zig\");\nfn f() void {\n    self.late();\n    _ = .late;\n    _ = \"late\"; // late()\n}",
        "const S = struct {\n    late: u8,\n};",
        "const std = @import(\"std\");\nconst testing = std.testing;\nfn helper() void {\n    b.late();\n}",
    };
    for (fine) |src| try expectTestSectionUse(null, src);
}

test "no production code uses a declaration of a test section (both lints skip the test sections)" {
    const all = comptime sources(@import("lint_files").src_files);
    const users = comptime sources(&linted_files);
    if (try testSectionUse(testing.allocator, &all, &users)) |u| {
        std.debug.print("{s}:{d}: production code uses {s}, which sits after `" ++ test_section_start ++ "` in {s}: move it above that line: {s}\n", .{ u.user, u.at.line_no, u.decl, u.file, u.at.text });
        return error.TestUnexpectedResult;
    }
}

/// A comment the code may not carry (guidelines 4.1): `plain` is a `//` comment that is no doc
/// comment, `private_doc` a `///` on a declaration without `pub`. In any `///` block:
/// `review_id` a gate or review ID, `address` a vendor address, `doc_link` a link to the docs,
/// `long_doc` more than `max_doc_lines` lines.
pub const CommentFinding = struct {
    line_no: usize,
    text: []const u8,
    kind: enum { plain, private_doc, review_id, address, doc_link, long_doc },
};

/// The longest `///` block on one declaration or field: a contract, not an explanation.
const max_doc_lines = 4;

/// Texts that mark a vendor address (`@0x8b37`, `app:0x100003c20`).
const address_marks = [_][]const u8{ "@0x", "app:0x" };

/// The docs folder and the extension of a doc file (as a whole word: `.mdx` is none).
const docs_dir = "docs/";
const doc_extension = ".md";

/// Whether `t` links to the docs.
fn hasDocLink(t: []const u8) bool {
    if (std.mem.indexOf(u8, t, docs_dir) != null) return true;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, t, at, doc_extension)) |i| {
        const end = i + doc_extension.len;
        if (end == t.len or !isWord(t[end])) return true;
        at = end;
    }
    return false;
}

/// The length of a gate or review ID at the start of `s`, or null: one or two capitals, digits,
/// `-`, an optional capital and digits (`F-7`, `C2-5`, `G3-C1`, `FS-025`), or a gate round
/// (`P3 r2`). Three capitals (`UTF-8`) are no ID: the third is neither a digit nor `-`.
fn reviewIdLen(s: []const u8) ?usize {
    var j: usize = 0;
    while (j < s.len and j < 2 and std.ascii.isUpper(s[j])) j += 1;
    if (j == 0) return null;
    const letters = j;
    while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
    const digits = j - letters;
    if (j + 1 < s.len and s[j] == ' ' and s[j + 1] == 'r' and s[0] == 'P' and letters == 1 and digits > 0) {
        j += 2;
        const r = j;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        return if (j > r) j else null;
    }
    if (j == s.len or s[j] != '-') return null;
    j += 1;
    if (j < s.len and std.ascii.isUpper(s[j])) j += 1;
    const d = j;
    while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
    return if (j > d) j else null;
}

/// Whether `t` holds a gate or review ID as a whole word.
fn hasReviewId(t: []const u8) bool {
    for (0..t.len) |i| {
        if (i > 0 and isWord(t[i - 1])) continue;
        const n = reviewIdLen(t[i..]) orelse continue;
        if (i + n == t.len or !isWord(t[i + n])) return true;
    }
    return false;
}

/// What a `///` line may not say, or null.
fn docProblem(t: []const u8) ?@FieldType(CommentFinding, "kind") {
    if (hasReviewId(t)) return .review_id;
    for (address_marks) |m| if (std.mem.indexOf(u8, t, m) != null) return .address;
    if (hasDocLink(t)) return .doc_link;
    return null;
}

/// The comments that may stay: the license line and the formatter's switches.
const allowed_comments = [_][]const u8{ "// SPDX-License-Identifier: ", "// zig fmt: off", "// zig fmt: on" };

/// The first index of `//` outside string and character literals, or null.
fn commentStart(line: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            '"', '\'' => i = literalEnd(line, i),
            '/' => if (i + 1 < line.len and line[i + 1] == '/') return i,
            else => {},
        }
    }
    return null;
}

/// The declaration keywords a private `///` may not document (a `pub` one may).
const private_decl_starts = [_][]const u8{ "fn ", "const ", "var ", "inline fn ", "noinline fn ", "extern ", "export ", "threadlocal " };

/// The first explanatory comment in the production lines of `src`.
pub fn explanatoryComment(src: []const u8) ?CommentFinding {
    var lines = ProductionLines.init(src);
    var doc_at: ?CommentFinding = null;
    var doc_lines: usize = 0;
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, t, "\\\\")) {
            doc_at = null;
            continue;
        }
        if (std.mem.startsWith(u8, t, "///") and !std.mem.startsWith(u8, t, "////")) {
            if (doc_at == null) {
                doc_at = .{ .line_no = lines.line_no, .text = t, .kind = .private_doc };
                doc_lines = 0;
            }
            doc_lines += 1;
            if (doc_lines > max_doc_lines) return .{ .line_no = doc_at.?.line_no, .text = doc_at.?.text, .kind = .long_doc };
            if (docProblem(t)) |k| return .{ .line_no = lines.line_no, .text = t, .kind = k };
            continue;
        }
        if (t.len == 0) continue;
        if (std.mem.startsWith(u8, t, "//!")) continue;
        if (commentStart(line)) |at| {
            const c = line[at..];
            for (allowed_comments) |a| {
                if (std.mem.startsWith(u8, c, a)) break;
            } else return .{ .line_no = lines.line_no, .text = t, .kind = .plain };
        }
        if (doc_at) |d| {
            doc_at = null;
            for (private_decl_starts) |s| if (std.mem.startsWith(u8, t, s)) return d;
        }
    }
    return null;
}

fn expectComment(want: ?usize, src: []const u8) !void {
    const got = explanatoryComment(src);
    if (want) |w| {
        try testing.expect(got != null);
        try testing.expectEqual(w, got.?.line_no);
    } else try testing.expect(got == null);
}

test "the comment lint: what it catches and what it lets through" {
    // Caught: a full-line comment, a trailing one, a doc comment on a private declaration.
    try expectComment(2, "const a = 1;\n// why\nconst b = 2;\n");
    try expectComment(1, "const a = 1; // why\n");
    try expectComment(1, "/// what\nfn f() void {}\n");
    try expectComment(2, "pub const S = struct {\n    /// what\n    const inner = 1;\n};\n");
    // Fine: the license line, docs on pub declarations and fields, module docs, `//` in strings,
    // multiline strings, comments in tests and in the test section.
    try expectComment(null, "// SPDX-License-Identifier: GPL-3.0-or-later\n//! module\n/// what\npub fn f() void {}\n");
    try expectComment(null, "pub const S = struct {\n    /// a field\n    x: u8,\n};\n");
    try expectComment(null, "const url = \"http://x\";\nconst c = '/';\nconst m =\n    \\\\// text\n;\n");
    try expectComment(null, "test \"t\" {\n    // fine here\n}\nconst testing = std.testing;\n// fine here too\n");
}

fn expectCommentKind(want: @FieldType(CommentFinding, "kind"), line: usize, src: []const u8) !void {
    const got = explanatoryComment(src) orelse {
        std.debug.print("want {s} at {d}, got nothing for:\n{s}\n", .{ @tagName(want), line, src });
        return error.TestUnexpectedResult;
    };
    if (got.kind != want or got.line_no != line) {
        std.debug.print("want {s} at {d}, got {s} at {d} for:\n{s}\n", .{ @tagName(want), line, @tagName(got.kind), got.line_no, src });
        return error.TestUnexpectedResult;
    }
}

test "the comment lint: a private doc comment is caught across blank lines" {
    try expectCommentKind(.private_doc, 1, "/// what\n\nfn f() void {}\n");
    try expectCommentKind(.private_doc, 2, "const a = 1;\n/// what\n\n\nconst b = 2;\n");
    try expectComment(null, "/// what\n\npub fn f() void {}\n");
}

test "the comment lint: a pub doc comment says what, briefly, without IDs, addresses or doc links" {
    // Gate and review IDs, in every form, as a whole word.
    const ids = [_][]const u8{ "F-7", "C2-5", "G3-C1", "FS-025", "W2-8", "G6-T1", "HR-1", "P3 r2", "(C-1)" };
    for (ids) |id| {
        var buf: [96]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "/// what\n/// see {s}.\npub fn f() void {{}}\n", .{id});
        try expectCommentKind(.review_id, 2, src);
    }
    try expectCommentKind(.review_id, 2, "pub const S = struct {\n    /// a field (gate finding F-7)\n    x: u8,\n};\n");
    // Vendor addresses and doc links.
    try expectCommentKind(.address, 1, "/// The app waits (`InitSlotCmd` @0x8b37).\npub fn f() void {}\n");
    try expectCommentKind(.address, 1, "/// Like `checkStatus` app:0x1000042d5.\npub fn f() void {}\n");
    try expectCommentKind(.doc_link, 1, "/// See docs/safety.md.\npub fn f() void {}\n");
    try expectCommentKind(.doc_link, 1, "/// See [safety](safety.md).\npub fn f() void {}\n");
    // More than four lines on one declaration, blank lines not counted; four are fine.
    try expectCommentKind(.long_doc, 1, "/// a\n/// b\n/// c\n/// d\n/// e\npub fn f() void {}\n");
    try expectCommentKind(.long_doc, 2, "pub const S = struct {\n    /// a\n    /// b\n\n    /// c\n    /// d\n    /// e\n    x: u8,\n};\n");
    try expectComment(null, "/// a\n/// b\n/// c\n/// d\npub fn f() void {}\n/// a\n/// b\n/// c\n/// d\npub fn g() void {}\n");
    // No false hits: words that only look like IDs, numbers and plain hex.
    const fine = [_][]const u8{
        "/// UTF-8 text, UTF-16LE on the wire.\npub fn f() void {}\n",
        "/// Keys F1..F12, a 2-key rollover, x86-64, 0x88 packets, IPv4.\npub fn f() void {}\n",
        "/// The P3 build, ABC-1, AB-x, A-, -1.\npub fn f() void {}\n",
        "/// A path like /tmp/x.mdx or a.md5 sum.\npub fn f() void {}\n",
    };
    for (fine) |src| try expectComment(null, src);
}

test "no explanatory comments in production code (guidelines 4.1; the why lives in docs/)" {
    inline for (@import("lint_files").src_files) |name| {
        if (explanatoryComment(@embedFile(name))) |f| {
            std.debug.print("{s}:{d}: {s} (move the why to docs/ and delete it): {s}\n", .{ name, f.line_no, @tagName(f.kind), f.text });
            return error.TestUnexpectedResult;
        }
    }
}

// ---- No nested conditional expressions (AGENTS.md "Style"; docs/lints.md)

const Ast = std.zig.Ast;

fn isBlock(tree: *const Ast, node: Ast.Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .block, .block_two, .block_semicolon, .block_two_semicolon => true,
        else => false,
    };
}

fn ungrouped(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    var n = node;
    while (tree.nodeTag(n) == .grouped_expression) n = tree.nodeData(n).node_and_token[0];
    return n;
}

/// An `if` with an `else` whose then branch is not a block: a conditional expression (a value,
/// or a one-line statement shaped like one).
fn conditionalExpr(tree: *const Ast, node: Ast.Node.Index) bool {
    const f = tree.fullIf(ungrouped(tree, node)) orelse return false;
    if (f.ast.else_expr == .none) return false;
    return !isBlock(tree, f.ast.then_expr);
}

/// The 1-based line of every conditional expression nested in another one in the production code
/// of `src`: an `if … else` expression whose then or else branch is an `if … else` expression,
/// and a `switch` prong whose value is an `if … else` expression.
pub fn nestedConditionals(gpa: std.mem.Allocator, src: [:0]const u8, out: *std.ArrayList(usize)) !void {
    var tree = try Ast.parse(gpa, src, .zig);
    defer tree.deinit(gpa);
    const prod_end = if (std.mem.indexOf(u8, src, "\n" ++ test_section_start)) |i| i else src.len;
    var tests: std.ArrayList([2]usize) = .empty;
    defer tests.deinit(gpa);
    for (tree.rootDecls()) |d| if (tree.nodeTag(d) == .test_decl)
        try tests.append(gpa, .{ tree.tokenStart(tree.firstToken(d)), tree.tokenStart(tree.lastToken(d)) });
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @enumFromInt(i);
        const at = tree.tokenStart(tree.firstToken(node));
        if (at >= prod_end) continue;
        const in_test = for (tests.items) |t| {
            if (at >= t[0] and at <= t[1]) break true;
        } else false;
        if (in_test) continue;
        const nested = blk: {
            if (tree.fullIf(node)) |f| {
                if (!conditionalExpr(&tree, node)) break :blk false;
                const e = f.ast.else_expr.unwrap().?;
                break :blk conditionalExpr(&tree, f.ast.then_expr) or conditionalExpr(&tree, e);
            }
            if (tree.fullSwitchCase(node)) |c| break :blk conditionalExpr(&tree, c.ast.target_expr);
            break :blk false;
        };
        if (nested) try out.append(gpa, std.mem.count(u8, src[0..at], "\n") + 1);
    }
}

test "no nested conditional expressions in production code (AGENTS.md \"Style\")" {
    var bad = false;
    inline for (@import("lint_files").src_files) |name| {
        var found: std.ArrayList(usize) = .empty;
        defer found.deinit(testing.allocator);
        try nestedConditionals(testing.allocator, @embedFile(name), &found);
        for (found.items) |l| {
            std.debug.print("{s}:{d}: nested conditional expression (use a switch or a small function)\n", .{ name, l });
            bad = true;
        }
    }
    try testing.expect(!bad);
}

fn expectNested(want: []const usize, src: [:0]const u8) !void {
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(testing.allocator);
    try nestedConditionals(testing.allocator, src, &found);
    try testing.expectEqualSlices(usize, want, found.items);
}

test "the nested-conditional lint: what it catches and what it lets through" {
    try expectNested(&.{1}, "const a = if (x) 1 else if (y) 2 else 3;\n");
    try expectNested(&.{1}, "const a = if (x) (if (y) 1 else 2) else 3;\n");
    try expectNested(&.{1}, "const a = if (o) |v| (if (v == 0) 1 else 2) else 3;\n");
    try expectNested(&.{2}, "fn f() void {\n    if (x) g() else if (y) h() else k();\n}\n");
    try expectNested(&.{2}, "const a = switch (e) {\n    .x => if (y) 1 else 2,\n    else => 3,\n};\n");
    try expectNested(&.{ 1, 3 }, "const a = if (x) 1 else if (y) 2 else 3;\nconst b = 1;\nconst c = if (x) 1 else if (y) 2 else 3;\n");
    try expectNested(&.{}, "fn f() void {\n    if (x) {\n        g();\n    } else if (y) {\n        h();\n    } else k();\n}\n");
    try expectNested(&.{}, "const a = if (x) 1 else 2;\nconst b = if (o) |v| v else 0;\n");
    try expectNested(&.{}, "const a = switch (e) {\n    .x => if (y) g(),\n    .z => blk: {\n        if (y) break :blk 1;\n        break :blk 2;\n    },\n};\n");
    try expectNested(&.{}, "test \"t\" {\n    const a = if (x) 1 else if (y) 2 else 3;\n}\n");
    try expectNested(&.{}, "const b = 1;\nconst testing = std.testing;\nconst a = if (x) 1 else if (y) 2 else 3;\n");
}

// ---- Text lives in the text catalog (AGENTS.md 4.2; docs/lints.md "Text lives in text.zig")

/// The catalogs: `text.zig` (output, usage, errors and the texts handed to log events) and
/// `events.zig` (the log lines).
const text_catalogs = [_][]const u8{ "text.zig", "events.zig" };

/// Files whose texts move into the catalog in later commits (emptied by the last of them).
const text_pending = [_][]const u8{
    "capture.zig",
    "cli.zig",
    "config.zig",
    "daemon.zig",
    "hoverguard.zig",
    "main.zig",
    "portal.zig",
    "session.zig",
    "throttle.zig",
};

/// A literal that reads like text but is not ours to word: a wire or file-format word.
const TextException = struct { file: []const u8, literal: []const u8, why: []const u8 };

const text_exceptions = [_]TextException{
    .{ .file = "dbus.zig", .literal = "AUTH EXTERNAL ", .why = "a SASL command of the D-Bus wire" },
    .{ .file = "dbus.zig", .literal = "OK ", .why = "a SASL reply of the D-Bus wire" },
    .{ .file = "dbus.zig", .literal = "REJECTED EXTERNAL", .why = "a SASL reply of the D-Bus wire" },
    .{ .file = "dbus.zig", .literal = "No such method", .why = "the D-Bus error text we answer an unknown method call with (on the bus, not to the user)" },
    .{ .file = "portal.zig", .literal = "ugreen-link-token ", .why = "the header word of the restore token file (a versioned file format)" },
};

/// A test double that sits above its file's test section (other modules' tests use it): its
/// protocol-error texts are not the program's.
const TextFake = struct { file: []const u8, decl: []const u8, why: []const u8 };

const text_fakes = [_]TextFake{
    .{ .file = "eis.zig", .decl = "FakeEis", .why = "the EIS server of the tests" },
    .{ .file = "wayland_clip.zig", .decl = "FakeCompositor", .why = "the compositor of the clipboard tests" },
    .{ .file = "hoverguard.zig", .decl = "TestCompositor", .why = "the compositor of the hover guard tests" },
};

/// A text: after the `{…}` placeholders and the escapes are dropped, it has a letter and a space.
fn isText(body: []const u8) bool {
    var letter = false;
    var space = false;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}' and depth > 0) {
            depth -= 1;
            continue;
        }
        if (depth > 0) continue;
        if (std.ascii.isAlphabetic(c)) letter = true;
        if (c == ' ') space = true;
    }
    return letter and space;
}

pub const TextFinding = struct { line_no: usize, literal: []const u8 };

/// Every text literal in the production code of `src` (not in `@compileError`, `@panic` or
/// `@import`), as its source line and its body.
pub fn textLiterals(gpa: std.mem.Allocator, src: [:0]const u8, fakes: []const []const u8, out: *std.ArrayList(TextFinding)) !void {
    var tree = try Ast.parse(gpa, src, .zig);
    defer tree.deinit(gpa);
    const prod_end = if (std.mem.indexOf(u8, src, "\n" ++ test_section_start)) |i| i else src.len;
    var skip: std.ArrayList([2]usize) = .empty;
    defer skip.deinit(gpa);
    for (tree.rootDecls()) |d| {
        if (tree.nodeTag(d) == .test_decl) try skip.append(gpa, .{ tree.firstToken(d), tree.lastToken(d) });
        const v = tree.fullVarDecl(d) orelse continue;
        const decl_name = tree.tokenSlice(v.ast.mut_token + 1);
        for (fakes) |f| if (std.mem.eql(u8, f, decl_name)) try skip.append(gpa, .{ tree.firstToken(d), tree.lastToken(d) });
    }
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @enumFromInt(i);
        switch (tree.nodeTag(node)) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {},
            else => continue,
        }
        const name = tree.tokenSlice(tree.nodeMainToken(node));
        for ([_][]const u8{ "@compileError", "@panic", "@import" }) |b| {
            if (std.mem.eql(u8, name, b)) try skip.append(gpa, .{ tree.firstToken(node), tree.lastToken(node) });
        }
    }
    const tags = tree.tokens.items(.tag);
    for (tags, 0..) |tag, t| {
        const body = switch (tag) {
            .string_literal => blk: {
                const s = tree.tokenSlice(@intCast(t));
                break :blk s[1 .. s.len - 1];
            },
            .multiline_string_literal_line => tree.tokenSlice(@intCast(t))[2..],
            else => continue,
        };
        const at = tree.tokenStart(@intCast(t));
        if (at >= prod_end) continue;
        const skipped = for (skip.items) |r| {
            if (t >= r[0] and t <= r[1]) break true;
        } else false;
        if (skipped or !isText(body)) continue;
        try out.append(gpa, .{ .line_no = std.mem.count(u8, src[0..at], "\n") + 1, .literal = body });
    }
}

test "every text of the program is in the text catalog (AGENTS.md 4.2; docs/lints.md)" {
    var bad: usize = 0;
    inline for (linted_files) |name| {
        const skip_file = comptime blk: {
            for (text_catalogs ++ text_pending) |c| if (std.mem.eql(u8, c, name)) break :blk true;
            break :blk false;
        };
        if (!skip_file) {
            var fakes: std.ArrayList([]const u8) = .empty;
            defer fakes.deinit(testing.allocator);
            for (text_fakes) |f| if (std.mem.eql(u8, f.file, name)) try fakes.append(testing.allocator, f.decl);
            var found: std.ArrayList(TextFinding) = .empty;
            defer found.deinit(testing.allocator);
            try textLiterals(testing.allocator, @embedFile(name), fakes.items, &found);
            for (found.items) |f| {
                const excepted = for (text_exceptions) |x| {
                    if (std.mem.eql(u8, x.file, name) and std.mem.eql(u8, x.literal, f.literal)) break true;
                } else false;
                if (!excepted) {
                    std.debug.print("{s}:{d}: text outside the catalog (move it to text.zig): \"{s}\"\n", .{ name, f.line_no, f.literal });
                    bad += 1;
                }
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

fn expectTexts(want: []const usize, src: [:0]const u8) !void {
    var found: std.ArrayList(TextFinding) = .empty;
    defer found.deinit(testing.allocator);
    try textLiterals(testing.allocator, src, &.{"Fake"}, &found);
    var lines: std.ArrayList(usize) = .empty;
    defer lines.deinit(testing.allocator);
    for (found.items) |f| try lines.append(testing.allocator, f.line_no);
    try testing.expectEqualSlices(usize, want, lines.items);
}

test "the text lint: what it catches and what it lets through" {
    try expectTexts(&.{1}, "const a = \"no daemon here\";\n");
    try expectTexts(&.{2}, "fn f(w: anytype) !void {\n    try w.print(\"sent {d} bytes\\n\", .{n});\n}\n");
    try expectTexts(&.{ 2, 3 }, "const u =\n    \\\\usage: a b\n    \\\\  more words\n;\n");
    try expectTexts(&.{}, "const a = \"{s}: {s}\\n\";\nconst b = \"files\";\nconst c = \"{{\\\"ok\\\":true}}\";\nconst d = \" \\t\";\n");
    try expectTexts(&.{}, "const a = @import(\"some file.zig\");\nfn f() void {\n    @compileError(\"not this type\");\n}\n");
    try expectTexts(&.{}, "pub const Fake = struct {\n    const e = \"bad header here\";\n};\n");
    try expectTexts(&.{}, "test \"t\" {\n    const a = \"a test text\";\n}\nconst testing = std.testing;\nconst b = \"a helper text\";\n");
}
