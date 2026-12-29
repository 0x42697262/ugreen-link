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

/// One evdev key and its HID usage: the kernel's name (linux/input-event-codes.h, without
/// `KEY_`), the evdev code and the usage on the keyboard page 0x07.
const Row = struct { name: []const u8, code: u16, usage: u8 };

fn r(name: []const u8, code: u16, usage: u8) Row {
    return .{ .name = name, .code = code, .usage = usage };
}

/// The evdev codes `usage_by_code` covers (0..255).
const table_codes = 256;

/// evdev key -> HID usage. Built from the USB HID Usage Tables (keyboard page 0x07) and
/// linux/input-event-codes.h.
const rows = [_]Row{
    r("esc", 1, 0x29),
    r("1", 2, 0x1E), r("2", 3, 0x1F), r("3", 4, 0x20), r("4", 5, 0x21), r("5", 6, 0x22),
    r("6", 7, 0x23), r("7", 8, 0x24), r("8", 9, 0x25), r("9", 10, 0x26), r("0", 11, 0x27),
    r("minus", 12, 0x2D), r("equal", 13, 0x2E), r("backspace", 14, 0x2A), r("tab", 15, 0x2B),
    r("q", 16, 0x14), r("w", 17, 0x1A), r("e", 18, 0x08), r("r", 19, 0x15), r("t", 20, 0x17),
    r("y", 21, 0x1C), r("u", 22, 0x18), r("i", 23, 0x0C), r("o", 24, 0x12), r("p", 25, 0x13),
    r("leftbrace", 26, 0x2F), r("rightbrace", 27, 0x30), r("enter", 28, 0x28),
    r("a", 30, 0x04), r("s", 31, 0x16), r("d", 32, 0x07), r("f", 33, 0x09), r("g", 34, 0x0A),
    r("h", 35, 0x0B), r("j", 36, 0x0D), r("k", 37, 0x0E), r("l", 38, 0x0F),
    r("semicolon", 39, 0x33), r("apostrophe", 40, 0x34), r("grave", 41, 0x35), r("backslash", 43, 0x31),
    r("z", 44, 0x1D), r("x", 45, 0x1B), r("c", 46, 0x06), r("v", 47, 0x19), r("b", 48, 0x05),
    r("n", 49, 0x11), r("m", 50, 0x10), r("comma", 51, 0x36), r("dot", 52, 0x37), r("slash", 53, 0x38),
    r("kpasterisk", 55, 0x55), r("space", 57, 0x2C), r("capslock", 58, 0x39),
    r("f1", 59, 0x3A), r("f2", 60, 0x3B), r("f3", 61, 0x3C), r("f4", 62, 0x3D), r("f5", 63, 0x3E),
    r("f6", 64, 0x3F), r("f7", 65, 0x40), r("f8", 66, 0x41), r("f9", 67, 0x42), r("f10", 68, 0x43),
    r("numlock", 69, 0x53), r("scrolllock", 70, 0x47),
    r("kp7", 71, 0x5F), r("kp8", 72, 0x60), r("kp9", 73, 0x61), r("kpminus", 74, 0x56),
    r("kp4", 75, 0x5C), r("kp5", 76, 0x5D), r("kp6", 77, 0x5E), r("kpplus", 78, 0x57),
    r("kp1", 79, 0x59), r("kp2", 80, 0x5A), r("kp3", 81, 0x5B), r("kp0", 82, 0x62), r("kpdot", 83, 0x63),
    r("102nd", 86, 0x64), // ISO key; not in the app's table, so dropped below
    r("f11", 87, 0x44), r("f12", 88, 0x45),
    r("kpenter", 96, 0x58), r("kpslash", 98, 0x54), r("sysrq", 99, 0x46),
    r("home", 102, 0x4A), r("up", 103, 0x52), r("pageup", 104, 0x4B), r("left", 105, 0x50),
    r("right", 106, 0x4F), r("end", 107, 0x4D), r("down", 108, 0x51), r("pagedown", 109, 0x4E),
    r("insert", 110, 0x49), r("delete", 111, 0x4C),
    r("power", 116, 0x66), r("kpequal", 117, 0x67), r("pause", 119, 0x48),
    r("compose", 127, 0x65), // Application / Menu key
    r("f13", 183, 0x68), r("f14", 184, 0x69), r("f15", 185, 0x6A), r("f16", 186, 0x6B),
    r("f17", 187, 0x6C), r("f18", 188, 0x6D), r("f19", 189, 0x6E),
};

/// evdev code -> HID usage, for codes below 256 (0 = no mapping).
const usage_by_code = blk: {
    var t = [_]u8{0} ** table_codes;
    for (rows) |row| t[row.code] = row.usage;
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

test "keymap: the rows agree with the evdev names" {
    var named: usize = 0;
    inline for (rows) |row| {
        if (@hasDecl(evdev, "key_" ++ row.name)) {
            try testing.expectEqual(@field(evdev, "key_" ++ row.name), row.code);
            named += 1;
        }
    }
    for (evdev.function_keys, 0..) |code, i| {
        var buf: [4]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "f{d}", .{i + 1});
        var found = false;
        for (rows) |row| if (std.mem.eql(u8, row.name, name)) {
            try testing.expectEqual(code, row.code);
            found = true;
        };
        try testing.expect(found);
    }
    // esc, w, a, s, l, scrolllock, pause
    try testing.expectEqual(@as(usize, 7), named);
    // No code twice.
    for (rows, 0..) |row, i| for (rows[i + 1 ..]) |other| try testing.expect(row.code != other.code);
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
