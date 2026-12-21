//! Data Link packets between the two PCs (docs/protocol.md sections 7 and 8).
//!
//! The packets we build, each in the exact shape of the app's builder: 0xC1 DpConnect, 0xC2
//! DpDisconnect, 0xC3 DpAlive (phase 2), 0x53 ChgOrien and the 0x85 code-4 ack (3a), 0x50
//! MouseCross (3b), and the clipboard text stream 0x41 + 0x88 (3b). `checkOutbound` is the packet
//! rule of the allowlist (docs/safety.md): the type-0 transmit payload must be one of these, byte
//! for byte (`SendDpConnect` @0x16ea2 + the fields `GlTransmitPacket` @0x1886d writes itself,
//! `SendDpDisconnect` @0x17230, `SendDpAlive` @0x17b17, `SendDpChgOrien` @0x16f63, `ReceiveData`
//! @0x1918a, `SendDpMouseCross` @0x17372, `SendDpClipboard` @0x17631). Everything inside a packet
//! is little-endian.

const std = @import("std");

/// Minimum packet size and the size of every packet this phase sends (`GetMinPacketSize`).
pub const min_len: u32 = 0x800;
/// `GlGetMaxTransferLength` @0x8f58.
pub const max_len: u32 = 0x80000;
pub const header_len = 0x10;

pub const Type = enum(u8) {
    file_end = 0x07,
    clipboard = 0x41,
    paste_files = 0x42,
    abort_files = 0x43,
    send_files = 0x44,
    mouse_cross = 0x50,
    mouse_cross_rsp = 0x51,
    ctrl_alt_del = 0x52,
    chg_orien = 0x53,
    stream_announce = 0x84,
    response = 0x85,
    file_info = 0x86,
    folder_info = 0x87,
    data = 0x88,
    peer_pause = 0x89,
    dp_connect = 0xC1,
    dp_disconnect = 0xC2,
    dp_alive = 0xC3,
    _,
};

/// Flags byte [0x0E].
pub const flag_last: u8 = 0x01;
pub const flag_sequenced: u8 = 0x02;

/// Version pair `GlGetHbVersion` @0x1696b reports for framework 1.03: u16 0x0300 at [0x14]
/// (written by `GlTransmitPacket` @0x18ac7), u16 0x0102 at [0x16] (`SendDpConnect` @0x16ee7).
pub const version_a: u16 = 0x0300;
pub const version_b: u16 = 0x0102;
/// [0x1A] ConnectType written by `SendDpConnect` @0x16efe.
pub const connect_type: u8 = 2;

pub const Header = struct {
    length: u32,
    next_size: u32,
    stream_id: u32,
    ty: Type,
    resp: u8,
    flags: u8,
    tx_seq: u8,

    pub fn last(self: Header) bool {
        return self.flags & flag_last != 0;
    }
};

pub fn parseHeader(buf: []const u8) ?Header {
    if (buf.len < header_len) return null;
    return .{
        .length = std.mem.readInt(u32, buf[0..4], .little),
        .next_size = std.mem.readInt(u32, buf[4..8], .little),
        .stream_id = std.mem.readInt(u32, buf[8..12], .little),
        .ty = @enumFromInt(buf[0x0C]),
        .resp = buf[0x0D],
        .flags = buf[0x0E],
        .tx_seq = buf[0x0F],
    };
}

/// `s_u32StreamIndex` in `GlTransmitPacket` (@0x189fd..0x18a1c): starts at 1, a builder's
/// StreamId 0 means "assign the next one"; after 0xFFFFFFFF the counter restarts at 1.
pub const StreamIds = struct {
    next_id: u32 = 1,

    pub fn next(self: *StreamIds) u32 {
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        return id;
    }
};

pub const Packet = [min_len]u8;

pub fn header(ty: Type, stream_id: u32) Packet {
    var p = [_]u8{0} ** min_len;
    std.mem.writeInt(u32, p[0..4], min_len, .little); // Length
    // [0x04] NextPacketSize = 0 (8-byte store of 0x800 at [0x00]).
    std.mem.writeInt(u32, p[8..12], stream_id, .little);
    p[0x0C] = @intFromEnum(ty);
    p[0x0E] = flag_last;
    return p;
}

/// Local settings the DpConnect carries.
pub const ConnectParams = struct {
    /// `s_cfg+4` (ini ClipboardMode).
    clipboard: bool,
    /// `s_cfg+0` (ini BoundaryMode): 0 Left, 1 Right, 2 Top, 3 Down.
    arrangement: u32,
};

