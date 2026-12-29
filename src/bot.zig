// SPDX-License-Identifier: GPL-3.0-or-later
//! USB Mass Storage Bulk-Only Transport (BOT) wrappers: CBW (31 bytes) and CSW (13 bytes).
//! Little-endian on the wire. Pure encode/decode, no I/O.

const std = @import("std");

pub const cbw_len = 31;
pub const csw_len = 13;
pub const cbw_signature: u32 = 0x43425355; // "USBC"
pub const csw_signature: u32 = 0x53425355; // "USBS"
pub const max_cb_len = 16;

/// bmCBWFlags bit 7: data-in; clear: data-out, or no data.
pub const flag_data_in: u8 = 0x80;
pub const flag_data_out: u8 = 0x00;

/// Class-specific requests (interface recipient).
pub const request_mass_storage_reset: u8 = 0xFF;
pub const request_get_max_lun: u8 = 0xFE;

/// CBW field offsets (USB Mass Storage Bulk-Only Transport 5.1).
pub const signature_offset = 0;
pub const cbw_tag_offset = 4;
pub const cbw_data_len_offset = 8;
pub const cbw_flags_offset = 12;
pub const cbw_lun_offset = 13;
pub const cbw_cb_len_offset = 14;
pub const cbw_cb_offset = 15;
/// bCBWLUN bits 0..3 and bCBWCBLength bits 0..4 (the rest is reserved).
pub const cbw_lun_mask: u8 = 0x0f;
pub const cbw_cb_len_mask: u8 = 0x1f;

/// CSW field offsets (5.2).
pub const csw_tag_offset = 4;
pub const csw_residue_offset = 8;
pub const csw_status_offset = 12;

fn readU32(b: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, b[offset..][0..@sizeOf(u32)], .little);
}

fn writeU32(b: []u8, offset: usize, v: u32) void {
    std.mem.writeInt(u32, b[offset..][0..@sizeOf(u32)], v, .little);
}

pub const DataDirection = enum { none, in, out };

pub const Cbw = struct {
    tag: u32,
    data_len: u32,
    direction: DataDirection,
    lun: u4 = 0,
    cb: []const u8,
};

pub const EncodeError = error{BadCdbLength};

pub fn encodeCbw(c: Cbw) EncodeError![cbw_len]u8 {
    if (c.cb.len == 0 or c.cb.len > max_cb_len) return error.BadCdbLength;
    var b = [_]u8{0} ** cbw_len;
    writeU32(&b, signature_offset, cbw_signature);
    writeU32(&b, cbw_tag_offset, c.tag);
    writeU32(&b, cbw_data_len_offset, c.data_len);
    b[cbw_flags_offset] = if (c.direction == .in) flag_data_in else flag_data_out;
    b[cbw_lun_offset] = c.lun;
    b[cbw_cb_len_offset] = @intCast(c.cb.len);
    @memcpy(b[cbw_cb_offset .. cbw_cb_offset + c.cb.len], c.cb);
    return b;
}

pub const DecodedCbw = struct {
    tag: u32,
    data_len: u32,
    flags: u8,
    lun: u8,
    cb_len: u8,
    cb: [max_cb_len]u8,
};

pub const DecodeError = error{ BadLength, BadSignature, BadCdbLength, BadStatus };

pub fn decodeCbw(b: []const u8) DecodeError!DecodedCbw {
    if (b.len != cbw_len) return error.BadLength;
    if (readU32(b, signature_offset) != cbw_signature) return error.BadSignature;
    const cb_len = b[cbw_cb_len_offset] & cbw_cb_len_mask;
    if (cb_len == 0 or cb_len > max_cb_len) return error.BadCdbLength;
    return .{
        .tag = readU32(b, cbw_tag_offset),
        .data_len = readU32(b, cbw_data_len_offset),
        .flags = b[cbw_flags_offset],
        .lun = b[cbw_lun_offset] & cbw_lun_mask,
        .cb_len = cb_len,
        .cb = b[cbw_cb_offset..][0..max_cb_len].*,
    };
}

pub const Status = enum(u8) {
    passed = 0,
    failed = 1,
    phase_error = 2,
};

pub const Csw = struct {
    tag: u32,
    residue: u32,
    status: Status,
};

/// Decode a CSW. Only checks structure (length, signature, status range); the caller checks
/// the tag against the CBW and handles `phase_error`.
pub fn decodeCsw(b: []const u8) DecodeError!Csw {
    if (b.len != csw_len) return error.BadLength;
    if (readU32(b, signature_offset) != csw_signature) return error.BadSignature;
    return .{
        .tag = readU32(b, csw_tag_offset),
        .residue = readU32(b, csw_residue_offset),
        .status = std.meta.intToEnum(Status, b[csw_status_offset]) catch return error.BadStatus,
    };
}

pub fn encodeCsw(c: Csw) [csw_len]u8 {
    var b = [_]u8{0} ** csw_len;
    writeU32(&b, signature_offset, csw_signature);
    writeU32(&b, csw_tag_offset, c.tag);
    writeU32(&b, csw_residue_offset, c.residue);
    b[csw_status_offset] = @intFromEnum(c.status);
    return b;
}

const testing = std.testing;

test "CBW layout" {
    const cdb = [_]u8{ 0xF2, 0x09, 0x04, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 };
    const b = try encodeCbw(.{ .tag = 0x102, .data_len = 1, .direction = .in, .cb = &cdb });
    try testing.expectEqualSlices(u8, "USBC", b[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0x02, 0x01, 0, 0 }, b[4..8]);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0 }, b[8..12]);
    try testing.expectEqual(@as(u8, 0x80), b[12]);
    try testing.expectEqual(@as(u8, 0), b[13]);
    try testing.expectEqual(@as(u8, 16), b[14]);
    try testing.expectEqualSlices(u8, &cdb, b[15..31]);

    const d = try decodeCbw(&b);
    try testing.expectEqual(@as(u32, 0x102), d.tag);
    try testing.expectEqual(@as(u8, 16), d.cb_len);
}

test "CBW rejects bad CDB lengths" {
    try testing.expectError(error.BadCdbLength, encodeCbw(.{ .tag = 1, .data_len = 0, .direction = .none, .cb = &.{} }));
    const big = [_]u8{0} ** 17;
    try testing.expectError(error.BadCdbLength, encodeCbw(.{ .tag = 1, .data_len = 0, .direction = .none, .cb = &big }));
}

test "short CDB is zero padded" {
    const b = try encodeCbw(.{ .tag = 0xfd, .data_len = 0x48, .direction = .in, .cb = &.{ 0x12, 0, 0, 0x55, 0x48, 0 } });
    try testing.expectEqual(@as(u8, 6), b[14]);
    for (b[21..]) |x| try testing.expectEqual(@as(u8, 0), x);
}

test "CSW decode and errors" {
    const ok = encodeCsw(.{ .tag = 7, .residue = 17, .status = .passed });
    const c = try decodeCsw(&ok);
    try testing.expectEqual(@as(u32, 7), c.tag);
    try testing.expectEqual(@as(u32, 17), c.residue);
    try testing.expectEqual(Status.passed, c.status);

    try testing.expectError(error.BadLength, decodeCsw(ok[0..12]));
    var bad = ok;
    bad[3] = 'C';
    try testing.expectError(error.BadSignature, decodeCsw(&bad));
    bad = ok;
    bad[12] = 3;
    try testing.expectError(error.BadStatus, decodeCsw(&bad));
    bad[12] = 2;
    try testing.expectEqual(Status.phase_error, (try decodeCsw(&bad)).status);
}
