// SPDX-License-Identifier: GPL-3.0-or-later
//! UGREEN CM691 host-bridge (05e3:0627) vendor command set.
//!
//! Reference: $RE/notes/protocol.md (static analysis of the macOS app) and the
//! real-app capture in tests/fixtures. Every command the transport may send is listed here;
//! `checkAllowed` is the single gate that raw CDB bytes must pass before they reach the wire.
//!
//! Vendor CDB layout (16 bytes):
//!   [0] 0xF2   [1] checksum   [2] command type   [3] argument
//!   [4..8] data length, big-endian   [8..16] zero, or the HID piggyback report (types 0, 1, 4)
//! The checksum makes all 16 bytes sum to 0 mod 256. Callers never pass it in.

const std = @import("std");
const packet = @import("packet.zig");

pub const vendor_opcode: u8 = 0xF2;
pub const vendor_cdb_len = 16;
/// Vendor CDB bytes: [0] opcode, [1] checksum, [2] command type, [3] argument, [4..8] the data
/// length (big-endian u32), [8..16] a piggybacked HID report.
pub const cdb_opcode_offset = 0;
pub const cdb_checksum_offset = 1;
pub const cdb_type_offset = 2;
pub const cdb_arg_offset = 3;
pub const cdb_len_offset = 4;
pub const cdb_report_offset = 8;

/// Standard-opcode vendor INQUIRY sent once by the app at device open (`createInterface`).
pub const vendor_inquiry_cdb = [6]u8{ 0x12, 0x00, 0x00, 0x55, 0x48, 0x00 };
pub const vendor_inquiry_len: u32 = 0x48;
/// The INQUIRY CDB's allocation length byte (0x48).
pub const inquiry_alloc_len_offset = 4;

/// Timeouts used by the app (`SetTimeoutDuration`).
pub const vendor_timeout_ms: u32 = 6000;
pub const inquiry_timeout_ms: u32 = 1000;

/// Length of a HID report sent with IssueHidCmd (type 2).
pub const hid_report_len: u32 = 8;

/// The only HID report with evidence: queued after a DpConnect transmit (protocol.md section 5).
/// Arbitrary reports would be keyboard/mouse injection into the other PC; Phase 2/3 widens this
/// deliberately, with evidence.
pub const hid_report_dp_connect = [hid_report_len]u8{ 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };

pub const HidReport = [hid_report_len]u8;

/// Report ID 1: relative mouse, `[01, buttons, wheel, dX, dY, 00, 00, 00]`
/// (`SlaveMouseMoveCommand` @0xe6a6..0xe6c6; buttons from `monitorStruct`).
pub const hid_report_id_mouse: u8 = 0x01;
/// Report ID 2: boot keyboard, one key slot, `[02, modifiers, usage, 00 x 5]`
/// (`SendKeyboardCommand` @0x10bb2..0x10bc5; key-up has usage 0, @0x10bff).
pub const hid_report_id_keyboard: u8 = 0x02;
/// Report bytes: [0] the report ID; mouse [1] buttons, bytes from [5] zero; keyboard [1] modifiers,
/// [2..8] the key slots (the app fills only [2]).
pub const hid_id_offset = 0;
pub const hid_buttons_offset = 1;
pub const hid_mouse_pad_offset = 5;
pub const hid_modifiers_offset = 1;
pub const hid_slot_offset = 2;
pub const hid_second_slot_offset = hid_slot_offset + 1;

/// Mouse button byte: one value at a time, never ORed (`SlaveMouseButtonCommand`
/// @0x107ac..0x10831 stores 1, 2 or 4 in `monitorStruct`, 0 on release).
pub const mouse_button_left: u8 = 0x01;
pub const mouse_button_right: u8 = 0x02;
pub const mouse_button_middle: u8 = 0x04;
pub const mouse_buttons = [_]u8{ 0x00, mouse_button_left, mouse_button_right, mouse_button_middle };

/// Every HID usage in the app's `KeyCodeTable` @0x1b6e0 (108 entries of {macOS keycode,
/// usage}, byte 4 of each; 106 distinct values). The only usages the app can put in a keyboard
/// report besides 0 (key-up).
pub const key_usages = [_]u8{
    0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10, 0x11, 0x12, 0x13,
    0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23,
    0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f, 0x30, 0x31, 0x33, 0x34,
    0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f, 0x40, 0x41, 0x42, 0x43, 0x44,
    0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f, 0x50, 0x51, 0x52, 0x53, 0x54,
    0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x5b, 0x5c, 0x5d, 0x5e, 0x5f, 0x60, 0x61, 0x62, 0x63, 0x65,
    0x6b, 0x6c, 0x6d, 0x6e, 0xe0, 0xe1, 0xe2, 0xe3, 0xe5, 0xe7,
};

pub fn isAppKeyUsage(u: u8) bool {
    return std.mem.indexOfScalar(u8, &key_usages, u) != null;
}

/// Key slots of the bridge's boot keyboard report (its HID descriptor, interface 1: 6 x u8 usages,
/// logical max 0x65; OBSERVED, docs/safety.md "6-key rollover"). The app fills only the first.
pub const key_slots = 6;
/// Highest usage the descriptor allows in a slot.
pub const key_slot_max_usage: u8 = 0x65;
/// Keys per keyboard report the app sends.
pub const app_key_rollover: u8 = 1;

/// The type-2 report rule: the DpConnect report, or a mouse / keyboard report in exactly the
/// shape the app builds. Mouse: buttons one of `mouse_buttons`, wheel/dX/dY any int8, bytes 5..7
/// zero. Keyboard: any modifier mask, usage 0 or one of `key_usages`, bytes 3..7 zero.
pub fn isAllowedHidReport(r: []const u8) bool {
    return isAllowedHidReportWith(.{}, r);
}

/// `isAllowedHidReport` with a policy: `key_rollover` > 1 (the daemon's default 6, `KeyRollover`)
/// also allows keyboard reports with 2..key_rollover keys held. Not app-evidenced; descriptor
/// shape, OBSERVED forwarded by the CM691 on the hardware (docs/safety.md "6-key rollover", reports/p3-6kro.md):
/// the usages packed from slot 1, distinct, each in `key_usages` and at most 0x65, the rest zero.
pub fn isAllowedHidReportWith(policy: Policy, r: []const u8) bool {
    if (r.len == hid_report_len and r[hid_id_offset] == hid_report_id_keyboard and r[hid_second_slot_offset] != 0) {
        if (policy.key_rollover <= app_key_rollover) return false;
        var n: usize = 0;
        for (r[hid_slot_offset..], 0..) |u, i| {
            if (u == 0) {
                for (r[hid_slot_offset + i ..]) |z| if (z != 0) return false;
                break;
            }
            if (u > key_slot_max_usage or !isAppKeyUsage(u)) return false;
            if (std.mem.indexOfScalar(u8, r[hid_slot_offset .. hid_slot_offset + i], u) != null) return false;
            n += 1;
        }
        return n <= @min(policy.key_rollover, key_slots);
    }
    return isAllowedHidReportApp(r);
}

fn isAllowedHidReportApp(r: []const u8) bool {
    if (r.len != hid_report_len) return false;
    if (std.mem.eql(u8, r, &hid_report_dp_connect)) return true;
    switch (r[hid_id_offset]) {
        hid_report_id_mouse => {
            if (std.mem.indexOfScalar(u8, &mouse_buttons, r[hid_buttons_offset]) == null) return false;
            for (r[hid_mouse_pad_offset..]) |b| if (b != 0) return false;
            return true;
        },
        hid_report_id_keyboard => {
            if (r[hid_slot_offset] != 0 and !isAppKeyUsage(r[hid_slot_offset])) return false;
            for (r[hid_second_slot_offset..]) |b| if (b != 0) return false;
            return true;
        },
        else => return false,
    }
}

pub fn mouseReport(buttons: u8, wheel: i8, dx: i8, dy: i8) HidReport {
    return .{ hid_report_id_mouse, buttons, @bitCast(wheel), @bitCast(dx), @bitCast(dy), 0, 0, 0 };
}

/// Keyboard report modifier bits and a usage (USB HID Usage Tables, Keyboard page).
pub const hid_mod_left_ctrl: u8 = 0x01;
pub const hid_mod_left_shift: u8 = 0x02;
pub const hid_mod_left_alt: u8 = 0x04;
pub const hid_mod_left_gui: u8 = 0x08;
pub const hid_mod_right_ctrl: u8 = 0x10;
pub const hid_mod_right_shift: u8 = 0x20;
pub const hid_mod_right_alt: u8 = 0x40;
pub const hid_mod_right_gui: u8 = 0x80;
pub const hid_usage_delete: u8 = 0x4C;
pub const hid_usage_caps_lock: u8 = 0x39;
pub const hid_usage_f1: u8 = 0x3A;
pub const hid_usage_insert: u8 = 0x49;
pub const hid_usage_home: u8 = 0x4A;

pub fn keyReport(modifiers: u8, usage: u8) HidReport {
    return .{ hid_report_id_keyboard, modifiers, usage, 0, 0, 0, 0, 0 };
}

/// A keyboard report with up to 6 keys held (`usages` packed from slot 1; 6-key rollover).
pub fn keyReportMulti(modifiers: u8, usages: []const u8) HidReport {
    var r: HidReport = .{ hid_report_id_keyboard, modifiers, 0, 0, 0, 0, 0, 0 };
    const n = @min(usages.len, key_slots);
    @memcpy(r[hid_slot_offset..][0..n], usages[0..n]);
    return r;
}