/// The DpConnect exactly as it goes on the wire: `SendDpConnect` @0x16ea2 plus the two
/// fields `GlTransmitPacket` overwrites for type 0xC1 (@0x18abf..0x18ac7) and the StreamId it
/// assigns (@0x189fd).
pub fn dpConnect(stream_id: u32, p: ConnectParams) Packet {
    var b = header(.dp_connect, stream_id);
    std.mem.writeInt(u32, b[0x10..0x14], max_len, .little);
    std.mem.writeInt(u16, b[0x14..0x16], version_a, .little);
    std.mem.writeInt(u16, b[0x16..0x18], version_b, .little);
    b[0x18] = @intFromBool(p.clipboard);
    // arrangement + 1, or 1 when out of range (cmovb @0x16f17).
    b[0x19] = if (p.arrangement < 4) @intCast(p.arrangement + 1) else 1;
    b[0x1A] = connect_type;
    return b;
}

/// `SendDpDisconnect` @0x17230: type 0xC2, flags 0x01, no payload.
pub fn dpDisconnect(stream_id: u32) Packet {
    return header(.dp_disconnect, stream_id);
}

/// `SendDpAlive` @0x17b17: type 0xC3, flags 0x01, no payload.
pub fn dpAlive(stream_id: u32) Packet {
    return header(.dp_alive, stream_id);
}

/// `SendDpMouseCross` @0x17372: type 0x50, flags 0x01 (@0x173c9..0x173db), [0x10] u16 X and
/// [0x12] u16 Y = the entry point on the peer, normalized to 0..4095 (@0x173df, @0x173e4;
/// `SetPositonForOutOfMonitorForDefault` @0xe778), [0x14] u8 drag (@0x173e9; forced 0 unless
/// file drag is enabled, @0x17406). We never send a drag.
pub fn mouseCross(stream_id: u32, x: u16, y: u16) Packet {
    var p = header(.mouse_cross, stream_id);
    std.mem.writeInt(u16, p[0x10..0x12], @min(x, max_cross_coord), .little);
    std.mem.writeInt(u16, p[0x12..0x14], @min(y, max_cross_coord), .little);
    return p;
}

/// `SendDpChgOrien` @0x16f63: type 0x53, flags 0x01 (@0x16f91..0x16fa3), [0x10] = arrangement + 1
/// (1..4; 1 if out of range, @0x16fae..0x16fbf), [0x11] bit0 = clipboard sharing (@0x16fc7..0x16fd0).
pub fn chgOrien(stream_id: u32, arrangement: u32, clipboard: bool) Packet {
    var p = header(.chg_orien, stream_id);
    p[0x10] = if (arrangement < 4) @intCast(arrangement + 1) else 1;
    p[0x11] = @intFromBool(clipboard);
    return p;
}

pub const OrienInfo = struct { arrangement_byte: u8, clipboard: bool };

/// A received 0x53 (`ReceiveDpChgOrien` @0x1709a reads [0x10] and [0x11] bit0).
pub fn parseChgOrien(buf: []const u8) ?OrienInfo {
    if (buf.len < 0x12) return null;
    return .{ .arrangement_byte = buf[0x10], .clipboard = buf[0x11] & 1 != 0 };
}

/// The 0x85 end-of-stream acknowledgement (`ReceiveData` @0x1918a..0x191bb): type 0x85,
/// RespCode 4, flags 0x01, [0x10] = the StreamId being acknowledged.
pub const resp_end_of_stream: u8 = 4;

pub fn ackEndOfStream(stream_id: u32, target: u32) Packet {
    var p = header(.response, stream_id);
    p[0x0D] = resp_end_of_stream;
    std.mem.writeInt(u32, p[0x10..0x14], target, .little);
    return p;
}

/// A received 0x85: its code and the StreamId it answers.
pub fn parseResponse(buf: []const u8) ?struct { code: u8, target: u32 } {
    if (buf.len < 0x14) return null;
    return .{ .code = buf[0x0D], .target = std.mem.readInt(u32, buf[0x10..0x14], .little) };
}

/// Entry coordinates are 0..4095 (value * 4096 / size, @0xe778).
pub const max_cross_coord: u16 = 0xFFF;

pub const CrossInfo = struct { x: u16, y: u16, drag: bool };

/// A received 0x50 (`ReceiveDpMouseCross` @0x174ef reads [0x10], [0x12], [0x14]).
pub fn parseMouseCross(buf: []const u8) ?CrossInfo {
    if (buf.len < 0x15) return null;
    return .{
        .x = @min(std.mem.readInt(u16, buf[0x10..0x12], .little), max_cross_coord),
        .y = @min(std.mem.readInt(u16, buf[0x12..0x14], .little), max_cross_coord),
        .drag = buf[0x14] != 0,
    };
}

