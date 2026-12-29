// SPDX-License-Identifier: GPL-3.0-or-later
//! The log events (guidelines 4.2): every log line of the daemon, the session and the capture is
//! an event here, with its level and its text. A call site names the event and gives the text's
//! arguments (`self.log(.device_gone, .{})`); the line reads exactly as the text says.

const std = @import("std");
const builtin = @import("builtin");
const logging = @import("logging.zig");
const Level = logging.Level;

/// One event: the level of its lines and the format of their text.
pub const Spec = struct {
    /// The level of every line; with more than one, the call site picks one of them (`logAt`).
    levels: []const Level,
    fmt: []const u8,
};

fn err(comptime fmt: []const u8) Spec {
    return .{ .levels = &.{.err}, .fmt = fmt };
}

fn warn(comptime fmt: []const u8) Spec {
    return .{ .levels = &.{.warn}, .fmt = fmt };
}

fn info(comptime fmt: []const u8) Spec {
    return .{ .levels = &.{.info}, .fmt = fmt };
}

fn debug(comptime fmt: []const u8) Spec {
    return .{ .levels = &.{.debug}, .fmt = fmt };
}

/// An event whose level depends on what happened; the call site picks one of `levels`.
fn picked(comptime levels: []const Level, comptime fmt: []const u8) Spec {
    return .{ .levels = levels, .fmt = fmt };
}

/// Every event, by name.
const Catalog = struct {
    // ---- daemon: device, control socket, config, files, clipboard (daemon.zig, main.zig) ----
    daemon_started: Spec = info("ugreen-link {s} daemon: socket {s}{s}{s}"),
    daemon_stopping: Spec = info("stopping ({s})"),
    device_claimed: Spec = info("device: 05e3:0627 at {s} (bus {d}, dev {d}), interface 0 claimed"),
    device_absent: Spec = info("device: 05e3:0627 not present; waiting for it"),
    device_permission_denied: Spec = warn("device: permission denied on the usbfs node (udev rule missing, or not applied yet); retrying"),
    device_interface_busy: Spec = warn("device: interface 0 is held by another process; retrying"),
    device_rejected: Spec = err("device: this bridge failed the INQUIRY check (status MisMatch 0x10); interface 0 released; it is checked again after it re-enumerates"),
    device_open_failed: Spec = err("device: open failed ({s}); retrying"),
    device_gone: Spec = info("device: gone (re-enumeration or unplug); reopening"),
    device_released: Spec = info("device: released interface 0{s}"),
    hover_guard_not_kde: Spec = info("hover guard: not a KDE session (XDG_CURRENT_DESKTOP={s}); not used"),
    hover_guard_connect_failed: Spec = warn("hover guard: cannot connect to the compositor ({s}); crossing works without it"),
    socket_refused_uid: Spec = warn("control socket: refused a client running as uid {d} (not this user)"),
    socket_refused_unknown_uid: Spec = warn("control socket: refused a client whose uid is unknown"),
    switch_requested: Spec = info("switch requested (link: {s})"),
    config_reload_refused: Spec = err("{s}"),
    config_warning: Spec = warn("config warning: {f}"),
    config_more_warnings: Spec = warn("config warning: ... and {d} more"),
    files_send_busy: Spec = warn("files: the other PC asks for our files, but a send is running"),
    files_send_failed: Spec = err("files: cannot start sending: {s}"),
    files_sending: Spec = info("files: sending {d} file(s), {d} bytes"),
    files_transfer_ended: Spec = picked(&.{ .err, .warn, .info }, "files: {s}"),
    files_disk_io: Spec = info("files: disk {s} {d} MB for {d} MB {s} in {d}.{d:0>1} s (this process, read-ahead included)"),
    files_offer_not_armed: Spec = info("files: the other PC offers files; `ugreen-link files auto on` lets AutoPasteDir take them"),
    files_offer_too_soon: Spec = warn("files: an offer within {d} s of the last automatic paste; not taken"),
    files_offer_while_busy: Spec = warn("files: an offer while a transfer runs; not taken"),
    files_auto_budget_used: Spec = warn("files: automatic paste took {d} offers / {d} MiB on this link; off until `ugreen-link files auto on`"),
    files_auto_mkdir_failed: Spec = err("files: AutoPasteDir: cannot make a new folder in {s}: {s}"),
    files_auto_paste_failed: Spec = err("files: AutoPasteDir paste not started: {s}"),
    files_asking: Spec = info("files: asking the other PC for its files, into {s}"),
    files_writer_queue_full: Spec = err("files: the writer's queue is full; canceling the job"),
    files_writer_ioprio_failed: Spec = warn("files: {s} failed ({s}); the writer keeps the current disk I/O priority (FileIoPriority)"),
    files_reader_ioprio_failed: Spec = warn("files: {s} failed ({s}); the reader keeps the current disk I/O priority (FileIoPriority)"),
    files_writer_stalled: Spec = err("files: the writer took nothing for {d} s; canceling the job"),
    files_peer_stalled: Spec = warn("files: the other PC sent nothing for {d} s; canceling the job"),
    files_auto_paste_switched: Spec = info("files: automatic paste {s}"),
    files_offering: Spec = info("files: offering {d} file(s), {d} bytes ({d} skipped)"),
    files_mkdir_failed: Spec = err("files: cannot make a new folder in {s}: {s}"),
    files_paste_dir_tmpfs: Spec = warn("files: PasteDir {s} is in RAM (tmpfs) and is lost at reboot"),
    clipboard_text_no_connection: Spec = warn("clipboard: received a text, but there is no clipboard connection"),
    clipboard_text_set_failed: Spec = err("clipboard: cannot set the received text: {s}"),
    clipboard_text_received: Spec = debug("clipboard: received a text from the other PC"),
    clipboard_image_unreadable: Spec = warn("clipboard: received an image this PC cannot read ({s})"),
    clipboard_image_convert_failed: Spec = err("clipboard: cannot convert the received image: {s}"),
    clipboard_image_set_failed: Spec = err("clipboard: cannot set the received image: {s}"),
    clipboard_image_received: Spec = debug("clipboard: received an image ({d} bytes) from the other PC"),
    clipboard_image_send_busy: Spec = warn("clipboard: an image was copied while a send was running; not sent"),
    clipboard_image_read_failed: Spec = err("clipboard: cannot read the copied image ({s}); not sent"),
    clipboard_image_encode_failed: Spec = err("clipboard: cannot convert the copied image: {s}"),
    clipboard_image_send_failed: Spec = err("clipboard: cannot send the image: {s}"),
    clipboard_image_sending: Spec = debug("clipboard: sending an image ({d} x {d}) to the other PC"),
    clipboard_connected: Spec = info("clipboard: connected to the compositor"),
    clipboard_secret_image_skipped: Spec = debug("clipboard: an image marked secret was not shared"),
    clipboard_secret_item_skipped: Spec = debug("clipboard: an item marked secret (or with an unreadable mark) was not shared"),
    clipboard_connection_ended: Spec = warn("clipboard: the compositor connection ended ({s}); retrying in 5 s"),
    clipboard_item_read_failed: Spec = warn("clipboard: cannot read the new item: {s}"),
    clipboard_text_send_failed: Spec = err("clipboard: cannot send: {s}"),
    clipboard_text_sending: Spec = debug("clipboard: sending a text to the other PC"),
    clipboard_no_compositor: Spec = warn("clipboard: no Wayland compositor ({s}); clipboard sharing is off for now"),
    clipboard_send_failed: Spec = err("clipboard: send failed: {s}"),
};