pub const MouseError = error{ ButtonsNotAllowed, TooManyReports };

/// What this PC holds down on the other PC through the bridge, from the reports already sent.
/// Any abort replaces the rest of a sequence with `releases()`, like the app's release-all path
/// (`HidCmdProc` @0x17d76..0x17de8: `ReleaseSlaveMouseButton` @0xe590 sends `01 00..`,
/// `ReleaseOtherSideKey` @0xe5e5 sends `02 00..`).
pub const HidHeld = struct {
    key: bool = false,
    button: bool = false,

    pub const key_release = keyReport(0, 0);
    pub const button_release = mouseReport(0, 0, 0, 0);

    /// Update after a report reached the device (CSW passed).
    pub fn noteSent(self: *HidHeld, r: HidReport) void {
        switch (r[hid_id_offset]) {
            // Any modifier or any of the 6 slots (6-key rollover: one all-up `02 00..` releases all).
            hid_report_id_keyboard => self.key = !std.mem.allEqual(u8, r[hid_modifiers_offset..], 0),
            hid_report_id_mouse => self.button = r[hid_buttons_offset] != 0,
            else => {},
        }
    }

    pub fn any(self: HidHeld) bool {
        return self.key or self.button;
    }

    /// The most release reports: a key and a button.
    pub const max_releases = 2;

    /// The release reports for what is held (0, 1 or 2 reports).
    pub fn releases(self: HidHeld, out: *[max_releases]HidReport) []HidReport {
        var n: usize = 0;
        if (self.key) {
            out[n] = key_release;
            n += 1;
        }
        if (self.button) {
            out[n] = button_release;
            n += 1;
        }
        return out[0..n];
    }
};

/// The reports one `HidRequest` may expand to (the session's HID queue).
pub const max_request_reports = 32;
/// The largest |dx| and |dy| of a mouse `HidRequest` (the CLI and the socket refuse more).
pub const max_request_move: i32 = std.math.maxInt(i16);
/// The wheel step of a mouse `HidRequest` (an int8 in the report; -128 is refused).
pub const max_request_wheel: i32 = std.math.maxInt(i8);
/// The reports of a key `HidRequest`: the press and the release.
pub const key_request_reports = 2;
/// The largest |dX| and |dY| of one mouse report (int8; -128 is not used).
pub const mouse_step_max: i32 = std.math.maxInt(i8);

/// What `debug hid` asks for.
pub const HidRequest = union(enum) {
    mouse: struct { dx: i32, dy: i32, buttons: u8 = 0, wheel: i8 = 0 },
    /// Press, then release all keys (`02 00 00..`). More than one usage: one report with all of
    /// them held (6-key rollover; the gate needs `Policy.key_rollover`).
    key: struct { usage: u8, modifiers: u8 = 0, more: [key_slots - 1]u8 = .{0} ** (key_slots - 1), n_more: u8 = 0 },

    pub const Error = MouseError || error{UsageNotAllowed};

    pub fn reports(self: HidRequest, out: []HidReport) Error![]HidReport {
        switch (self) {
            .mouse => |m| return mouseMove(m.dx, m.dy, m.buttons, m.wheel, out),
            .key => |k| {
                if (k.usage != 0 and !isAppKeyUsage(k.usage)) return error.UsageNotAllowed;
                if (out.len < key_request_reports) return error.TooManyReports;
                out[0] = keyReport(k.modifiers, k.usage);
                if (k.n_more > 0) {
                    var all: [key_slots]u8 = undefined;
                    all[0] = k.usage;
                    @memcpy(all[1..][0..k.n_more], k.more[0..k.n_more]);
                    const keys = all[0 .. 1 + @as(usize, k.n_more)];
                    for (keys, 0..) |u, i| {
                        if (u == 0 or u > key_slot_max_usage or !isAppKeyUsage(u)) return error.UsageNotAllowed;
                        if (std.mem.indexOfScalar(u8, keys[0..i], u) != null) return error.UsageNotAllowed;
                    }
                    out[0] = keyReportMulti(k.modifiers, keys);
                }
                out[1] = keyReport(0, 0);
                return out[0..key_request_reports];
            },
        }
    }
};

/// Reports for a relative move of (dx, dy) with an optional button held and a wheel step:
/// deltas are split into steps of at most 127 (int8, protocol.md 9.1: the app truncates; we
/// split). With a button, a final release report `01 00 00..` follows.
pub fn mouseMove(dx: i32, dy: i32, buttons: u8, wheel: i8, out: []HidReport) MouseError![]HidReport {
    if (std.mem.indexOfScalar(u8, &mouse_buttons, buttons) == null) return error.ButtonsNotAllowed;
    var n: usize = 0;
    var rx = dx;
    var ry = dy;
    var w = wheel;
    while (true) {
        const sx: i8 = @intCast(std.math.clamp(rx, -mouse_step_max, mouse_step_max));
        const sy: i8 = @intCast(std.math.clamp(ry, -mouse_step_max, mouse_step_max));
        if (n == out.len) return error.TooManyReports;
        out[n] = mouseReport(buttons, w, sx, sy);
        n += 1;
        rx -= sx;
        ry -= sy;
        w = 0;
        if (rx == 0 and ry == 0) break;
    }
    if (buttons != 0) {
        if (n == out.len) return error.TooManyReports;
        out[n] = mouseReport(0, 0, 0, 0);
        n += 1;
    }
    return out[0..n];
}

/// Command types the app has but no phase uses yet. The allowlist rejects them
/// (error.CommandNotEnabled) until a phase needs them: file transfer (9). Abort (5) is enabled in
/// phase 3c (`GlAbortTransfer` @0x19689: cancel of a received file job).
/// Phase 2 enables packet transmit (0) and receive (1), each restricted further below.
pub fn typeEnabled(ty: CommandType) bool {
    return switch (ty) {
        .cmd_file_transfer => false,
        else => true,
    };
}

/// Length of the SwitchKmKey (type 8) data-out payload.
pub const km_key_payload_len = 11;
/// SwitchKmKey payload bytes: [0] the modifier mask, [2] the HID keycode.
pub const km_payload_modifier_offset = 0;
pub const km_payload_keycode_offset = 2;
/// Data length of SendCmd (type 3, out) and GetState (type 4, in).
pub const send_cmd_len: u32 = 1;
pub const get_state_len: u32 = 1;

pub const CommandType = enum(u8) {
    transmit_packet = 0,
    receive_data = 1,
    hid_cmd = 2,
    send_cmd = 3,
    get_state = 4,
    abort_transfer = 5,
    flush_cmd_req = 6,
    switch_ufp = 7,
    switch_km_key = 8,
    cmd_file_transfer = 9,
};

pub const Direction = enum { none, in, out };

/// GlSwitchUFP argument. Only these two values appear in the app.
pub const SwitchUfpArg = enum(u8) {
    /// Sent 400 ms after first init and 10 s after every re-appearance.
    init = 0x01,
    /// "Invoke Port-Switching" (user action).
    invoke = 0x80,

    pub fn fromByte(b: u8) ?SwitchUfpArg {
        return std.meta.intToEnum(SwitchUfpArg, b) catch null;
    }
};

/// SendCmd argument: the only caller passes 0x10 (request to transmit).
pub const send_cmd_request_transmit: u8 = 0x10;
/// The request byte of the SendCmd payload.
pub const send_cmd_request_offset = 0;