/// Fields of a received DpConnect (`RecieveDpConnect` @0x17134).
pub const ConnectInfo = struct {
    max_transfer: u32,
    version_a: u16,
    version_b: u16,
    clipboard: bool,
    /// [0x19]: the peer's arrangement + 1.
    arrangement_byte: u8,
    connect_type: u8,

    /// @0x1716d..0x17183: both version fields must match, else ConnectError |= 2.
    pub fn versionsOk(self: ConnectInfo) bool {
        return self.version_a == version_a and self.version_b == version_b;
    }

    /// Slave side: arrangement = table @0x1ba80 {1, 0, 3, 2}[[0x19] - 1] (Left<->Right,
    /// Top<->Down); null when [0x19] is out of 1..4 (the app keeps its own value).
    pub fn mirroredArrangement(self: ConnectInfo) ?u32 {
        const mirror = [_]u32{ 1, 0, 3, 2 };
        if (self.arrangement_byte < 1 or self.arrangement_byte > 4) return null;
        return mirror[self.arrangement_byte - 1];
    }
};

pub fn parseDpConnect(buf: []const u8) ?ConnectInfo {
    if (buf.len < 0x1B) return null;
    return .{
        .max_transfer = std.mem.readInt(u32, buf[0x10..0x14], .little),
        .version_a = std.mem.readInt(u16, buf[0x14..0x16], .little),
        .version_b = std.mem.readInt(u16, buf[0x16..0x18], .little),
        .clipboard = buf[0x18] & 1 != 0,
        .arrangement_byte = buf[0x19],
        .connect_type = buf[0x1A],
    };
}

pub const OutboundError = error{PacketNotAllowed};

/// Allowlist rule for the type-0 transmit payload: exactly one packet in a shape built above (0x800
/// bytes, except clipboard data up to 0x80000). Any other packet type, size, flag, header field or
/// non-zero byte outside the evidenced fields is refused.
pub fn checkOutbound(data: []const u8) OutboundError!void {
    if (data.len < min_len) return error.PacketNotAllowed;
    const h = parseHeader(data).?;
    // Phase 3b: the clipboard stream (text, format 7) in the shapes of `SendDpClipboard`.
    if (h.ty == .clipboard or h.ty == .data) return checkClipboardOutbound(data, h);
    if (data.len != min_len) return error.PacketNotAllowed;
    if (h.length != min_len or h.next_size != 0 or h.stream_id == 0) return error.PacketNotAllowed;
    // RespCode only in a 0x85 (checked below).
    if ((h.resp != 0 and h.ty != .response) or h.flags != flag_last or h.tx_seq != 0) return error.PacketNotAllowed;
    const payload_end: usize = switch (h.ty) {
        .dp_connect => blk: {
            const c = parseDpConnect(data).?;
            if (c.max_transfer != max_len or !c.versionsOk()) return error.PacketNotAllowed;
            if (data[0x18] > 1) return error.PacketNotAllowed;
            if (c.arrangement_byte < 1 or c.arrangement_byte > 4) return error.PacketNotAllowed;
            if (c.connect_type != connect_type) return error.PacketNotAllowed;
            break :blk 0x1B;
        },
        .dp_disconnect, .dp_alive => header_len,
        // Phase 3 (docs/safety.md "Phase 3a"): `chgOrien` and the end-of-stream ack only.
        .chg_orien => blk: {
            if (data[0x10] < 1 or data[0x10] > 4) return error.PacketNotAllowed;
            if (data[0x11] > 1) return error.PacketNotAllowed;
            break :blk 0x12;
        },
        .response => blk: {
            if (h.resp != resp_end_of_stream) return error.PacketNotAllowed;
            if (std.mem.readInt(u32, data[0x10..0x14], .little) == 0) return error.PacketNotAllowed;
            break :blk 0x14;
        },
        // Phase 3b (docs/safety.md "Mouse crossing"): the shape of `mouseCross`, no drag.
        .mouse_cross => blk: {
            if (std.mem.readInt(u16, data[0x10..0x12], .little) > max_cross_coord) return error.PacketNotAllowed;
            if (std.mem.readInt(u16, data[0x12..0x14], .little) > max_cross_coord) return error.PacketNotAllowed;
            if (data[0x14] != 0) return error.PacketNotAllowed;
            break :blk 0x15;
        },
        else => return error.PacketNotAllowed,
    };
    for (data[payload_end..]) |b| if (b != 0) return error.PacketNotAllowed;
}

/// Clipboard text in the app's format 7: UTF-16LE plus a 2-byte NUL (protocol.md 8.9).
pub const clip_format_text: u8 = 7;
/// The longest clipboard text we send or accept: 4 MiB of UTF-16 (2 Mi code units), plus the NUL.
pub const max_clip_bytes: u64 = 4 * 1024 * 1024 + 2;
/// Payload bytes per data packet: [0x10] u32 DataSize, data from 0x18.
pub const data_offset: u32 = 0x18;

