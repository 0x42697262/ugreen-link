// SPDX-License-Identifier: GPL-3.0-or-later
//! The log events (guidelines 4.2): every log line of the daemon, the session, the capture and
//! the hover guard is an event here, with its level and its text. A call site names the event and gives the text's
//! arguments (`self.log(.device_gone, .{})`); the line reads exactly as the text says.

const std = @import("std");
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

    // ---- session: HID (session.zig) ----
    hid_sequence_cut: Spec = warn("hid: sequence cut short ({s}); sending the release report(s)"),
    hid_released_after_open: Spec = debug("hid: all keys and buttons up after the device open (mouse crossing is enabled)"),

    // ---- session: device (session.zig) ----
    device_needs_replug: Spec = warn("device: the bridge has not answered INQUIRY for {d} s (Bulk-Only resets did not help); it needs a replug: unplug the bridge's cable from this PC for 5 s and plug it in again (docs/known-issues.md \"Bridge does not answer\")"),
    device_inquiry: Spec = info("device: INQUIRY {d} bytes, role {c}, check {s}"),
    device_inquiry_failed: Spec = err("device: INQUIRY check failed (\"GENE\" at 0x28 and byte 0x2f == 2 required): no further commands; released until it re-enumerates"),

    // ---- session: link (session.zig) ----
    link_silent: Spec = warn("link: no traffic for {d} ms, disconnected"),
    link_status: Spec = info("link: {s} ({d})"),

    // ---- session: the peer's packets (session.zig) ----
    peer_packet_too_large: Spec = warn("peer stream packet of {d} bytes is larger than the receive buffer; dropped"),
    receive_short_read: Spec = warn("ReceiveData: short read ({d} bytes)"),
    peer_connect_unlinked: Spec = info("received 0xC3 while not linked: answering 0xC2"),
    ack_queue_full: Spec = warn("end-of-stream acks: queue full, stream {d} not acknowledged"),
    peer_disconnected: Spec = info("peer sent 0xC2: disconnected"),
    peer_offers_files: Spec = debug("the other PC offers files (0x41 format 1)"),
    peer_arrangement_changed: Spec = info("peer changed the arrangement / clipboard (0x53): arrangement {d}, clipboard {s}"),
    peer_response: Spec = debug("peer response code {d} for stream {d}"),
    peer_cad_ignored: Spec = warn("peer asked for Ctrl+Alt+Delete (0x52): ignored ({s})"),
    peer_cad_typed: Spec = info("peer asked for Ctrl+Alt+Delete (0x52): typing it to the peer through the bridge"),
    peer_asks_files: Spec = debug("the other PC asks for our files (0x42)"),
    peer_packet_unhandled: Spec = debug("dropped peer packet type 0x{x:0>2} ({d} bytes): not handled in phase 2"),
    peer_version_mismatch: Spec = err("peer DpConnect version 0x{x:0>4}/0x{x:0>4}: MisMatch"),

    // ---- session: transmit requests (session.zig) ----
    tx_grant_timeout: Spec = warn("transmit request for 0x{x:0>2}: no grant within {d} ms"),
    tx_paste_canceled: Spec = info("transmit request for 0x42 closed: the paste was canceled"),
    tx_sent: Spec = debug("sent 0x{x:0>2} (stream {d})"),
    tx_dropped_unlinked: Spec = warn("transmit request dropped: data from the peer while not linked"),

    // ---- session: file jobs (session.zig) ----
    job_cancel_dropped: Spec = warn("file job: the cancel of stream {d} dropped (two others wait)"),
    job_pause_failed: Spec = err("file job: the pause of stream {d} failed; job ended"),
    job_peer_silent: Spec = err("file job: no answer from the other PC for {d} ms; job ended"),
    job_read_ahead_late: Spec = warn("file job: the data to send was not read ahead within {d} ms; the stream starts anyway"),
    job_disk_stalled: Spec = err("file job: the disk did not deliver the next packet for {d} ms; ending the job (0x07 status 2) before the other PC's read fails"),
    job_packet_refused: Spec = err("file job: packet {d} not taken {d} times; job ended"),
    job_packet_not_taken: Spec = debug("file job: packet {d} not taken; waiting for the other PC (0x85)"),
    job_packet_resent: Spec = debug("file job: packet {d} sent again (the other PC asked for it)"),
    job_resend_before_first: Spec = debug("file job: the other PC asks for a resend (code {d}); no packet went out yet"),
    job_resend_requested: Spec = debug("file job: the other PC asks for a resend (code {d}): the last packet it got first"),
    job_peer_canceled: Spec = warn("file job: the other PC canceled it (code {d})"),
    job_canceling_received: Spec = warn("file job: canceling the received stream {d}"),
    job_second_start: Spec = warn("file job: a second 0x44 on stream {d}; canceling the job"),
    job_receiving: Spec = info("file job: receiving stream {d}"),
    job_stream_refused: Spec = warn("file job: refused stream {d} (no paste of ours is waiting for it)"),
    job_duplicate_dropped: Spec = debug("file job: packet with TxSeq {d} dropped (sent again; {d} expected)"),
    job_packets_missing: Spec = err("file job: TxSeq {d} where {d} was expected: packets are missing; canceling the job"),

    // ---- session: Bulk-Only reset recovery (session.zig) ----
    recovery_sent_owed: Spec = warn("Bulk-Only reset recovery sent to the bridge (owed{s}; {d} so far)"),
    recovery_waiting: Spec = warn("{s}: waiting for the owed Bulk-Only reset recovery (at most one per 10 s); nothing is sent meanwhile"),
    recovery_sent: Spec = warn("{s}: Bulk-Only reset recovery sent to the bridge (after {s}; {d} so far)"),
    recovery_skipped: Spec = warn("{s}: no Bulk-Only reset recovery ({s}; {d} skipped so far)"),

    // ---- session: bridge commands (session.zig) ----
    command_device_gone: Spec = info("{s}: device gone ({s})"),
    command_refused: Spec = err("{s}: REFUSED by the allowlist ({s})"),
    command_failed: Spec = picked(&.{ .warn, .err }, "{s}: {s}"),

    // ---- mouse crossing (capture.zig) ----
    mouse_backend_start_failed: Spec = err("mouse: capture backend {s} failed to start: {s}"),
    mouse_backend_note: Spec = warn("mouse: {s}: {s}"),
    mouse_off: Spec = info("mouse: off ({s})"),
    mouse_capture_disabled: Spec = picked(&.{ .info, .debug }, "mouse: capturing disabled ({s}): {s}"),
    mouse_not_rearmed: Spec = warn("mouse: crossing is not re-armed by itself: a new capture session may ask for the permission again; run `ugreen-link mouse enable`"),
    mouse_rearm_timed: Spec = info("mouse: crossing comes back on by itself in {d} s, or soon after a device reopen or relink (RearmAfterEscapeS)"),
    mouse_rearm_on_relink: Spec = info("mouse: crossing comes back on by itself at a device reopen or relink (RearmAfterEscapeS)"),
    mouse_no_barrier_edge: Spec = warn("mouse: no screen edge on the {s} side can take a barrier"),
    mouse_barriers_failed: Spec = err("mouse: setting barriers failed: {s}"),
    mouse_enable_failed: Spec = err("mouse: enabling capture failed: {s}"),
    mouse_session_ready: Spec = info("mouse: capture session ready ({s}{s})"),
    mouse_token_problem: Spec = warn("mouse: restore token problem ({s}): the desktop may ask for the permission again"),
    mouse_permission_not_remembered: Spec = warn("mouse: the permission is not remembered: the desktop may ask again at the next start (KDE: tick \"Allow the application to do this without asking next time\")"),
    mouse_barriers_refused: Spec = warn("mouse: the compositor refused all {d} barriers"),
    mouse_close_detail: Spec = warn("mouse: why: {s}"),
    mouse_unavailable: Spec = err("mouse: {s} offers no usable InputCapture; mouse crossing stays off until `ugreen-link mouse enable`"),
    mouse_permission_denied: Spec = warn("mouse: the permission was denied: Deny was pressed or the dialog was closed (KDE closes it on Escape or when it loses the request). Run `ugreen-link mouse enable` to ask again"),
    mouse_activated_at: Spec = debug("mouse: activated {d} at ({d:.1}, {d:.1})"),
    mouse_activated: Spec = debug("mouse: activated {d} (no position)"),
    mouse_activation_burst: Spec = warn("mouse: {d} activations within a second: stopping the capture session (retry in 5 s)"),
    mouse_activation_loops: Spec = warn("mouse: three activation loops within a minute: crossing stays off until `ugreen-link mouse enable` or the re-arm"),
    mouse_input_unactivated: Spec = debug("mouse: {s} input arrives without an Activated from the portal ({s}); releasing"),
    mouse_input_after_release: Spec = warn("mouse: input still arrives {d} ms after the capture was released (last: {s}): closing the session"),
    mouse_cross_send_failed: Spec = err("mouse: cannot send the 0x50 MouseCross: {s}"),
    mouse_cross_not_sent: Spec = warn("mouse: the 0x50 MouseCross was not sent: the cursor stays here"),
    mouse_cursor_arrived: Spec = debug("mouse: the other PC sent the cursor here; it stays where it is"),
    mouse_forward_failed: Spec = err("mouse: cannot forward: {s}"),
    mouse_forwarding: Spec = debug("mouse: forwarding to the other PC (activation {d})"),
    mouse_cursor_returned: Spec = debug("mouse: the cursor came back over the other PC's edge"),
    mouse_not_capturing: Spec = warn("mouse: input reached this PC's desktop while the capture was active: the compositor is not capturing"),
    mouse_back_here: Spec = debug("mouse: back on this PC ({s})"),
    mouse_session_ended_forwarding: Spec = warn("mouse: the session ended forwarding: {s}"),
    mouse_disabled_as_escape: Spec = warn("mouse: capturing was disabled while nothing was captured four times within a minute: treated as the escape"),
    mouse_backend_silent: Spec = warn("mouse: the capture backend did not answer within {d} ms: closing the session"),
    mouse_watchdog: Spec = warn("mouse: watchdog: no report went out for {d} ms"),
    mouse_forwarding_without_input: Spec = info("mouse: forwarding for {d} s without any input from the compositor (moved on the other PC's own mouse, or the capture gets nothing; {d} inputs since the start)"),
    mouse_rearming: Spec = info("mouse: re-arming crossing: it was off ({s}) for {d} s; {s}"),

    // ---- hover guard: a failure turns it off (hoverguard.zig `logFail`) ----
    hover_guard_off_no_display: Spec = warn("hover guard: no Wayland display (WAYLAND_DISPLAY / XDG_RUNTIME_DIR); hover guard off"),
    hover_guard_off_no_socket: Spec = warn("hover guard: cannot create a socket; hover guard off"),
    hover_guard_off_connect_failed: Spec = warn("hover guard: cannot connect to the compositor ({s}); hover guard off"),
    hover_guard_off_socket_setup: Spec = warn("hover guard: cannot set up the Wayland socket; hover guard off"),
    hover_guard_off_closed: Spec = warn("hover guard: the compositor closed the connection; hover guard off"),
    hover_guard_off_read_failed: Spec = warn("hover guard: cannot read from the compositor; hover guard off"),
    hover_guard_off_too_many_objects: Spec = warn("hover guard: too many Wayland objects; hover guard off"),
    hover_guard_off_request_too_long: Spec = warn("hover guard: request too long; hover guard off"),
    hover_guard_off_output_full: Spec = warn("hover guard: output buffer full; hover guard off"),
    hover_guard_off_write_failed: Spec = warn("hover guard: cannot write to the compositor; hover guard off"),
    hover_guard_off_malformed: Spec = warn("hover guard: malformed message from the compositor; hover guard off"),
    hover_guard_off_truncated: Spec = warn("hover guard: truncated event {d}.{d} from the compositor; hover guard off"),
    hover_guard_off_protocol_error: Spec = warn("hover guard: compositor error on object {d} ({s}) code {d}: {s}; hover guard off"),
    hover_guard_off_no_layer_shell: Spec = warn("hover guard: the compositor has no zwlr_layer_shell_v1 (layer shell); hover guard off"),
    hover_guard_off_no_shm: Spec = warn("hover guard: the compositor lacks wl_compositor or wl_shm; hover guard off"),

    // ---- hover guard: the overlay and the pointer lock (hoverguard.zig) ----
    hover_guard_lock_refused: Spec = warn("hover guard: the compositor never locked the pointer (no keyboard focus for the overlay?)"),
    hover_guard_uncaptured: Spec = warn("hover guard: a {s} press reached the overlay: the compositor is not capturing; overlay removed"),
    hover_guard_overlay_removed: Spec = debug("hover guard: overlay removed"),
    hover_guard_pointer_enter: Spec = debug("hover guard: pointer enter {s} at {f},{f}"),
    hover_guard_pointer_leave: Spec = debug("hover guard: pointer leave {s}"),
    hover_guard_pointer_locked: Spec = debug("hover guard: pointer locked"),
    hover_guard_pointer_unlocked: Spec = debug("hover guard: pointer unlocked by the compositor"),
    hover_guard_ready_lock_off: Spec = info("hover guard: ready (layer shell v{d}; pointer lock off)"),
    hover_guard_ready_lock: Spec = info("hover guard: ready (layer shell v{d}, pointer constraints)"),
    hover_guard_ready_no_lock: Spec = warn("hover guard: ready (layer shell v{d}) without a pointer lock: {s}; the overlay still takes the hover"),
    hover_guard_overlay_bad_size: Spec = warn("hover guard: overlay configured with size {d}x{d}; removed"),
    hover_guard_buffer_failed: Spec = warn("hover guard: cannot create the {d}x{d} shm buffer ({s}); overlay removed"),
    hover_guard_overlay_mapped: Spec = debug("hover guard: overlay mapped {d}x{d}{s}"),
    hover_guard_overlay_closed: Spec = warn("hover guard: overlay closed by the compositor"),
    hover_guard_release_late: Spec = warn("hover guard: no answer from the compositor after {d} ms; sending the Release anyway"),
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