/// KM hotkey selection, as indexed by `GlSetKmKey(index)` (jump table @0x16cb0).
/// Index 8 sends nothing in the app, so it has no entry here.
pub const KmKey = enum(u8) {
    L_CTRL = 0,
    L_SHIFT = 1,
    L_ALT = 2,
    L_GUI = 3,
    R_CTRL = 4,
    R_SHIFT = 5,
    R_ALT = 6,
    R_GUI = 7,
    CAPS_LOCK = 9,
    INSERT = 10,
    F1 = 11,
    F2 = 12,
    F3 = 13,
    F4 = 14,
    F5 = 15,
    F6 = 16,
    F7 = 17,
    F8 = 18,
    F9 = 19,
    F10 = 20,
    F11 = 21,
    F12 = 22,
    HOME = 23,
    PAGE_UP = 24,
    DELETE = 25,
    END = 26,
    PAGE_DOWN = 27,

    /// App default when the ini has no KmKey= (mKmkey initial value 1).
    pub const default: KmKey = .L_SHIFT;
    /// The index that sends nothing ("none").
    pub const none_index: u8 = 8;
    /// `parse` also takes the index in decimal.
    const index_radix = 10;

    /// The six keys the macOS settings UI offers (`mKmKeyGroup`).
    pub const ui_choices = [_]KmKey{ .L_CTRL, .L_SHIFT, .L_ALT, .R_CTRL, .R_SHIFT, .R_ALT };

    pub fn index(self: KmKey) u8 {
        return @intFromEnum(self);
    }

    pub fn isUiChoice(self: KmKey) bool {
        return std.mem.indexOfScalar(KmKey, &ui_choices, self) != null;
    }

    /// (modifier mask, HID keycode). Exactly one of the two is non-zero.
    pub fn code(self: KmKey) struct { modifier: u8, keycode: u8 } {
        const i = @intFromEnum(self);
        return switch (self) {
            .L_CTRL, .L_SHIFT, .L_ALT, .L_GUI, .R_CTRL, .R_SHIFT, .R_ALT, .R_GUI => .{
                .modifier = @as(u8, 1) << @intCast(i),
                .keycode = 0,
            },
            .CAPS_LOCK => .{ .modifier = 0, .keycode = hid_usage_caps_lock },
            .INSERT => .{ .modifier = 0, .keycode = hid_usage_insert },
            // F1..F12 = 0x3A..0x45
            .F1, .F2, .F3, .F4, .F5, .F6, .F7, .F8, .F9, .F10, .F11, .F12 => .{
                .modifier = 0,
                .keycode = hid_usage_f1 + (i - @intFromEnum(KmKey.F1)),
            },
            // Home, PgUp, Delete, End, PgDn = 0x4A..0x4E
            .HOME, .PAGE_UP, .DELETE, .END, .PAGE_DOWN => .{
                .modifier = 0,
                .keycode = hid_usage_home + (i - @intFromEnum(KmKey.HOME)),
            },
        };
    }

    /// 11-byte SwitchKmKey payload: [modifier, 0, keycode, 0 x 8].
    pub fn payload(self: KmKey) [km_key_payload_len]u8 {
        const c = self.code();
        var p = [_]u8{0} ** km_key_payload_len;
        p[km_payload_modifier_offset] = c.modifier;
        p[km_payload_keycode_offset] = c.keycode;
        return p;
    }

    /// Case-insensitive name lookup; also accepts the GlSetKmKey index as a decimal number.
    pub fn parse(name: []const u8) ?KmKey {
        inline for (@typeInfo(KmKey).@"enum".fields) |f| {
            if (std.ascii.eqlIgnoreCase(name, f.name)) return @enumFromInt(f.value);
        }
        const n = std.fmt.parseInt(u8, name, index_radix) catch return null;
        return std.meta.intToEnum(KmKey, n) catch null;
    }

    pub fn fromPayload(p: []const u8) ?KmKey {
        if (p.len != km_key_payload_len) return null;
        inline for (@typeInfo(KmKey).@"enum".fields) |f| {
            const k: KmKey = @enumFromInt(f.value);
            if (std.mem.eql(u8, p, &k.payload())) return k;
        }
        return null;
    }
};

/// A command the app sends. This is the only input the encoder accepts.
pub const Command = union(enum) {
    /// INQUIRY `12 00 00 55 48 00`, 72 bytes in.
    vendor_inquiry,
    /// Type 2: data-out HID report `00 01 00 00 00 00 00 00` (queued after a DpConnect).
    hid_cmd,
    /// Type 2 with a mouse or keyboard report (`isAllowedHidReport`).
    hid_report: HidReport,
    /// Type 3: SendCmd(0x10), 1 byte out.
    send_cmd,
    /// Type 4: GetState, 1 byte in (the app always reads 1 byte).
    get_state,
    /// Type 4 carrying the queued HID report `00 01 00 00 00 00 00 00` in the CDB (piggyback,
    /// `GlIssueScsiCommand` @0x8d09..0x8d74): byte 3 = 8, bytes 8..15 = the report.
    get_state_hid,
    /// Type 0: transmit one Data Link packet of 0x800 bytes. The payload comes from the caller
    /// (`Io.out`) and must pass `packet.checkOutbound`.
    transmit_packet,
    /// Type 0 with a longer packet (a clipboard data packet: a multiple of 0x800 up to 0x80000,
    /// `GlTransmitPacket` @0x18aa5 sends the rounded Length). Also checked by `checkOutbound`.
    transmit_long: u32,
    /// Type 1: read `len` bytes of peer packet data (0x800, or a stream's announced size).
    receive_data: u32,
    /// Type 5: GlAbortTransfer (@0x19689), no data (`F2 09 05 00..`, @0x1973f..0x19760).
    abort_transfer,
    /// Type 6.
    flush_cmd_req,
    /// Type 7.
    switch_ufp: SwitchUfpArg,
    /// Type 8: 11 bytes out.
    switch_km_key: KmKey,
};

/// Fully encoded request: CDB, transfer direction/length and, for commands whose payload is
/// fixed by the protocol, the payload itself.
pub const Request = struct {
    cdb_buf: [vendor_cdb_len]u8 = [_]u8{0} ** vendor_cdb_len,
    cdb_len: u8,
    direction: Direction,
    data_len: u32,
    timeout_ms: u32,
    /// Payload built by the encoder (every data-out command has a fixed payload).
    fixed_out_buf: [km_key_payload_len]u8 = [_]u8{0} ** km_key_payload_len,
    fixed_out_len: u8 = 0,

    pub fn cdb(self: *const Request) []const u8 {
        return self.cdb_buf[0..self.cdb_len];
    }

    /// Non-null when the encoder fixed the data-out payload.
    pub fn fixedOut(self: *const Request) ?[]const u8 {
        if (self.fixed_out_len == 0) return null;
        return self.fixed_out_buf[0..self.fixed_out_len];
    }
};

pub const EncodeError = error{};

/// Sum of all bytes mod 256.
pub fn byteSum(bytes: []const u8) u8 {
    var s: u8 = 0;
    for (bytes) |b| s +%= b;
    return s;
}

/// Checksum for byte 1: the value that makes the 16 bytes sum to 0 mod 256, computed with
/// byte 1 treated as 0 (as `GlIssueScsiCommand` does).
pub fn checksum(cdb: *const [vendor_cdb_len]u8) u8 {
    var tmp = cdb.*;
    tmp[cdb_checksum_offset] = 0;
    return 0 -% byteSum(&tmp);
}

fn vendorCdb(ty: CommandType, arg: u8, len: u32) [vendor_cdb_len]u8 {
    var c = [_]u8{0} ** vendor_cdb_len;
    c[cdb_opcode_offset] = vendor_opcode;
    c[cdb_type_offset] = @intFromEnum(ty);
    c[cdb_arg_offset] = arg;
    std.mem.writeInt(u32, c[cdb_len_offset..][0..@sizeOf(u32)], len, .big);
    // Bytes 8..15 stay zero: byte 8 is forced to 0 by the app, and no HID piggyback.
    c[cdb_checksum_offset] = checksum(&c);
    return c;
}

pub fn encode(cmd: Command) EncodeError!Request {
    switch (cmd) {
        .vendor_inquiry => {
            var r = Request{ .cdb_len = vendor_inquiry_cdb.len, .direction = .in, .data_len = vendor_inquiry_len, .timeout_ms = inquiry_timeout_ms };
            @memcpy(r.cdb_buf[0..vendor_inquiry_cdb.len], &vendor_inquiry_cdb);
            return r;
        },
        .hid_cmd => return simple(.hid_cmd, 0, .out, hid_report_len, &hid_report_dp_connect),
        .hid_report => |r| return simple(.hid_cmd, 0, .out, hid_report_len, &r),
        .send_cmd => return simple(.send_cmd, 0, .out, send_cmd_len, &.{send_cmd_request_transmit}),
        .get_state => return simple(.get_state, 0, .in, get_state_len, &.{}),
        .get_state_hid => {
            var r = simple(.get_state, 0, .in, get_state_len, &.{});
            r.cdb_buf[cdb_arg_offset] = hid_report_len;
            @memcpy(r.cdb_buf[cdb_report_offset..][0..hid_report_len], &hid_report_dp_connect);
            r.cdb_buf[cdb_checksum_offset] = checksum(&r.cdb_buf);
            return r;
        },
        .transmit_packet => return simple(.transmit_packet, 0, .out, packet.min_len, &.{}),
        .transmit_long => |len| return simple(.transmit_packet, 0, .out, len, &.{}),
        .receive_data => |len| return simple(.receive_data, 0, .in, len, &.{}),
        .flush_cmd_req => return simple(.flush_cmd_req, 0, .none, 0, &.{}),
        .abort_transfer => return simple(.abort_transfer, 0, .none, 0, &.{}),
        .switch_ufp => |arg| return simple(.switch_ufp, @intFromEnum(arg), .none, 0, &.{}),
        .switch_km_key => |key| return simple(.switch_km_key, 0, .out, km_key_payload_len, &key.payload()),
    }
}

/// The type of an encoded request that can carry a piggybacked HID report: a vendor CDB of type 0, 1
/// or 4 whose byte 3 and bytes 8..15 are still zero (so not a GetState with the DpConnect report).
pub fn piggybackSlot(req: *const Request) ?CommandType {
    if (req.cdb_len != vendor_cdb_len or req.cdb_buf[cdb_opcode_offset] != vendor_opcode) return null;
    const ty = std.meta.intToEnum(CommandType, req.cdb_buf[cdb_type_offset]) catch return null;
    if (!piggybackType(ty) or req.cdb_buf[cdb_arg_offset] != 0) return null;
    for (req.cdb_buf[cdb_report_offset..]) |b| if (b != 0) return null;
    return ty;
}

/// Put `r` into the CDB as the app does (`GlIssueScsiCommand` @0x8d4b, @0x8d57): byte 3 = the
/// report length, bytes 8..15 = the report, then the checksum again (@0x8d79..0x8d9a). Only for a
/// request `piggybackSlot` accepts; the gate checks the result like any other CDB.
pub fn attachPiggyback(req: *Request, r: HidReport) void {
    std.debug.assert(piggybackSlot(req) != null);
    req.cdb_buf[cdb_arg_offset] = hid_report_len;
    @memcpy(req.cdb_buf[cdb_report_offset..][0..hid_report_len], &r);
    req.cdb_buf[cdb_checksum_offset] = checksum(&req.cdb_buf);
}

