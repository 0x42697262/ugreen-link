// SPDX-License-Identifier: GPL-3.0-or-later
//! Data Link packets between the two PCs (docs/protocol.md sections 7 and 8).
//!
//! The packets we build, each in the exact shape of the app's builder: 0xC1 DpConnect, 0xC2
//! DpDisconnect, 0xC3 DpAlive (phase 2), 0x53 ChgOrien and the 0x85 code-4 ack (3a), 0x50
//! MouseCross (3b), the clipboard stream 0x41 + 0x88 (3b: text, format 7; images, format 2), and the
//! file job 0x41 format 1, 0x42, 0x44, 0x87, 0x86, 0x88, 0x07, 0x84 and the 0x85 code-2 cancel (3c).
//! `checkOutbound` is the packet rule of the allowlist (docs/safety.md): the type-0 transmit
//! payload must be one of these, byte for byte (`SendDpConnect` @0x16ea2 + the fields `GlTransmitPacket` @0x1886d writes itself,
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

/// The type byte [0x0C] and the response code byte [0x0D] (`parseHeader`).
pub const type_offset = 0x0C;
pub const resp_offset = 0x0D;
/// Type bit 0x40: a command packet (`CommandStartTime`, @0x19405).
pub const type_bit_command: u8 = 0x40;
/// 0x86 FileInfo: the file size, u64 at [0x10] (`fileInfo`).
pub const file_info_size_offset = 0x10;
/// 0x07 FileEnd: the status byte [0x10] (`fileEnd`).
pub const file_end_status_offset = 0x10;

/// Flags byte [0x0E].
pub const flag_last: u8 = 0x01;
pub const flag_sequenced: u8 = 0x02;