/// `SendDpClipboard` @0x17631 (format != 1): header 0x41 with flags 0x02 (@0x17713), [0x04] = the
/// first data packet's length (@0x17703; rounded by `GlTransmitPacket` @0x1893f), [0x10] u64
/// total size (@0x1770b), [0x18] format (@0x1770f); TxSeq 1 (`GlTransmitPacket` @0x18acd).
pub fn clipHeader(stream_id: u32, total: u64, first_chunk: u32) Packet {
    var p = header(.clipboard, stream_id);
    p[0x0E] = flag_sequenced;
    p[0x0F] = 1;
    std.mem.writeInt(u32, p[4..8], roundUp(first_chunk + data_offset), .little);
    std.mem.writeInt(u64, p[0x10..0x18], total, .little);
    p[0x18] = clip_format_text;
    return p;
}

/// One 0x88 data packet of the stream (@0x17754..0x177f2): Length = chunk + 0x18 rounded, [0x10]
/// u32 DataSize, data at 0x18, flags 0x02, the last one 0x03 with [0x04] = 0, else [0x04] = the
/// next packet's length. Written into `buf` (at least `roundUp(chunk.len + 0x18)` bytes).
pub fn clipData(buf: []u8, stream_id: u32, seq: u8, chunk: []const u8, next_chunk: u32) []u8 {
    const len = roundUp(@intCast(chunk.len + data_offset));
    const p = buf[0..len];
    @memset(p, 0);
    std.mem.writeInt(u32, p[0..4], len, .little);
    std.mem.writeInt(u32, p[4..8], if (next_chunk == 0) 0 else roundUp(next_chunk + data_offset), .little);
    std.mem.writeInt(u32, p[8..12], stream_id, .little);
    p[0x0C] = @intFromEnum(Type.data);
    p[0x0E] = flag_sequenced | (if (next_chunk == 0) flag_last else 0);
    p[0x0F] = seq;
    std.mem.writeInt(u32, p[0x10..0x14], @intCast(chunk.len), .little);
    @memcpy(p[data_offset..][0..chunk.len], chunk);
    return p;
}

fn checkClipboardOutbound(data: []const u8, h: Header) OutboundError!void {
    if (data.len % min_len != 0 or data.len > max_len or h.length != data.len) return error.PacketNotAllowed;
    if (h.stream_id == 0 or h.resp != 0) return error.PacketNotAllowed;
    switch (h.ty) {
        .clipboard => {
            if (data.len != min_len or h.flags != flag_sequenced or h.tx_seq != 1) return error.PacketNotAllowed;
            if (!validReadLength(h.next_size)) return error.PacketNotAllowed;
            const total = std.mem.readInt(u64, data[0x10..0x18], .little);
            if (total == 0 or total > max_clip_bytes) return error.PacketNotAllowed;
            if (data[0x18] != clip_format_text) return error.PacketNotAllowed;
            for (data[0x19..]) |b| if (b != 0) return error.PacketNotAllowed;
        },
        .data => {
            const last = h.flags == flag_sequenced | flag_last;
            if (!last and h.flags != flag_sequenced) return error.PacketNotAllowed;
            if (h.tx_seq < 2) return error.PacketNotAllowed;
            if (last != (h.next_size == 0)) return error.PacketNotAllowed;
            if (!last and !validReadLength(h.next_size)) return error.PacketNotAllowed;
            const size = std.mem.readInt(u32, data[0x10..0x14], .little);
            if (size == 0 or roundUp(size + data_offset) != data.len) return error.PacketNotAllowed;
            for (data[0x14..data_offset]) |b| if (b != 0) return error.PacketNotAllowed;
            for (data[data_offset + size ..]) |b| if (b != 0) return error.PacketNotAllowed;
        },
        else => unreachable,
    }
}

/// A received 0x41 header: total size and format.
pub fn parseClipHeader(buf: []const u8) ?struct { total: u64, format: u8 } {
    if (buf.len < 0x19) return null;
    return .{ .total = std.mem.readInt(u64, buf[0x10..0x18], .little), .format = buf[0x18] };
}

/// A received 0x88: its payload (bounded by the packet).
pub fn dataPayload(buf: []const u8) ?[]const u8 {
    if (buf.len < data_offset) return null;
    const size = std.mem.readInt(u32, buf[0x10..0x14], .little);
    if (size > buf.len - data_offset) return null;
    return buf[data_offset..][0..size];
}

/// Round a length up to a multiple of 0x800 (`GlTransmitPacket` @0x1892a..0x18956).
pub fn roundUp(len: u32) u32 {
    return (len + (min_len - 1)) & ~(min_len - 1);
}

/// A type-1 read length the app uses: 0x800 first, then the announced [0x04] of the stream,
/// always a multiple of 0x800 and at most `max_len` (ReceiveData @0x18f6c, @0x19210).
pub fn validReadLength(len: u32) bool {
    return len >= min_len and len <= max_len and len % min_len == 0;
}