fn simple(ty: CommandType, arg: u8, dir: Direction, len: u32, fixed: []const u8) Request {
    var r = Request{
        .cdb_buf = vendorCdb(ty, arg, len),
        .cdb_len = vendor_cdb_len,
        .direction = dir,
        .data_len = len,
        .timeout_ms = vendor_timeout_ms,
        .fixed_out_len = @intCast(fixed.len),
    };
    @memcpy(r.fixed_out_buf[0..fixed.len], fixed);
    return r;
}

// ---------------------------------------------------------------------------------------------
// Allowlist
// ---------------------------------------------------------------------------------------------

/// Opt-in widening of the allowlist. The default is the macOS app's behavior.
pub const Policy = struct {
    /// Allow all 27 KM hotkeys of the GlSetKmKey table, not only the 6 the macOS UI offers.
    /// Enabled by `[ugreen-link] AllowExtendedKmKeys=1` or `debug kmkey --extended`.
    extended_km_keys: bool = false,
    /// Keys per keyboard report: 1 (the app) or up to 6 (`[ugreen-link] KeyRollover=6`, or
    /// `debug hid key --multi-key`). Not app-evidenced; OBSERVED on the hardware (docs/safety.md).
    key_rollover: u8 = app_key_rollover,
};

pub const AllowError = error{
    /// CDB length other than 6 (INQUIRY) or 16 (vendor).
    BadCdbLength,
    /// Opcode is neither 0xF2 nor the exact vendor INQUIRY.
    OpcodeNotAllowed,
    /// 6-byte CDB that is not exactly `12 00 00 55 48 00`.
    InquiryNotAllowed,
    /// Vendor CDB bytes do not sum to 0 mod 256.
    BadChecksum,
    /// Command type byte outside 0..9.
    UnknownCommandType,
    /// A type the app has but no phase uses yet (0, 1, 5, 9); see `typeEnabled`.
    CommandNotEnabled,
    /// Byte 3 (argument) not one the app uses for this type.
    ArgumentNotAllowed,
    /// Bytes 8..15 not zero, other than an allowed HID piggyback (`isAllowedPiggyback`).
    TrailingBytesNotAllowed,
    /// Length field (bytes 4..7) not one the app uses for this type.
    LengthNotAllowed,
    /// Transfer direction or transfer length does not match the CDB.
    TransferMismatch,
    /// Data-out payload not one the app sends for this type.
    PayloadNotAllowed,
    /// A KM hotkey outside the 6 UI keys without the extended opt-in (`Policy`).
    KmKeyNotEnabled,
    /// Type-0 payload that is not one of the packets the app builds (see `packet.checkOutbound`).
    PacketNotAllowed,
};

/// The command types that may carry a HID report in their CDB: transmit (0), receive (1) and
/// GetState (4), mask 0x13 (`GlIssueScsiCommand` @0x8d22).
pub fn piggybackType(ty: CommandType) bool {
    return ty == .transmit_packet or ty == .receive_data or ty == .get_state;
}

/// HID piggyback as the app does it (protocol.md 3.4, docs/safety.md "HID piggyback"): byte 3 = 8
/// and bytes 8..15 = the report, on types 0, 1 and 4 only. A mouse or keyboard report must pass the
/// type-2 rule (`isAllowedHidReportWith`); the DpConnect report rides on GetState only (narrower
/// than the app, which may put it on 0/1 too).
fn isAllowedPiggyback(policy: Policy, ty: CommandType, cdb: []const u8) bool {
    if (!piggybackType(ty) or cdb[cdb_arg_offset] != hid_report_len) return false;
    const r = cdb[cdb_report_offset..][0..hid_report_len];
    if (std.mem.eql(u8, r, &hid_report_dp_connect)) return ty == .get_state;
    return isAllowedHidReportWith(policy, r);
}

/// Gate for raw bytes about to be sent. `data_out` must be the exact payload for data-out
/// commands and null otherwise. Accepts only the app's command set (protocol.md section 2).
pub fn checkAllowed(cdb: []const u8, direction: Direction, data_len: u32, data_out: ?[]const u8) AllowError!void {
    return checkAllowedWith(.{}, cdb, direction, data_len, data_out);
}

/// `checkAllowed` with an explicit opt-in policy.
pub fn checkAllowedWith(policy: Policy, cdb: []const u8, direction: Direction, data_len: u32, data_out: ?[]const u8) AllowError!void {
    if (direction == .out) {
        const d = data_out orelse return error.TransferMismatch;
        if (d.len != data_len) return error.TransferMismatch;
    } else if (data_out != null) return error.TransferMismatch;

    if (cdb.len == vendor_inquiry_cdb.len) {
        if (cdb[cdb_opcode_offset] != vendor_inquiry_cdb[cdb_opcode_offset]) return error.OpcodeNotAllowed;
        if (!std.mem.eql(u8, cdb, &vendor_inquiry_cdb)) return error.InquiryNotAllowed;
        if (direction != .in or data_len != vendor_inquiry_len) return error.TransferMismatch;
        return;
    }
    if (cdb.len != vendor_cdb_len) return error.BadCdbLength;
    if (cdb[cdb_opcode_offset] != vendor_opcode) return error.OpcodeNotAllowed;
    if (byteSum(cdb) != 0) return error.BadChecksum;
    const ty = std.meta.intToEnum(CommandType, cdb[cdb_type_offset]) catch return error.UnknownCommandType;
    if (!typeEnabled(ty)) return error.CommandNotEnabled;
    const piggyback = isAllowedPiggyback(policy, ty, cdb);
    if (!piggyback) for (cdb[cdb_report_offset..]) |b| if (b != 0) return error.TrailingBytesNotAllowed;

    const arg = cdb[cdb_arg_offset];
    const len = std.mem.readInt(u32, cdb[cdb_len_offset..][0..@sizeOf(u32)], .big);
    if (ty == .switch_ufp) {
        if (SwitchUfpArg.fromByte(arg) == null) return error.ArgumentNotAllowed;
    } else if (arg != 0 and !piggyback) return error.ArgumentNotAllowed;

    const want: struct { dir: Direction, len_ok: bool } = switch (ty) {
        .cmd_file_transfer => unreachable, // typeEnabled
        .abort_transfer => .{ .dir = .none, .len_ok = len == 0 },
        // 0x800-byte link packets; longer ones only as clipboard data (checkOutbound decides).
        .transmit_packet => .{ .dir = .out, .len_ok = packet.validReadLength(len) },
        .receive_data => .{ .dir = .in, .len_ok = packet.validReadLength(len) },
        .hid_cmd => .{ .dir = .out, .len_ok = len == hid_report_len },
        .send_cmd => .{ .dir = .out, .len_ok = len == send_cmd_len },
        .get_state => .{ .dir = .in, .len_ok = len == get_state_len },
        .flush_cmd_req, .switch_ufp => .{ .dir = .none, .len_ok = len == 0 },
        .switch_km_key => .{ .dir = .out, .len_ok = len == km_key_payload_len },
    };
    if (!want.len_ok) return error.LengthNotAllowed;
    if (direction != want.dir or data_len != len) return error.TransferMismatch;

    switch (ty) {
        .send_cmd => if (data_out.?[send_cmd_request_offset] != send_cmd_request_transmit) return error.PayloadNotAllowed,
        .switch_km_key => {
            const key = KmKey.fromPayload(data_out.?) orelse return error.PayloadNotAllowed;
            if (!key.isUiChoice() and !policy.extended_km_keys) return error.KmKeyNotEnabled;
        },
        .hid_cmd => if (!isAllowedHidReportWith(policy, data_out.?)) return error.PayloadNotAllowed,
        .transmit_packet => packet.checkOutbound(data_out.?) catch return error.PacketNotAllowed,
        else => {},
    }
}

/// Check an encoded request (with the caller's data-out buffer when the encoder did not fix it).
pub fn checkRequest(req: *const Request, data_out: ?[]const u8) AllowError!void {
    return checkRequestWith(.{}, req, data_out);
}

pub fn checkRequestWith(policy: Policy, req: *const Request, data_out: ?[]const u8) AllowError!void {
    const out = req.fixedOut() orelse data_out;
    return checkAllowedWith(policy, req.cdb(), req.direction, req.data_len, if (req.direction == .out) out else null);
}

// ---------------------------------------------------------------------------------------------
// Response decoding
// ---------------------------------------------------------------------------------------------

pub const Role = enum(u8) {
    /// 'H': this host owns the KM ("Master").
    master = 'H',
    /// 'S': the other host owns the KM ("Slave").
    slave = 'S',
    _,

    pub fn letter(self: Role) u8 {
        return @intFromEnum(self);
    }
};