/// Version pair `GlGetHbVersion` @0x1696b reports for framework 1.03: u16 0x0300 at [0x14]
/// (written by `GlTransmitPacket` @0x18ac7), u16 0x0102 at [0x16] (`SendDpConnect` @0x16ee7).
pub const version_a: u16 = 0x0300;
pub const version_b: u16 = 0x0102;
/// [0x1A] ConnectType written by `SendDpConnect` @0x16efe.
pub const connect_type: u8 = 2;
/// A peer's ConnectType that takes no images on the clipboard.
pub const connect_type_no_images: u8 = 4;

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
    // Phase 3b: the clipboard stream (text, format 7) in the shapes of `SendDpClipboard`; phase 3c:
    // the format-1 announcement and the file job (`SendfilesProcess` @0x132d7).
    switch (h.ty) {
        .clipboard, .data => return checkClipboardOutbound(data, h),
        .send_files, .folder_info, .file_info, .file_end, .stream_announce => return checkJobOutbound(data, h),
        else => {},
    }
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
        // Phase 3c: 0x42 PasteFiles, clipboard paste only (`SendDpPasteFiles` @0x17992, drag 0).
        .paste_files => blk: {
            if (data[0x10] != 0) return error.PacketNotAllowed;
            break :blk 0x11;
        },
        .response => blk: {
            // Code 4 end-of-stream ack (3a); code 2 cancel of a file job (3c, `SendRespPacket`);
            // code 0 resume after our own pause (R5, `SendRespPacket` @0x4e25 from @0x4cbe). Codes 1
            // and 3 stay refused. The transport adds the order: code 0 only after our type 5.
            if (h.resp != resp_end_of_stream and h.resp != resp_cancel and h.resp != resp_resume) return error.PacketNotAllowed;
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
/// Clipboard image in the app's format 2: a BMP file without its 14-byte file header (a DIB),
/// `SendClipboardDataWithImage` @0x6a62 (protocol.md 8.9; docs/clip-img-re.md).
pub const clip_format_dib: u8 = 2;
/// The largest image we send or accept: 64 MiB of pixels plus the header (the app has no cap).
pub const max_clip_image: u64 = 64 * 1024 * 1024 + 64;
/// The longest clipboard text we send or accept: 4 MiB of UTF-16 (2 Mi code units), plus the NUL.
pub const max_clip_bytes: u64 = 4 * 1024 * 1024 + 2;
/// Payload bytes per data packet: [0x10] u32 DataSize, data from 0x18.
pub const data_offset: u32 = 0x18;

/// `SendDpClipboard` @0x17631 (format != 1): header 0x41 with flags 0x02 (@0x17713), [0x04] = the
/// first data packet's length (@0x17703; rounded by `GlTransmitPacket` @0x1893f), [0x10] u64
/// total size (@0x1770b), [0x18] format (@0x1770f); TxSeq 1 (`GlTransmitPacket` @0x18acd).
pub fn clipHeader(stream_id: u32, total: u64, first_chunk: u32) Packet {
    return clipHeaderFormat(stream_id, total, first_chunk, clip_format_text);
}

/// The same for another format: 2 (an image as a DIB) is the only other one we send.
pub fn clipHeaderFormat(stream_id: u32, total: u64, first_chunk: u32, format: u8) Packet {
    var p = header(.clipboard, stream_id);
    p[0x0E] = flag_sequenced;
    p[0x0F] = 1;
    std.mem.writeInt(u32, p[4..8], roundUp(first_chunk + data_offset), .little);
    std.mem.writeInt(u64, p[0x10..0x18], total, .little);
    p[0x18] = format;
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
            // Format 1, "I have files" (`SendClipboardDataWithFiles` @0x662c): flags 0x01, no TxSeq,
            // [0x04] 0, total 0, [0x18] 1.
            if (h.flags == flag_last) {
                if (data.len != min_len or h.tx_seq != 0 or h.next_size != 0) return error.PacketNotAllowed;
                if (std.mem.readInt(u64, data[0x10..0x18], .little) != 0 or data[0x18] != clip_format_files) return error.PacketNotAllowed;
                for (data[0x19..]) |b| if (b != 0) return error.PacketNotAllowed;
                return;
            }
            if (data.len != min_len or h.flags != flag_sequenced or h.tx_seq != 1) return error.PacketNotAllowed;
            if (!validReadLength(h.next_size)) return error.PacketNotAllowed;
            const total = std.mem.readInt(u64, data[0x10..0x18], .little);
            // Text (format 7) up to 4 MiB of UTF-16; an image (format 2, the DIB of
            // `SendClipboardDataWithImage` @0x6a62) up to `max_clip_image`.
            const cap: u64 = switch (data[0x18]) {
                clip_format_text => max_clip_bytes,
                clip_format_dib => max_clip_image,
                else => return error.PacketNotAllowed,
            };
            if (total == 0 or total > cap) return error.PacketNotAllowed;
            // A DIB is at least a 40-byte header and a pixel (gate P3 r3 G3-W3; the Mac receiver reads
            // biSize unchecked, @0x7250).
            if (data[0x18] == clip_format_dib and total < 44) return error.PacketNotAllowed;
            // [0x04] is the first data packet: never longer than the data needs (@0x176df..0x17708,
            // gate P3 W-4).
            if (h.next_size > roundUp(@intCast(@min(total, max_len - data_offset) + data_offset))) return error.PacketNotAllowed;
            for (data[0x19..]) |b| if (b != 0) return error.PacketNotAllowed;
        },
        .data => {
            const last = h.flags == flag_sequenced | flag_last;
            if (!last and h.flags != flag_sequenced) return error.PacketNotAllowed;
            // Clipboard data starts at TxSeq 2; file data runs on, 255 wraps to 1 (@0x573e).
            if (h.tx_seq == 0) return error.PacketNotAllowed;
            if (last != (h.next_size == 0)) return error.PacketNotAllowed;
            if (!last and !validReadLength(h.next_size)) return error.PacketNotAllowed;
            const size = std.mem.readInt(u32, data[0x10..0x14], .little);
            if (size == 0 or size > max_len or roundUp(size + data_offset) != data.len) return error.PacketNotAllowed;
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

// ---- phase 3c: file transfer (protocol.md 8.10, 8.11; docs/files-re.md) ------------------------

/// 0x41 format 1: "I have files on my clipboard" (no payload).
pub const clip_format_files: u8 = 1;
/// 0x85 code 2: cancel the job (`RespCancel` @0x16e8c).
pub const resp_cancel: u8 = 2;
/// 0x85 code 0: resume a stream we paused with type 5 (receiver pacing, `GlReceiveAndWriteFile`
/// @0x54ae -> `ReceiveFileData` @0x4cbe -> `SendRespPacket` @0x4e25, LastResponseCode 0).
pub const resp_resume: u8 = 0;

/// The packet is an 0x85 with code 0 (the transport lets it out only right after our type 5).
pub fn isResume(data: []const u8) bool {
    return data.len >= header_len and data[0x0C] == @intFromEnum(Type.response) and data[0x0D] == resp_resume;
}
/// [0x1C] of 0x44: UTF-16 units to skip at the start of every name (the leading `\`, @0x158b9).
pub const name_skip: u16 = 1;
/// [0x30] of 0x86: FILE_ATTRIBUTE_ARCHIVE (@0x15c96).
pub const file_attributes: u32 = 0x20;
/// Name field: UTF-16LE from 0x38, length in units at [0x34]; it must fit the 0x800 packet.
pub const name_offset: usize = 0x38;
pub const max_name_units: u32 = (min_len - name_offset) / 2;
/// FILETIME of the Unix epoch (@0x15c64): seconds * 10^7 + this.
pub const filetime_epoch: u64 = 116444736000000000;

/// FILETIME of a Unix time in whole seconds (the app drops tv_nsec); times before 1970 become the
/// epoch.
pub fn filetime(secs: i64) u64 {
    if (secs <= 0) return filetime_epoch;
    // Far-future times (a file dated year 60000) saturate at the largest whole-second FILETIME
    // (gate P3 r2 F2-6: the multiplication overflowed).
    const max_secs: u64 = (std.math.maxInt(u64) - filetime_epoch) / 10_000_000;
    const s: u64 = @min(@as(u64, @intCast(secs)), max_secs);
    return s * 10_000_000 + filetime_epoch;
}

/// Unix seconds of a received FILETIME (`MAC_getFileName` @0x1389b: 0 if not after the epoch).
pub fn unixTime(ft: u64) i64 {
    if (ft <= filetime_epoch) return 0;
    return @intCast((ft - filetime_epoch) / 10_000_000);
}

/// 0x41 format 1 (`SendDpClipboard` @0x176aa..0x176bd with format 1): flags 0x01, [0x04] 0.
pub fn clipFiles(stream_id: u32) Packet {
    var p = header(.clipboard, stream_id);
    p[0x18] = clip_format_files;
    return p;
}

/// 0x42 PasteFiles, "send me your copied files" (`SendDpPasteFiles` @0x17992, drag 0).
pub fn pasteFiles(stream_id: u32) Packet {
    return header(.paste_files, stream_id);
}

/// 0x85 with a code for a job stream (`SendRespPacket` @0x4e25 / `SendDpResponse` @0x172e2).
pub fn response(stream_id: u32, code: u8, target: u32) Packet {
    var p = header(.response, stream_id);
    p[0x0D] = code;
    std.mem.writeInt(u32, p[0x10..0x14], target, .little);
    return p;
}

fn jobHeader(ty: Type, stream_id: u32, seq: u8, next_len: u32, cancel: bool) Packet {
    var p = header(ty, stream_id);
    std.mem.writeInt(u32, p[4..8], if (cancel) 0 else next_len, .little);
    p[0x0E] = flag_sequenced | (if (cancel) flag_last else 0);
    p[0x0F] = seq;
    return p;
}

/// 0x44 SendFiles (`MAC_sendFilesPacket` @0x15853): total bytes, number of files (folders not
/// counted), the name prefix to skip. The job's stream; TxSeq 1.
pub fn sendFiles(stream_id: u32, total: u64, files: u32) Packet {
    var p = jobHeader(.send_files, stream_id, 1, min_len, false);
    std.mem.writeInt(u64, p[0x10..0x18], total, .little);
    std.mem.writeInt(u32, p[0x18..0x1C], files, .little);
    std.mem.writeInt(u16, p[0x1C..0x1E], name_skip, .little);
    return p;
}

fn putName(p: *Packet, name: []const u16) void {
    std.debug.assert(name.len <= max_name_units);
    std.mem.writeInt(u32, p[0x34..0x38], @intCast(name.len), .little);
    for (name, 0..) |u, i| std.mem.writeInt(u16, p[name_offset + 2 * i ..][0..2], u, .little);
}

/// 0x87 FolderInfo (`MAC_sendFolderInfoPacket` @0x15a0e): `\Top\Sub\` (leading and trailing `\`),
/// [0x04] 0x800; when the job is cancelled: flags 0x03, [0x04] 0.
pub fn folderInfo(stream_id: u32, seq: u8, name: []const u16, cancel: bool) Packet {
    var p = jobHeader(.folder_info, stream_id, seq, min_len, cancel);
    putName(&p, name);
    return p;
}

pub const FileTimes = struct { birth: u64, access: u64, change: u64 };

/// 0x86 FileInfo (`MAC_sendFileInfoPacket` @0x15bd1): size, three FILETIMEs ([0x28] is the status
/// change time, applied as mtime by the receiver), attributes 0x20, `\Top\file`. `next_len`: the
/// first data packet's length, or 0x800 for an empty file.
pub fn fileInfo(stream_id: u32, seq: u8, size: u64, times: FileTimes, name: []const u16, next_len: u32, cancel: bool) Packet {
    var p = jobHeader(.file_info, stream_id, seq, next_len, cancel);
    std.mem.writeInt(u64, p[0x10..0x18], size, .little);
    std.mem.writeInt(u64, p[0x18..0x20], times.birth, .little);
    std.mem.writeInt(u64, p[0x20..0x28], times.access, .little);
    std.mem.writeInt(u64, p[0x28..0x30], times.change, .little);
    std.mem.writeInt(u32, p[0x30..0x34], file_attributes, .little);
    putName(&p, name);
    return p;
}

/// One 0x88 of a file (`MAC_sendFileDataPacket` @0x15dbd): as the clipboard's, but [0x04] is the
/// next packet's length (0x800 after a file's last chunk); cancelled: flags 0x03, [0x04] 0.
pub fn fileData(buf: []u8, stream_id: u32, seq: u8, chunk: []const u8, next_len: u32, cancel: bool) []u8 {
    const len = roundUp(@intCast(chunk.len + data_offset));
    const p = buf[0..len];
    @memset(p, 0);
    std.mem.writeInt(u32, p[0..4], len, .little);
    std.mem.writeInt(u32, p[4..8], if (cancel) 0 else next_len, .little);
    std.mem.writeInt(u32, p[8..12], stream_id, .little);
    p[0x0C] = @intFromEnum(Type.data);
    p[0x0E] = flag_sequenced | (if (cancel) flag_last else 0);
    p[0x0F] = seq;
    std.mem.writeInt(u32, p[0x10..0x14], @intCast(chunk.len), .little);
    @memcpy(p[data_offset..][0..chunk.len], chunk);
    return p;
}

/// 0x07 FileEnd (`MAC_sendFileEndPacket` @0x1592f): flags 0x03, [0x10] status (0 OK, 1 nothing to
/// send, 2 read error).
pub const FileEndStatus = enum(u8) { ok = 0, not_found = 1, read_error = 2 };

pub fn fileEnd(stream_id: u32, seq: u8, status: FileEndStatus) Packet {
    var p = jobHeader(.file_end, stream_id, seq, 0, false);
    p[0x0E] = flag_sequenced | flag_last;
    p[0x10] = @intFromEnum(status);
    return p;
}

/// 0x84 StreamAnnounce (`GlTransmitPacket` @0x18986..0x1899f): before a longer packet of a stream
/// that is no longer active; [0x04] its length, flags 0x02, no TxSeq.
pub fn streamAnnounce(stream_id: u32, next_len: u32) Packet {
    var p = header(.stream_announce, stream_id);
    std.mem.writeInt(u32, p[4..8], next_len, .little);
    p[0x0E] = flag_sequenced;
    return p;
}

pub const JobInfo = struct { total: u64, files: u32, skip: u16 };

/// A received 0x44.
pub fn parseSendFiles(buf: []const u8) ?JobInfo {
    if (buf.len < 0x1E) return null;
    return .{
        .total = std.mem.readInt(u64, buf[0x10..0x18], .little),
        .files = std.mem.readInt(u32, buf[0x18..0x1C], .little),
        .skip = std.mem.readInt(u16, buf[0x1C..0x1E], .little),
    };
}

pub const EntryInfo = struct {
    size: u64,
    times: FileTimes,
    /// UTF-16LE bytes of the name (bounded by the packet).
    name: []const u8,
};

/// A received 0x86 / 0x87: null when the name does not fit the packet.
pub fn parseEntry(buf: []const u8) ?EntryInfo {
    if (buf.len < name_offset) return null;
    const n = std.mem.readInt(u32, buf[0x34..0x38], .little);
    if (n > (buf.len - name_offset) / 2) return null;
    return .{
        .size = std.mem.readInt(u64, buf[0x10..0x18], .little),
        .times = .{
            .birth = std.mem.readInt(u64, buf[0x18..0x20], .little),
            .access = std.mem.readInt(u64, buf[0x20..0x28], .little),
            .change = std.mem.readInt(u64, buf[0x28..0x30], .little),
        },
        .name = buf[name_offset..][0 .. 2 * n],
    };
}

fn validFiletime(ft: u64) bool {
    return ft >= filetime_epoch and (ft - filetime_epoch) % 10_000_000 == 0;
}

/// A job name both the Mac and the Windows receivers take as a plain relative path (gate P3 W-2;
/// the app's receiver joins `..` as it comes, files-re 4.2): `\A\B\` (folder) or `\A\b` (file),
/// non-empty components, none `.` or `..`, no `/`, no control unit (< 0x20, 0x7F..0x9F), no
/// unpaired surrogate.
fn checkJobName(data: []const u8, folder: bool) OutboundError!usize {
    const n = std.mem.readInt(u32, data[0x34..0x38], .little);
    if (n < (if (folder) @as(u32, 3) else 2) or n > max_name_units) return error.PacketNotAllowed;
    const units = data[name_offset..][0 .. 2 * n];
    const unit = struct {
        fn at(u: []const u8, i: usize) u16 {
            return std.mem.readInt(u16, u[2 * i ..][0..2], .little);
        }
    }.at;
    if (unit(units, 0) != '\\' or (unit(units, n - 1) == '\\') != folder) return error.PacketNotAllowed;
    // Components between the separators.
    var start: usize = 1;
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        const end_here = i == n or unit(units, i) == '\\';
        if (!end_here) {
            const u = unit(units, i);
            if (u < 0x20 or (u >= 0x7F and u <= 0x9F) or u == '/') return error.PacketNotAllowed;
            // Bidi controls: a name that looks different in a file manager (r2 W2-11).
            if ((u >= 0x202A and u <= 0x202E) or (u >= 0x2066 and u <= 0x2069)) return error.PacketNotAllowed;
            if (u >= 0xD800 and u <= 0xDBFF) {
                if (i + 1 >= n) return error.PacketNotAllowed;
                const lo = unit(units, i + 1);
                if (lo < 0xDC00 or lo > 0xDFFF) return error.PacketNotAllowed;
                i += 1;
            } else if (u >= 0xDC00 and u <= 0xDFFF) return error.PacketNotAllowed;
            continue;
        }
        // A folder's trailing separator ends the last component; nothing follows it.
        if (i == n and folder) break;
        const len = i - start;
        if (len == 0) return error.PacketNotAllowed;
        if (len <= 2) {
            var dots = true;
            for (start..i) |k| {
                if (unit(units, k) != '.') dots = false;
            }
            if (dots) return error.PacketNotAllowed;
        }
        start = i + 1;
    }
    return name_offset + 2 * n;
}

/// The file job in the shapes of `SendfilesProcess` (docs/safety.md "Phase 3c"): all 0x800 bytes,
/// sequenced (flags 0x02; 0x03 on a cancelled last packet), TxSeq set, the evidenced fields only.
fn checkJobOutbound(data: []const u8, h: Header) OutboundError!void {
    if (data.len != min_len or h.length != min_len or h.stream_id == 0 or h.resp != 0) return error.PacketNotAllowed;
    const cancel = h.flags == flag_sequenced | flag_last;
    if (!cancel and h.flags != flag_sequenced) return error.PacketNotAllowed;
    const end: usize = switch (h.ty) {
        .send_files => blk: {
            if (cancel or h.tx_seq != 1 or h.next_size != min_len) return error.PacketNotAllowed;
            if (std.mem.readInt(u16, data[0x1C..0x1E], .little) != name_skip) return error.PacketNotAllowed;
            break :blk 0x1E;
        },
        .stream_announce => blk: {
            if (cancel or h.tx_seq != 0) return error.PacketNotAllowed;
            if (!validReadLength(h.next_size) or h.next_size == min_len) return error.PacketNotAllowed;
            break :blk header_len;
        },
        .file_end => blk: {
            if (!cancel or h.tx_seq == 0 or h.next_size != 0) return error.PacketNotAllowed;
            if (data[0x10] > @intFromEnum(FileEndStatus.read_error)) return error.PacketNotAllowed;
            break :blk 0x11;
        },
        .folder_info => blk: {
            if (h.tx_seq == 0 or h.next_size != (if (cancel) @as(u32, 0) else min_len)) return error.PacketNotAllowed;
            for (data[0x10..0x34]) |b| if (b != 0) return error.PacketNotAllowed;
            break :blk try checkJobName(data, true);
        },
        .file_info => blk: {
            if (h.tx_seq == 0) return error.PacketNotAllowed;
            const size = std.mem.readInt(u64, data[0x10..0x18], .little);
            if (cancel) {
                if (h.next_size != 0) return error.PacketNotAllowed;
            } else if (size == 0) {
                if (h.next_size != min_len) return error.PacketNotAllowed;
            } else {
                if (!validReadLength(h.next_size)) return error.PacketNotAllowed;
                if (size < max_len and h.next_size > roundUp(@as(u32, @intCast(size)) + data_offset)) return error.PacketNotAllowed;
            }
            for ([_]usize{ 0x18, 0x20, 0x28 }) |o| if (!validFiletime(std.mem.readInt(u64, data[o..][0..8], .little))) return error.PacketNotAllowed;
            if (std.mem.readInt(u32, data[0x30..0x34], .little) != file_attributes) return error.PacketNotAllowed;
            break :blk try checkJobName(data, false);
        },
        else => unreachable,
    };
    for (data[end..]) |b| if (b != 0) return error.PacketNotAllowed;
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
    for ([_]u8{ 1, 3, 5 }) |code| {
        var q = p;
        q[0x0D] = code; // skip, error are not enabled (cancel: phase 3c; resume: R5)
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

test "0x85 code 0 (receiver pacing R5): SendRespPacket @0x4e25 bytes @0x4e62..0x4e99; exactly that shape, every variation refused" {
    // ZeroMemory(0x800); movb $-0x7b,0xc; movl $0,0x8 (new id); movl %ebx,0x10 (target);
    // movq $0x800,(%r15) ([0x04] = 0); orb $1,0xe; movb %r14b,0xd (code 0). No TxSeq (flags&2 = 0).
    const p = response(0x01020304, resp_resume, 0x0A0B0C0D);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x08, 0, 0, 0, 0, 0, 0, 0x04, 0x03, 0x02, 0x01, 0x85, 0x00, 0x01, 0x00, 0x0D, 0x0C, 0x0B, 0x0A }, p[0..0x14]);
    for (p[0x14..]) |b| try testing.expectEqual(@as(u8, 0), b);
    try checkOutbound(&p);
    try testing.expect(isResume(&p));
    // The same bytes as the code-2 cancel except [0x0D].
    var c2 = response(0x01020304, resp_cancel, 0x0A0B0C0D);
    try testing.expect(!isResume(&c2));
    c2[0x0D] = 0;
    try testing.expectEqualSlices(u8, &p, &c2);
    const E = error.PacketNotAllowed;
    // Every byte outside the two ids and the code, changed in any of 4 ways, is refused (Length,
    // [0x04], type, flags, TxSeq, every padding byte).
    for (0..min_len) |i| {
        if ((i >= 0x08 and i < 0x0C) or (i >= 0x10 and i < 0x14) or i == 0x0D) continue;
        for ([_]u8{ 0x01, 0x02, 0x80, 0xFF }) |x| {
            var q = p;
            q[i] ^= x;
            try testing.expectError(E, checkOutbound(&q));
        }
    }
    // Codes other than 0, 2 (cancel) and 4 (ack).
    for (1..256) |code| {
        if (code == resp_cancel or code == resp_end_of_stream) continue;
        var q = p;
        q[0x0D] = @intCast(code);
        try testing.expectError(E, checkOutbound(&q));
    }
    var z = p;
    @memset(z[0x10..0x14], 0);
    try testing.expectError(E, checkOutbound(&z));
    var zi = p;
    @memset(zi[0x08..0x0C], 0);
    try testing.expectError(E, checkOutbound(&zi));
    // As a sequenced packet (flags 0x03 with a TxSeq), longer or shorter than 0x800: refused.
    var sq = p;
    sq[0x0E] = 0x03;
    sq[0x0F] = 1;
    try testing.expectError(E, checkOutbound(&sq));
    var long: [0x1000]u8 = [_]u8{0} ** 0x1000;
    @memcpy(long[0..min_len], &p);
    std.mem.writeInt(u32, long[0..4], 0x1000, .little);
    try testing.expectError(E, checkOutbound(&long));
    try testing.expectError(E, checkOutbound(p[0..0x7FF]));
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
    for ([_][2]usize{ .{ 0x0E, 3 }, .{ 0x0F, 2 }, .{ 0x18, 5 }, .{ 0x19, 1 }, .{ 0x0D, 1 } }) |mu| {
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
    for ([_][2]usize{ .{ 0x0E, 1 }, .{ 0x0F, 0 }, .{ 0x14, 1 }, .{ 0x1E, 1 } }) |mu| {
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

fn utf16(comptime s: []const u8) [s.len]u16 {
    var out: [s.len]u16 = undefined;
    for (s, 0..) |c, i| out[i] = c;
    return out;
}

test "file job (SendfilesProcess @0x132d7): builders in the app's shapes; the allowlist takes exactly these" {
    const E = error.PacketNotAllowed;
    // 0x41 format 1 and 0x42.
    const a = clipFiles(9);
    try testing.expectEqualSlices(u8, &.{ 0, 8, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0, 0x41, 0, 1, 0 }, a[0..16]);
    try testing.expectEqual(@as(u8, 1), a[0x18]);
    try checkOutbound(&a);
    for ([_][2]usize{ .{ 0x18, 7 }, .{ 0x10, 1 }, .{ 0x0F, 1 }, .{ 0x04, 8 }, .{ 0x19, 1 } }) |mu| {
        var q = a;
        q[mu[0]] = @intCast(mu[1]);
        try testing.expectError(E, checkOutbound(&q));
    }
    const pf = pasteFiles(3);
    try testing.expectEqualSlices(u8, &.{ 0, 8, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0x42, 0, 1, 0 }, pf[0..16]);
    try checkOutbound(&pf);
    var drag = pf;
    drag[0x10] = 1; // drag-and-drop paste: not used
    try testing.expectError(E, checkOutbound(&drag));
    // 0x85 cancel (code 2) for a target; never code 1 or 3 (code 0: see the receiver pacing test).
    const c = response(4, resp_cancel, 77);
    try testing.expectEqual(@as(u8, 2), c[0x0D]);
    try checkOutbound(&c);
    var c0 = c;
    std.mem.writeInt(u32, c0[0x10..0x14], 0, .little);
    try testing.expectError(E, checkOutbound(&c0));
    // 0x44.
    const s = sendFiles(5, 1234, 3);
    try testing.expectEqualSlices(u8, &.{ 0, 8, 0, 0, 0, 8, 0, 0, 5, 0, 0, 0, 0x44, 0, 2, 1 }, s[0..16]);
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, s[0x18..0x1C], .little));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, s[0x1C..0x1E], .little));
    try checkOutbound(&s);
    for ([_][2]usize{ .{ 0x0F, 2 }, .{ 0x0E, 3 }, .{ 0x1C, 2 }, .{ 0x1E, 1 }, .{ 0x05, 0x10 }, .{ 0x0D, 1 } }) |mu| {
        var q = s;
        q[mu[0]] = @intCast(mu[1]);
        try testing.expectError(E, checkOutbound(&q));
    }
    // 0x87: `\Top\Sub\`.
    const fname = utf16("\\Top\\Sub\\");
    const fo = folderInfo(5, 2, &fname, false);
    try testing.expectEqual(@as(u32, 9), std.mem.readInt(u32, fo[0x34..0x38], .little));
    try testing.expectEqual(@as(u8, '\\'), fo[0x38]);
    try checkOutbound(&fo);
    const foc = folderInfo(5, 2, &fname, true);
    try testing.expectEqual(@as(u8, 3), foc[0x0E]);
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, foc[4..8], .little));
    try checkOutbound(&foc);
    const nodir = utf16("\\Top");
    const nolead = utf16("Top\\Sub\\");
    try testing.expectError(E, checkOutbound(&folderInfo(5, 2, &nolead, false)));
    const nolead_file = utf16("a.txt");
    try testing.expectError(E, checkOutbound(&fileInfo(5, 3, 0, .{ .birth = filetime(1), .access = filetime(1), .change = filetime(1) }, &nolead_file, min_len, false)));
    try testing.expectError(E, checkOutbound(&folderInfo(5, 2, &nodir, false)));
    for ([_][2]usize{ .{ 0x0F, 0 }, .{ 0x10, 1 }, .{ 0x30, 0x20 }, .{ 0x38 + 18, 1 }, .{ 0x05, 0 } }) |mu| {
        var q = fo;
        q[mu[0]] = @intCast(mu[1]);
        try testing.expectError(E, checkOutbound(&q));
    }
    var nul = fo;
    nul[0x38 + 2] = 0; // a NUL unit in the name
    nul[0x38 + 3] = 0;
    try testing.expectError(E, checkOutbound(&nul));
    var long = fo;
    std.mem.writeInt(u32, long[0x34..0x38], max_name_units + 1, .little);
    try testing.expectError(E, checkOutbound(&long));
    // 0x86.
    const t = FileTimes{ .birth = filetime(1_700_000_000), .access = filetime(1_700_000_100), .change = filetime(1_700_000_200) };
    const name = utf16("\\Top\\a.txt");
    const fi = fileInfo(5, 3, 100, t, &name, roundUp(100 + data_offset), false);
    try testing.expectEqual(@as(u32, 0x800), std.mem.readInt(u32, fi[4..8], .little));
    try testing.expectEqual(@as(u32, 0x20), std.mem.readInt(u32, fi[0x30..0x34], .little));
    try checkOutbound(&fi);
    try checkOutbound(&fileInfo(5, 3, 0, t, &name, min_len, false));
    try checkOutbound(&fileInfo(5, 3, 100, t, &name, 0, true));
    var fic = fileInfo(5, 3, 100, t, &name, 0, true);
    std.mem.writeInt(u32, fic[4..8], 0x800, .little); // cancelled, but announces a next packet
    try testing.expectError(E, checkOutbound(&fic));
    for ([_]u8{ 0x00, 0x01, 0x06 }) |fl| { // neither sequenced nor sequenced + last
        var q = fo;
        q[0x0E] = fl;
        try testing.expectError(E, checkOutbound(&q));
    }
    try checkOutbound(&fileInfo(5, 3, 1 << 33, t, &name, max_len, false));
    try testing.expectError(E, checkOutbound(&fileInfo(5, 3, 100, t, &name, 0x1000, false))); // longer than the data
    try testing.expectError(E, checkOutbound(&fileInfo(5, 3, 0, t, &name, 0x1000, false)));
    try testing.expectError(E, checkOutbound(&fileInfo(5, 3, 100, t, &name, 0, false)));
    const dirname = utf16("\\Top\\");
    try testing.expectError(E, checkOutbound(&fileInfo(5, 3, 0, t, &dirname, min_len, false)));
    for ([_][2]usize{ .{ 0x18, 1 }, .{ 0x20, 1 }, .{ 0x28, 1 }, .{ 0x31, 1 }, .{ 0x0F, 0 }, .{ 0x38 + 20, 1 } }) |mu| {
        var q = fi;
        q[mu[0]] +%= @intCast(mu[1]);
        if (mu[0] == 0x0F) q[0x0F] = 0;
        try testing.expectError(E, checkOutbound(&q));
    }
    // 0x88 file data: [0x04] is 0x800 after a file's last chunk; TxSeq may wrap to 1.
    var buf: [0x1000]u8 = undefined;
    const d = fileData(&buf, 5, 1, "hello", min_len, false);
    try testing.expectEqual(@as(u8, 0x02), d[0x0E]);
    try checkOutbound(d);
    const dc = fileData(&buf, 5, 1, "hello", min_len, true);
    try testing.expectEqual(@as(u8, 0x03), dc[0x0E]);
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, dc[4..8], .little));
    try checkOutbound(dc);
    // 0x07.
    const fe = fileEnd(5, 9, .ok);
    try testing.expectEqualSlices(u8, &.{ 0, 8, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 0x07, 0, 3, 9 }, fe[0..16]);
    try checkOutbound(&fe);
    try checkOutbound(&fileEnd(5, 9, .read_error));
    for ([_][2]usize{ .{ 0x10, 3 }, .{ 0x0E, 2 }, .{ 0x0F, 0 }, .{ 0x11, 1 }, .{ 0x05, 8 } }) |mu| {
        var q = fe;
        q[mu[0]] = @intCast(mu[1]);
        try testing.expectError(E, checkOutbound(&q));
    }
    // 0x84.
    const an = streamAnnounce(5, 0x2000);
    try testing.expectEqualSlices(u8, &.{ 0, 8, 0, 0, 0, 0x20, 0, 0, 5, 0, 0, 0, 0x84, 0, 2, 0 }, an[0..16]);
    try checkOutbound(&an);
    try testing.expectError(E, checkOutbound(&streamAnnounce(5, 0x800)));
    try testing.expectError(E, checkOutbound(&streamAnnounce(5, 0x2001)));
    try testing.expectError(E, checkOutbound(&streamAnnounce(0, 0x2000)));
    var an1 = an;
    an1[0x0F] = 1;
    try testing.expectError(E, checkOutbound(&an1));
    var an2 = an;
    an2[0x10] = 1;
    try testing.expectError(E, checkOutbound(&an2));
    // FILETIME round trip, seconds only.
    try testing.expectEqual(@as(i64, 1_700_000_000), unixTime(filetime(1_700_000_000)));
    try testing.expectEqual(filetime_epoch, filetime(-5));
    try testing.expectEqual(@as(i64, 0), unixTime(5));
}