// ---------------------------------------------------------------------------------------------
// Tests (the golden DpConnect vector from protocol.md 8.1 lives in tests/golden_test.zig)
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "DpConnect field offsets follow SendDpConnect @0x16ea2 and GlTransmitPacket @0x18ab9" {
    const p = dpConnect(7, .{ .clipboard = true, .arrangement = 2 });
    try testing.expectEqual(@as(u32, 0x800), std.mem.readInt(u32, p[0..4], .little)); // movq $0x800, (%rbx)
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p[4..8], .little));
    try testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, p[8..12], .little));
    try testing.expectEqual(@as(u8, 0xC1), p[0x0C]); // movb $-0x3f, 0xc(%rbx)
    try testing.expectEqual(@as(u8, 0x00), p[0x0D]);
    try testing.expectEqual(@as(u8, 0x01), p[0x0E]); // orb $0x1, 0xe(%rbx)
    try testing.expectEqual(@as(u8, 0x00), p[0x0F]);
    try testing.expectEqual(@as(u32, 0x80000), std.mem.readInt(u32, p[0x10..0x14], .little)); // GlGetMaxTransferLength
    try testing.expectEqual(@as(u16, 0x0300), std.mem.readInt(u16, p[0x14..0x16], .little)); // movw $0x300, 0x14(%rbx)
    try testing.expectEqual(@as(u16, 0x0102), std.mem.readInt(u16, p[0x16..0x18], .little)); // movw $0x102, 0x16(%rbx)
    try testing.expectEqual(@as(u8, 1), p[0x18]); // clipboard bit
    try testing.expectEqual(@as(u8, 3), p[0x19]); // arrangement + 1
    try testing.expectEqual(@as(u8, 2), p[0x1A]); // movb $0x2, 0x1a(%rbx)
    for (p[0x1B..]) |b| try testing.expectEqual(@as(u8, 0), b);
    // Out-of-range arrangement -> 1 (cmovb).
    try testing.expectEqual(@as(u8, 1), dpConnect(1, .{ .clipboard = false, .arrangement = 9 })[0x19]);
    try testing.expectEqual(@as(u8, 0), dpConnect(1, .{ .clipboard = false, .arrangement = 0 })[0x18]);
}

test "DpDisconnect and DpAlive are bare 0x800-byte headers" {
    for ([_]Packet{ dpDisconnect(3), dpAlive(3) }, [_]u8{ 0xC2, 0xC3 }) |p, ty| {
        try testing.expectEqual(@as(u32, 0x800), std.mem.readInt(u32, p[0..4], .little));
        try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, p[8..12], .little));
        try testing.expectEqual(ty, p[0x0C]);
        try testing.expectEqual(@as(u8, 1), p[0x0E]);
        for (p[0x10..]) |b| try testing.expectEqual(@as(u8, 0), b);
        try checkOutbound(&p);
    }
}

test "stream ids start at 1 and skip 0 on wrap" {
    var s = StreamIds{};
    try testing.expectEqual(@as(u32, 1), s.next());
    try testing.expectEqual(@as(u32, 2), s.next());
    s.next_id = 0xFFFFFFFF;
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), s.next());
    try testing.expectEqual(@as(u32, 1), s.next());
}

test "checkOutbound accepts the builders' packets only" {
    for (0..4) |a| for ([_]bool{ false, true }) |cb| try checkOutbound(&dpConnect(5, .{ .clipboard = cb, .arrangement = @intCast(a) }));
    const good = dpConnect(5, .{ .clipboard = true, .arrangement = 0 });
    const E = error.PacketNotAllowed;
    // Wrong size.
    try testing.expectError(E, checkOutbound(good[0..0x7FF]));
    const big = [_]u8{0} ** 0x1000;
    try testing.expectError(E, checkOutbound(&big));
    // Each header field and each payload byte outside the evidenced shape.
    const Mut = struct { off: usize, val: u8 };
    const muts = [_]Mut{
        .{ .off = 0x01, .val = 0x10 }, // Length 0x1000
        .{ .off = 0x05, .val = 0x08 }, // NextPacketSize
        .{ .off = 0x0D, .val = 0x01 }, // RespCode
        .{ .off = 0x0E, .val = 0x03 }, // flags: sequenced
        .{ .off = 0x0F, .val = 0x01 }, // TxSeq
        .{ .off = 0x12, .val = 0x09 }, // MaxTransferLength
        .{ .off = 0x14, .val = 0x01 }, // version A
        .{ .off = 0x16, .val = 0x03 }, // version B
        .{ .off = 0x18, .val = 0x02 }, // clipboard byte other than 0/1
        .{ .off = 0x19, .val = 0x00 }, // arrangement 0
        .{ .off = 0x19, .val = 0x05 }, // arrangement 5
        .{ .off = 0x1A, .val = 0x04 }, // ConnectType 4
        .{ .off = 0x1B, .val = 0x01 }, // first byte after the payload
        .{ .off = 0x7FF, .val = 0x01 }, // last byte
    };
    for (muts) |m| {
        var p = good;
        p[m.off] = m.val;
        checkOutbound(&p) catch continue;
        std.debug.print("mutation at 0x{x} = 0x{x} accepted\n", .{ m.off, m.val });
        return error.TestExpectedError;
    }
    // StreamId 0 (unassigned).
    var z = good;
    @memset(z[8..12], 0);
    try testing.expectError(E, checkOutbound(&z));
    // Other packet types, even well-formed: response, clipboard, change orientation.
    for ([_]u8{ 0x41, 0x51, 0x52, 0x84, 0x88, 0x07, 0x00, 0xC0, 0xC4 }) |ty| {
        var p = dpAlive(5);
        p[0x0C] = ty;
        try testing.expectError(E, checkOutbound(&p));
    }
    // C2/C3 with any payload byte.
    var a = dpAlive(5);
    a[0x10] = 1;
    try testing.expectError(E, checkOutbound(&a));
}