pub const InquiryInfo = struct {
    /// Number of valid bytes (the device returns 55 of 72).
    len: usize,
    /// Offset of "GENE" in the data, if found (0x28 in the capture).
    gene_offset: ?usize,
    /// Byte 0x2e, when present.
    role: ?Role,
    /// Byte 0x2f; the app requires 2.
    version: ?u8,

    pub const role_offset = 0x2e;
    pub const version_offset = 0x2f;
    /// The USB VID and PID bytes (`vid_pid` in `version`).
    pub const vid_pid_offset = 0x24;
    pub const vid_pid_len = 4;
    /// "GENE": the vendor tag, where the app's check finds it.
    pub const vendor_tag = "GENE";
    pub const vendor_tag_offset = 0x28;
    pub const vendor_tag_len = vendor_tag.len;
    /// bcdDevice, little-endian u16.
    pub const bcd_device_offset = 0x31;
    pub const bcd_device_len = @sizeOf(u16);
    /// Data long enough for every field above.
    pub const ids_len = bcd_device_offset + bcd_device_len;
    /// The version byte the app requires.
    pub const app_version: u8 = 2;

    /// The app's checkFwContent acceptance (GENE present, byte 0x2f == 2).
    pub fn matchesApp(self: InquiryInfo) bool {
        return self.gene_offset != null and self.version != null and self.version.? == app_version;
    }
};

/// The link status code (`GlGetHbConnectionStatus` @0x16664), as `code` in `status` and `watch`.
pub const LinkCode = enum(u8) {
    disconnected = 0,
    /// Linked; this side is the slave.
    connected_slave = 1,
    /// Linked; this side is the master.
    connected_master = 3,
    /// The master without a peer (ForceConnected).
    force_connected = 4,
    /// The device failed the INQUIRY check (`ConnectError` bit `connect_error_device`).
    mismatch_device = 0x10,
    /// The peer's DpConnect versions do not match (`ConnectError` bit `connect_error_peer`).
    mismatch_peer = 0x20,

    pub fn int(self: LinkCode) u8 {
        return @intFromEnum(self);
    }
};

/// `ConnectError` bits: the INQUIRY check failed (`checkFwContent` @0xa299).
pub const connect_error_device: u8 = 1;
/// `ConnectError` bits: the peer's DpConnect versions do not match.
pub const connect_error_peer: u8 = 2;

pub fn parseInquiry(data: []const u8) InquiryInfo {
    return .{
        .len = data.len,
        .gene_offset = std.mem.indexOf(u8, data, InquiryInfo.vendor_tag),
        .role = if (data.len > InquiryInfo.role_offset) @enumFromInt(data[InquiryInfo.role_offset]) else null,
        .version = if (data.len > InquiryInfo.version_offset) data[InquiryInfo.version_offset] else null,
    };
}

/// GetState byte 0 (`i8StateCode`).
pub const State = struct {
    raw: u8,

    pub const grant_send_bit: u8 = 0x80;
    pub const peer_data_bit: u8 = 0x10;

    /// Bit 7: the device grants a pending SendCmd(0x10) transmit request.
    pub fn grantSend(self: State) bool {
        return self.raw & grant_send_bit != 0;
    }
    /// Bit 4: data from the peer is waiting (ReceiveData).
    pub fn peerData(self: State) bool {
        return self.raw & peer_data_bit != 0;
    }
    /// Bits 0..2: keyboard LED state (LedChanged).
    pub fn leds(self: State) u3 {
        return @truncate(self.raw);
    }
};

/// The bits of `State.leds` (the HID LED output report's).
pub const led_num: u3 = 1;
pub const led_caps: u3 = 2;
pub const led_scroll: u3 = 4;

// ---------------------------------------------------------------------------------------------
// Tests (golden vectors from files live in tests/golden_test.zig)
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "checksum makes the CDB sum to zero" {
    for (0..10) |t| {
        const c = vendorCdb(@enumFromInt(t), 0, @intCast(t * 3));
        try testing.expectEqual(@as(u8, 0), byteSum(&c));
    }
    const sw = vendorCdb(.switch_ufp, 0x80, 0);
    try testing.expectEqual(@as(u8, 0x87), sw[1]);
}

test "checksum ignores the current byte 1" {
    var c = vendorCdb(.get_state, 0, 1);
    const good = c[1];
    c[1] = 0x5a;
    try testing.expectEqual(good, checksum(&c));
}

test "every encodable command passes the allowlist" {
    var cmds: std.ArrayList(Command) = .empty;
    defer cmds.deinit(testing.allocator);
    try cmds.appendSlice(testing.allocator, &.{
        .vendor_inquiry, .hid_cmd,                 .send_cmd,                  .get_state,
        .flush_cmd_req,  .{ .switch_ufp = .init }, .{ .switch_ufp = .invoke }, .get_state_hid,
        .{ .receive_data = 0x800 }, .{ .receive_data = 0x80000 },
    });
    inline for (@typeInfo(KmKey).@"enum".fields) |f| try cmds.append(testing.allocator, .{ .switch_km_key = @enumFromInt(f.value) });

    for (cmds.items) |cmd| {
        const req = try encode(cmd);
        // Every data-out command has its payload fixed by the encoder.
        if (req.direction == .out) try testing.expect(req.fixedOut() != null);
        try checkRequestWith(.{ .extended_km_keys = true }, &req, null);
    }
}

test "disabled command types are rejected even with app-valid arguments" {
    // protocol.md section 2: file transfer (9). Types 0 and 1 are enabled in phase 2, abort (5) in
    // 3c, exactly as the app sends it.
    try checkAllowed(&cdbWith(5, 0, 0), .none, 0, null);
    try testing.expectError(error.LengthNotAllowed, checkAllowed(&cdbWith(5, 0, 1), .none, 1, null));
    try testing.expectError(error.ArgumentNotAllowed, checkAllowed(&cdbWith(5, 1, 0), .none, 0, null));
    try testing.expectError(error.TransferMismatch, checkAllowed(&cdbWith(5, 0, 0), .in, 0, null));
    try testing.expectError(error.CommandNotEnabled, checkAllowed(&cdbWith(9, 0, 1), .out, 1, &.{0x10}));
}

test "type 0 carries only the app's packet shapes" {
    const c = cdbWith(0, 0, 0x800);
    try testing.expectEqualSlices(u8, &.{ 0xF2, 0x06, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00 }, c[0..8]);
    // The app's CDB with an all-zero packet: not a link packet.
    try testing.expectError(error.PacketNotAllowed, checkAllowed(&c, .out, 0x800, &([_]u8{0} ** 0x800)));
    for ([_]packet.Packet{
        packet.dpConnect(1, .{ .clipboard = true, .arrangement = 0 }),
        packet.dpDisconnect(2),
        packet.dpAlive(3),
    }) |p| try checkAllowed(&c, .out, 0x800, &p);
    // A well-formed 0x85 response (phase 3) is refused.
    var r = packet.dpAlive(4);
    r[0x0C] = 0x85;
    try testing.expectError(error.PacketNotAllowed, checkAllowed(&c, .out, 0x800, &r));
    // Longer lengths: only multiples of 0x800 up to 0x80000, and only for a clipboard data packet.
    const big = [_]u8{0} ** 0x1000;
    try testing.expectError(error.PacketNotAllowed, checkAllowed(&cdbWith(0, 0, 0x1000), .out, 0x1000, &big));
    const odd = [_]u8{0} ** 0x900;
    try testing.expectError(error.LengthNotAllowed, checkAllowed(&cdbWith(0, 0, 0x900), .out, 0x900, &odd));
    var dbuf: [0x1000]u8 = undefined;
    const long = packet.clipData(&dbuf, 3, 2, &([_]u8{0x61} ** 0x7F0), 0);
    try testing.expectEqual(@as(usize, 0x1000), long.len);
    try checkAllowed(&cdbWith(0, 0, 0x1000), .out, 0x1000, long);
    try checkRequest(&(try encode(.{ .transmit_long = 0x1000 })), long);
    // Encoder: type 0, 0x800 out, payload supplied by the caller.
    const req = try encode(.transmit_packet);
    try testing.expectEqualSlices(u8, &c, req.cdb());
    try testing.expect(req.fixedOut() == null);
    try checkRequest(&req, &packet.dpAlive(9));
    try testing.expectError(error.TransferMismatch, checkRequest(&req, null));
}

test "type 1 reads 0x800 .. 0x80000 in steps of 0x800" {
    try checkAllowed(&cdbWith(1, 0, 0x800), .in, 0x800, null);
    try checkAllowed(&cdbWith(1, 0, 0x80000), .in, 0x80000, null);
    try testing.expectError(error.LengthNotAllowed, checkAllowed(&cdbWith(1, 0, 0x100), .in, 0x100, null));
    try testing.expectError(error.LengthNotAllowed, checkAllowed(&cdbWith(1, 0, 0x80800), .in, 0x80800, null));
    try testing.expectError(error.LengthNotAllowed, checkAllowed(&cdbWith(1, 0, 0), .in, 0, null));
    try testing.expectError(error.TransferMismatch, checkAllowed(&cdbWith(1, 0, 0x800), .out, 0x800, &([_]u8{0} ** 0x800)));
    const req = try encode(.{ .receive_data = 0x800 });
    try testing.expectEqualSlices(u8, &.{ 0xF2, 0x05, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00 }, req.cdb()[0..8]);
}

