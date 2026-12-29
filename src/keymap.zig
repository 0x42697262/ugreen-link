// SPDX-License-Identifier: GPL-3.0-or-later
//! evdev key and button codes (what libei delivers) to the app's HID report values
//! (docs/mouse-crossing.md 4.1, 4.2).
//!
//! - Keys map to the USB HID keyboard usage of the same physical key (the mapping of Linux
//!   `hid-input.c`), but only usages the macOS app can send (`protocol.key_usages`, from
//!   `KeyCodeTable` @0x1b6e0) are returned. Everything else is dropped.
//! - The eight modifier keys map to a bit of the report's modifier byte, never to a usage: the
//!   bridge keyboard's descriptor has logical max 0x65 for the key slots, so E0..E7 in a slot
//!   would be ignored by the receiving OS.
//! - Buttons map to the app's single button value (1 left, 2 right, 4 middle). Side and extra
//!   buttons are dropped: the app's "any other button = 4" would turn Back into a middle-click
//!   paste on a Linux peer.

const std = @import("std");
const protocol = @import("protocol.zig");
const evdev = @import("evdev.zig");

pub const Key = union(enum) {
    /// A usage for key slot 1 (one of `protocol.key_usages`).
    usage: u8,
    /// A bit of the modifier byte (01 LCtrl .. 80 RGUI).
    modifier: u8,
};

/// evdev code -> HID usage, for codes below 256 (0 = no mapping). Built from the USB HID Usage
/// Tables (keyboard page 0x07) and linux/input-event-codes.h.
const usage_by_code = blk: {
    var t = [_]u8{0} ** 256;
    const pairs = [_][2]u16{
        .{ 1, 0x29 }, // ESC
        .{ 2, 0x1E }, .{ 3, 0x1F }, .{ 4, 0x20 }, .{ 5, 0x21 }, .{ 6, 0x22 }, // 1..5
        .{ 7, 0x23 }, .{ 8, 0x24 }, .{ 9, 0x25 }, .{ 10, 0x26 }, .{ 11, 0x27 }, // 6..0
        .{ 12, 0x2D }, .{ 13, 0x2E }, .{ 14, 0x2A }, .{ 15, 0x2B }, // - = BACKSPACE TAB
        .{ 16, 0x14 }, .{ 17, 0x1A }, .{ 18, 0x08 }, .{ 19, 0x15 }, .{ 20, 0x17 }, // Q W E R T
        .{ 21, 0x1C }, .{ 22, 0x18 }, .{ 23, 0x0C }, .{ 24, 0x12 }, .{ 25, 0x13 }, // Y U I O P
        .{ 26, 0x2F }, .{ 27, 0x30 }, .{ 28, 0x28 }, // [ ] ENTER
        .{ 30, 0x04 }, .{ 31, 0x16 }, .{ 32, 0x07 }, .{ 33, 0x09 }, .{ 34, 0x0A }, // A S D F G
        .{ 35, 0x0B }, .{ 36, 0x0D }, .{ 37, 0x0E }, .{ 38, 0x0F }, // H J K L
        .{ 39, 0x33 }, .{ 40, 0x34 }, .{ 41, 0x35 }, .{ 43, 0x31 }, // ; ' ` backslash
        .{ 44, 0x1D }, .{ 45, 0x1B }, .{ 46, 0x06 }, .{ 47, 0x19 }, .{ 48, 0x05 }, // Z X C V B
        .{ 49, 0x11 }, .{ 50, 0x10 }, .{ 51, 0x36 }, .{ 52, 0x37 }, .{ 53, 0x38 }, // N M , . /
        .{ 55, 0x55 }, .{ 57, 0x2C }, .{ 58, 0x39 }, // KP* SPACE CAPSLOCK
        .{ 59, 0x3A }, .{ 60, 0x3B }, .{ 61, 0x3C }, .{ 62, 0x3D }, .{ 63, 0x3E }, // F1..F5
        .{ 64, 0x3F }, .{ 65, 0x40 }, .{ 66, 0x41 }, .{ 67, 0x42 }, .{ 68, 0x43 }, // F6..F10
        .{ 69, 0x53 }, .{ 70, 0x47 }, // NUMLOCK SCROLLLOCK
        .{ 71, 0x5F }, .{ 72, 0x60 }, .{ 73, 0x61 }, .{ 74, 0x56 }, // KP7 KP8 KP9 KP-
        .{ 75, 0x5C }, .{ 76, 0x5D }, .{ 77, 0x5E }, .{ 78, 0x57 }, // KP4 KP5 KP6 KP+
        .{ 79, 0x59 }, .{ 80, 0x5A }, .{ 81, 0x5B }, .{ 82, 0x62 }, .{ 83, 0x63 }, // KP1 KP2 KP3 KP0 KP.
        .{ 86, 0x64 }, // 102ND (ISO key; not in the app's table, so dropped below)
        .{ 87, 0x44 }, .{ 88, 0x45 }, // F11 F12
        .{ 96, 0x58 }, .{ 98, 0x54 }, .{ 99, 0x46 }, // KPENTER KP/ SYSRQ
        .{ 102, 0x4A }, .{ 103, 0x52 }, .{ 104, 0x4B }, .{ 105, 0x50 }, // HOME UP PGUP LEFT
        .{ 106, 0x4F }, .{ 107, 0x4D }, .{ 108, 0x51 }, .{ 109, 0x4E }, // RIGHT END DOWN PGDN
        .{ 110, 0x49 }, .{ 111, 0x4C }, // INSERT DELETE
        .{ 116, 0x66 }, .{ 117, 0x67 }, .{ 119, 0x48 }, // POWER KP= PAUSE
        .{ 127, 0x65 }, // COMPOSE (Application / Menu key)
        .{ 183, 0x68 }, .{ 184, 0x69 }, .{ 185, 0x6A }, .{ 186, 0x6B }, // F13..F16
        .{ 187, 0x6C }, .{ 188, 0x6D }, .{ 189, 0x6E }, // F17..F19
    };
    for (pairs) |p| t[p[0]] = p[1];
    break :blk t;
};