test "received DpConnect: version check and the Slave's arrangement mirror" {
    const p = dpConnect(1, .{ .clipboard = true, .arrangement = 0 });
    const c = parseDpConnect(&p).?;
    try testing.expect(c.versionsOk());
    try testing.expect(c.clipboard);
    try testing.expectEqual(@as(?u32, 1), c.mirroredArrangement()); // Left -> Right
    var q = dpConnect(1, .{ .clipboard = false, .arrangement = 2 });
    try testing.expectEqual(@as(?u32, 3), parseDpConnect(&q).?.mirroredArrangement()); // Top -> Down
    q[0x16] = 0x03;
    try testing.expect(!parseDpConnect(&q).?.versionsOk());
    q[0x19] = 0;
    try testing.expectEqual(@as(?u32, null), parseDpConnect(&q).?.mirroredArrangement());
}

test "read lengths: multiples of 0x800 from 0x800 to 0x80000" {
    try testing.expect(validReadLength(0x800));
    try testing.expect(validReadLength(0x80000));
    try testing.expect(validReadLength(0x1000));
    try testing.expect(!validReadLength(0));
    try testing.expect(!validReadLength(0x400));
    try testing.expect(!validReadLength(0x801));
    try testing.expect(!validReadLength(0x80800));
    try testing.expectEqual(@as(u32, 0x1000), roundUp(0x801));
    try testing.expectEqual(@as(u32, 0x800), roundUp(0x800));
}

test "MouseCross 0x50: SendDpMouseCross @0x17372 layout; the allowlist takes exactly that shape" {
    const p = mouseCross(9, 3, 2048);
    try testing.expectEqual(@as(u32, 0x800), std.mem.readInt(u32, p[0..4], .little)); // movq $0x800, (%rbx)
    try testing.expectEqual(@as(u32, 9), std.mem.readInt(u32, p[8..12], .little));
    try testing.expectEqual(@as(u8, 0x50), p[0x0C]); // movb $0x50, 0xc(%rbx)
    try testing.expectEqual(@as(u8, 0x01), p[0x0E]); // orb $0x1, 0xe(%rbx)
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, p[0x10..0x12], .little)); // movw %r15w, 0x10
    try testing.expectEqual(@as(u16, 2048), std.mem.readInt(u16, p[0x12..0x14], .little)); // movw %r12w, 0x12
    try testing.expectEqual(@as(u8, 0), p[0x14]); // drag
    for (p[0x15..]) |b| try testing.expectEqual(@as(u8, 0), b);
    try checkOutbound(&p);
    try checkOutbound(&mouseCross(1, 0xFFC, 4095));
    // The exact bound: 0x0FFF passes, 0x1000 does not (gate G02, G03).
    var lim = mouseCross(1, 0, 0);
    std.mem.writeInt(u16, lim[0x10..0x12], 0x0FFF, .little);
    std.mem.writeInt(u16, lim[0x12..0x14], 0x0FFF, .little);
    try checkOutbound(&lim);
    std.mem.writeInt(u16, lim[0x10..0x12], 0x1000, .little);
    try testing.expectError(error.PacketNotAllowed, checkOutbound(&lim));
    std.mem.writeInt(u16, lim[0x10..0x12], 0x0FFF, .little);
    std.mem.writeInt(u16, lim[0x12..0x14], 0x1000, .little);
    try testing.expectError(error.PacketNotAllowed, checkOutbound(&lim));
    // Clamped to 0..4095 by the builder.
    try testing.expectEqual(@as(u16, 0xFFF), std.mem.readInt(u16, mouseCross(1, 9000, 0)[0x10..0x12], .little));
    const E = error.PacketNotAllowed;
    var x = p;
    x[0x11] = 0x10; // X = 0x1003
    try testing.expectError(E, checkOutbound(&x));
    var y = p;
    y[0x13] = 0x10;
    try testing.expectError(E, checkOutbound(&y));
    var d = p;
    d[0x14] = 1; // drag
    try testing.expectError(E, checkOutbound(&d));
    var t = p;
    t[0x15] = 1; // a byte after the payload
    try testing.expectError(E, checkOutbound(&t));
    var f = p;
    f[0x0E] = 0x03;
    try testing.expectError(E, checkOutbound(&f));
    var s = p;
    @memset(s[8..12], 0);
    try testing.expectError(E, checkOutbound(&s));
    // Parsing a received one.
    const c = parseMouseCross(&p).?;
    try testing.expectEqual(@as(u16, 3), c.x);
    try testing.expectEqual(@as(u16, 2048), c.y);
    try testing.expect(!c.drag);
    var big = p;
    std.mem.writeInt(u16, big[0x10..0x12], 0xFFFF, .little);
    big[0x14] = 1;
    const cb = parseMouseCross(&big).?;
    try testing.expectEqual(@as(u16, 0xFFF), cb.x);
    try testing.expect(cb.drag);
    try testing.expect(parseMouseCross(p[0..0x14]) == null);
}

