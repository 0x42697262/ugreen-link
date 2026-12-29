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
    "mem.eql",                    "mem.startsWith",             "mem.endsWith",
    "mem.indexOf",                "mem.indexOfPos",             "mem.lastIndexOf",
    "mem.indexOfAny",             "mem.indexOfAnyPos",          "mem.lastIndexOfAny",
    "mem.indexOfNone",            "mem.indexOfNonePos",         "mem.lastIndexOfNone",
    "mem.indexOfDiff",            "mem.order",                  "mem.lessThan",
    "mem.containsAtLeast",        "mem.count",                  "ascii.eqlIgnoreCase",
    "ascii.startsWithIgnoreCase", "ascii.endsWithIgnoreCase",   "ascii.indexOfIgnoreCase",
    "ascii.indexOfIgnoreCasePos", "ascii.orderIgnoreCase",      "ascii.lessThanIgnoreCase",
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
/// the `test_section_start` line.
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
            if (std.mem.startsWith(u8, line, test_section_start)) return null;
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
