// SPDX-License-Identifier: GPL-3.0-or-later
//! The final gate: runs on the exact 31 CBW bytes handed to the bulk-out endpoint and on the
//! data-out slice that follows. Nothing reaches the wire without passing it.
//!
//! Checks, in order: signature, LUN 0 (whole byte), flags exactly 0x00 or 0x80, CB length 6 or
//! 16 with zero padding, dCBWDataTransferLength equal to the length the CDB declares, then the
//! command allowlist (`protocol.checkAllowed`) on the CB taken from those bytes.

const std = @import("std");
const protocol = @import("protocol.zig");
const bot = @import("bot.zig");

pub const Error = protocol.AllowError || error{
    /// The CBW wrapper itself is malformed or disagrees with its CDB.
    CbwNotAllowed,
};

/// What the transfer phases must do for a CBW that passed the gate.
pub const Checked = struct {
    direction: protocol.Direction,
    data_len: u32,
};

/// Transfer length declared by an allowed CDB: INQUIRY allocation length (byte 4) or the
/// big-endian length in bytes 4..7 of a vendor CDB.
fn declaredLength(cb: []const u8) ?u32 {
    return switch (cb.len) {
        protocol.vendor_inquiry_cdb.len => cb[protocol.inquiry_alloc_len_offset],
        protocol.vendor_cdb_len => std.mem.readInt(u32, cb[protocol.cdb_len_offset..][0..@sizeOf(u32)], .big),
        else => null,
    };
}

pub fn checkCbw(cbw: *const [bot.cbw_len]u8, data_out: ?[]const u8) Error!Checked {
    return checkCbwWith(.{}, cbw, data_out);
}

/// `checkCbw` with an explicit opt-in policy (see `protocol.Policy`).
pub fn checkCbwWith(policy: protocol.Policy, cbw: *const [bot.cbw_len]u8, data_out: ?[]const u8) Error!Checked {
    if (std.mem.readInt(u32, cbw[bot.signature_offset..][0..@sizeOf(u32)], .little) != bot.cbw_signature) return error.CbwNotAllowed;
    const data_len = std.mem.readInt(u32, cbw[bot.cbw_data_len_offset..][0..@sizeOf(u32)], .little);
    const flags = cbw[bot.cbw_flags_offset];
    if (cbw[bot.cbw_lun_offset] != 0) return error.CbwNotAllowed; // LUN 0, reserved bits clear
    const cb_len = cbw[bot.cbw_cb_len_offset];
    if (cb_len != protocol.vendor_inquiry_cdb.len and cb_len != protocol.vendor_cdb_len) return error.CbwNotAllowed;
    for (cbw[bot.cbw_cb_offset + cb_len ..]) |b| if (b != 0) return error.CbwNotAllowed;
    const cb = cbw[bot.cbw_cb_offset .. bot.cbw_cb_offset + cb_len];

    const direction: protocol.Direction = switch (flags) {
        bot.flag_data_in => .in,
        bot.flag_data_out => if (data_len == 0) .none else .out,
        else => return error.CbwNotAllowed,
    };
    const declared = declaredLength(cb) orelse return error.CbwNotAllowed;
    if (declared != data_len) return error.CbwNotAllowed;
    try protocol.checkAllowedWith(policy, cb, direction, data_len, data_out);
    return .{ .direction = direction, .data_len = data_len };
}

const testing = std.testing;

fn cbwFor(cmd: protocol.Command) ![bot.cbw_len]u8 {
    const req = try protocol.encode(cmd);
    return bot.encodeCbw(.{
        .tag = 0x1234,
        .data_len = req.data_len,
        .direction = switch (req.direction) {
            .none => .none,
            .in => .in,
            .out => .out,
        },
        .cb = req.cdb(),
    });
}

test "gate accepts encoder output" {
    const gs = try cbwFor(.get_state);
    const c = try checkCbw(&gs, null);
    try testing.expectEqual(protocol.Direction.in, c.direction);
    try testing.expectEqual(@as(u32, 1), c.data_len);
    const inq = try cbwFor(.vendor_inquiry);
    try testing.expectEqual(@as(u32, 72), (try checkCbw(&inq, null)).data_len);
    const sw = try cbwFor(.{ .switch_ufp = .invoke });
    try testing.expectEqual(protocol.Direction.none, (try checkCbw(&sw, null)).direction);
    const km = try cbwFor(.{ .switch_km_key = .L_SHIFT });
    try testing.expectEqual(protocol.Direction.out, (try checkCbw(&km, &protocol.KmKey.L_SHIFT.payload())).direction);
}

test "gate rejects malformed or inconsistent CBW wrappers" {
    const base = try cbwFor(.get_state);
    const E = error.CbwNotAllowed;
    var b = base;
    b[0] = 'X'; // signature
    try testing.expectError(E, checkCbw(&b, null));
    b = base;
    b[13] = 1; // LUN 1
    try testing.expectError(E, checkCbw(&b, null));
    b = base;
    b[12] = 0x40; // reserved flag bit
    try testing.expectError(E, checkCbw(&b, null));
    b = base;
    b[14] = 12; // CB length
    try testing.expectError(E, checkCbw(&b, null));
    b = base;
    b[8] = 2; // dCBWDataTransferLength != CDB length (1)
    try testing.expectError(E, checkCbw(&b, null));
    b = base;
    b[8] = 0; // no data phase for a data-in CDB
    try testing.expectError(E, checkCbw(&b, null));

    var inq = try cbwFor(.vendor_inquiry);
    inq[25] = 0x01; // padding after a 6-byte CB
    try testing.expectError(E, checkCbw(&inq, null));
    inq = try cbwFor(.vendor_inquiry);
    inq[8] = 0x40; // 64 instead of 72
    try testing.expectError(E, checkCbw(&inq, null));

    // A no-data command wrapped as data-in: the allowlist sees the wrong direction.
    var sw = try cbwFor(.{ .switch_ufp = .invoke });
    sw[12] = 0x80;
    try testing.expectError(error.TransferMismatch, checkCbw(&sw, null));
    // GetState wrapped as data-out.
    b = base;
    b[12] = 0x00;
    try testing.expectError(error.TransferMismatch, checkCbw(&b, &.{0}));
}

test "gate checks the data-out slice that will actually be sent" {
    const km = try cbwFor(.{ .switch_km_key = .L_SHIFT });
    try testing.expectError(error.PayloadNotAllowed, checkCbw(&km, &([_]u8{0x03} ++ [_]u8{0} ** 10)));
    try testing.expectError(error.TransferMismatch, checkCbw(&km, null));
    try testing.expectError(error.TransferMismatch, checkCbw(&km, &([_]u8{0x02} ++ [_]u8{0} ** 11)));
}