test "ChgOrien 0x53: SendDpChgOrien @0x16f63 layout; the allowlist takes exactly that shape" {
    const p = chgOrien(4, 2, true);
    try testing.expectEqual(@as(u8, 0x53), p[0x0C]); // movb $0x53, 0xc(%rbx)
    try testing.expectEqual(@as(u8, 0x01), p[0x0E]); // orb $0x1, 0xe(%rbx)
    try testing.expectEqual(@as(u8, 3), p[0x10]); // arrangement + 1
    try testing.expectEqual(@as(u8, 1), p[0x11]); // clipboard bit
    for (p[0x12..]) |b| try testing.expectEqual(@as(u8, 0), b);
    try checkOutbound(&p);
    try testing.expectEqual(@as(u8, 1), chgOrien(1, 7, false)[0x10]); // out of range -> 1 (cmovb)
    try checkOutbound(&chgOrien(1, 3, false));
    const E = error.PacketNotAllowed;
    for ([_][2]usize{ .{ 0x10, 0 }, .{ 0x10, 5 }, .{ 0x11, 2 }, .{ 0x12, 1 }, .{ 0x0D, 4 } }) |m| {
        var q = p;
        q[m[0]] = @intCast(m[1]);
        try testing.expectError(E, checkOutbound(&q));
    }
    const o = parseChgOrien(&p).?;
    try testing.expectEqual(@as(u8, 3), o.arrangement_byte);
    try testing.expect(o.clipboard);
}

test "0x85 end-of-stream ack: ReceiveData @0x1918a layout; only code 4 with a target goes out" {
    const p = ackEndOfStream(8, 0x1234);
    try testing.expectEqual(@as(u32, 0x800), std.mem.readInt(u32, p[0..4], .little)); // movq $0x800
    try testing.expectEqual(@as(u8, 0x85), p[0x0C]); // movb $-0x7b
    try testing.expectEqual(@as(u8, 4), p[0x0D]); // movb $0x4
    try testing.expectEqual(@as(u8, 0x01), p[0x0E]); // orb $0x1
    try testing.expectEqual(@as(u32, 0x1234), std.mem.readInt(u32, p[0x10..0x14], .little)); // target
    for (p[0x14..]) |b| try testing.expectEqual(@as(u8, 0), b);
    try checkOutbound(&p);
    const E = error.PacketNotAllowed;
    for ([_]u8{ 0, 1, 2, 3, 5 }) |code| {
        var q = p;
        q[0x0D] = code; // resume / skip / cancel are not enabled
        try testing.expectError(E, checkOutbound(&q));
    }
    var z = p;
    @memset(z[0x10..0x14], 0);
    try testing.expectError(E, checkOutbound(&z));
    var t = p;
    t[0x14] = 1;
    try testing.expectError(E, checkOutbound(&t));
    // RespCode stays refused on other types.
    var a = dpAlive(3);
    a[0x0D] = 4;
    try testing.expectError(E, checkOutbound(&a));
    const r = parseResponse(&p).?;
    try testing.expectEqual(@as(u8, 4), r.code);
    try testing.expectEqual(@as(u32, 0x1234), r.target);
}