test "hid_cmd: the DpConnect report, and mouse/keyboard reports only in the app's shapes" {
    const req = try encode(.hid_cmd);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 0, 0, 0, 0, 0, 0 }, req.fixedOut().?);
    const c = cdbWith(2, 0, 8);
    try checkAllowed(&c, .out, 8, &hid_report_dp_connect);
    // Mouse: [01, buttons in {0,1,2,4}, wheel, dX, dY, 0, 0, 0], any int8 deltas.
    try checkAllowed(&c, .out, 8, &.{ 0x01, 0, 0, 100, 0, 0, 0, 0 });
    try checkAllowed(&c, .out, 8, &.{ 0x01, 4, 0xFF, 0x81, 0x7F, 0, 0, 0 });
    try checkAllowed(&c, .out, 8, &.{ 0x01, 1, 0, 0, 0, 0, 0, 0 });
    // Keyboard: [02, any modifier mask, usage 0 or in KeyCodeTable, 0 x 5].
    try checkAllowed(&c, .out, 8, &.{ 0x02, 0, 0x04, 0, 0, 0, 0, 0 });
    try checkAllowed(&c, .out, 8, &.{ 0x02, 0xFF, 0xE7, 0, 0, 0, 0, 0 });
    try checkAllowed(&c, .out, 8, &.{ 0x02, 0x02, 0, 0, 0, 0, 0, 0 });
    const bad = [_][8]u8{
        .{ 0, 0, 0, 0, 0, 0, 0, 0 }, // report ID 0 other than the DpConnect report
        .{ 0, 1, 0, 0, 0, 0, 0, 1 },
        .{ 0x03, 0, 0, 0, 0, 0, 0, 0 }, // unknown report ID
        .{ 0x01, 3, 0, 0, 0, 0, 0, 0 }, // ORed buttons (the app sends one value)
        .{ 0x01, 8, 0, 0, 0, 0, 0, 0 }, // button 4/5
        .{ 0x01, 0, 0, 1, 1, 1, 0, 0 }, // byte 5 (horizontal wheel?) not in the app's report
        .{ 0x01, 0, 0, 1, 1, 0, 0, 1 },
        .{ 0x02, 0, 0x32, 0, 0, 0, 0, 0 }, // usage not in KeyCodeTable (Non-US #)
        .{ 0x02, 0, 0x66, 0, 0, 0, 0, 0 }, // Power
        .{ 0x02, 0, 0xE4, 0, 0, 0, 0, 0 }, // RCtrl usage: the table has 0x10 there (app bug)
        .{ 0x02, 0, 0x04, 0x05, 0, 0, 0, 0 }, // a second key slot
        .{ 0x02, 0, 0x04, 0, 0, 0, 0, 0x01 },
    };
    for (bad) |r| {
        checkAllowed(&c, .out, 8, &r) catch continue;
        std.debug.print("report {x} accepted\n", .{r});
        return error.TestExpectedError;
    }
    // The encoder puts the report in the data-out phase of the app's CDB.
    const kr = try encode(.{ .hid_report = keyReport(0x02, 0x04) });
    try testing.expectEqualSlices(u8, &c, kr.cdb());
    try testing.expectEqualSlices(u8, &.{ 2, 2, 4, 0, 0, 0, 0, 0 }, kr.fixedOut().?);
    try checkRequest(&kr, null);
}

test "key usages are exactly KeyCodeTable @0x1b6e0 (106 distinct values)" {
    try testing.expectEqual(@as(usize, 106), key_usages.len);
    for (key_usages[1..], 0..) |u, i| try testing.expect(u > key_usages[i]); // sorted, distinct
    try testing.expect(isAppKeyUsage(0x29)); // Escape, the table's first entry (keycode 0x35)
    try testing.expect(isAppKeyUsage(0x65)); // the last entry (keycode 0x6e)
    try testing.expect(!isAppKeyUsage(0x00));
    try testing.expect(!isAppKeyUsage(0x32));
}

test "mouse moves split into int8 steps; a held button is released at the end" {
    var buf: [16]HidReport = undefined;
    const one = try mouseMove(100, 0, 0, 0, &buf);
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 100, 0, 0, 0, 0 }, &one[0]);
    const big = try mouseMove(300, -130, 0, -1, &buf);
    try testing.expectEqual(@as(usize, 3), big.len);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0xFF, 127, 0x81, 0, 0, 0 }, &big[0]); // wheel once
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 127, 0xFD, 0, 0, 0 }, &big[1]);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 46, 0, 0, 0, 0 }, &big[2]);
    const click = try mouseMove(0, 0, 1, 0, &buf);
    try testing.expectEqual(@as(usize, 2), click.len);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 0, 0, 0, 0, 0, 0 }, &click[0]);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &click[1]);
    try testing.expectError(error.ButtonsNotAllowed, mouseMove(0, 0, 3, 0, &buf));
    for (big) |r| try testing.expect(isAllowedHidReport(&r));
}

fn cdbWith(ty: u8, arg: u8, len: u32) [16]u8 {
    var c = [_]u8{0} ** 16;
    c[0] = 0xF2;
    c[2] = ty;
    c[3] = arg;
    std.mem.writeInt(u32, c[4..8], len, .big);
    c[1] = checksum(&c);
    return c;
}

test "allowlist rejects disallowed CDBs" {
    const E = AllowError;
    const cases = [_]struct { cdb: []const u8, dir: Direction, len: u32, out: ?[]const u8, err: E }{
        // Standard SCSI commands the app never sends.
        .{ .cdb = &[_]u8{ 0x00, 0, 0, 0, 0, 0 }, .dir = .none, .len = 0, .out = null, .err = error.OpcodeNotAllowed }, // TEST UNIT READY
        .{ .cdb = &[_]u8{ 0x03, 0, 0, 0, 0x12, 0 }, .dir = .in, .len = 18, .out = null, .err = error.OpcodeNotAllowed }, // REQUEST SENSE
        .{ .cdb = &[_]u8{ 0x12, 0, 0, 0, 0x24, 0 }, .dir = .in, .len = 36, .out = null, .err = error.InquiryNotAllowed }, // standard INQUIRY
        .{ .cdb = &[_]u8{ 0x12, 0, 0, 0x55, 0x24, 0 }, .dir = .in, .len = 36, .out = null, .err = error.InquiryNotAllowed },
        .{ .cdb = &[_]u8{ 0x2a, 0, 0, 0, 0, 0, 0, 0, 1, 0 }, .dir = .out, .len = 1, .out = &[_]u8{0}, .err = error.BadCdbLength }, // WRITE(10)
        .{ .cdb = &([_]u8{0x3B} ++ [_]u8{0} ** 15), .dir = .none, .len = 0, .out = null, .err = error.OpcodeNotAllowed }, // WRITE BUFFER (firmware)
        // INQUIRY with the wrong transfer.
        .{ .cdb = &vendor_inquiry_cdb, .dir = .in, .len = 8, .out = null, .err = error.TransferMismatch },
        // Bad checksum.
        .{ .cdb = &[_]u8{ 0xF2, 0x88, 0x07, 0x80 } ++ [_]u8{0} ** 12, .dir = .none, .len = 0, .out = null, .err = error.BadChecksum },
        // Unknown type 10, 0xff.
        .{ .cdb = &cdbWith(10, 0, 0), .dir = .none, .len = 0, .out = null, .err = error.UnknownCommandType },
        .{ .cdb = &cdbWith(0xff, 0, 0), .dir = .none, .len = 0, .out = null, .err = error.UnknownCommandType },
        // SwitchUFP with arguments the app never uses (no direct port select).
        .{ .cdb = &cdbWith(7, 0x00, 0), .dir = .none, .len = 0, .out = null, .err = error.ArgumentNotAllowed },
        .{ .cdb = &cdbWith(7, 0x02, 0), .dir = .none, .len = 0, .out = null, .err = error.ArgumentNotAllowed },
        .{ .cdb = &cdbWith(7, 0x81, 0), .dir = .none, .len = 0, .out = null, .err = error.ArgumentNotAllowed },
        // Argument byte on a type that has none.
        .{ .cdb = &cdbWith(6, 0x01, 0), .dir = .none, .len = 0, .out = null, .err = error.ArgumentNotAllowed },
        // GetState with a length the app does not use (sg_raw test used 8).
        .{ .cdb = &cdbWith(4, 0, 8), .dir = .in, .len = 8, .out = null, .err = error.LengthNotAllowed },
        // Packet-layer read with a length the app never uses.
        .{ .cdb = &cdbWith(1, 0, 0x100), .dir = .in, .len = 0x100, .out = null, .err = error.LengthNotAllowed },
        // Disabled types.
        .{ .cdb = &cdbWith(9, 0, 0), .dir = .none, .len = 0, .out = null, .err = error.CommandNotEnabled },
        // Right direction, but the transfer length differs from the CDB length field.
        .{ .cdb = &cdbWith(4, 0, 1), .dir = .in, .len = 8, .out = null, .err = error.TransferMismatch },
        .{ .cdb = &cdbWith(8, 0, 11), .dir = .out, .len = 12, .out = &([_]u8{0x02} ++ [_]u8{0} ** 11), .err = error.TransferMismatch },
        // hid_cmd with a report length other than 8.
        .{ .cdb = &cdbWith(2, 0, 7), .dir = .out, .len = 7, .out = &[_]u8{ 0, 1, 0, 0, 0, 0, 0 }, .err = error.LengthNotAllowed },
        .{ .cdb = &cdbWith(2, 0, 9), .dir = .out, .len = 9, .out = &[_]u8{ 0, 1, 0, 0, 0, 0, 0, 0, 0 }, .err = error.LengthNotAllowed },
        // Direction mismatch.
        .{ .cdb = &cdbWith(4, 0, 1), .dir = .out, .len = 1, .out = &[_]u8{0}, .err = error.TransferMismatch },
        .{ .cdb = &cdbWith(7, 0x80, 0), .dir = .in, .len = 0, .out = null, .err = error.TransferMismatch },
        // Data-out payloads the app never sends.
        .{ .cdb = &cdbWith(3, 0, 1), .dir = .out, .len = 1, .out = &[_]u8{0x11}, .err = error.PayloadNotAllowed },
        .{ .cdb = &cdbWith(9, 0, 1), .dir = .out, .len = 1, .out = &[_]u8{0x01}, .err = error.CommandNotEnabled },
        .{ .cdb = &cdbWith(8, 0, 11), .dir = .out, .len = 11, .out = &[_]u8{ 0x03, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .err = error.PayloadNotAllowed },
        .{ .cdb = &cdbWith(8, 0, 11), .dir = .out, .len = 11, .out = &[_]u8{ 0x02, 0, 0x39, 0, 0, 0, 0, 0, 0, 0, 0 }, .err = error.PayloadNotAllowed },
        .{ .cdb = &cdbWith(8, 0, 11), .dir = .out, .len = 11, .out = &[_]u8{ 0, 0, 0x04, 0, 0, 0, 0, 0, 0, 0, 0 }, .err = error.PayloadNotAllowed },
        .{ .cdb = &cdbWith(8, 0, 11), .dir = .out, .len = 11, .out = &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .err = error.PayloadNotAllowed }, // index 8 = nothing
        .{ .cdb = &cdbWith(8, 0, 12), .dir = .out, .len = 12, .out = &([_]u8{0x02} ++ [_]u8{0} ** 11), .err = error.LengthNotAllowed },
        // Data-out without a payload / with the wrong size.
        .{ .cdb = &cdbWith(3, 0, 1), .dir = .out, .len = 1, .out = null, .err = error.TransferMismatch },
        .{ .cdb = &cdbWith(3, 0, 1), .dir = .out, .len = 1, .out = &[_]u8{ 0x10, 0x10 }, .err = error.TransferMismatch },
        // Payload on a no-data command.
        .{ .cdb = &cdbWith(6, 0, 0), .dir = .none, .len = 0, .out = &[_]u8{0x10}, .err = error.TransferMismatch },
    };
    for (cases, 0..) |c, i| {
        checkAllowed(c.cdb, c.dir, c.len, c.out) catch |e| {
            if (e != c.err) {
                std.debug.print("case {d}: expected {s}, got {s}\n", .{ i, @errorName(c.err), @errorName(e) });
                return error.TestUnexpectedError;
            }
            continue;
        };
        std.debug.print("case {d}: accepted, expected {s}\n", .{ i, @errorName(c.err) });
        return error.TestExpectedError;
    }
}

test "allowlist rejects a piggyback length without a report, and stray trailing bytes" {
    // Piggyback = byte 3 report length + report in bytes 8..15.
    var c = cdbWith(4, 8, 1);
    try testing.expectError(error.ArgumentNotAllowed, checkAllowed(&c, .in, 1, null));
    // Report ID 0 other than the DpConnect report is no report (`01 00..` would be a mouse report).
    c[10] = 0x01;
    c[1] = checksum(&c);
    try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&c, .in, 1, null));
    var d = cdbWith(6, 0, 0);
    d[15] = 0x01;
    d[1] = 0;
    d[1] = checksum(&d);
    try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&d, .none, 0, null));
}