const catalog: Catalog = .{};

pub const Event = std.meta.FieldEnum(Catalog);

pub fn spec(comptime ev: Event) Spec {
    return @field(catalog, @tagName(ev));
}

/// The level of a line of `ev`, an event with one level (`log`).
pub fn level(comptime ev: Event) Level {
    const s = comptime spec(ev);
    if (s.levels.len != 1) @compileError("the call site picks the level of ." ++ @tagName(ev) ++ ": log it with logAt");
    return s.levels[0];
}

/// `chosen` as the level of a line of `ev`, an event whose call site picks one of its levels
/// (`logAt`).
pub fn pickedLevel(comptime ev: Event, chosen: Level) Level {
    const s = comptime spec(ev);
    if (s.levels.len < 2) @compileError("." ++ @tagName(ev) ++ " has one level: log it with log");
    if (builtin.is_test) std.debug.assert(std.mem.indexOfScalar(Level, s.levels, chosen) != null);
    return chosen;
}

const testing = std.testing;
const keys = @import("keys.zig");

const event_names = std.meta.fieldNames(Catalog);

const all_specs = blk: {
    var a: [event_names.len]Spec = undefined;
    for (event_names, 0..) |n, i| a[i] = @field(catalog, n);
    break :blk a;
};

test "every event has its own text, and one level or a choice of different levels" {
    for (all_specs, 0..) |a, i| {
        try testing.expect(a.levels.len > 0);
        for (a.levels, 0..) |l, j| for (a.levels[j + 1 ..]) |m| try testing.expect(l != m);
        for (all_specs[i + 1 ..], i + 1..) |b, k| {
            if (!std.mem.eql(u8, a.fmt, b.fmt)) continue;
            std.debug.print(".{s} and .{s} have the same text: {s}\n", .{ event_names[i], event_names[k], a.fmt });
            return error.TestUnexpectedResult;
        }
    }
}

// ---- lint: every log line of the application logic is an event of the catalog -------------

/// `log` and `logAt` name an event; `logLine` writes a finished line. None takes a string literal.
const log_calls = [_][]const u8{ ".log(", ".logAt(", ".logLine(" };

/// The call whose `(` is at `open` has a string literal among its direct arguments (on this line);
/// a literal inside an argument tuple `.{ ... }` or a nested call is an argument of the text.
fn literalArgument(line: []const u8, open: usize) bool {
    var depth: usize = 0;
    var i = open;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            '(', '{', '[' => depth += 1,
            ')', '}', ']' => {
                depth -= 1;
                if (depth == 0) return false;
            },
            '"' => {
                if (depth == 1) return true;
                i = keys.literalEnd(line, i);
            },
            '\'' => i = keys.literalEnd(line, i),
            else => {},
        }
    }
    return false;
}