/// evdev code -> modifier bit.
pub fn modifierBit(code: u32) ?u8 {
    return switch (code) {
        evdev.key_leftctrl => protocol.hid_mod_left_ctrl,
        evdev.key_leftshift => protocol.hid_mod_left_shift,
        evdev.key_leftalt => protocol.hid_mod_left_alt,
        evdev.key_leftmeta => protocol.hid_mod_left_gui,
        evdev.key_rightctrl => protocol.hid_mod_right_ctrl,
        evdev.key_rightshift => protocol.hid_mod_right_shift,
        evdev.key_rightalt => protocol.hid_mod_right_alt,
        evdev.key_rightmeta => protocol.hid_mod_right_gui,
        else => null,
    };
}

/// The report value for an evdev key code, or null if the app could not send it.
pub fn key(code: u32) ?Key {
    if (modifierBit(code)) |b| return .{ .modifier = b };
    if (code >= usage_by_code.len) return null;
    const u = usage_by_code[code];
    if (u == 0 or !protocol.isAppKeyUsage(u)) return null;
    return .{ .usage = u };
}

/// The app's button value for an evdev button code (`SlaveMouseButtonCommand` @0x10760).
pub fn button(code: u32) ?u8 {
    return switch (code) {
        evdev.btn_left => protocol.mouse_button_left,
        evdev.btn_right => protocol.mouse_button_right,
        evdev.btn_middle => protocol.mouse_button_middle,
        else => null,
    };
}

const testing = std.testing;

test "keymap: every mapped key is a usage the app can send, and the gate accepts its report" {
    var mapped: usize = 0;
    var code: u32 = 0;
    while (code < 256) : (code += 1) {
        const k = key(code) orelse continue;
        switch (k) {
            .usage => |u| {
                mapped += 1;
                try testing.expect(protocol.isAllowedHidReport(&protocol.keyReport(0, u)));
            },
            .modifier => |b| try testing.expect(protocol.isAllowedHidReport(&protocol.keyReport(b, 0))),
        }
    }
    // All 100 non-modifier usages of the app's 106 have a Linux key (0x6B..0x6E are F16..F19);
    // the other six (E0..E3, E5, E7) are modifier bits here.
    try testing.expectEqual(@as(usize, 100), mapped);
}

test "keymap: letters, digits, navigation and keypad" {
    try testing.expectEqual(Key{ .usage = 0x04 }, key(30).?); // A
    try testing.expectEqual(Key{ .usage = 0x1D }, key(44).?); // Z
    try testing.expectEqual(Key{ .usage = 0x27 }, key(11).?); // 0
    try testing.expectEqual(Key{ .usage = 0x29 }, key(1).?); // ESC
    try testing.expectEqual(Key{ .usage = 0x52 }, key(103).?); // UP
    try testing.expectEqual(Key{ .usage = 0x4C }, key(111).?); // DELETE
    try testing.expectEqual(Key{ .usage = 0x58 }, key(96).?); // KPENTER
    try testing.expectEqual(Key{ .usage = 0x65 }, key(127).?); // COMPOSE
    try testing.expectEqual(Key{ .usage = 0x6E }, key(189).?); // F19
}

test "keymap: modifiers go to the modifier byte, never to a slot" {
    const want = [_][2]u32{ .{ 29, 0x01 }, .{ 42, 0x02 }, .{ 56, 0x04 }, .{ 125, 0x08 }, .{ 97, 0x10 }, .{ 54, 0x20 }, .{ 100, 0x40 }, .{ 126, 0x80 } };
    for (want) |w| try testing.expectEqual(Key{ .modifier = @intCast(w[1]) }, key(w[0]).?);
}

test "keymap: keys outside the app's table are dropped" {
    // 102ND (0x64), POWER (0x66), KP= (0x67), F13..F15 (0x68..0x6A), media keys, unknown codes.
    for ([_]u32{ 86, 116, 117, 183, 184, 185, 113, 114, 115, 0, 84, 255, 256, 0x110, 99999 }) |c| try testing.expect(key(c) == null);
}

test "keymap: buttons left, right, middle; side and extra are dropped" {
    try testing.expectEqual(@as(?u8, 1), button(0x110));
    try testing.expectEqual(@as(?u8, 2), button(0x111));
    try testing.expectEqual(@as(?u8, 4), button(0x112));
    try testing.expect(button(0x113) == null); // BTN_SIDE
    try testing.expect(button(0x114) == null); // BTN_EXTRA
    try testing.expect(button(30) == null);
}