test "received job packets: parse bounded by the packet" {
    const t = FileTimes{ .birth = filetime(10), .access = filetime(20), .change = filetime(30) };
    const name = utf16("\\x\\y");
    const fi = fileInfo(5, 3, 42, t, &name, min_len, false);
    const e = parseEntry(&fi).?;
    try testing.expectEqual(@as(u64, 42), e.size);
    try testing.expectEqual(@as(usize, 8), e.name.len);
    try testing.expectEqual(t.change, e.times.change);
    var bad = fi;
    std.mem.writeInt(u32, bad[0x34..0x38], 0x3E5, .little);
    try testing.expect(parseEntry(&bad) == null);
    const j = parseSendFiles(&sendFiles(5, 99, 2)).?;
    try testing.expectEqual(@as(u64, 99), j.total);
    try testing.expectEqual(@as(u32, 2), j.files);
    try testing.expectEqual(@as(u16, 1), j.skip);
}

test "gate P3 W-2: job names are plain relative paths for both receivers" {
    const E = error.PacketNotAllowed;
    const t = FileTimes{ .birth = filetime(1), .access = filetime(1), .change = filetime(1) };
    const ok_dirs = [_][]const u8{ "\\A\\", "\\Top\\Sub\\", "\\.hidden\\", "\\a..b\\", "\\...\\" };
    const bad_dirs = [_][]const u8{ "\\\\", "\\..\\", "\\.\\", "\\A\\..\\", "\\A\\\\", "\\A/B\\", "\\..\\..\\", "\\A\\.\\" };
    const ok_files = [_][]const u8{ "\\a", "\\Top\\a.txt", "\\.bashrc", "\\x..y" };
    const bad_files = [_][]const u8{ "\\..", "\\.", "\\A\\..", "\\A\\\\b", "\\a/b", "\\\\b", "\\A\\.\\b" };
    var buf: [64]u16 = undefined;
    for (ok_dirs) |s| {
        for (s, 0..) |c, i| buf[i] = c;
        try checkOutbound(&folderInfo(5, 2, buf[0..s.len], false));
    }
    for (bad_dirs) |s| {
        for (s, 0..) |c, i| buf[i] = c;
        checkOutbound(&folderInfo(5, 2, buf[0..s.len], false)) catch continue;
        std.debug.print("accepted folder {s}\n", .{s});
        return error.TestExpectedError;
    }
    for (ok_files) |s| {
        for (s, 0..) |c, i| buf[i] = c;
        try checkOutbound(&fileInfo(5, 3, 0, t, buf[0..s.len], min_len, false));
    }
    for (bad_files) |s| {
        for (s, 0..) |c, i| buf[i] = c;
        checkOutbound(&fileInfo(5, 3, 0, t, buf[0..s.len], min_len, false)) catch continue;
        std.debug.print("accepted file {s}\n", .{s});
        return error.TestExpectedError;
    }
    // Control units, DEL / C1, lone surrogates; a valid pair passes.
    for ([_]u16{ 0x01, 0x1F, 0x7F, 0x85, 0xD800, 0xDC00 }) |u| {
        const name = [_]u16{ '\\', 'a', u, 'b' };
        try testing.expectError(E, checkOutbound(&fileInfo(5, 3, 0, t, &name, min_len, false)));
    }
    const pair = [_]u16{ '\\', 0xD83D, 0xDE00 };
    try checkOutbound(&fileInfo(5, 3, 0, t, &pair, min_len, false));
    const high_last = [_]u16{ '\\', 'a', 0xD83D };
    try testing.expectError(E, checkOutbound(&fileInfo(5, 3, 0, t, &high_last, min_len, false)));
    const high_then_sep = [_]u16{ '\\', 0xD83D, '\\' };
    try testing.expectError(E, checkOutbound(&folderInfo(5, 2, &high_then_sep, false)));
}