fn expectRefused(r: AllowError!void) !void {
    r catch |e| switch (e) {
        error.TrailingBytesNotAllowed, error.ArgumentNotAllowed => return,
        else => return e,
    };
    return error.TestExpectedError;
}

fn withPiggyback(ty: u8, len: u32, report: [8]u8) [16]u8 {
    var c = cdbWith(ty, 0, len);
    c[3] = 8;
    @memcpy(c[8..16], &report);
    c[1] = 0;
    c[1] = checksum(&c);
    return c;
}

test "GetState piggyback: exactly F2 00 04 08 00 00 00 01 00 01 00.. with the evidenced report" {
    const req = try encode(.get_state_hid);
    const want = [_]u8{ 0xF2, 0x00, 0x04, 0x08, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try testing.expectEqualSlices(u8, &want, req.cdb());
    try checkRequest(&req, null);
    try testing.expectEqual(Direction.in, req.direction);
    try testing.expectEqual(@as(u32, 1), req.data_len);
    // The DpConnect report on other types: refused (the app may use 0/1 too; ugreen-link does not).
    try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&withPiggyback(1, 0x800, hid_report_dp_connect), .in, 0x800, null));
    try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&withPiggyback(6, 0, hid_report_dp_connect), .none, 0, null));
    try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&withPiggyback(3, 1, hid_report_dp_connect), .out, 1, &.{0x10}));
    // Wrong report length byte with the right report.
    var c = withPiggyback(4, 1, hid_report_dp_connect);
    c[3] = 7;
    c[1] = 0;
    c[1] = checksum(&c);
    try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&c, .in, 1, null));
}

test "HID piggyback (GlIssueScsiCommand @0x8d22): mouse and keyboard reports on types 0, 1 and 4 under the type-2 rule; nothing else" {
    const mouse = mouseReport(1, -1, 5, -5);
    const key = keyReport(0x02, 0x04);
    const pkt = packet.dpAlive(3);
    for ([_]HidReport{ mouse, key, HidHeld.key_release, HidHeld.button_release }) |r| {
        try checkAllowed(&withPiggyback(4, 1, r), .in, 1, null);
        try checkAllowed(&withPiggyback(1, 0x800, r), .in, 0x800, null);
        try checkAllowed(&withPiggyback(1, 0x80000, r), .in, 0x80000, null);
        try checkAllowed(&withPiggyback(0, 0x800, r), .out, 0x800, &pkt);
        // Every other type: refused, the type-2 report rule notwithstanding.
        try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&withPiggyback(2, 8, r), .out, 8, &r));
        try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&withPiggyback(3, 1, r), .out, 1, &.{0x10}));
        try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&withPiggyback(5, 0, r), .none, 0, null));
        try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&withPiggyback(6, 0, r), .none, 0, null));
        try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&withPiggyback(8, 11, r), .out, 11, &KmKey.L_SHIFT.payload()));
        var sw = withPiggyback(7, 0, r);
        sw[3] = 0x80;
        sw[1] = checksum(&sw);
        try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&sw, .none, 0, null));
        // Byte 3 other than 8 with the report: refused.
        for ([_]u8{ 0, 1, 7, 9, 0x80 }) |b3| {
            var c = withPiggyback(1, 0x800, r);
            c[3] = b3;
            c[1] = checksum(&c);
            try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&c, .in, 0x800, null));
        }
    }
    // The data phase stays checked as before: a piggyback does not let a packet the gate refuses through.
    try testing.expectError(error.PacketNotAllowed, checkAllowed(&withPiggyback(0, 0x800, mouse), .out, 0x800, &([_]u8{0} ** 0x800)));
    // Reports the type-2 rule refuses are refused here too.
    const bad = [_][8]u8{
        .{ 0, 0, 0, 0, 0, 0, 0, 0 },
        .{ 0x01, 3, 0, 0, 0, 0, 0, 0 }, // ORed buttons
        .{ 0x01, 0, 0, 1, 1, 1, 0, 0 }, // byte 5
        .{ 0x02, 0, 0x32, 0, 0, 0, 0, 0 }, // usage not in KeyCodeTable
        .{ 0x03, 0, 0, 0, 0, 0, 0, 0 }, // report ID 3
        .{ 0x02, 0, 0x04, 0x05, 0, 0, 0, 0 }, // a second key without the rollover policy
    };
    for (bad) |r| {
        // An all-zero tail is no piggyback at all: byte 3 alone is refused as an argument.
        try expectRefused(checkAllowed(&withPiggyback(4, 1, r), .in, 1, null));
        try expectRefused(checkAllowed(&withPiggyback(1, 0x800, r), .in, 0x800, null));
        try expectRefused(checkAllowed(&withPiggyback(0, 0x800, r), .out, 0x800, &pkt));
    }
    // The rollover policy applies as for type 2.
    const two = keyReportMulti(0, &.{ 0x04, 0x05 });
    try checkAllowedWith(.{ .key_rollover = 6 }, &withPiggyback(1, 0x800, two), .in, 0x800, null);
    // The DpConnect report stays on GetState only.
    try testing.expectError(error.TrailingBytesNotAllowed, checkAllowed(&withPiggyback(0, 0x800, hid_report_dp_connect), .out, 0x800, &pkt));
}