test "clipboard 0x41 + 0x88: SendDpClipboard @0x17631 shapes; the allowlist takes exactly these" {
    const h = clipHeader(5, 10, 10);
    try testing.expectEqual(@as(u32, 0x800), std.mem.readInt(u32, h[0..4], .little));
    try testing.expectEqual(@as(u32, 0x800), std.mem.readInt(u32, h[4..8], .little)); // 10 + 0x18 rounded
    try testing.expectEqual(@as(u8, 0x41), h[0x0C]);
    try testing.expectEqual(@as(u8, 0x02), h[0x0E]);
    try testing.expectEqual(@as(u8, 1), h[0x0F]);
    try testing.expectEqual(@as(u64, 10), std.mem.readInt(u64, h[0x10..0x18], .little));
    try testing.expectEqual(@as(u8, 7), h[0x18]);
    try checkOutbound(&h);
    var buf: [0x2000]u8 = undefined;
    const text = "h\x00i\x00\x00\x00"; // "hi" + NUL, UTF-16LE
    const d = clipData(&buf, 5, 2, text, 0);
    try testing.expectEqual(@as(usize, 0x800), d.len);
    try testing.expectEqual(@as(u8, 0x88), d[0x0C]);
    try testing.expectEqual(@as(u8, 0x03), d[0x0E]);
    try testing.expectEqual(@as(u8, 2), d[0x0F]);
    try testing.expectEqual(@as(u32, 6), std.mem.readInt(u32, d[0x10..0x14], .little));
    try testing.expectEqualSlices(u8, text, d[0x18..0x1E]);
    try checkOutbound(d);
    try testing.expectEqualSlices(u8, text, dataPayload(d).?);
    // A middle packet of a long stream: 0x7FFE8 bytes, flags 0x02, [0x04] = the next length.
    const big = try testing.allocator.alloc(u8, max_len);
    defer testing.allocator.free(big);
    const chunk = try testing.allocator.alloc(u8, max_len - data_offset);
    defer testing.allocator.free(chunk);
    @memset(chunk, 0x41);
    const m = clipData(big, 5, 3, chunk, 100);
    try testing.expectEqual(@as(usize, max_len), m.len);
    try testing.expectEqual(@as(u8, 0x02), m[0x0E]);
    try testing.expectEqual(@as(u32, 0x800), std.mem.readInt(u32, m[4..8], .little));
    try checkOutbound(m);
    const E = error.PacketNotAllowed;
    // Header mutations.
    for ([_][2]usize{ .{ 0x0E, 3 }, .{ 0x0F, 2 }, .{ 0x18, 2 }, .{ 0x19, 1 }, .{ 0x0D, 1 } }) |mu| {
        var q = h;
        q[mu[0]] = @intCast(mu[1]);
        try testing.expectError(E, checkOutbound(&q));
    }
    var tot = h;
    std.mem.writeInt(u64, tot[0x10..0x18], max_clip_bytes + 1, .little);
    try testing.expectError(E, checkOutbound(&tot));
    var nx = h;
    std.mem.writeInt(u32, nx[4..8], 0x801, .little);
    try testing.expectError(E, checkOutbound(&nx));
    // Data mutations.
    var dd: [0x800]u8 = undefined;
    for ([_][2]usize{ .{ 0x0E, 1 }, .{ 0x0F, 1 }, .{ 0x14, 1 }, .{ 0x1E, 1 } }) |mu| {
        @memcpy(&dd, d);
        dd[mu[0]] = @intCast(mu[1]);
        try testing.expectError(E, checkOutbound(&dd));
    }
    @memcpy(&dd, d);
    std.mem.writeInt(u32, dd[0x10..0x14], 0x800, .little); // DataSize does not fit
    try testing.expectError(E, checkOutbound(&dd));
    @memcpy(&dd, d);
    std.mem.writeInt(u32, dd[4..8], 0x800, .little); // last packet with a next size
    try testing.expectError(E, checkOutbound(&dd));
    @memcpy(&dd, d);
    std.mem.writeInt(u32, dd[0..4], 0x1000, .little); // Length field != size
    try testing.expectError(E, checkOutbound(&dd));
    // A 0x1000-byte payload of another type stays refused.
    var other = [_]u8{0} ** 0x1000;
    std.mem.writeInt(u32, other[0..4], 0x1000, .little);
    other[0x0C] = 0xC3;
    other[0x0E] = 1;
    other[8] = 1;
    try testing.expectError(E, checkOutbound(&other));
    // Parsing a received header.
    const ph = parseClipHeader(&h).?;
    try testing.expectEqual(@as(u64, 10), ph.total);
    try testing.expectEqual(@as(u8, 7), ph.format);
    var bad = [_]u8{0} ** 0x20;
    std.mem.writeInt(u32, bad[0x10..0x14], 100, .little);
    try testing.expect(dataPayload(&bad) == null);
}