test "gate P3 W-4, W-8 and the test gaps of section 4: clipboard and data shapes are pinned" {
    const E = error.PacketNotAllowed;
    // W-4: the clipboard header announces at most what the data needs.
    const h = clipHeader(5, 10, 10);
    try checkOutbound(&h);
    var big = h;
    std.mem.writeInt(u32, big[4..8], 0x1000, .little);
    try testing.expectError(E, checkOutbound(&big));
    // M03: StreamId 0; M12: total 0; M10/M66: a header longer than 0x800.
    var s0 = h;
    @memset(s0[8..12], 0);
    try testing.expectError(E, checkOutbound(&s0));
    var t0 = h;
    @memset(t0[0x10..0x18], 0);
    try testing.expectError(E, checkOutbound(&t0));
    var long_hdr: [0x1000]u8 = [_]u8{0} ** 0x1000;
    @memcpy(long_hdr[0..0x800], &h);
    std.mem.writeInt(u32, long_hdr[0..4], 0x1000, .little);
    try testing.expectError(E, checkOutbound(&long_hdr));
    // Data packets.
    var buf: [0x2000]u8 = undefined;
    var chunk: [0x1000]u8 = undefined;
    @memset(&chunk, 0x41);
    const mid = clipData(&buf, 5, 2, &chunk, 0x10);
    try checkOutbound(mid);
    var m = [_]u8{0} ** 0x2000;
    // M18: a non-last packet must announce a valid read length.
    @memcpy(m[0..mid.len], mid);
    std.mem.writeInt(u32, m[4..8], 0x801, .little);
    try testing.expectError(E, checkOutbound(m[0..mid.len]));
    // M19: DataSize 0.
    @memcpy(m[0..mid.len], mid);
    std.mem.writeInt(u32, m[0x10..0x14], 0, .little);
    try testing.expectError(E, checkOutbound(m[0..mid.len]));
    // M20: an under-filled long packet (DataSize fits a shorter one).
    @memcpy(m[0..mid.len], mid);
    std.mem.writeInt(u32, m[0x10..0x14], 0x10, .little);
    @memset(m[0x18 + 0x10 .. mid.len], 0);
    try testing.expectError(E, checkOutbound(m[0..mid.len]));
    // M23: flags other than 0x02 / 0x03.
    for ([_]u8{ 0x00, 0x01, 0x06 }) |fl| {
        @memcpy(m[0..mid.len], mid);
        m[0x0E] = fl;
        try testing.expectError(E, checkOutbound(m[0..mid.len]));
    }
    // W-8: a DataSize near 2^32 is refused, not an overflow.
    @memcpy(m[0..mid.len], mid);
    std.mem.writeInt(u32, m[0x10..0x14], 0xFFFF_FFF0, .little);
    try testing.expectError(E, checkOutbound(m[0..mid.len]));
    // M26/M67: job packets with Length or size other than 0x800.
    const sf = sendFiles(5, 1, 1);
    var sf2 = sf;
    std.mem.writeInt(u32, sf2[0..4], 0x1000, .little);
    try testing.expectError(E, checkOutbound(&sf2));
    var sf_long: [0x1000]u8 = [_]u8{0} ** 0x1000;
    @memcpy(sf_long[0..0x800], &sf);
    try testing.expectError(E, checkOutbound(&sf_long));
    // M64: a link packet whose Length differs from its size.
    var al = dpAlive(5);
    std.mem.writeInt(u32, al[0..4], 0x1000, .little);
    try testing.expectError(E, checkOutbound(&al));
}