/// The event named by the call argument at `start` (after `skip` arguments), or null.
fn eventArgument(line: []const u8, start: usize, skip: bool) ?Event {
    var i = start;
    if (skip) {
        var depth: usize = 0;
        while (i < line.len) : (i += 1) {
            switch (line[i]) {
                '(', '{', '[' => depth += 1,
                ')', '}', ']' => if (depth == 0) return null else {
                    depth -= 1;
                },
                ',' => if (depth == 0) break,
                '"', '\'' => i = keys.literalEnd(line, i),
                else => {},
            }
        } else return null;
        i += 1;
    }
    while (i < line.len and line[i] == ' ') i += 1;
    if (i == line.len or line[i] != '.') return null;
    const name_start = i + 1;
    var end = name_start;
    while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_')) end += 1;
    return std.meta.stringToEnum(Event, line[name_start..end]);
}

/// Every log call on `line` names an event (each goes into `used`) and passes no string literal.
/// Text inside string and character literals and after `//` is not code.
fn logCallsCataloged(line: []const u8, used: *std.EnumSet(Event)) bool {
    const t = std.mem.trimLeft(u8, line, " \t");
    if (std.mem.startsWith(u8, t, "\\\\")) return true;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            '"', '\'' => i = keys.literalEnd(line, i),
            '/' => if (i + 1 < line.len and line[i + 1] == '/') return true,
            else => for (log_calls) |c| {
                if (!std.mem.startsWith(u8, line[i..], c)) continue;
                const open = i + c.len - 1;
                if (literalArgument(line, open)) return false;
                if (std.mem.eql(u8, c, ".logLine(")) continue;
                const ev = eventArgument(line, open + 1, std.mem.eql(u8, c, ".logAt(")) orelse return false;
                used.insert(ev);
            },
        }
    }
    return true;
}

/// The first production line of `src` (`keys.ProductionLines`) with a log call that is not
/// cataloged, or null.
fn uncatalogedLog(src: []const u8, used: *std.EnumSet(Event)) ?keys.Finding {
    var lines = keys.ProductionLines.init(src);
    while (lines.next()) |line| {
        if (!logCallsCataloged(line, used)) return .{ .line_no = lines.line_no, .text = std.mem.trim(u8, line, " \t") };
    }
    return null;
}

test "the log-event lint: what it catches and what it lets through" {
    var used: std.EnumSet(Event) = .initEmpty();
    const caught = [_][]const u8{
        "    self.log(.info, \"device: gone\", .{});",
        "    self.log(level, \"files: {s}\", .{m});",
        "    self.logAt(.warn, \"{s}: {s}\", .{ what, name });",
        "    self.logAt(level, .no_such_event, .{});",
        "    d.logLine(.err, \"line\");",
        "    if (x) self.log(.device_gone, .{}) else self.log(.debug, \"y\", .{});",
    };
    for (caught) |l| try testing.expect(!logCallsCataloged(l, &used));
    used = .initEmpty();
    const fine = [_][]const u8{
        "    self.log(.device_gone, .{});",
        "    self.logAt(if (e == error.Timeout) .warn else .err, .files_transfer_ended, .{m});",
        "    self.log(.device_released, .{if (r) \", re-attached\" else \" (left)\"});",
        "    self.logLine(level, msg);",
        "    // self.log(.info, \"in a comment\", .{});",
        "    const s = \"self.log(.info, \\\"x\\\", .{})\";",
        "    \\\\ self.log(.info, \"in a multiline string\", .{});",
    };
    for (fine) |l| try testing.expect(logCallsCataloged(l, &used));
    try testing.expectEqual(@as(usize, 3), used.count());
    const src =
        \\fn f() void {
        \\    self.log(.device_gone, .{});
        \\}
        \\test "t" {
        \\    d.log(.err, "line", .{});
        \\}
        \\fn g() void {
        \\    self.log(.err, "line", .{});
        \\}
    ;
    try testing.expectEqual(@as(usize, 8), uncatalogedLog(src, &used).?.line_no);
}

/// Files whose log lines move into the catalog in the next commits.
const not_yet_cataloged = [_][]const u8{ "capture.zig", "session.zig" };

test "every log call of the application logic names an event, and every event is logged somewhere" {
    var used: std.EnumSet(Event) = .initEmpty();
    inline for (keys.app_files) |name| {
        for (not_yet_cataloged) |n| {
            if (std.mem.eql(u8, n, name)) break;
        } else if (uncatalogedLog(@embedFile(name), &used)) |f| {
            std.debug.print("{s}:{d}: a log call without an event of events.zig: {s}\n", .{ name, f.line_no, f.text });
            return error.TestUnexpectedResult;
        }
    }
    var unused = used.complement().iterator();
    var n_unused: usize = 0;
    while (unused.next()) |ev| : (n_unused += 1) std.debug.print("events.zig: .{s} is never logged\n", .{@tagName(ev)});
    try testing.expectEqual(@as(usize, 0), n_unused);
}