/// The levels a call site may pick for `ev`, an event with a choice of levels (`logAt`): an
/// enum of exactly those levels, so another level does not compile.
pub fn Choice(comptime ev: Event) type {
    const s = comptime spec(ev);
    if (s.levels.len < 2) @compileError("." ++ @tagName(ev) ++ " has one level: log it with log");
    var fields: [s.levels.len]std.builtin.Type.EnumField = undefined;
    for (s.levels, &fields) |l, *f| f.* = .{ .name = @tagName(l), .value = @intFromEnum(l) };
    return @Type(.{ .@"enum" = .{ .tag_type = @typeInfo(Level).@"enum".tag_type, .fields = &fields, .decls = &.{}, .is_exhaustive = true } });
}

/// `chosen` as the level of a line of `ev` (`logAt`).
pub fn pickedLevel(comptime ev: Event, chosen: Choice(ev)) Level {
    return @enumFromInt(@intFromEnum(chosen));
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

test "a picked level is one of its event's levels, checked at compile time in every build" {
    inline for (event_names) |n| {
        const ev = @field(Event, n);
        const levels = comptime spec(ev).levels;
        if (levels.len < 2) continue;
        const fields = @typeInfo(Choice(ev)).@"enum".fields;
        try testing.expectEqual(levels.len, fields.len);
        inline for (fields, 0..) |f, i| {
            try testing.expectEqual(levels[i], pickedLevel(ev, @field(Choice(ev), f.name)));
        }
    }
    try testing.expect(!@hasField(Choice(.command_failed), "info") and !@hasField(Choice(.command_failed), "debug"));
}

// ---- lint: every log line is an event of the catalog ----------------------------------------

/// The log calls that name an event: `log`, `logAt` and `logFail` (the hover guard's: log, then
/// off). Each takes the event first, and no string literal.
const event_calls = [_][]const u8{ ".log(", ".logAt(", ".logFail(" };

/// The raw writers: a finished line (`logLine`, `sessLog`), an event at any level (`logEvent`),
/// and the log callbacks (`log_fn`, `logger`). Only `log_helpers` use them.
const raw_writers = [_][]const u8{
    ".logLine(",     "sessLog(",  ".logEvent(",     ".log_fn orelse", ".log_fn.?",
    ".log_fn)",      ".logger.?", ".logger orelse", ".logger)",
};

/// std's own log (`std.log`): its lines are no events.
const std_log = [_][]const u8{ "std.log", "@import(\"std\").log" };

/// A function that may use the raw writers, and why.
const Helper = struct { file: []const u8, func: []const u8, why: []const u8 };

const log_helpers = [_]Helper{
    .{ .file = "daemon.zig", .func = "log", .why = "logs an event at its one level (events.level)" },
    .{ .file = "daemon.zig", .func = "logAt", .why = "logs an event at a level it allows (events.Choice)" },
    .{ .file = "daemon.zig", .func = "logEvent", .why = "formats the event's text and writes the line (logLine)" },
    .{ .file = "daemon.zig", .func = "sessLog", .why = "the log callback of the session, the capture and the hover guard: their lines are events already" },
    .{ .file = "session.zig", .func = "log", .why = "logs an event at its one level (events.level)" },
    .{ .file = "session.zig", .func = "logAt", .why = "logs an event at a level it allows (events.Choice)" },
    .{ .file = "session.zig", .func = "logEvent", .why = "formats the event's text and hands the line to the logger" },
    .{ .file = "capture.zig", .func = "log", .why = "logs an event at its one level (events.level)" },
    .{ .file = "capture.zig", .func = "logAt", .why = "logs an event at a level it allows (events.Choice)" },
    .{ .file = "capture.zig", .func = "logEvent", .why = "formats the event's text and hands the line to log_fn" },
    .{ .file = "hoverguard.zig", .func = "log", .why = "logs an event at its one level" },
    .{ .file = "hoverguard.zig", .func = "logFail", .why = "logs an event at its one level, then turns the guard off" },
    .{ .file = "hoverguard.zig", .func = "logEvent", .why = "formats the event's text and hands the line, at the event's level, to log_fn" },
};

fn isHelper(file: []const u8, func: []const u8) bool {
    for (log_helpers) |h| {
        if (std.mem.eql(u8, h.file, file) and std.mem.eql(u8, h.func, func)) return true;
    }
    return false;
}

/// The event named by the call argument at `start` of `Code.text`, or null.
fn eventArgument(text: []const u8, start: usize) ?Event {
    if (start >= text.len or text[start] != '.') return null;
    var end = start + 1;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
    return std.meta.stringToEnum(Event, text[start + 1 .. end]);
}

/// The first place in `code` (of `file`) where a log line goes around the catalog: a log call
/// that names no event of the catalog first or passes a string literal, a raw writer outside
/// `log_helpers`, or std.log; null if none. Each event named goes into `used`.
fn uncatalogedLog(file: []const u8, code: keys.Code, used: *std.EnumSet(Event)) ?keys.Finding {
    const t = code.text;
    for (0..t.len) |i| {
        switch (t[i]) {
            '.', 's', '@' => {},
            else => continue,
        }
        for (std_log) |l| if (keys.wordAt(t, i, l)) return code.finding(i);
        for (raw_writers) |w| {
            if (!keys.wordAt(t, i, w) or std.mem.endsWith(u8, t[0..i], "fn ")) continue;
            if (!isHelper(file, code.fnAt(i))) return code.finding(i);
        }
        for (event_calls) |c| {
            if (!std.mem.startsWith(u8, t[i..], c)) continue;
            const open = i + c.len - 1;
            if (keys.literalArgument(t, open, "([{")) return code.finding(i);
            used.insert(eventArgument(t, open + 1) orelse return code.finding(i));
        }
    }
    return null;
}

fn expectLog(want: ?usize, file: []const u8, src: []const u8, used: *std.EnumSet(Event)) !void {
    const code = try keys.Code.init(testing.allocator, src);
    defer code.deinit(testing.allocator);
    const f = uncatalogedLog(file, code, used);
    if ((want == null) != (f == null) or (f != null and f.?.line_no != want.?)) {
        std.debug.print("want {?d}, got {?d} for:\n{s}\n", .{ want, if (f) |x| x.line_no else null, src });
        return error.TestUnexpectedResult;
    }
}

test "the log-event lint: what it catches and what it lets through" {
    var used: std.EnumSet(Event) = .initEmpty();
    const caught = [_][]const u8{
        "    self.log(.info, \"device: gone\", .{});",
        "    self.log(level, \"files: {s}\", .{m});",
        "    self.logAt(.warn, \"{s}: {s}\", .{ what, name });",
        "    self.logAt(level, .command_failed, .{});",
        "    self.log(.no_such_event, .{});",
        "    if (x) self.log(.device_gone, .{}) else self.log(.debug, \"y\", .{});",
        "    self.logFail(\"cannot read\", .{});",
        "    return self.logFail(.no_such_event, .{});",
        // A literal on a later line of the call.
        "    self.log(\n        .device_gone,\n        \"device: gone\",\n    );",
        "    self.logAt(.command_failed, .warn, .{\n        what,\n    }, \"x\");",
        // A raw writer outside the helpers: a finished line, an event at any level, a callback.
        "    d.logLine(.err, \"line\");",
        "    d.logLine(.err, msg);",
        "    self.logEvent(.err, .device_gone, .{});",
        "    const f = self.log_fn orelse return;",
        "    if (self.logger) |l| l.func(l.ctx, .err, msg);",
        "    D.sessLog(ctx, .err, msg);",
        // std's log.
        "    std.log.info(\"x\", .{});",
        "const log = std.log;",
        "    @import(\"std\").log.err(\"x\", .{});",
    };
    for (caught) |l| expectLog(1, "daemon.zig", l, &used) catch |e| return e;
    used = .initEmpty();
    const fine = [_][]const u8{
        "    self.log(.device_gone, .{});",
        "    self.logAt(.files_transfer_ended, if (e == error.Timeout) .warn else .err, .{m});",
        "    self.log(.device_released, .{if (r) \", re-attached\" else \" (left)\"});",
        "    .eof => return self.logFail(.hover_guard_off_closed, .{}),",
        "    // self.log(.info, \"in a comment\", .{});",
        "    const s = \"self.log(.info, \\\"x\\\", .{})\";",
        "    \\\\ self.log(.info, \"in a multiline string\", .{});",
        "    fresh.log_fn = self.log_fn;",
        "    self.mouse.?.log_fn = sessLog;",
        "pub fn logLine(self: *Self, level: Level, msg: []const u8) void {}",
        "const stdlog = x.std.logx;",
    };
    for (fine) |l| expectLog(null, "daemon.zig", l, &used) catch |e| return e;
    try testing.expectEqual(@as(usize, 4), used.count());
    // A raw writer inside a helper of its file only.
    const helper_src =
        \\fn sessLog(ctx: ?*anyopaque, level: Level, msg: []const u8) void {
        \\    self.logLine(level, msg);
        \\}
        \\fn other() void {
        \\    self.logLine(.err, msg);
        \\}
    ;
    try expectLog(5, "daemon.zig", helper_src, &used);
    try expectLog(2, "capture.zig", helper_src, &used);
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
    try expectLog(8, "daemon.zig", src, &used);
}

test "every log call of a linted file names an event, and every event is logged somewhere" {
    var used: std.EnumSet(Event) = .initEmpty();
    inline for (keys.linted_files) |name| {
        const code = try keys.Code.init(testing.allocator, @embedFile(name));
        defer code.deinit(testing.allocator);
        if (uncatalogedLog(name, code, &used)) |f| {
            std.debug.print("{s}:{d}: a log line without an event of events.zig (or a raw writer outside the log helpers): {s}\n", .{ name, f.line_no, f.text });
            return error.TestUnexpectedResult;
        }
    }
    var unused = used.complement().iterator();
    var n_unused: usize = 0;
    while (unused.next()) |ev| : (n_unused += 1) std.debug.print("events.zig: .{s} is never logged\n", .{@tagName(ev)});
    try testing.expectEqual(@as(usize, 0), n_unused);
    // Every helper is a function of its file (a stale entry would allow nothing and mislead).
    inline for (log_helpers) |h| {
        const code = try keys.Code.init(testing.allocator, @embedFile(h.file));
        defer code.deinit(testing.allocator);
        for (code.fn_of) |f| {
            if (std.mem.eql(u8, f, h.func)) break;
        } else {
            std.debug.print("events.zig: log_helpers names {s} in {s}, which has no such function\n", .{ h.func, h.file });
            return error.TestUnexpectedResult;
        }
    }
}