test "clipboard image (format 2, SendClipboardDataWithImage @0x6a62): header shape and caps; format 5 and others refused" {
    const E = error.PacketNotAllowed;
    const h = clipHeaderFormat(5, 1000, 1000, clip_format_dib);
    try testing.expectEqual(@as(u8, 2), h[0x18]);
    try checkOutbound(&h);
    const big = clipHeaderFormat(5, max_clip_image, @intCast(max_len - data_offset), clip_format_dib);
    try checkOutbound(&big);
    try testing.expectError(E, checkOutbound(&clipHeaderFormat(5, max_clip_image + 1, 1000, clip_format_dib)));
    // Text keeps its own, smaller cap.
    try testing.expectError(E, checkOutbound(&clipHeaderFormat(5, max_clip_bytes + 1, 1000, clip_format_text)));
    // Formats the app never sends: 5 (receive only), 3, 4, 6, 8.
    for ([_]u8{ 0, 3, 4, 5, 6, 8, 0xFF }) |f| try testing.expectError(E, checkOutbound(&clipHeaderFormat(5, 1000, 1000, f)));
}

test "gate P3 r2: filetime saturates; bidi names refused; the test gaps M19, E07, G4, J08, J15, G1, M52" {
    const E = error.PacketNotAllowed;
    // F2-6.
    try testing.expectEqual(@as(u64, 0), (filetime(std.math.maxInt(i64)) - filetime_epoch) % 10_000_000);
    try testing.expect(filetime(std.math.maxInt(i64)) > filetime(1_000_000_000_000));
    try testing.expect(validFiletime(filetime(std.math.maxInt(i64))));
    const t = FileTimes{ .birth = filetime(1), .access = filetime(1), .change = filetime(1) };
    // W2-11, J08 (0x9F), J15 (lone 0xDBFF at the end of a component).
    for ([_]u16{ 0x202A, 0x202E, 0x2066, 0x2069, 0x9F }) |u| {
        const name = [_]u16{ '\\', 'a', u };
        try testing.expectError(E, checkOutbound(&fileInfo(5, 3, 0, t, &name, min_len, false)));
    }
    const lone = [_]u16{ '\\', 0xDBFF, '\\', 'b' };
    try testing.expectError(E, checkOutbound(&fileInfo(5, 3, 0, t, &lone, min_len, false)));
    const ok_bidi_neighbor = [_]u16{ '\\', 0x2029, 0x2070 };
    try checkOutbound(&fileInfo(5, 3, 0, t, &ok_bidi_neighbor, min_len, false));
    // G1: the longest name that fits (996 units) passes, one more does not.
    var long: [max_name_units]u16 = undefined;
    @memset(&long, 'a');
    long[0] = '\\';
    try checkOutbound(&fileInfo(5, 3, 0, t, &long, min_len, false));
    var p = fileInfo(5, 3, 0, t, &long, min_len, false);
    std.mem.writeInt(u32, p[0x34..0x38], max_name_units + 1, .little);
    try testing.expectError(E, checkOutbound(&p));
    // M52: n = 0 and 1.
    for ([_]u32{ 0, 1 }) |n| {
        var q = fileInfo(5, 3, 0, t, &long, min_len, false);
        @memset(q[0x34..], 0);
        std.mem.writeInt(u32, q[0x34..0x38], n, .little);
        if (n == 1) q[0x38] = '\\';
        try testing.expectError(E, checkOutbound(&q));
    }
    // M19: DataSize 0 in a 0x800 data packet.
    var buf: [0x800]u8 = undefined;
    const d = clipData(&buf, 5, 2, "x", 0);
    var dz: [0x800]u8 = undefined;
    @memcpy(&dz, d);
    std.mem.writeInt(u32, dz[0x10..0x14], 0, .little);
    dz[0x18] = 0;
    try testing.expectError(E, checkOutbound(&dz));
    // E07: 0x84 with flags 0x03.
    var an = streamAnnounce(5, 0x2000);
    an[0x0E] = 0x03;
    try testing.expectError(E, checkOutbound(&an));
    // G4: a format-7 header with [0x04] 0 or 0x801.
    for ([_]u32{ 0, 0x801 }) |nx| {
        var h = clipHeader(5, 10, 10);
        std.mem.writeInt(u32, h[4..8], nx, .little);
        try testing.expectError(E, checkOutbound(&h));
    }
}

test "gate P3 r3 G3-W3, G3-W4, X09: DIB at least 44 bytes; folder names of 1 or 2 units; format 1 with flags 0x03" {
    const E = error.PacketNotAllowed;
    try testing.expectError(E, checkOutbound(&clipHeaderFormat(5, 43, 43, clip_format_dib)));
    try checkOutbound(&clipHeaderFormat(5, 44, 44, clip_format_dib));
    const one = [_]u16{'\\'};
    try testing.expectError(E, checkOutbound(&folderInfo(5, 2, &one, false)));
    const two = [_]u16{ '\\', '\\' };
    try testing.expectError(E, checkOutbound(&folderInfo(5, 2, &two, false)));
    var f1 = clipFiles(5);
    f1[0x0E] = 0x03;
    try testing.expectError(E, checkOutbound(&f1));
}