test "attachPiggyback: types 0, 1 and 4 with an empty slot only; byte 3, bytes 8..15, checksum; the gate passes the result" {
    const r = mouseReport(2, 0, -3, 7);
    var gs = try encode(.get_state);
    try testing.expectEqual(CommandType.get_state, piggybackSlot(&gs).?);
    attachPiggyback(&gs, r);
    try testing.expectEqualSlices(u8, &withPiggyback(4, 1, r), gs.cdb());
    try testing.expectEqual(@as(u8, 0), byteSum(gs.cdb()));
    try checkRequest(&gs, null);
    // Taken: no second report.
    try testing.expectEqual(@as(?CommandType, null), piggybackSlot(&gs));
    var rd = try encode(.{ .receive_data = 0x1000 });
    attachPiggyback(&rd, r);
    try testing.expectEqualSlices(u8, &withPiggyback(1, 0x1000, r), rd.cdb());
    try checkRequest(&rd, null);
    var tx = try encode(.transmit_packet);
    attachPiggyback(&tx, r);
    try testing.expectEqualSlices(u8, &withPiggyback(0, 0x800, r), tx.cdb());
    try checkRequest(&tx, &packet.dpAlive(2));
    var tl = try encode(.{ .transmit_long = 0x1000 });
    try testing.expectEqual(CommandType.transmit_packet, piggybackSlot(&tl).?);
    // No slot: the DpConnect GetState, and every other command.
    try testing.expectEqual(@as(?CommandType, null), piggybackSlot(&(try encode(.get_state_hid))));
    for ([_]Command{ .vendor_inquiry, .hid_cmd, .{ .hid_report = r }, .send_cmd, .flush_cmd_req, .abort_transfer, .{ .switch_ufp = .init }, .{ .switch_km_key = .L_SHIFT } }) |c| {
        try testing.expectEqual(@as(?CommandType, null), piggybackSlot(&(try encode(c))));
    }
}

test "KmKey payload for every allowed key" {
    // Modifier keys: one bit each, keycode 0.
    const mods = [_]struct { KmKey, u8 }{
        .{ .L_CTRL, 0x01 }, .{ .L_SHIFT, 0x02 }, .{ .L_ALT, 0x04 }, .{ .L_GUI, 0x08 },
        .{ .R_CTRL, 0x10 }, .{ .R_SHIFT, 0x20 }, .{ .R_ALT, 0x40 }, .{ .R_GUI, 0x80 },
    };
    for (mods) |m| {
        const p = m[0].payload();
        try testing.expectEqual(m[1], p[0]);
        for (p[1..]) |b| try testing.expectEqual(@as(u8, 0), b);
    }
    const keys = [_]struct { KmKey, u8 }{
        .{ .CAPS_LOCK, 0x39 }, .{ .INSERT, 0x49 }, .{ .F1, 0x3A },  .{ .F2, 0x3B },
        .{ .F3, 0x3C },        .{ .F4, 0x3D },     .{ .F5, 0x3E },  .{ .F6, 0x3F },
        .{ .F7, 0x40 },        .{ .F8, 0x41 },     .{ .F9, 0x42 },  .{ .F10, 0x43 },
        .{ .F11, 0x44 },       .{ .F12, 0x45 },    .{ .HOME, 0x4A }, .{ .PAGE_UP, 0x4B },
        .{ .DELETE, 0x4C },    .{ .END, 0x4D },    .{ .PAGE_DOWN, 0x4E },
    };
    for (keys) |k| {
        const p = k[0].payload();
        try testing.expectEqual(@as(u8, 0), p[0]);
        try testing.expectEqual(@as(u8, 0), p[1]);
        try testing.expectEqual(k[1], p[2]);
        for (p[3..]) |b| try testing.expectEqual(@as(u8, 0), b);
    }
    // Every enum member is covered above, and the payload round-trips.
    try testing.expectEqual(@typeInfo(KmKey).@"enum".fields.len, mods.len + keys.len);
    inline for (@typeInfo(KmKey).@"enum".fields) |f| {
        const k: KmKey = @enumFromInt(f.value);
        try testing.expectEqual(k, KmKey.fromPayload(&k.payload()).?);
    }
    try testing.expectEqual(KmKey.L_SHIFT, KmKey.default);
    try testing.expectEqualSlices(KmKey, &.{ .L_CTRL, .L_SHIFT, .L_ALT, .R_CTRL, .R_SHIFT, .R_ALT }, &KmKey.ui_choices);
}

test "KmKey name parsing" {
    try testing.expectEqual(KmKey.L_SHIFT, KmKey.parse("L_SHIFT").?);
    try testing.expectEqual(KmKey.R_ALT, KmKey.parse("r_alt").?);
    try testing.expectEqual(KmKey.F12, KmKey.parse("22").?);
    try testing.expectEqual(@as(?KmKey, null), KmKey.parse("8"));
    try testing.expectEqual(@as(?KmKey, null), KmKey.parse("SHIFT"));
}

test "GetState bits" {
    const s = State{ .raw = 0x93 };
    try testing.expect(s.grantSend());
    try testing.expect(s.peerData());
    try testing.expectEqual(@as(u3, 3), s.leds());
    try testing.expect(!(State{ .raw = 0 }).grantSend());
}

test "KmKey policy: 6 UI keys by default, all 27 only with the extended opt-in" {
    const c = cdbWith(8, 0, 11);
    inline for (@typeInfo(KmKey).@"enum".fields) |f| {
        const k: KmKey = @enumFromInt(f.value);
        const p = k.payload();
        try checkAllowedWith(.{ .extended_km_keys = true }, &c, .out, 11, &p);
        if (k.isUiChoice()) {
            try checkAllowed(&c, .out, 11, &p);
        } else {
            try testing.expectError(error.KmKeyNotEnabled, checkAllowed(&c, .out, 11, &p));
        }
    }
    // The opt-in does not widen anything else.
    try testing.expectError(error.PayloadNotAllowed, checkAllowedWith(.{ .extended_km_keys = true }, &c, .out, 11, &([_]u8{0x03} ++ [_]u8{0} ** 10)));
    try testing.expectError(error.ArgumentNotAllowed, checkAllowedWith(.{ .extended_km_keys = true }, &cdbWith(7, 0x02, 0), .none, 0, null));
}

test "6-key rollover: only with the policy; packed, distinct, app usages up to 0x65, zero padded" {
    const six = Policy{ .key_rollover = 6 };
    const two = Policy{ .key_rollover = 2 };
    const r2 = keyReportMulti(0x02, &.{ 0x04, 0x05 });
    try testing.expect(!isAllowedHidReport(&r2));
    try testing.expect(isAllowedHidReportWith(six, &r2));
    try testing.expect(isAllowedHidReportWith(two, &r2));
    const r6 = keyReportMulti(0, &.{ 0x04, 0x05, 0x06, 0x07, 0x08, 0x65 });
    try testing.expect(isAllowedHidReportWith(six, &r6));
    try testing.expect(!isAllowedHidReportWith(two, &r6)); // more keys than the rollover
    // Duplicates, a gap, a usage over 0x65, one not in KeyCodeTable: refused.
    try testing.expect(!isAllowedHidReportWith(six, &keyReportMulti(0, &.{ 0x04, 0x04 })));
    try testing.expect(!isAllowedHidReportWith(six, &[_]u8{ 2, 0, 0x04, 0, 0x05, 0, 0, 0 }));
    try testing.expect(!isAllowedHidReportWith(six, &[_]u8{ 2, 0, 0, 0x05, 0, 0, 0, 0 }));
    try testing.expect(!isAllowedHidReportWith(six, &keyReportMulti(0, &.{ 0x04, 0x6b })));
    try testing.expect(!isAllowedHidReportWith(six, &keyReportMulti(0, &.{ 0x04, 0xe0 })));
    try testing.expect(!isAllowedHidReportWith(six, &keyReportMulti(0, &.{ 0x04, 0x32 })));
    try testing.expect(!isAllowedHidReportWith(six, &keyReportMulti(0, &.{ 0x04, 0x01 })));
    // One key stays the app's rule (0x6b and modifiers' usages allowed in slot 1).
    try testing.expect(isAllowedHidReportWith(six, &keyReport(0, 0x6b)));
    // Mouse reports unchanged.
    try testing.expect(!isAllowedHidReportWith(six, &[_]u8{ 1, 3, 0, 0, 0, 0, 0, 0 }));
    // The CDB gate follows the policy.
    const req = try encode(.{ .hid_report = r2 });
    try testing.expectError(error.PayloadNotAllowed, checkRequest(&req, &r2));
    try checkRequestWith(six, &req, &r2);
    // The ledger: any slot is a held key.
    var held = HidHeld{};
    held.noteSent(keyReportMulti(0, &.{ 0x04, 0x05 }));
    try testing.expect(held.key);
    held.noteSent(keyReportMulti(0, &.{0x05}));
    try testing.expect(held.key);
    held.noteSent(HidHeld.key_release);
    try testing.expect(!held.key);
    held.noteSent([_]u8{ 2, 0, 0, 0, 0, 0, 0, 0x07 });
    try testing.expect(held.key);
    // debug hid key with several usages.
    var out: [4]HidReport = undefined;
    const rq = HidRequest{ .key = .{ .usage = 0x04, .more = .{ 0x05, 0x06, 0, 0, 0 }, .n_more = 2 } };
    const rs = try rq.reports(&out);
    try testing.expectEqualSlices(u8, &keyReportMulti(0, &.{ 0x04, 0x05, 0x06 }), &rs[0]);
    try testing.expectEqualSlices(u8, &keyReport(0, 0), &rs[1]);
    try testing.expectError(error.UsageNotAllowed, (HidRequest{ .key = .{ .usage = 0x04, .more = .{ 0x04, 0, 0, 0, 0 }, .n_more = 1 } }).reports(&out));
    try testing.expectError(error.UsageNotAllowed, (HidRequest{ .key = .{ .usage = 0x04, .more = .{ 0xe0, 0, 0, 0, 0 }, .n_more = 1 } }).reports(&out));
}
