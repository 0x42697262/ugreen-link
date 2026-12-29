// SPDX-License-Identifier: GPL-3.0-or-later
//! Clipboard images (docs: clip-img-re sections 1.3, 2.3, 2.4).
//!
//! The app sends an image as clipboard format 2: a BMP file without its 14-byte file header (a
//! "DIB"). The receiver rebuilds the file header with bfOffBits = 14 + biSize and hands it to
//! ImageIO, so what we send is the shape that rebuild gets right: a 40-byte BITMAPINFOHEADER,
//! 32 bpp, BI_RGB, bottom-up, pixels right after the header. Format 5 is an image file of any
//! type (PNG, JPEG, ...), recognized here by its magic bytes.
//!
//! Locally, images go through PNG (the Wayland/X11 clipboard type everyone offers) and RGBA.
//!
//! Every input is untrusted (it comes from another PC or another app): no input may panic.
//! Lengths and offsets use checked arithmetic, every slice is bounds-checked, and image sizes
//! are checked against `max_side` / `max_pixels` before anything is allocated for them.
//!
//! No libc: only `std` (inflate is `std.compress.flate`, used in direct mode only: see
//! `inflateExact`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;
const Adler32 = std.hash.Adler32;

/// Largest width or height accepted (decode and encode).
pub const max_side: u32 = 16384;
/// Most pixels accepted: 64 MiB of RGBA.
pub const max_pixels: u64 = 16 * 1024 * 1024;
/// Largest output of `encodePng` for any image within `max_side` / `max_pixels` (67 130 436
/// bytes, at 1024 x 16384: the most rows, so the most filter bytes). Use this (or
/// `max_png_bytes`) as the cap for PNG bytes we hand out or take in.
pub const max_png_encoded: usize = pngEncodedLen(max_pixels / max_side, max_side);
/// Largest PNG file accepted by `decodePng`: our own worst case plus 1 MiB for other encoders'
/// overhead (smaller stored blocks, split IDATs, metadata chunks).
pub const max_png_bytes: usize = max_png_encoded + 1024 * 1024;
/// Largest inflated PNG stream: 16-bit RGBA at `max_pixels`, plus one filter byte per row.
const max_raw_bytes: u64 = max_pixels * max_png_pixel_bytes + max_side * filter_byte_len;

/// Channels of an RGBA and an RGB pixel; at 8 bits per sample, also their bytes.
const rgba_channels = 4;
const rgb_channels = 3;
const gray_alpha_channels = 2;
/// Bytes per pixel of `Rgba`.
const rgba_bytes = rgba_channels;
const bits_per_byte = 8;
/// The largest 8-bit sample: an opaque alpha, the white of a scaled gray.
const sample8_max = 255;
const alpha_opaque = sample8_max;
const alpha_clear = 0;

comptime {
    // `max_png_encoded` assumes the worst shape fills `max_pixels` with `max_side` rows.
    std.debug.assert(max_pixels % max_side == 0 and max_pixels / max_side <= max_side);
}

/// An 8-bit RGBA image, rows top to bottom, `px.len == w * h * 4`.
pub const Rgba = struct {
    w: u32,
    h: u32,
    px: []u8,

    pub fn deinit(self: *Rgba, gpa: Allocator) void {
        gpa.free(self.px);
        self.* = undefined;
    }
};

pub const Error = error{ OutOfMemory, BadImage, TooLarge, Unsupported };

/// Checks the dimensions against the limits; returns the RGBA byte count.
fn rgbaLen(w: u64, h: u64) Error!usize {
    if (w == 0 or h == 0) return error.BadImage;
    if (w > max_side or h > max_side) return error.TooLarge;
    const n = w * h; // both <= 2^14: no overflow
    if (n > max_pixels) return error.TooLarge;
    return std.math.cast(usize, n * rgba_bytes) orelse error.TooLarge;
}

fn be32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .big);
}
fn le32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}
fn le16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}
fn put32be(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .big);
}
fn put32le(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}
fn put16le(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .little);
}

// ---------------------------------------------------------------------------------------------
// PNG

const png_sig = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

/// A chunk: a 4-byte big-endian data length, the 4-byte type, the data, then a 4-byte CRC of the
/// type and the data.
const chunk_layout = struct {
    const type_at = 4;
    const type_len = 4;
    const data_at = type_at + type_len;
    const crc_len = 4;
    /// Length, type and CRC: the bytes of an empty chunk.
    const overhead = data_at + crc_len;
    const max_len = 0x7fff_ffff;
    /// Bit 5 of the first type byte: set in ancillary chunks, clear in critical ones.
    const ancillary_bit = 0x20;
};

const chunk_type = struct {
    const ihdr = "IHDR";
    const plte = "PLTE";
    const idat = "IDAT";
    const iend = "IEND";
    const trns = "tRNS";
};

/// The IHDR chunk's data.
const ihdr_layout = struct {
    const width = 0;
    const height = 4;
    const depth = 8;
    const color = 9;
    const compression = 10;
    const filter = 11;
    const interlace = 12;
    const len = 13;
};
const compression_deflate = 0;
const filter_method_adaptive = 0;
const interlace_none = 0;
const interlace_adam7 = 1;

const color_type = struct {
    const gray = 0;
    const rgb = 2;
    const palette = 3;
    const gray_alpha = 4;
    const rgba = 6;
};

const bit_depth = struct {
    const one = 1;
    const two = 2;
    const four = 4;
    const eight = 8;
    const sixteen = 16;
};
/// The bit depths each color type allows.
const gray_depths = [_]u8{ bit_depth.one, bit_depth.two, bit_depth.four, bit_depth.eight, bit_depth.sixteen };
const palette_depths = [_]u8{ bit_depth.one, bit_depth.two, bit_depth.four, bit_depth.eight };
const multi_channel_depths = [_]u8{ bit_depth.eight, bit_depth.sixteen };
/// Bytes of one 16-bit sample.
const sample16_bytes = 2;
/// The most bytes one pixel takes: 16-bit RGBA.
const max_png_pixel_bytes = rgba_channels * sample16_bytes;

const filter_type = struct {
    const none = 0;
    const sub = 1;
    const up = 2;
    const average = 3;
    const paeth = 4;
};
/// Every scanline starts with its filter type byte.
const filter_byte_len = 1;
/// The filters' bytes per pixel: at least one, also below 8 bits per pixel.
const min_filter_bpp = 1;

/// A PLTE entry is R, G, B; a palette holds at most 256 entries.
const palette_entry_len = rgb_channels;
const palette_max_entries = 256;
const plte_max_len = palette_max_entries * palette_entry_len;
/// tRNS color keys: one 16-bit gray sample, or 16-bit R, G, B.
const trns_gray_len = sample16_bytes;
const trns_rgb_len = rgb_channels * sample16_bytes;

/// The zlib container (RFC 1950).
const zlib_format = struct {
    const cmf_at = 0;
    const flg_at = 1;
    const header_len = 2;
    const adler_len = 4;
    /// CMF: the compression method in the low nibble, log2(window size) - 8 in the high one.
    const method_mask = 0x0f;
    const method_deflate = 8;
    const info_shift = 4;
    /// A 32 KiB window.
    const info_max = 7;
    /// (CMF << 8 | FLG) is a multiple of this.
    const check_mod = 31;
    /// FLG: a preset dictionary follows.
    const dict_bit = 0x20;
    /// The header we write: deflate, 32 KiB window; FCHECK, no dictionary, fastest.
    const cmf_deflate_32k = 0x78;
    const flg_fastest = 0x01;
};

/// Stored deflate blocks (RFC 1951 3.2.4): a BFINAL/BTYPE byte, LEN, NLEN, then the bytes.
/// `inflateExact`'s spare output byte.
const inflate_spare = 1;

const stored_block = struct {
    const len_at = 1;
    const nlen_at = 3;
    const header_len = 5;
    /// BFINAL set, BTYPE 00 (stored).
    const last = 1;
    const not_last = 0;
};

/// Bytes of the zlib stream `encodePng` writes for `raw_len` bytes in `blocks` stored blocks.
fn storedZlibLen(raw_len: u64, blocks: u64) u64 {
    return zlib_format.header_len + raw_len + stored_block.header_len * blocks + zlib_format.adler_len;
}

/// Bytes of the PNG `encodePng` writes around a `zlen`-byte zlib stream.
fn encodedFileLen(zlen: u64) u64 {
    return png_sig.len + (chunk_layout.overhead + ihdr_layout.len) + (chunk_layout.overhead + zlen) + chunk_layout.overhead;
}

const Chunk = struct { kind: [chunk_layout.type_len]u8, data: []const u8 };

/// Reads the chunk at `pos.*` (length, type, data, CRC), checks its CRC and advances `pos`.
fn nextChunk(png: []const u8, pos: *usize) Error!Chunk {
    const p = pos.*;
    if (p > png.len or png.len - p < chunk_layout.overhead) return error.BadImage;
    const len = be32(png, p);
    if (len > chunk_layout.max_len) return error.BadImage;
    if (len > png.len - p - chunk_layout.overhead) return error.BadImage;
    const end = p + chunk_layout.data_at + len;
    const kind = png[p + chunk_layout.type_at ..][0..chunk_layout.type_len].*;
    for (kind) |c| if (!std.ascii.isAlphabetic(c)) return error.BadImage;
    if (Crc32.hash(png[p + chunk_layout.type_at .. end]) != be32(png, end)) return error.BadImage;
    pos.* = end + chunk_layout.crc_len;
    return .{ .kind = kind, .data = png[p + chunk_layout.data_at .. end] };
}

fn channelsOf(ctype: u8) u8 {
    return switch (ctype) {
        color_type.gray, color_type.palette => 1,
        color_type.rgb => rgb_channels,
        color_type.gray_alpha => gray_alpha_channels,
        color_type.rgba => rgba_channels,
        else => 0,
    };
}

fn validDepth(ctype: u8, depth: u8) bool {
    const allowed: []const u8 = switch (ctype) {
        color_type.gray => &gray_depths,
        color_type.palette => &palette_depths,
        color_type.rgb, color_type.gray_alpha, color_type.rgba => &multi_channel_depths,
        else => return false,
    };
    return std.mem.indexOfScalar(u8, allowed, depth) != null;
}

const Ihdr = struct { w: u32, h: u32, depth: u8, ctype: u8 };

fn parseIhdr(d: []const u8) Error!Ihdr {
    if (d.len != ihdr_layout.len) return error.BadImage;
    const h: Ihdr = .{
        .w = be32(d, ihdr_layout.width),
        .h = be32(d, ihdr_layout.height),
        .depth = d[ihdr_layout.depth],
        .ctype = d[ihdr_layout.color],
    };
    _ = try rgbaLen(h.w, h.h);
    if (!validDepth(h.ctype, h.depth)) return error.BadImage;
    if (d[ihdr_layout.compression] != compression_deflate or d[ihdr_layout.filter] != filter_method_adaptive) return error.BadImage;
    switch (d[ihdr_layout.interlace]) {
        interlace_none => {},
        interlace_adam7 => return error.Unsupported,
        else => return error.BadImage,
    }
    return h;
}

/// Reverses the PNG filter of one scanline (`row` without the filter byte) in place.
fn unfilter(filter: u8, row: []u8, prior: []const u8, bpp: usize) Error!void {
    switch (filter) {
        filter_type.none => {},
        filter_type.sub => {
            var i: usize = bpp;
            while (i < row.len) : (i += 1) row[i] +%= row[i - bpp];
        },
        filter_type.up => for (row, prior) |*x, b| {
            x.* +%= b;
        },
        filter_type.average => for (row, 0..) |*x, i| {
            const a: u16 = if (i >= bpp) row[i - bpp] else 0;
            x.* +%= @intCast((a + prior[i]) >> 1);
        },
        filter_type.paeth => for (row, 0..) |*x, i| {
            const a: u8 = if (i >= bpp) row[i - bpp] else 0;
            const c: u8 = if (i >= bpp) prior[i - bpp] else 0;
            x.* +%= paeth(a, prior[i], c);
        },
        else => return error.BadImage,
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i16 = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// The largest sample at a bit depth below 8.
fn lowMax(depth: u8) u8 {
    return @intCast((@as(u16, 1) << @intCast(depth)) - 1);
}

/// Sample `x` of a row packed at `depth` < 8 bits (most significant bits first).
fn lowSample(row: []const u8, x: usize, depth: u8) u8 {
    const bit = x * depth;
    const shift: u3 = @intCast(bits_per_byte - depth - bit % bits_per_byte);
    return (row[bit / bits_per_byte] >> shift) & lowMax(depth);
}

/// The high byte of 16-bit sample `i` of `p`.
fn high8(p: []const u8, i: usize) u8 {
    return p[i * sample16_bytes];
}

/// 16-bit big-endian sample `i` of `p`.
fn sample16(p: []const u8, i: usize) u16 {
    return std.mem.readInt(u16, p[i * sample16_bytes ..][0..sample16_bytes], .big);
}

const Transparency = struct {
    palette: [palette_max_entries][rgba_channels]u8 = undefined,
    pal_len: usize = 0,
    /// tRNS color key for types 0 (gray in [0]) and 2, in the image's sample depth.
    key: ?[rgb_channels]u16 = null,
};

/// Converts one unfiltered scanline to RGBA.
fn convertRow(hdr: Ihdr, t: *const Transparency, row: []const u8, out: []u8) Error!void {
    const w: usize = hdr.w;
    var x: usize = 0;
    while (x < w) : (x += 1) {
        const o = out[x * rgba_bytes ..][0..rgba_bytes];
        switch (hdr.depth) {
            bit_depth.one, bit_depth.two, bit_depth.four => {
                const s = lowSample(row, x, hdr.depth);
                if (hdr.ctype == color_type.palette) {
                    if (s >= t.pal_len) return error.BadImage;
                    o.* = t.palette[s];
                } else {
                    const scale: u8 = sample8_max / lowMax(hdr.depth);
                    const g = s * scale;
                    o.* = .{ g, g, g, alpha_opaque };
                    if (t.key) |k| {
                        if (k[0] == s) o[3] = alpha_clear;
                    }
                }
            },
            bit_depth.eight => switch (hdr.ctype) {
                color_type.gray => {
                    const g = row[x];
                    o.* = .{ g, g, g, alpha_opaque };
                    if (t.key) |k| {
                        if (k[0] == g) o[3] = alpha_clear;
                    }
                },
                color_type.rgb => {
                    const p = row[x * rgb_channels ..][0..rgb_channels];
                    o.* = .{ p[0], p[1], p[2], alpha_opaque };
                    if (t.key) |k| {
                        if (k[0] == p[0] and k[1] == p[1] and k[2] == p[2]) o[3] = alpha_clear;
                    }
                },
                color_type.palette => {
                    if (row[x] >= t.pal_len) return error.BadImage;
                    o.* = t.palette[row[x]];
                },
                color_type.gray_alpha => {
                    const p = row[x * gray_alpha_channels ..][0..gray_alpha_channels];
                    o.* = .{ p[0], p[0], p[0], p[1] };
                },
                else => o.* = row[x * rgba_channels ..][0..rgba_channels].*,
            },
            else => { // 16: keep the high byte; the color key compares full samples
                const n = channelsOf(hdr.ctype);
                const p = row[x * sample16_bytes * n ..][0 .. sample16_bytes * n];
                switch (hdr.ctype) {
                    color_type.gray => {
                        o.* = .{ high8(p, 0), high8(p, 0), high8(p, 0), alpha_opaque };
                        if (t.key) |k| {
                            if (k[0] == sample16(p, 0)) o[3] = alpha_clear;
                        }
                    },
                    color_type.rgb => {
                        o.* = .{ high8(p, 0), high8(p, 1), high8(p, 2), alpha_opaque };
                        if (t.key) |k| {
                            if (k[0] == sample16(p, 0) and
                                k[1] == sample16(p, 1) and
                                k[2] == sample16(p, 2)) o[3] = alpha_clear;
                        }
                    },
                    color_type.gray_alpha => o.* = .{ high8(p, 0), high8(p, 0), high8(p, 0), high8(p, 1) },
                    else => o.* = .{ high8(p, 0), high8(p, 1), high8(p, 2), high8(p, 3) },
                }
            },
        }
    }
}

/// PNG -> RGBA. Non-interlaced PNGs of every standard color type and bit depth (16-bit samples
/// keep their high byte). Chunk CRCs, the zlib header and its Adler-32 are checked; the inflated
/// data must be exactly `h * (1 + row_bytes)` bytes. Unknown ancillary chunks are ignored,
/// unknown critical chunks and Adam7 interlace give `error.Unsupported`.
pub fn decodePng(gpa: Allocator, png: []const u8) Error!Rgba {
    if (png.len > max_png_bytes) return error.TooLarge;
    if (png.len < png_sig.len or !std.mem.eql(u8, png[0..png_sig.len], &png_sig)) return error.BadImage;

    var pos: usize = png_sig.len;
    const first = try nextChunk(png, &pos);
    if (!std.mem.eql(u8, &first.kind, chunk_type.ihdr)) return error.BadImage;
    const hdr = try parseIhdr(first.data);

    var t: Transparency = .{};
    var have_plte = false;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    var in_idat = false;
    var idat_done = false;
    while (true) {
        const ch = try nextChunk(png, &pos);
        const k = &ch.kind;
        const is_idat = std.mem.eql(u8, k, chunk_type.idat);
        if (in_idat and !is_idat) idat_done = true;
        if (std.mem.eql(u8, k, chunk_type.iend)) break;
        if (is_idat) {
            if (idat_done) return error.BadImage; // IDATs must be consecutive
            in_idat = true;
            try idat.appendSlice(gpa, ch.data);
        } else if (std.mem.eql(u8, k, chunk_type.plte)) {
            if (in_idat or have_plte) return error.BadImage;
            if (ch.data.len == 0 or ch.data.len % palette_entry_len != 0 or ch.data.len > plte_max_len) return error.BadImage;
            have_plte = true;
            if (hdr.ctype == color_type.palette) {
                t.pal_len = ch.data.len / palette_entry_len;
                for (0..t.pal_len) |i| {
                    const c = ch.data[i * palette_entry_len ..][0..palette_entry_len];
                    t.palette[i] = .{ c[0], c[1], c[2], alpha_opaque };
                }
            }
        } else if (std.mem.eql(u8, k, chunk_type.trns)) {
            // Invalid tRNS chunks are ignored, as libpng does.
            if (in_idat) return error.BadImage;
            const d = ch.data;
            switch (hdr.ctype) {
                color_type.palette => if (have_plte and d.len <= t.pal_len) {
                    for (d, 0..) |a, i| t.palette[i][3] = a;
                },
                color_type.gray => if (d.len == trns_gray_len) {
                    t.key = .{ sample16(d, 0), 0, 0 };
                },
                color_type.rgb => if (d.len == trns_rgb_len) {
                    t.key = .{ sample16(d, 0), sample16(d, 1), sample16(d, 2) };
                },
                else => {},
            }
        } else if (std.mem.eql(u8, k, chunk_type.ihdr)) {
            return error.BadImage;
        } else if (k[0] & chunk_layout.ancillary_bit == 0) {
            return error.Unsupported; // unknown critical chunk
        }
    }
    // No IDAT: `z` below is empty and refused.
    if (hdr.ctype == color_type.palette and !have_plte) return error.BadImage;

    // zlib header (RFC 1950): deflate, window <= 32 KiB, FCHECK, no preset dictionary.
    const z = idat.items;
    if (z.len < zlib_format.header_len) return error.BadImage;
    const cmf = z[zlib_format.cmf_at];
    const flg = z[zlib_format.flg_at];
    if (cmf & zlib_format.method_mask != zlib_format.method_deflate or cmf >> zlib_format.info_shift > zlib_format.info_max) return error.BadImage;
    if ((@as(u16, cmf) << bits_per_byte | flg) % zlib_format.check_mod != 0) return error.BadImage;
    if (flg & zlib_format.dict_bit != 0) return error.BadImage;

    const bits_pp: usize = @as(usize, channelsOf(hdr.ctype)) * hdr.depth;
    const row_bytes: usize = (@as(usize, hdr.w) * bits_pp + bits_per_byte - 1) / bits_per_byte;
    const bpp: usize = @max(min_filter_bpp, bits_pp / bits_per_byte);
    const out_len = try rgbaLen(hdr.w, hdr.h);
    // The inflated stream: one filter byte, then the packed samples, per row. Bounded by the
    // pixel limit (at most 8 bytes per pixel) before anything is allocated for it.
    const stride: usize = filter_byte_len + row_bytes;
    const raw_len = std.math.mul(usize, stride, hdr.h) catch return error.TooLarge;
    if (raw_len > max_raw_bytes) return error.TooLarge;

    // One spare byte: a stream that fills it holds extra data.
    const raw = try gpa.alloc(u8, raw_len + inflate_spare);
    defer gpa.free(raw);
    try inflateExact(z, raw);
    idat.clearAndFree(gpa);

    // The row before the first one is all zeros (for the Up, Average and Paeth filters).
    const zero = try gpa.alloc(u8, row_bytes);
    defer gpa.free(zero);
    @memset(zero, 0);
    const px = try gpa.alloc(u8, out_len);
    errdefer gpa.free(px);
    const out_stride: usize = @as(usize, hdr.w) * rgba_bytes;
    for (0..hdr.h) |y| {
        const line = raw[y * stride ..][0..stride];
        const prior = if (y == 0) zero else raw[(y - 1) * stride + filter_byte_len ..][0..row_bytes];
        try unfilter(line[0], line[filter_byte_len..], prior, bpp);
        try convertRow(hdr, &t, line[filter_byte_len..], px[y * out_stride ..][0..out_stride]);
    }
    return .{ .w = hdr.w, .h = hdr.h, .px = px };
}

/// Inflates the zlib stream `z` (header already checked) into `buf`. The stream must give
/// exactly `buf.len - 1` bytes, end with its Adler-32 footer, and the checksum must match.
/// The spare last byte catches extra data, and lets a final empty stored block (which asks
/// the writer for one byte of room) pass when the output is complete.
///
/// The decompressor runs in direct mode (no buffer of its own), writing into a fixed `Writer`
/// over `buf`: matches are copied inside `buf` (the window is the output itself), and a write
/// past its end fails with `error.WriteFailed` instead of calling `rebase`. Zig 0.15.2's
/// buffered (indirect) mode is not used: its fixed-Huffman path writes a match without
/// checking the space left and reaches `unreachable` in `Writer.rebase` on valid streams
/// (review G3-I1; regression test "png: fixed Huffman ..."). Re-check on every Zig upgrade.
fn inflateExact(z: []const u8, buf: []u8) Error!void {
    std.debug.assert(buf.len >= inflate_spare);
    const want = buf.len - inflate_spare;
    var in: std.Io.Reader = .fixed(z);
    var dec = flate.Decompress.init(&in, .zlib, &.{});
    var out: std.Io.Writer = .fixed(buf);
    _ = dec.reader.streamRemaining(&out) catch return error.BadImage;
    if (out.end != want) return error.BadImage;
    // The decompressor reads the (big-endian) checksum as a little-endian integer.
    if (@byteSwap(dec.container_metadata.zlib.adler) != Adler32.hash(buf[0..out.end])) return error.BadImage;
}

/// Stored deflate blocks hold at most this many bytes.
const stored_max: u64 = 65535;

/// Byte count of `encodePng` output for a `w` x `h` image: signature, IHDR, one IDAT (zlib
/// header, stored blocks of 5 header bytes each, Adler-32), IEND.
fn pngEncodedLen(w: u64, h: u64) u64 {
    const raw_len: u64 = (w * rgba_bytes + filter_byte_len) * h;
    return encodedFileLen(storedZlibLen(raw_len, storedBlocks(raw_len)));
}

/// Stored blocks `encodePng` writes for `raw_len` bytes (at least one, also for no bytes).
fn storedBlocks(raw_len: u64) u64 {
    return @max(1, (raw_len + stored_max - 1) / stored_max);
}

/// Copies bytes `[off, off + dst.len)` of the unfiltered PNG stream of `img` (each row is a 0
/// filter byte, then `w * 4` RGBA bytes) into `dst`.
fn rawCopy(img: Rgba, off: usize, dst: []u8) void {
    const stride: usize = @as(usize, img.w) * rgba_bytes + filter_byte_len;
    var o = off;
    var i: usize = 0;
    while (i < dst.len) {
        const row = o / stride;
        const col = o % stride;
        if (col == 0) {
            dst[i] = filter_type.none;
            i += filter_byte_len;
            o += filter_byte_len;
            continue;
        }
        const n = @min(dst.len - i, stride - col);
        const src = row * (stride - filter_byte_len) + col - filter_byte_len;
        @memcpy(dst[i..][0..n], img.px[src..][0..n]);
        i += n;
        o += n;
    }
}

fn putChunk(out: []u8, pos: *usize, kind: *const [chunk_layout.type_len]u8, data: []const u8) void {
    const p = pos.*;
    put32be(out, p, @intCast(data.len));
    @memcpy(out[p + chunk_layout.type_at ..][0..chunk_layout.type_len], kind);
    @memcpy(out[p + chunk_layout.data_at ..][0..data.len], data);
    const end = p + chunk_layout.data_at + data.len;
    put32be(out, end, Crc32.hash(out[p + chunk_layout.type_at .. end]));
    pos.* = end + chunk_layout.crc_len;
}

/// RGBA -> PNG: color type 6, bit depth 8, filter 0 on every row, one IDAT holding a zlib
/// stream of stored deflate blocks.
pub fn encodePng(gpa: Allocator, img: Rgba) Error![]u8 {
    const n = try rgbaLen(img.w, img.h);
    if (img.px.len != n) return error.BadImage;
    const stride: u64 = @as(u64, img.w) * rgba_bytes + filter_byte_len;
    const raw_len: u64 = stride * img.h;
    const blocks: u64 = storedBlocks(raw_len);
    const zlen: u64 = storedZlibLen(raw_len, blocks);
    if (zlen > chunk_layout.max_len) return error.TooLarge;
    const total = std.math.cast(usize, encodedFileLen(zlen)) orelse return error.TooLarge;
    std.debug.assert(total == pngEncodedLen(img.w, img.h) and total <= max_png_encoded);
    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);

    @memcpy(out[0..png_sig.len], &png_sig);
    var pos: usize = png_sig.len;
    var ihdr: [ihdr_layout.len]u8 = undefined;
    put32be(&ihdr, ihdr_layout.width, img.w);
    put32be(&ihdr, ihdr_layout.height, img.h);
    ihdr[ihdr_layout.depth] = bit_depth.eight;
    ihdr[ihdr_layout.color] = color_type.rgba;
    ihdr[ihdr_layout.compression] = compression_deflate;
    ihdr[ihdr_layout.filter] = filter_method_adaptive;
    ihdr[ihdr_layout.interlace] = interlace_none;
    putChunk(out, &pos, chunk_type.ihdr, &ihdr);

    const chunk = pos;
    put32be(out, chunk, @intCast(zlen));
    @memcpy(out[chunk + chunk_layout.type_at ..][0..chunk_layout.type_len], chunk_type.idat);
    var p = chunk + chunk_layout.data_at;
    out[p + zlib_format.cmf_at] = zlib_format.cmf_deflate_32k; // deflate, 32 KiB window
    out[p + zlib_format.flg_at] = zlib_format.flg_fastest; // FCHECK: 0x7801 % 31 == 0, no dictionary, fastest
    p += zlib_format.header_len;
    var adler: Adler32 = .{};
    var off: usize = 0;
    const raw: usize = @intCast(raw_len);
    var b: u64 = 0;
    while (b < blocks) : (b += 1) {
        const len: usize = @min(raw - off, stored_max);
        out[p] = if (b + 1 == blocks) stored_block.last else stored_block.not_last; // BFINAL, BTYPE 00
        std.mem.writeInt(u16, out[p + stored_block.len_at ..][0..2], @intCast(len), .little);
        std.mem.writeInt(u16, out[p + stored_block.nlen_at ..][0..2], ~@as(u16, @intCast(len)), .little);
        p += stored_block.header_len;
        rawCopy(img, off, out[p..][0..len]);
        adler.update(out[p..][0..len]);
        p += len;
        off += len;
    }
    put32be(out, p, adler.adler);
    p += zlib_format.adler_len;
    put32be(out, p, Crc32.hash(out[chunk + chunk_layout.type_at .. p]));
    pos = p + chunk_layout.crc_len;
    putChunk(out, &pos, chunk_type.iend, "");
    std.debug.assert(pos == out.len);
    return out;
}

// ---------------------------------------------------------------------------------------------
// DIB (clipboard format 2) and BMP

const bi_rgb: u32 = 0;
const bi_rle8: u32 = 1;
const bi_rle4: u32 = 2;
const bi_bitfields: u32 = 3;
const bi_jpeg: u32 = 4;
const bi_png: u32 = 5;
const bi_alphabitfields: u32 = 6;

/// BITMAPINFOHEADER fields (also the start of the V4 and V5 headers).
const dib_layout = struct {
    const size = 0;
    const size_len = 4;
    const width = 4;
    const height = 8;
    const planes = 12;
    const bit_count = 14;
    const compression = 16;
    const size_image = 20;
    const x_pels_per_meter = 24;
    const y_pels_per_meter = 28;
    const clr_used = 32;
    const clr_used_len = 4;
    /// The R, G, B, A masks: inside a V4/V5 header, or right after a 40-byte one.
    const masks = 40;
    const mask_len = 4;
};

/// biSize values.
const dib_size = struct {
    /// BITMAPINFOHEADER, V4 and V5: taken.
    const info = 40;
    const v4 = 108;
    const v5 = 124;
    /// OS/2 and V2/V3 headers.
    const core = 12;
    const os2_short = 16;
    const v2 = 52;
    const v3 = 56;
    const os2 = 64;
};

/// biBitCount values.
const dib_bpp = struct {
    const bgr = 24;
    const bgra = 32;
    /// Unsupported: implied by JPEG/PNG, palettes, 16 bpp.
    const implied = 0;
    const indexed1 = 1;
    const indexed2 = 2;
    const indexed4 = 4;
    const indexed8 = 8;
    const rgb16 = 16;
};

const dib_planes = 1;
/// A color table entry (RGBQUAD).
const clr_entry_len = 4;
/// Rows are padded to a multiple of 4 bytes.
const dib_row_align = 4;
/// 72 dpi.
const pels_per_meter_72dpi = 2835;
/// The byte of alpha in a BGRA pixel.
const bgra_alpha = 3;
/// Masks (r, g, b, a) of 32-bit BI_RGB: BGRA bytes.
const bgra_masks = [rgba_channels]u32{ 0x00ff_0000, 0x0000_ff00, 0x0000_00ff, 0xff00_0000 };
/// A color whose mask is empty reads as this.
const absent_color = 0;
/// An empty mask: the channel is absent.
const no_mask = 0;

/// The BMP file header (BITMAPFILEHEADER) before the DIB.
const bmp_layout = struct {
    const magic = "BM";
    const file_size = 2;
    const reserved = 6;
    const off_bits = 10;
    const len = 14;
};

const Field = struct {
    mask: u32,
    shift: u5,
    bits: u6,

    fn init(mask: u32) Error!Field {
        if (mask == 0) return .{ .mask = 0, .shift = 0, .bits = 0 };
        const shift: u5 = @intCast(@ctz(mask));
        const m: u64 = mask >> shift;
        if (m & (m + 1) != 0) return error.BadImage; // not contiguous
        return .{ .mask = mask, .shift = shift, .bits = @intCast(@popCount(mask)) };
    }

    /// The field of pixel `v`, scaled to 8 bits (`none` if the mask is empty).
    fn get(f: Field, v: u32, none: u8) u8 {
        if (f.bits == 0) return none;
        const x: u32 = (v & f.mask) >> f.shift;
        if (f.bits >= bits_per_byte) return @intCast(x >> @intCast(f.bits - bits_per_byte));
        const max: u32 = (@as(u32, 1) << @intCast(f.bits)) - 1;
        return @intCast(x * sample8_max / max);
    }
};

const Dib = struct {
    w: u32,
    h: u32,
    top_down: bool,
    bpp: u16,
    /// Masks (r, g, b, a) for BI_BITFIELDS / BI_ALPHABITFIELDS, null for BI_RGB.
    masks: ?[rgba_channels]u32,
    /// Offset of the pixel data in the DIB.
    off: usize,
    stride: usize,
};

/// Mask `i` (r, g, b, a) at `dib_layout.masks`.
fn dibMask(dib: []const u8, i: usize) u32 {
    return le32(dib, dib_layout.masks + i * dib_layout.mask_len);
}

fn parseDib(dib: []const u8) Error!Dib {
    if (dib.len < dib_layout.size_len) return error.BadImage;
    const size = le32(dib, dib_layout.size);
    switch (size) {
        dib_size.info, dib_size.v4, dib_size.v5 => {},
        dib_size.core, dib_size.os2_short, dib_size.v2, dib_size.v3, dib_size.os2 => return error.Unsupported, // OS/2 and V2/V3 headers
        else => return error.BadImage,
    }
    if (dib.len < size) return error.BadImage;
    const sw: i32 = @bitCast(le32(dib, dib_layout.width));
    const sh: i32 = @bitCast(le32(dib, dib_layout.height));
    if (sw <= 0 or sh == 0) return error.BadImage;
    const w: u32 = @intCast(sw);
    const h: u32 = @abs(sh);
    if (le16(dib, dib_layout.planes) != dib_planes) return error.BadImage;
    const bpp = le16(dib, dib_layout.bit_count);
    switch (bpp) {
        dib_bpp.bgr, dib_bpp.bgra => {},
        dib_bpp.implied, dib_bpp.indexed1, dib_bpp.indexed2, dib_bpp.indexed4, dib_bpp.indexed8, dib_bpp.rgb16 => return error.Unsupported,
        else => return error.BadImage,
    }
    const comp = le32(dib, dib_layout.compression);
    var off: usize = size;
    var masks: ?[rgba_channels]u32 = null;
    switch (comp) {
        bi_rgb => {},
        bi_bitfields, bi_alphabitfields => {
            if (bpp != dib_bpp.bgra) return error.BadImage;
            if (size == dib_size.info) {
                const n: usize = if (comp == bi_alphabitfields) rgba_channels else rgb_channels;
                if (dib.len - off < n * dib_layout.mask_len) return error.BadImage;
                masks = .{ dibMask(dib, 0), dibMask(dib, 1), dibMask(dib, 2), if (n == rgba_channels) dibMask(dib, 3) else no_mask };
                off += n * dib_layout.mask_len;
            } else {
                masks = .{ dibMask(dib, 0), dibMask(dib, 1), dibMask(dib, 2), dibMask(dib, 3) };
            }
            for (masks.?) |m| _ = try Field.init(m);
        },
        bi_rle8, bi_rle4, bi_jpeg, bi_png => return error.Unsupported, // RLE, JPEG, PNG
        else => return error.BadImage,
    }
    _ = try rgbaLen(w, h);
    const stride: usize = if (bpp == dib_bpp.bgr) (@as(usize, w) * rgb_channels + dib_row_align - 1) & ~@as(usize, dib_row_align - 1) else @as(usize, w) * rgba_bytes;
    const data_len = std.math.mul(usize, stride, h) catch return error.TooLarge;
    const fits = struct {
        fn f(len: usize, o: usize, n: usize) bool {
            return o <= len and len - o >= n;
        }
    }.f;
    // A color table is not expected at 24/32 bpp; skip biClrUsed entries only if that fits.
    const clr_used = le32(dib, dib_layout.clr_used);
    if (clr_used != 0) {
        if (std.math.mul(usize, clr_used, clr_entry_len)) |skip| {
            if (std.math.add(usize, off, skip)) |o| {
                if (fits(dib.len, o, data_len)) off = o;
            } else |_| {}
        } else |_| {}
    }
    if (!fits(dib.len, off, data_len)) return error.BadImage;
    return .{ .w = w, .h = h, .top_down = sh < 0, .bpp = bpp, .masks = masks, .off = off, .stride = stride };
}

/// RGBA -> clipboard format 2 payload: 40-byte BITMAPINFOHEADER, 32 bpp BI_RGB, bottom-up,
/// BGRA pixels (alpha in the 4th byte) right after the header.
pub fn encodeDib(gpa: Allocator, img: Rgba) Error![]u8 {
    const n = try rgbaLen(img.w, img.h);
    if (img.px.len != n) return error.BadImage;
    const out = try gpa.alloc(u8, dib_size.info + n);
    errdefer gpa.free(out);
    @memset(out[0..dib_size.info], 0);
    put32le(out, dib_layout.size, dib_size.info);
    put32le(out, dib_layout.width, img.w);
    put32le(out, dib_layout.height, img.h);
    put16le(out, dib_layout.planes, dib_planes);
    put16le(out, dib_layout.bit_count, dib_bpp.bgra);
    put32le(out, dib_layout.compression, bi_rgb);
    put32le(out, dib_layout.size_image, @intCast(n));
    put32le(out, dib_layout.x_pels_per_meter, pels_per_meter_72dpi);
    put32le(out, dib_layout.y_pels_per_meter, pels_per_meter_72dpi);
    const stride: usize = @as(usize, img.w) * rgba_bytes;
    for (0..img.h) |y| {
        const src = img.px[y * stride ..][0..stride];
        const dst = out[dib_size.info + (img.h - 1 - y) * stride ..][0..stride];
        var x: usize = 0;
        while (x < stride) : (x += rgba_bytes) {
            dst[x..][0..rgba_bytes].* = .{ src[x + 2], src[x + 1], src[x], src[x + 3] };
        }
    }
    return out;
}

/// A received clipboard format 2 payload -> RGBA. 24/32 bpp, BI_RGB or BI_BITFIELDS
/// (also BI_ALPHABITFIELDS), 40/108/124-byte headers, either row order.
pub fn decodeDib(gpa: Allocator, dib: []const u8) Error!Rgba {
    const d = try parseDib(dib);
    const n = try rgbaLen(d.w, d.h);
    const data = dib[d.off..][0 .. d.stride * d.h];
    const w: usize = d.w;

    var fields: [rgba_channels]Field = undefined;
    if (d.bpp == dib_bpp.bgra) {
        if (d.masks) |m| {
            for (&fields, m) |*f, mask| f.* = try Field.init(mask);
        } else {
            for (&fields, bgra_masks) |*f, mask| f.* = try Field.init(mask);
            // 32-bit BI_RGB: an all-zero alpha channel means "no alpha".
            var any = false;
            var i: usize = bgra_alpha;
            while (i < data.len) : (i += rgba_bytes) {
                if (data[i] != alpha_clear) {
                    any = true;
                    break;
                }
            }
            if (!any) fields[3] = try Field.init(no_mask);
        }
    }

    const px = try gpa.alloc(u8, n);
    errdefer gpa.free(px);
    for (0..d.h) |r| {
        const src = data[r * d.stride ..][0..d.stride];
        const y = if (d.top_down) r else d.h - 1 - r;
        const dst = px[y * w * rgba_bytes ..][0 .. w * rgba_bytes];
        for (0..w) |x| {
            const o = dst[x * rgba_bytes ..][0..rgba_bytes];
            if (d.bpp == dib_bpp.bgr) {
                const p = src[x * rgb_channels ..][0..rgb_channels];
                o.* = .{ p[2], p[1], p[0], alpha_opaque };
            } else {
                const v = le32(src, x * rgba_bytes);
                o.* = .{ fields[0].get(v, absent_color), fields[1].get(v, absent_color), fields[2].get(v, absent_color), fields[3].get(v, alpha_opaque) };
            }
        }
    }
    return .{ .w = d.w, .h = d.h, .px = px };
}

/// A full BMP file for a received DIB: 'BM', bfSize = 14 + dib.len, bfOffBits = 14 + the pixel
/// offset (biSize, + 12 masks after a 40-byte BI_BITFIELDS header), then the DIB unchanged.
pub fn bmpFile(gpa: Allocator, dib: []const u8) Error![]u8 {
    const d = try parseDib(dib);
    const total = std.math.add(usize, dib.len, bmp_layout.len) catch return error.TooLarge;
    if (total > std.math.maxInt(u32)) return error.TooLarge;
    const out = try gpa.alloc(u8, total);
    @memcpy(out[0..bmp_layout.magic.len], bmp_layout.magic);
    put32le(out, bmp_layout.file_size, @intCast(total));
    put32le(out, bmp_layout.reserved, 0);
    put32le(out, bmp_layout.off_bits, @intCast(bmp_layout.len + d.off));
    @memcpy(out[bmp_layout.len..], dib);
    return out;
}

/// The DIB of a BMP file, when its pixels start right after the header (and masks), as
/// `decodeDib` expects; null for other BMPs (gate P3 r3 G3-I7).
pub fn bmpFileDib(bytes: []const u8) ?[]const u8 {
    const clr_used_at = bmp_layout.len + dib_layout.clr_used;
    if (bytes.len < clr_used_at + dib_layout.clr_used_len or !std.mem.eql(u8, bytes[0..bmp_layout.magic.len], bmp_layout.magic)) return null;
    // A color table (biClrUsed) at 24/32 bpp would shift the pixels `decodeDib` reads; such
    // BMPs are not taken (gate P3 r4 G4-I1).
    if (le32(bytes, clr_used_at) != 0) return null;
    const off = le32(bytes, bmp_layout.off_bits);
    const bi = le32(bytes, bmp_layout.len + dib_layout.size);
    const comp = le32(bytes, bmp_layout.len + dib_layout.compression);
    if (@as(u64, off) != bmp_layout.len + @as(u64, bi) + masksAfterHeader(bi, comp)) return null;
    return bytes[bmp_layout.len..];
}

/// Bytes of the masks that follow a DIB header of `size` bytes with compression `comp`: the
/// 3 or 4 masks after a 40-byte BI_BITFIELDS or BI_ALPHABITFIELDS header, else none.
fn masksAfterHeader(size: u32, comp: u32) u64 {
    if (size != dib_size.info) return 0;
    return switch (comp) {
        bi_bitfields => rgb_channels * dib_layout.mask_len,
        bi_alphabitfields => rgba_channels * dib_layout.mask_len,
        else => 0,
    };
}

// ---------------------------------------------------------------------------------------------
// Format 5

/// Magic bytes of the image files `sniffMime` knows (besides `png_sig` and `bmp_layout.magic`).
const file_magic = struct {
    const jpeg = "\xff\xd8\xff";
    const gif87a = "GIF87a";
    const gif89a = "GIF89a";
    const tiff_le = "II*\x00";
    const tiff_be = "MM\x00*";
    const riff = "RIFF";
    const webp = "WEBP";
    /// `webp` follows the RIFF tag and the 4-byte RIFF size.
    const webp_at = 8;
};

pub const mime = struct {
    pub const png = "image/png";
    const jpeg = "image/jpeg";
    const gif = "image/gif";
    const tiff = "image/tiff";
    const webp = "image/webp";
    pub const bmp = "image/bmp";
};

/// MIME type of image file bytes, by magic; null if not a known image type.
pub fn sniffMime(bytes: []const u8) ?[]const u8 {
    const b = bytes;
    if (std.mem.startsWith(u8, b, &png_sig)) return mime.png;
    if (std.mem.startsWith(u8, b, file_magic.jpeg)) return mime.jpeg;
    if (std.mem.startsWith(u8, b, file_magic.gif87a) or std.mem.startsWith(u8, b, file_magic.gif89a)) return mime.gif;
    if (std.mem.startsWith(u8, b, file_magic.tiff_le) or std.mem.startsWith(u8, b, file_magic.tiff_be)) return mime.tiff;
    const webp_end = file_magic.webp_at + file_magic.webp.len;
    if (b.len >= webp_end and std.mem.eql(u8, b[0..file_magic.riff.len], file_magic.riff) and std.mem.eql(u8, b[file_magic.webp_at..webp_end], file_magic.webp)) return mime.webp;
    if (b.len >= bmp_layout.len + dib_layout.size_len and std.mem.startsWith(u8, b, bmp_layout.magic)) {
        const size = le32(b, bmp_layout.len + dib_layout.size);
        const off = le32(b, bmp_layout.off_bits);
        switch (size) {
            dib_size.core, dib_size.os2_short, dib_size.info, dib_size.v2, dib_size.v3, dib_size.os2, dib_size.v4, dib_size.v5 => if (off >= bmp_layout.len + size) return mime.bmp,
            else => {},
        }
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn unhex(comptime s: []const u8) [s.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

const ref8_png = unhex("89504e470d0a1a0a0000000d4948445200000008000000060806000000fe05dffb000000c44944415408d725c14f4bc2" ++
    "6000c0e1dfbbbd738e49e06c447f1c5ee6a18b86274f41b70e41e017e86b75e8cb74083a940da68188eea0bc7a3097c9" ++
    "68b87a3df83ce259af74c61a8f1cf56be1ff7f534f5276671257373035dcc9d777658ed7eaf42956a349a8ecbaa106c9" ++
    "429949aac455f7f6b1f61312d87fdcd7faccb60ecb871ec39721c7ae833cd97ebd6d444496177cc605d6b58df5d1c799" ++
    "09966c108daae804de392bb34a731aa3c50d465bb2984758a904970b421f2e39288b0a47b48012007b0d2444f5c78239" ++
    "510000000049454e44ae426082");
const ref8_rgba = unhex("c2ffedffb8ffdcffcaffd5ffb1f7daffc6f5cbffe3d5bbffdeefbfffe9eedfff607f76cc908877ccb09f95ccc9688bcc" ++
    "a18cd0ccc9cdc7cca8beabcccbb6b5cc31394999442c6e9962336b99b2463a99963a43997f9a969955606c99696b7599" ++
    "482d37663a2d3f66582c3b66891a36668e594a66846a65665e44666652445e66201101333e231c332b262d3351050133" ++
    "50064333523647333a1b18333f0b1c330b001c00251500002a0000000000000008010c000e002f000000060000000000");
const ref16_png = unhex("89504e470d0a1a0a0000000d494844520000000500000004100600000016a32903000000974944415408d763dc213bf3" ++
    "d4cf93ffffef5e6872fefe050606a7bb5fa3f72a31309c99fb37538d99814144ce20cec5918181e553afe0838d0f57af" ++
    "664b664bbb3d9181e16be7ddd5aa0d0c0cba62aaab35b81918fe84ecf65dbd9a818159c78f639db90703c3c2854bff7c" ++
    "eabd764de51c57dbb31dd7aed56bccdcb859fedab5578759aff34cba768d010114f391380c9ae57cb391f9001b233976" ++
    "533b25130000000049454e44ae426082");
const ref16_rgba = unhex("b81d99caf9c9ffff73becd99d899ffffb59bc2f495bbffff8138bf5dbbbeffff9556efbbffffffffaaaaaaaaaaaaaaaa" ++
    "7921d3ff852aaaaaaaaaaaaaaaaaaaaaae4ecf08e3b5aaaaaaaaaaaaaaaaaaaa81a35d038c9d55551e033d7d7af05555" ++
    "88247d19788555551a613fc160bc55554c48798c9145555500000000000000000000216f000000000000000000000000" ++
    "29770e9b000000000000000000000000");
/// The G3-I1 PoC: a valid 1000x100 8-bit gray PNG, all samples 0, one IDAT holding one
/// fixed-Huffman block (a literal, then length-258 distance-1 matches). zlib (Perl
/// Compress::Zlib) and ImageMagick decode it; Zig 0.15.2's buffered inflate panics on it.
const fixed_poc_png = unhex(
    "89504e470d0a1a0a0000000d49484452000003e8000000640800000000305245060000037b494441547801631805a360" ++
    "148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c128" ++
    "1805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c825130" ++
    "0a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a36014" ++
    "8c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c12818" ++
    "05a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a" ++
    "46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c" ++
    "8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805" ++
    "a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46" ++
    "c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c82" ++
    "51300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a3" ++
    "60148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1" ++
    "281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251" ++
    "300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360148c8251300a46c1281805a360" ++
    "143030303030303030303030303030303030303030303030303030303030303030303030303030303030303030303030" ++
    "303030303030303030303030303030303030303030303030303030303030303030303030303030303030303030303030" ++
    "303030303030303030303030303030303030303030303030303030303030303030303030303030303030303030303030" ++
    "303030303030303030303030303030303030303030303030303030303030303030303030303030303030303030303030" ++
    "303030303030303030303030303030303030303030303030303030303030303030303030303030303030303030303030" ++
    "303030303030303030303030303000008713000171fb5ac60000000049454e44ae426082");
/// 160x70 RGBA written by ImageMagick 7.1.2 / zlib with png:compression-strategy=4 (Z_FIXED),
/// level 9, adaptive filters: fixed-Huffman blocks, 44 870 inflated bytes. ImageMagick decodes
/// it to 44 800 RGBA bytes with CRC-32 0x47f789be.
const zfixed_png = unhex(
    "89504e470d0a1a0a0000000d49484452000000a00000004608060000004bd29fb20000088349444154780163fccfc000" ++
    "44a360140c0c60f9c3c0321a0aa360e012e05f06e6d1501805a325e028184d80c30e3052a979fb1f68d22818ad82071d" ++
    "180a09937190f731877c0948cb002625810db6c4c838440637067d022425202909746212102135d430835a7e1c4d8003" ++
    "14a0c4aaa324b16013c7671e2d4b4742fe1df455f0606b03e20b30620293901a724a317431621320ad122539614469b8" ++
    "0ecb129094c0a2464e27254190c2273781929218c9f13f29e1385089902e0990d4dc872e46addc4b6ae946099bd88449" ++
    "8c1c35121f31613a108990ee5530a90143cd80223681104a60c4aa23944049ad8e892dbdf0f1c9096f5a264e9a9780f4" ++
    "081c721220a9890c5fa223276152d216249429890d6362d8432e01921238c40600a9b99298928650a221262192934849" ++
    "ad8e49697e100a4f72e5699a006955059392d0284d88a456b9a4d0c4b0c94990d42c01c9095f5c34bd4b46aa9680e424" ++
    "3a723d8e2e4e6ea9874b0c5fc2232751925b1a9253bb9092e0284990832201e27210b9b98ed444486e554b2881e11223" ++
    "462da11291dc44484cc94728dc699d20699a00892989a8e131528b7d7c8d7b42090f5f42233641122a250955cbc42440" ++
    "72ab5d42898e92444a9504486e1b9050c947aaa7695dfa5192f048c5a424446a264062c39c940448eb1291e42a98d4b6" ++
    "1db9b98c548f91d2d62305ff6360a25a6224b63aa646d81393b0c891a376894854022437f7919babb0798cd88e073955" ++
    "2db644862e468c1a724a426a274062d9a4f2c9498c54af82a999f0f0e923c743f8c6f1d01301ae84832c4e2a9bdc9290" ++
    "d204486af863e3e31327b55424b54424b90424b6bd41ade29d9cea97d4ea165ba22244135b4a52ab1424a6cd4d6ec223" ++
    "558e9a71873701d2c2d3d468e812dbe9c0c6c79568f0d1c426427c2522256d41523a7ca4263c62e489291dc94e80c454" ++
    "c1e4967aa43a9e92462dbeb61fb1251ea96c52ab644aab6152aa604a1216a97a884988b8e292e812901ab98d9c5c44ca" ++
    "3a3f5c2520beaa925062c3c7272521125b15939b0809c50bb5121fb50b12ac09105f914f8c47492df2294d84e4947eb8" ++
    "aa5a5c898ed89270a04b416a262e72ab647c9d4a92aa60740388cd65c47a9e504224261791d2012154f2114a7cd4a88e" ++
    "a9d51624b51d486b8c2f8de02bd47056c1e47a90d23605b18e2766a50b31a51f31098e92ea98504948cb44484e7c807c" ++
    "45ab3621b6b8c44880e4b4fba891e3484d84e454c3c456bfa426447c890f9d8f6f2103315374e48c4c508af1254a52da" ++
    "f5781320a95d7d5a14f3e4b605090dc510530a2227266c7ab0252c524a4042099198f962723b2484e28b94520f592d31" ++
    "b520a1f8c3da0624b7ed478f4488ee467c5531b189105bc2424f94942c5c2076c604df1a427287c9882d30c84984c48c" ++
    "78101a1f24ba0a26b5dd474e5b82d2aa185b87043962896d9be1329b901a52dc444e1b915689101457a0b02136f1a1ab" ++
    "a5a41a26a90a26a5f4c3e7216c8993d2b604b69290940508c4943830d5303530362e9a9884486c6f9918b7915a701013" ++
    "57e871864f2dae261abe9a0c6f154c69fb0f5729486c6e23778684d4816942118d9cf0d04b025c34b29b4969a3122a0d" ++
    "7125445a8c0f22c71f3971464c338a2a5530b54a41624b426acc90102a6dd0877cb00528be44879ef090f9f8dc85afb3" ++
    "4249754cedf8a356e1819200c91d8221a74b4f8ce748cd4df8aa63629669119308d13b40e80914dfe62842ed41626751" ++
    "c82909496d1352637684ec2a981e09909a9e223511125b05e21be6c1d7d920542a93db6ba664888694ea9892928fd491" ++
    "0c8273c1b418862125119293ab48ad92496993517b1f09b1d379c4ce2193328f4fed2135620b0b9c5530bdaa616a8eb2" ++
    "53ba6881948448ec322e526653700d6aa3db43cc1c32399d126acf62516d26845a5371e4b627c82ddaa9b179899c528b" ++
    "9c44886f3918be0448ce4a6a5a9584e4ae0d24ba0d488fe938f4444aec9a426a27425a9582f81226be12901a3d625ace" ++
    "e953ba5f84a8d53003b9e487d0cc0bb1c33384a6edc8690f92520a92bab6909c8e08298b16a8b1b2895a6b3a495e904a" ++
    "af062db5565013b386905a4bfa895d494dca6a1a72876368b99d82d2761f55f784d0a2614bca2a0b528ef320743e1f35" ++
    "4a4172f69990ba8c8bdaf3c4e4244452369791bd27845aab70c95d214d0b0f53ab2d48ee764e52ab5c4a172990bb8f84" ++
    "dc8d64249780e424406aef13a1b498a764773eb53a2484c6f228d94d47ab85aba49686a41602c4c403c9871391eb114a" ++
    "c468e17152c607b12548428b4ea979b202251b9968759a0529e14f51094849ef9850db82143eb58a7c5a0c50537ac60c" ++
    "a5fb47482d34888d3362e589dd4046710224f6304a5a14efb43ca18994b304493de4881a2ba3090d3e135bfd125b8391" ++
    "1ae6149d8e45c919d1949c51474e82a3d77982f81200318986dc438ba87da41b3947e99113e6945ced40d5237ac9391d" ++
    "9516398f92cb6b483da89cdc850ab44c78d44e84d468ebd12501129b53687966312d122031ed425212253ebdc4263c52" ++
    "6e56223711523bb3533d0192732708256746d32a175223111293a8884d70d428f9c82d1ce891e8a8d60624b7d82737e1" ++
    "d122f1519208494994f8d4129a1e24b6e423b7502037d1512321d2e4aa2e4a4a466a253c72ef0da6f40a2f724a386a5f" ++
    "64436e554ccb0c3ee00990da01408bc0212631529228894974942640526fcea4f5fd7c035205939b2b29498094061831" ++
    "0b15c84d98949676e454bbe426b061775b263572293d028a92bb84c94960e49474c81be2a911c6b46cdb0db90448ad00" ++
    "a2664784d8c442e9a5d594b4f36811bef40474af82a91d80b40a4872132335ab566a861d2525e7b02b01290d4852038a" ++
    "d8038da891200722d10df64436241320290145eb0025946888bd7c7a3086dd6802a441e0512bf049493c941cdb361c13" ++
    "d6906e030e86044d69c945cf926f2827ca415d050f64440d54d539d2c0b04f80b4281d4613e768153c0a864d01c1f0ff" ++
    "ff68308c82810200c71110ffe2a2f0c70000000049454e44ae426082");

/// Test-side PNG writer: chunks with CRCs, independent of the decoder.
const TestPng = struct {
    buf: std.ArrayList(u8) = .empty,

    fn init() !TestPng {
        var t: TestPng = .{};
        try t.buf.appendSlice(testing.allocator, &png_sig);
        return t;
    }
    fn deinit(t: *TestPng) void {
        t.buf.deinit(testing.allocator);
    }
    fn chunk(t: *TestPng, kind: *const [4]u8, data: []const u8) !void {
        const a = testing.allocator;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(data.len), .big);
        try t.buf.appendSlice(a, &len);
        try t.buf.appendSlice(a, kind);
        try t.buf.appendSlice(a, data);
        var crc = Crc32.init();
        crc.update(kind);
        crc.update(data);
        std.mem.writeInt(u32, &len, crc.final(), .big);
        try t.buf.appendSlice(a, &len);
    }
    fn ihdr(t: *TestPng, w: u32, h: u32, depth: u8, ctype: u8, interlace: u8) !void {
        var d: [13]u8 = undefined;
        std.mem.writeInt(u32, d[0..4], w, .big);
        std.mem.writeInt(u32, d[4..8], h, .big);
        d[8..13].* = .{ depth, ctype, 0, 0, interlace };
        try t.chunk("IHDR", &d);
    }
};

/// zlib stream of stored blocks of at most `max_block` bytes.
fn testZlib(raw: []const u8, max_block: usize) ![]u8 {
    const a = testing.allocator;
    var z: std.ArrayList(u8) = .empty;
    errdefer z.deinit(a);
    try z.appendSlice(a, &.{ 0x78, 0x9c });
    var off: usize = 0;
    while (true) {
        const n = @min(max_block, raw.len - off);
        const last = off + n == raw.len;
        try z.append(a, if (last) 1 else 0);
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u16, hdr[0..2], @intCast(n), .little);
        std.mem.writeInt(u16, hdr[2..4], @intCast(0xffff - n), .little);
        try z.appendSlice(a, &hdr);
        try z.appendSlice(a, raw[off..][0..n]);
        off += n;
        if (last) break;
    }
    var ad: [4]u8 = undefined;
    std.mem.writeInt(u32, &ad, Adler32.hash(raw), .big);
    try z.appendSlice(a, &ad);
    return z.toOwnedSlice(a);
}

fn testPaeth(a: i32, b: i32, c: i32) i32 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

/// Applies PNG filter `kind` to `raw` (previous unfiltered row `prior`) into `out`.
fn testFilter(kind: u8, raw: []const u8, prior: []const u8, bpp: usize, out: []u8) void {
    for (raw, 0..) |x, i| {
        const a: i32 = if (i >= bpp) raw[i - bpp] else 0;
        const b: i32 = prior[i];
        const c: i32 = if (i >= bpp) prior[i - bpp] else 0;
        const pred: i32 = switch (kind) {
            0 => 0,
            1 => a,
            2 => b,
            3 => @divFloor(a + b, 2),
            else => testPaeth(a, b, c),
        };
        out[i] = @intCast(@mod(@as(i32, x) - pred, 256));
    }
}

/// Packs samples at `depth` bits, most significant first, rows padded to a byte.
fn testPack(samples: []const u16, depth: u8, out: []u8) void {
    @memset(out, 0);
    for (samples, 0..) |s, i| switch (depth) {
        16 => std.mem.writeInt(u16, out[i * 2 ..][0..2], s, .big),
        8 => out[i] = @intCast(s),
        else => {
            const bit = i * depth;
            out[bit / 8] |= @as(u8, @intCast(s)) << @intCast(8 - depth - bit % 8);
        },
    };
}

const PngCase = struct { ctype: u8, depth: u8, trns: bool = false, w: u32 = 5, h: u32 = 7 };

/// Builds a PNG for `c` with random samples, every filter type and split IDATs, and checks
/// that it decodes to independently computed RGBA.
fn runPngCase(c: PngCase) !void {
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(@as(u64, c.ctype) * 1000 + c.depth * 10 + @intFromBool(c.trns));
    const r = prng.random();
    const nch: usize = switch (c.ctype) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        else => 4,
    };
    const maxv: u32 = (@as(u32, 1) << @intCast(c.depth)) - 1;
    const w: usize = c.w;
    const h: usize = c.h;

    var pal: [256][4]u8 = undefined;
    const pal_len: usize = @min(maxv + 1, 20);
    for (pal[0..pal_len], 0..) |*p, i| {
        p.* = .{ r.int(u8), r.int(u8), r.int(u8), if (i + 2 < pal_len) r.int(u8) else 255 };
    }
    var key: [3]u16 = undefined;
    for (&key) |*k| k.* = @intCast(r.intRangeAtMost(u32, 0, maxv));

    const samples = try a.alloc(u16, w * h * nch);
    defer a.free(samples);
    for (samples) |*s| s.* = @intCast(r.intRangeAtMost(u32, 0, if (c.ctype == 3) @as(u32, @intCast(pal_len - 1)) else maxv));
    if (c.trns) for (0..h) |y| {
        for (0..nch) |k| samples[(y * w + 1) * nch + k] = key[k];
        // Near misses: one component off by one.
        for (0..nch) |m| if (2 + m < w) for (0..nch) |k| {
            samples[(y * w + 2 + m) * nch + k] = if (k == m) key[k] ^ 1 else key[k];
        };
    };

    const to8 = struct {
        fn f(v: u16, depth: u8) u8 {
            return switch (depth) {
                16 => @intCast(v >> 8),
                8 => @intCast(v),
                else => @intCast(@as(u32, v) * 255 / ((@as(u32, 1) << @intCast(depth)) - 1)),
            };
        }
    }.f;
    const want = try a.alloc(u8, w * h * 4);
    defer a.free(want);
    for (0..w * h) |i| {
        const s = samples[i * nch ..][0..nch];
        const o = want[i * 4 ..][0..4];
        switch (c.ctype) {
            0 => {
                const g = to8(s[0], c.depth);
                o.* = .{ g, g, g, if (c.trns and s[0] == key[0]) 0 else 255 };
            },
            2 => o.* = .{ to8(s[0], c.depth), to8(s[1], c.depth), to8(s[2], c.depth), if (c.trns and s[0] == key[0] and s[1] == key[1] and s[2] == key[2]) 0 else 255 },
            3 => o.* = pal[s[0]],
            4 => o.* = .{ to8(s[0], c.depth), to8(s[0], c.depth), to8(s[0], c.depth), to8(s[1], c.depth) },
            else => o.* = .{ to8(s[0], c.depth), to8(s[1], c.depth), to8(s[2], c.depth), to8(s[3], c.depth) },
        }
    }

    const bits = nch * c.depth;
    const row_bytes = (w * bits + 7) / 8;
    const bpp = @max(1, bits / 8);
    const stream = try a.alloc(u8, h * (1 + row_bytes));
    defer a.free(stream);
    const rows = try a.alloc(u8, 2 * row_bytes);
    defer a.free(rows);
    @memset(rows, 0);
    var prior = rows[0..row_bytes];
    var raw = rows[row_bytes..];
    for (0..h) |y| {
        testPack(samples[y * w * nch ..][0 .. w * nch], c.depth, raw);
        const f: u8 = @intCast((y + c.depth) % 5);
        const line = stream[y * (1 + row_bytes) ..][0 .. 1 + row_bytes];
        line[0] = f;
        testFilter(f, raw, prior, bpp, line[1..]);
        std.mem.swap([]u8, &prior, &raw);
    }
    const z = try testZlib(stream, 13);
    defer a.free(z);

    var png = try TestPng.init();
    defer png.deinit();
    try png.ihdr(c.w, c.h, c.depth, c.ctype, 0);
    try png.chunk("gAMA", &.{ 0, 0, 0xb1, 0x8f });
    if (c.ctype == 3) {
        var plte: [768]u8 = undefined;
        for (pal[0..pal_len], 0..) |p, i| plte[i * 3 ..][0..3].* = p[0..3].*;
        try png.chunk("PLTE", plte[0 .. pal_len * 3]);
        var trns: [256]u8 = undefined;
        for (pal[0 .. pal_len - 2], 0..) |p, i| trns[i] = p[3];
        try png.chunk("tRNS", trns[0 .. pal_len - 2]);
    } else if (c.trns) {
        var d: [6]u8 = undefined;
        for (0..3) |k| std.mem.writeInt(u16, d[k * 2 ..][0..2], key[k], .big);
        try png.chunk("tRNS", if (c.ctype == 0) d[0..2] else d[0..6]);
    }
    const half = z.len / 2;
    try png.chunk("IDAT", z[0..half]);
    try png.chunk("IDAT", z[half..]);
    try png.chunk("tEXt", "Comment\x00hi");
    try png.chunk("IEND", "");

    var img = try decodePng(a, png.buf.items);
    defer img.deinit(a);
    try testing.expectEqual(c.w, img.w);
    try testing.expectEqual(c.h, img.h);
    try testing.expectEqualSlices(u8, want, img.px);
}

test "png: every color type, bit depth and filter type" {
    const cases = [_]PngCase{
        .{ .ctype = 0, .depth = 1 },               .{ .ctype = 0, .depth = 2 },
        .{ .ctype = 0, .depth = 4 },               .{ .ctype = 0, .depth = 8 },
        .{ .ctype = 0, .depth = 16 },              .{ .ctype = 0, .depth = 2, .trns = true },
        .{ .ctype = 0, .depth = 8, .trns = true }, .{ .ctype = 0, .depth = 16, .trns = true },
        .{ .ctype = 2, .depth = 8 },               .{ .ctype = 2, .depth = 16 },
        .{ .ctype = 2, .depth = 8, .trns = true }, .{ .ctype = 2, .depth = 16, .trns = true },
        .{ .ctype = 3, .depth = 1 },               .{ .ctype = 3, .depth = 2 },
        .{ .ctype = 3, .depth = 4 },               .{ .ctype = 3, .depth = 8, .w = 9 },
        .{ .ctype = 4, .depth = 8 },               .{ .ctype = 4, .depth = 16 },
        .{ .ctype = 6, .depth = 8 },               .{ .ctype = 6, .depth = 16, .w = 3 },
        .{ .ctype = 0, .depth = 1, .w = 17 },      .{ .ctype = 0, .depth = 4, .w = 1, .h = 10 },
    };
    for (cases) |c| runPngCase(c) catch |e| {
        std.debug.print("case {any}\n", .{c});
        return e;
    };
}

test "png: Paeth ties pick a, then b, then c" {
    // Gray 8-bit 4x2; row 1 is Paeth over row 0. At x = 1: a = 14, b = 2, c = 10 (pb == pc,
    // pick b). At x = 3: a = 2, b = 14, c = 10 (pa == pc, pick a).
    const raw = [2][4]u8{ .{ 10, 2, 10, 14 }, .{ 14, 50, 2, 60 } };
    var stream: [2 * 5]u8 = undefined;
    stream[0] = 0;
    @memcpy(stream[1..5], &raw[0]);
    stream[5] = 4;
    testFilter(4, &raw[1], &raw[0], 1, stream[6..10]);
    try testing.expectEqual(@as(u8, 48), stream[7]);
    try testing.expectEqual(@as(u8, 58), stream[9]);
    const z = try testZlib(&stream, 100);
    defer testing.allocator.free(z);
    var png = try TestPng.init();
    defer png.deinit();
    try png.ihdr(4, 2, 8, 0, 0);
    try png.chunk("IDAT", z);
    try png.chunk("IEND", "");
    var img = try decodePng(testing.allocator, png.buf.items);
    defer img.deinit(testing.allocator);
    for (0..8) |i| try testing.expectEqual(raw[i / 4][i % 4], img.px[i * 4]);
}

test "png: real files with dynamic Huffman blocks (ImageMagick, 8 and 16 bit RGBA)" {
    var img = try decodePng(testing.allocator, &ref8_png);
    defer img.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 8), img.w);
    try testing.expectEqual(@as(u32, 6), img.h);
    try testing.expectEqualSlices(u8, &ref8_rgba, img.px);

    var img16 = try decodePng(testing.allocator, &ref16_png);
    defer img16.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 5), img16.w);
    try testing.expectEqual(@as(u32, 4), img16.h);
    var want: [ref16_rgba.len / 2]u8 = undefined;
    for (&want, 0..) |*x, i| x.* = ref16_rgba[i * 2];
    try testing.expectEqualSlices(u8, &want, img16.px);
}

test "png: fixed Huffman streams decode (G3-I1 PoC, zlib Z_FIXED), wrong sizes are refused" {
    const a = testing.allocator;
    // Both IDATs start with a fixed-Huffman block (BTYPE 01).
    try testing.expectEqual(@as(u8, 1), (fixed_poc_png[41 + 2] >> 1) & 3);
    try testing.expectEqual(@as(u8, 1), (zfixed_png[41 + 2] >> 1) & 3);

    var img = try decodePng(a, &fixed_poc_png);
    try testing.expectEqual(@as(u32, 1000), img.w);
    try testing.expectEqual(@as(u32, 100), img.h);
    for (0..1000 * 100) |i| try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, img.px[i * 4 ..][0..4]);
    img.deinit(a);

    img = try decodePng(a, &zfixed_png);
    try testing.expectEqual(@as(u32, 160), img.w);
    try testing.expectEqual(@as(u32, 70), img.h);
    try testing.expectEqual(@as(u32, 0x47f789be), Crc32.hash(img.px));
    img.deinit(a);

    // The same streams under a header one row short (a match runs past the end of the output
    // buffer, the G3-I1 crash site), one row long, or one column off: refused, no panic.
    for ([_][]const u8{ &fixed_poc_png, &zfixed_png }) |src| {
        const png = try a.dupe(u8, src);
        defer a.free(png);
        const w = be32(png, 16);
        const h = be32(png, 20);
        for ([_][2]u32{ .{ w, h - 1 }, .{ w, h + 1 }, .{ w - 1, h }, .{ w + 1, h }, .{ w, 1 } }) |dim| {
            put32be(png, 16, dim[0]);
            put32be(png, 20, dim[1]);
            fixCrcs(png);
            try testing.expectError(error.BadImage, decodePng(a, png));
        }
    }
}

test "png: inflate's direct mode was checked for this Zig version (re-check G3-I1 on upgrade)" {
    // `inflateExact` relies on std.compress.flate.Decompress in direct mode writing through
    // a fixed Writer (read in Zig 0.15.2). On a new Zig, re-read Decompress.zig, re-run the
    // fixed-Huffman test and a fuzz run, then update this check.
    const v = @import("builtin").zig_version;
    try testing.expect(v.major == 0 and v.minor == 15);
}

test "png: the size caps agree with encodePng's worst case (4096 x 4096 round trip)" {
    const a = testing.allocator;
    // For each row count the widest image is the largest; the most rows is the worst case.
    var worst: u64 = 0;
    var h: u64 = 1;
    while (h <= max_side) : (h += 1) {
        const w = @min(max_side, max_pixels / h);
        worst = @max(worst, pngEncodedLen(w, h));
    }
    try testing.expectEqual(@as(u64, max_png_encoded), worst);
    try testing.expectEqual(@as(usize, 67_130_436), max_png_encoded);
    try testing.expect(max_png_encoded <= max_png_bytes);
    try testing.expectEqual(@as(u64, 67_118_148), pngEncodedLen(4096, 4096));

    // The documented cap, 4096 x 4096, encodes within the cap and decodes back.
    var img = try testImage(4096, 4096, 42);
    const want = std.hash.Wyhash.hash(0, img.px);
    const png = encodePng(a, img) catch |e| {
        img.deinit(a);
        return e;
    };
    img.deinit(a);
    defer a.free(png);
    try testing.expectEqual(@as(usize, 67_118_148), png.len);
    var back = try decodePng(a, png);
    defer back.deinit(a);
    try testing.expectEqual(@as(u32, 4096), back.w);
    try testing.expectEqual(@as(u32, 4096), back.h);
    try testing.expectEqual(want, std.hash.Wyhash.hash(0, back.px));
}

fn testImage(w: u32, h: u32, seed: u64) !Rgba {
    const px = try testing.allocator.alloc(u8, @as(usize, w) * h * 4);
    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().bytes(px);
    return .{ .w = w, .h = h, .px = px };
}

test "png: RGBA -> PNG -> RGBA round trip, stored blocks, header fields" {
    const a = testing.allocator;
    // 130 * (1 + 130 * 4) = 67730 raw bytes: two stored blocks.
    for ([_][2]u32{ .{ 130, 130 }, .{ 1, 1 }, .{ 3, 2 } }) |dim| {
        var img = try testImage(dim[0], dim[1], dim[0]);
        defer img.deinit(a);
        const png = try encodePng(a, img);
        defer a.free(png);
        try testing.expectEqualSlices(u8, &png_sig, png[0..8]);
        try testing.expectEqualSlices(u8, "\x00\x00\x00\x0dIHDR", png[8..16]);
        try testing.expectEqual(dim[0], be32(png, 16));
        try testing.expectEqual(dim[1], be32(png, 20));
        try testing.expectEqualSlices(u8, &.{ 8, 6, 0, 0, 0 }, png[24..29]);
        try testing.expectEqualSlices(u8, "\x00\x00\x00\x00IEND\xae\x42\x60\x82", png[png.len - 12 ..]);
        // The stream is exactly the stored blocks (no padding blocks).
        const raw_len = dim[1] * (1 + dim[0] * 4);
        const blocks = (raw_len + 65534) / 65535;
        try testing.expectEqual(@as(usize, 8 + 25 + 12 + 2 + raw_len + 5 * blocks + 4 + 12), png.len);
        var back = try decodePng(a, png);
        defer back.deinit(a);
        try testing.expectEqual(img.w, back.w);
        try testing.expectEqual(img.h, back.h);
        try testing.expectEqualSlices(u8, img.px, back.px);
    }
    {
        // The first of the two stored blocks is full: BFINAL 0, LEN 65535, NLEN 0.
        var img = try testImage(130, 130, 1);
        defer img.deinit(a);
        const png = try encodePng(a, img);
        defer a.free(png);
        try testing.expectEqualSlices(u8, &.{ 0x78, 0x01, 0, 0xff, 0xff, 0, 0 }, png[41..48]);
        try testing.expectEqualSlices(u8, &.{ 1, 0x93, 0x08, 0x6c, 0xf7 }, png[48 + 65535 ..][0..5]);
    }
    // Invalid images are refused.
    var px: [8]u8 = undefined;
    try testing.expectError(error.BadImage, encodePng(a, .{ .w = 1, .h = 1, .px = &px }));
    try testing.expectError(error.BadImage, encodePng(a, .{ .w = 0, .h = 2, .px = px[0..0] }));
    try testing.expectError(error.TooLarge, encodePng(a, .{ .w = 16385, .h = 1, .px = &px }));
}

test "golden: encodePng, encodeDib and bmpFile bytes are pinned" {
    const a = testing.allocator;
    var px: [3 * 2 * 4]u8 = undefined;
    for (&px, 0..) |*b, i| b.* = @intCast((i * 37 + 11) & 0xff);
    const img = Rgba{ .w = 3, .h = 2, .px = &px };
    const png = try encodePng(a, img);
    defer a.free(png);
    try testing.expectEqualSlices(u8, &unhex("89504e470d0a1a0a0000000d49484452000000030000000208060000009d74661a00000025494441547801011a00e5ff" ++
        "000b30557a9fc4e90e33587da200c7ec11365b80a5caef14395e88780aed8b144f710000000049454e44ae426082"), png);
    const dib = try encodeDib(a, img);
    defer a.free(dib);
    const dib_hex = "280000000300000002000000010020000000000018000000130b0000130b0000000000000000000011ecc736a5805bca39" ++
        "14ef5e55300b7ae9c49f0e7d5833a2";
    try testing.expectEqualSlices(u8, &unhex(dib_hex), dib);
    const bmp = try bmpFile(a, dib);
    defer a.free(bmp);
    try testing.expectEqualSlices(u8, &unhex("424d4e0000000000000036000000" ++ dib_hex), bmp);
    // Two stored blocks, the first one full.
    var big = try testImage(130, 130, 1);
    defer big.deinit(a);
    const big_png = try encodePng(a, big);
    defer a.free(big_png);
    try testing.expectEqual(@as(usize, 67803), big_png.len);
    try testing.expectEqual(@as(u64, 0x532c09265ca16f0b), std.hash.Wyhash.hash(0, big_png));
}

test "png: CRC mismatch rejected" {
    const a = testing.allocator;
    var img = try testImage(2, 2, 1);
    defer img.deinit(a);
    const png = try encodePng(a, img);
    defer a.free(png);
    // IHDR data, IHDR CRC, IDAT data, IEND CRC.
    for ([_]usize{ 18, 30, 45, png.len - 1 }) |at| {
        png[at] ^= 0x01;
        try testing.expectError(error.BadImage, decodePng(a, png));
        png[at] ^= 0x01;
    }
    var ok = try decodePng(a, png);
    ok.deinit(a);
}

test "png: interlaced rejected" {
    var png = try TestPng.init();
    defer png.deinit();
    try png.ihdr(1, 1, 8, 0, 1);
    const z = try testZlib(&.{ 0, 0x55 }, 100);
    defer testing.allocator.free(z);
    try png.chunk("IDAT", z);
    try png.chunk("IEND", "");
    try testing.expectError(error.Unsupported, decodePng(testing.allocator, png.buf.items));
    png.buf.items[28] = 2; // invalid interlace method
    std.mem.writeInt(u32, png.buf.items[29..33], Crc32.hash(png.buf.items[12..29]), .big);
    try testing.expectError(error.BadImage, decodePng(testing.allocator, png.buf.items));
    png.buf.items[28] = 0;
    std.mem.writeInt(u32, png.buf.items[29..33], Crc32.hash(png.buf.items[12..29]), .big);
    var img = try decodePng(testing.allocator, png.buf.items);
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 0x55, 0x55, 0x55, 255 }, img.px);
}

/// A PNG with the given header and a tiny valid IDAT.
fn headerPng(w: u32, h: u32) !TestPng {
    var png = try TestPng.init();
    errdefer png.deinit();
    try png.ihdr(w, h, 8, 6, 0);
    const z = try testZlib(&.{ 0, 1, 2, 3, 4 }, 100);
    defer testing.allocator.free(z);
    try png.chunk("IDAT", z);
    try png.chunk("IEND", "");
    return png;
}

test "png: oversize dimensions rejected before any allocation" {
    for ([_][2]u32{
        .{ 100000, 100000 }, .{ 16385, 1 },   .{ 1, 16385 },
        .{ 16384, 16384 },   .{ 8192, 2049 }, .{ 0xffff_ffff, 0xffff_ffff },
    }) |dim| {
        var png = try headerPng(dim[0], dim[1]);
        defer png.deinit();
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectError(error.TooLarge, decodePng(fa.allocator(), png.buf.items));
        try testing.expectEqual(@as(usize, 0), fa.allocations);
    }
    // The largest accepted sizes pass the check (and then reach the allocator).
    for ([_][2]u32{ .{ 8192, 2048 }, .{ 16384, 1 }, .{ 1, 16384 } }) |dim| {
        var png = try headerPng(dim[0], dim[1]);
        defer png.deinit();
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectError(error.OutOfMemory, decodePng(fa.allocator(), png.buf.items));
    }
    // 16-bit RGBA at the pixel limit (8 bytes a pixel; 1024 x 16384 is the largest inflated
    // stream, exactly `max_raw_bytes`) passes the size checks and reaches the allocation of
    // the inflate buffer (allocation 1, after the IDAT copy).
    for ([_][2]u32{ .{ 1024, 16384 }, .{ 8192, 2048 }, .{ 16384, 1024 } }) |dim| {
        var png = try TestPng.init();
        defer png.deinit();
        try png.ihdr(dim[0], dim[1], 16, 6, 0);
        const z = try testZlib(&.{ 0, 1, 2, 3, 4 }, 100);
        defer testing.allocator.free(z);
        try png.chunk("IDAT", z);
        try png.chunk("IEND", "");
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
        try testing.expectError(error.OutOfMemory, decodePng(fa.allocator(), png.buf.items));
        try testing.expectEqual(@as(usize, 1), fa.allocations);
    }
    try testing.expectEqual(max_raw_bytes, @as(u64, 16384) * (1 + 1024 * 8));
    // Zero width or height, with exactly the data such a size would need (4 empty rows / none).
    for ([_][3]u32{ .{ 0, 4, 4 }, .{ 2, 0, 0 } }) |dim| {
        var zero = try TestPng.init();
        defer zero.deinit();
        try zero.ihdr(dim[0], dim[1], 8, 6, 0);
        const z = try testZlib((&[_]u8{0} ** 4)[0..dim[2]], 100);
        defer testing.allocator.free(z);
        try zero.chunk("IDAT", z);
        try zero.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(testing.allocator, zero.buf.items));
    }
    // An oversize file is refused before it is parsed.
    const big = try testing.allocator.alloc(u8, max_png_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 0);
    @memcpy(big[0..8], &png_sig);
    try testing.expectError(error.TooLarge, decodePng(testing.allocator, big));
    // Exactly `max_png_bytes` is parsed (and refused for its content: a chunk type of zeros).
    try testing.expectError(error.BadImage, decodePng(testing.allocator, big[0..max_png_bytes]));
}

/// A 2x1 gray 8-bit PNG whose IDAT is `z`, with extra chunks before the IDAT.
fn grayPng(z: []const u8, pre: []const [2][]const u8) !TestPng {
    var png = try TestPng.init();
    errdefer png.deinit();
    try png.ihdr(2, 1, 8, 0, 0);
    for (pre) |c| try png.chunk(c[0][0..4], c[1]);
    try png.chunk("IDAT", z);
    try png.chunk("IEND", "");
    return png;
}

/// A zlib header error must be found before anything is allocated after the IDAT copy.
fn expectGrayEarly(z: []const u8) !void {
    var png = try grayPng(z, &.{});
    defer png.deinit();
    var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(error.BadImage, decodePng(fa.allocator(), png.buf.items));
}

fn expectGray(want: anyerror!void, z: []const u8, pre: []const [2][]const u8) !void {
    var png = try grayPng(z, pre);
    defer png.deinit();
    if (decodePng(testing.allocator, png.buf.items)) |img| {
        var m = img;
        defer m.deinit(testing.allocator);
        try want;
        try testing.expectEqualSlices(u8, &.{ 7, 7, 7, 255, 9, 9, 9, 255 }, m.px);
    } else |err| {
        try testing.expectError(err, want);
    }
}

test "png: zlib container, data size and chunk rules" {
    const a = testing.allocator;
    const good = try testZlib(&.{ 0, 7, 9 }, 100);
    defer a.free(good);
    try expectGray({}, good, &.{});
    // Ancillary chunks are ignored, unknown critical ones are refused.
    try expectGray({}, good, &.{.{ "prVt", "x" }});
    try expectGray(error.Unsupported, good, &.{.{ "PRVT", "x" }});
    try expectGray(error.BadImage, good, &.{.{ "IHDR", "x" }});
    try expectGray(error.BadImage, good, &.{.{ "pr1t", "x" }}); // chunk types are letters
    // A gray tRNS must be exactly 2 bytes; other lengths are ignored (pixels stay opaque).
    try expectGray({}, good, &.{.{ "tRNS", "\x00\x07\x00" }});
    try expectGray({}, good, &.{.{ "tRNS", "\x00\x07\x00\x09" }});
    try expectGray({}, good, &.{.{ "tRNS", "\x07" }});
    {
        // An RGB tRNS must be exactly 6 bytes.
        const zr = try testZlib(&.{ 0, 1, 2, 3 }, 100);
        defer a.free(zr);
        for ([_][]const u8{ "\x00\x01\x00\x02\x00\x03", "\x00\x01\x00\x02\x00\x03\x00" }, [_]u8{ 0, 255 }) |trns, alpha| {
            var png = try TestPng.init();
            defer png.deinit();
            try png.ihdr(1, 1, 8, 2, 0);
            try png.chunk("tRNS", trns);
            try png.chunk("IDAT", zr);
            try png.chunk("IEND", "");
            var img = try decodePng(a, png.buf.items);
            defer img.deinit(a);
            try testing.expectEqualSlices(u8, &.{ 1, 2, 3, alpha }, img.px);
        }
    }
    {
        var png = try grayPng(good, &.{.{ "tRNS", "\x00\x07" }});
        defer png.deinit();
        var img = try decodePng(a, png.buf.items);
        defer img.deinit(a);
        try testing.expectEqualSlices(u8, &.{ 7, 7, 7, 0, 9, 9, 9, 255 }, img.px);
    }
    // Bad Adler-32.
    var z = try a.dupe(u8, good);
    defer a.free(z);
    z[z.len - 1] ^= 1;
    try expectGray(error.BadImage, z, &.{});
    // zlib header: FCHECK, method, window, preset dictionary.
    @memcpy(z, good);
    z[1] = 0x9d;
    try expectGray(error.BadImage, z, &.{});
    try expectGrayEarly(z);
    z[0] = 0x79; // CM 9, FCHECK valid
    z[1] = @intCast(31 - (@as(u16, 0x79) << 8) % 31);
    try expectGray(error.BadImage, z, &.{});
    try expectGrayEarly(z);
    z[0] = 0x88; // CINFO 8
    z[1] = @intCast(31 - (@as(u16, 0x88) << 8) % 31);
    try expectGray(error.BadImage, z, &.{});
    try expectGrayEarly(z);
    z[0] = 0x78;
    z[1] = 0xbb; // FDICT set, 0x78bb % 31 == 0
    try expectGray(error.BadImage, z, &.{});
    try expectGrayEarly(z);
    // Too little and too much image data, bad filter type.
    const short = try testZlib(&.{ 0, 7 }, 100);
    defer a.free(short);
    try expectGray(error.BadImage, short, &.{});
    const long = try testZlib(&.{ 0, 7, 9, 0 }, 100);
    defer a.free(long);
    try expectGray(error.BadImage, long, &.{});
    {
        // Extra data that leaves the Adler-32 unchanged (65521 zero bytes) is still refused.
        const tail = try a.alloc(u8, 3 + 65521);
        defer a.free(tail);
        @memset(tail, 0);
        tail[1] = 7;
        tail[2] = 9;
        try testing.expectEqual(Adler32.hash(tail[0..3]), Adler32.hash(tail));
        const zz = try testZlib(tail, 65535);
        defer a.free(zz);
        try expectGray(error.BadImage, zz, &.{});
    }
    {
        // Image data whose Adler-32 is 0, the value the decompressor reports before it reads
        // the footer: a stream cut right after the data must still be refused.
        var raw = [_]u8{0} ** 4000;
        @memset(raw[1..256], 255);
        raw[265] = 255;
        raw[1894] = 240;
        try testing.expectEqual(@as(u32, 0), Adler32.hash(&raw));
        const zz = try testZlib(&raw, 65535);
        defer a.free(zz);
        var png = try TestPng.init();
        defer png.deinit();
        try png.ihdr(3999, 1, 8, 0, 0);
        try png.chunk("IDAT", zz[0 .. zz.len - 4]);
        try png.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
        // The same data followed by one extra byte.
        var more: [4001]u8 = undefined;
        @memcpy(more[0..4000], &raw);
        more[4000] = 5;
        const zm = try testZlib(&more, 65535);
        defer a.free(zm);
        png.buf.items.len = 8 + 25;
        try png.chunk("IDAT", zm);
        try png.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
        png.buf.items.len = 8 + 25;
        try png.chunk("IDAT", zz);
        try png.chunk("IEND", "");
        var img = try decodePng(a, png.buf.items);
        img.deinit(a);
    }
    {
        // The data in a non-final stored block, then a final empty stored block (what a
        // zlib flush leaves): accepted.
        var zz: [2 + 5 + 3 + 5 + 4]u8 = .{ 0x78, 0x01, 0, 3, 0, 0xfc, 0xff, 0, 7, 9, 1, 0, 0, 0xff, 0xff, 0, 0, 0, 0 };
        put32be(&zz, zz.len - 4, Adler32.hash(&.{ 0, 7, 9 }));
        try expectGray({}, &zz, &.{});
    }
    const filt = try testZlib(&.{ 5, 7, 9 }, 100);
    defer a.free(filt);
    try expectGray(error.BadImage, filt, &.{});
    try expectGray(error.BadImage, good[0..1], &.{});
    // A truncated stream (no Adler-32).
    try expectGray(error.BadImage, good[0 .. good.len - 4], &.{});

    // IDATs must be consecutive; IEND is required; the signature is checked.
    {
        var png = try TestPng.init();
        defer png.deinit();
        try png.ihdr(2, 1, 8, 0, 0);
        try png.chunk("IDAT", good[0..4]);
        try png.chunk("tEXt", "a\x00b");
        try png.chunk("IDAT", good[4..]);
        try png.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
        const len = png.buf.items.len;
        png.buf.items.len = 8 + 25;
        try png.chunk("IDAT", good);
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items)); // no IEND
        try png.chunk("IEND", "");
        var img = try decodePng(a, png.buf.items);
        img.deinit(a);
        png.buf.items[1] = 'Q';
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
        _ = len;
    }
    // No IDAT; IHDR not first; bad color type / depth combinations; bad compression method.
    {
        var png = try TestPng.init();
        defer png.deinit();
        try png.ihdr(2, 1, 8, 0, 0);
        try png.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
    }
    {
        var png = try TestPng.init();
        defer png.deinit();
        try png.chunk("gAMA", &.{ 0, 0, 0xb1, 0x8f });
        try png.ihdr(2, 1, 8, 0, 0);
        try png.chunk("IDAT", good);
        try png.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
    }
    for ([_][2]u8{ .{ 2, 4 }, .{ 3, 16 }, .{ 4, 4 }, .{ 6, 1 }, .{ 0, 3 }, .{ 5, 8 }, .{ 1, 8 } }) |ct| {
        // With a PLTE and exactly the data the combination would need, so that only the depth
        // check refuses it (palette at 16 bits would index past the row in `convertRow`).
        var png = try TestPng.init();
        defer png.deinit();
        try png.ihdr(2, 1, ct[1], ct[0], 0);
        try png.chunk("PLTE", "\x01\x02\x03");
        var raw = [_]u8{0} ** (1 + 2 * 8);
        const raw_len = 1 + (2 * @as(usize, channelsOf(ct[0])) * ct[1] + 7) / 8;
        const zc = try testZlib(raw[0..raw_len], 100);
        defer a.free(zc);
        try png.chunk("IDAT", zc);
        try png.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
    }
    {
        var png = try TestPng.init();
        defer png.deinit();
        var d: [13]u8 = .{ 0, 0, 0, 2, 0, 0, 0, 1, 8, 0, 1, 0, 0 };
        try png.chunk("IHDR", &d);
        try png.chunk("IDAT", good);
        try png.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
        d[10] = 0;
        d[11] = 1;
        png.buf.items.len = 8;
        try png.chunk("IHDR", &d);
        try png.chunk("IDAT", good);
        try png.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
    }
}

test "png: palette rules" {
    const a = testing.allocator;
    // 2x1, 8-bit palette, indices 0 and 2.
    const z = try testZlib(&.{ 0, 0, 2 }, 100);
    defer a.free(z);
    const plte = "\x01\x02\x03\x04\x05\x06\x07\x08\x09";
    const Case = struct { plte: ?[]const u8, trns: ?[]const u8, want: anyerror![8]u8 };
    const cases = [_]Case{
        .{ .plte = plte, .trns = null, .want = .{ 1, 2, 3, 255, 7, 8, 9, 255 } },
        .{ .plte = plte, .trns = "\x10", .want = .{ 1, 2, 3, 0x10, 7, 8, 9, 255 } },
        .{ .plte = plte, .trns = "\x10\x20\x30", .want = .{ 1, 2, 3, 0x10, 7, 8, 9, 0x30 } },
        .{ .plte = plte, .trns = "\x10\x20\x30\x40", .want = .{ 1, 2, 3, 255, 7, 8, 9, 255 } }, // too long: ignored
        .{ .plte = plte[0..6], .trns = null, .want = error.BadImage }, // index 2 out of range
        .{ .plte = null, .trns = null, .want = error.BadImage }, // no PLTE
        .{ .plte = plte[0..5], .trns = null, .want = error.BadImage }, // not a multiple of 3
        .{ .plte = "", .trns = null, .want = error.BadImage },
    };
    for (cases) |c| {
        var png = try TestPng.init();
        defer png.deinit();
        try png.ihdr(2, 1, 8, 3, 0);
        if (c.plte) |p| try png.chunk("PLTE", p);
        if (c.trns) |t| try png.chunk("tRNS", t);
        try png.chunk("IDAT", z);
        try png.chunk("IEND", "");
        if (c.want) |want| {
            var img = try decodePng(a, png.buf.items);
            defer img.deinit(a);
            try testing.expectEqualSlices(u8, &want, img.px);
        } else |err| {
            try testing.expectError(err, decodePng(a, png.buf.items));
        }
    }
    {
        // A full 256-entry PLTE is accepted; index 255 is its last entry.
        var full: [768]u8 = undefined;
        for (0..256) |i| full[i * 3 ..][0..3].* = .{ @intCast(i), @intCast(255 - i), @as(u8, @intCast(i)) ^ 0x55 };
        const z255 = try testZlib(&.{ 0, 0, 255 }, 100);
        defer a.free(z255);
        var png = try TestPng.init();
        defer png.deinit();
        try png.ihdr(2, 1, 8, 3, 0);
        try png.chunk("PLTE", &full);
        try png.chunk("IDAT", z255);
        try png.chunk("IEND", "");
        var img = try decodePng(a, png.buf.items);
        defer img.deinit(a);
        try testing.expectEqualSlices(u8, &.{ 0, 255, 0x55, 255, 255, 0, 0xaa, 255 }, img.px);
    }
    {
        // No PLTE: refused before the image is allocated.
        var png = try TestPng.init();
        defer png.deinit();
        try png.ihdr(2, 1, 8, 3, 0);
        try png.chunk("IDAT", z);
        try png.chunk("IEND", "");
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = 1 });
        try testing.expectError(error.BadImage, decodePng(fa.allocator(), png.buf.items));
    }
    // Too many palette entries, two PLTEs, a PLTE after IDAT, a tRNS after IDAT.
    for (0..4) |k| {
        var png = try TestPng.init();
        defer png.deinit();
        try png.ihdr(2, 1, 8, 3, 0);
        const big = [_]u8{0} ** 771;
        if (k == 0) try png.chunk("PLTE", &big);
        if (k == 1) try png.chunk("PLTE", plte);
        if (k != 2) try png.chunk("PLTE", plte);
        try png.chunk("IDAT", z);
        if (k == 2) try png.chunk("PLTE", plte);
        if (k == 3) try png.chunk("tRNS", "\x10");
        try png.chunk("IEND", "");
        try testing.expectError(error.BadImage, decodePng(a, png.buf.items));
    }
}

// --- DIB / BMP ---

/// A DIB header (`size` bytes) with the given fields; masks go to offset 40 (V4/V5 layout).
fn dibHeader(buf: []u8, size: u32, w: i32, h: i32, bpp: u16, comp: u32, masks: [4]u32) void {
    @memset(buf[0..size], 0);
    put32le(buf, 0, size);
    put32le(buf, 4, @bitCast(w));
    put32le(buf, 8, @bitCast(h));
    put16le(buf, 12, 1);
    put16le(buf, 14, bpp);
    put32le(buf, 16, comp);
    if (size >= 56) for (masks, 0..) |m, i| put32le(buf, 40 + i * 4, m);
}

test "dib: RGBA -> DIB -> RGBA round trip and the header we send" {
    const a = testing.allocator;
    var img = try testImage(3, 2, 5);
    defer img.deinit(a);
    img.px[3] = 0; // one fully transparent pixel survives
    const dib = try encodeDib(a, img);
    defer a.free(dib);
    try testing.expectEqual(@as(usize, 40 + 24), dib.len);
    const hdr = [_]u32{ 40, 3, 2 };
    for (hdr, 0..) |v, i| try testing.expectEqual(v, le32(dib, i * 4));
    try testing.expectEqual(@as(u16, 1), le16(dib, 12));
    try testing.expectEqual(@as(u16, 32), le16(dib, 14));
    const rest = [_]u32{ 0, 24, 2835, 2835, 0, 0 };
    for (rest, 0..) |v, i| try testing.expectEqual(v, le32(dib, 16 + i * 4));
    // Bottom-up BGRA: the first stored row is the last image row.
    try testing.expectEqualSlices(u8, &.{ img.px[14], img.px[13], img.px[12], img.px[15] }, dib[40..44]);
    try testing.expectEqualSlices(u8, &.{ img.px[2], img.px[1], img.px[0], img.px[3] }, dib[52..56]);

    var back = try decodeDib(a, dib);
    defer back.deinit(a);
    try testing.expectEqual(img.w, back.w);
    try testing.expectEqual(img.h, back.h);
    try testing.expectEqualSlices(u8, img.px, back.px);

    var big = try testImage(61, 47, 6);
    defer big.deinit(a);
    const dib2 = try encodeDib(a, big);
    defer a.free(dib2);
    var back2 = try decodeDib(a, dib2);
    defer back2.deinit(a);
    try testing.expectEqualSlices(u8, big.px, back2.px);

    var px: [4]u8 = undefined;
    try testing.expectError(error.BadImage, encodeDib(a, .{ .w = 2, .h = 1, .px = &px }));
    try testing.expectError(error.TooLarge, encodeDib(a, .{ .w = 1, .h = 16385, .px = &px }));
}

test "dib: 24-bit bottom-up rows padded to 4 bytes (width 3)" {
    var dib: [40 + 2 * 12]u8 = undefined;
    dibHeader(&dib, 40, 3, 2, 24, 0, .{ 0, 0, 0, 0 });
    // Row stored first = bottom row. BGR triplets then 3 padding bytes.
    @memcpy(dib[40..52], &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 0xee, 0xee, 0xee });
    @memcpy(dib[52..64], &[_]u8{ 10, 11, 12, 13, 14, 15, 16, 17, 18, 0xee, 0xee, 0xee });
    var img = try decodeDib(testing.allocator, &dib);
    defer img.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{
        12, 11, 10, 255, 15, 14, 13, 255, 18, 17, 16, 255,
        3,  2,  1,  255, 6,  5,  4,  255, 9,  8,  7,  255,
    }, img.px);
    // Without the last padding bytes the data does not fit.
    try testing.expectError(error.BadImage, decodeDib(testing.allocator, dib[0 .. dib.len - 1]));
}

test "dib: 32-bit top-down, alpha used; all-zero alpha means opaque" {
    var dib: [40 + 2 * 4]u8 = undefined;
    dibHeader(&dib, 40, 1, -2, 32, 0, .{ 0, 0, 0, 0 });
    @memcpy(dib[40..48], &[_]u8{ 1, 2, 3, 0x80, 4, 5, 6, 0 });
    var img = try decodeDib(testing.allocator, &dib);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 0x80, 6, 5, 4, 0 }, img.px);
    img.deinit(testing.allocator);
    dib[43] = 0;
    img = try decodeDib(testing.allocator, &dib);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255, 6, 5, 4, 255 }, img.px);
    img.deinit(testing.allocator);
    dib[47] = 1; // the last alpha byte alone counts
    img = try decodeDib(testing.allocator, &dib);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 0, 6, 5, 4, 1 }, img.px);
    img.deinit(testing.allocator);
}

test "dib: V5 and V4 BI_BITFIELDS with an alpha mask" {
    const a = testing.allocator;
    // V5, bottom-up, masks in RGBA byte order.
    var dib: [124 + 2 * 4]u8 = undefined;
    dibHeader(&dib, 124, 1, 2, 32, 3, .{ 0x0000_00ff, 0x0000_ff00, 0x00ff_0000, 0xff00_0000 });
    @memcpy(dib[124..132], &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 });
    var img = try decodeDib(a, &dib);
    try testing.expectEqualSlices(u8, &.{ 5, 6, 7, 8, 1, 2, 3, 4 }, img.px);
    img.deinit(a);
    // Zero alpha mask: opaque.
    put32le(&dib, 52, 0);
    img = try decodeDib(a, &dib);
    try testing.expectEqualSlices(u8, &.{ 5, 6, 7, 255, 1, 2, 3, 255 }, img.px);
    img.deinit(a);

    // V4, A2R10G10B10, top-down.
    var v4: [108 + 2 * 4]u8 = undefined;
    dibHeader(&v4, 108, 2, -1, 32, 3, .{ 0x3ff0_0000, 0x000f_fc00, 0x0000_03ff, 0xc000_0000 });
    put32le(&v4, 108, (3 << 30) | (0x3ff << 20) | (0x200 << 10) | 0x004);
    put32le(&v4, 112, (1 << 30) | (0x0ff << 20) | (0x001 << 10) | 0x3fc);
    img = try decodeDib(a, &v4);
    try testing.expectEqualSlices(u8, &.{ 255, 128, 1, 255, 63, 0, 255, 85 }, img.px);
    img.deinit(a);

    // 5-bit fields are scaled up to 8 bits.
    dibHeader(&v4, 108, 1, 1, 32, 3, .{ 0x7c00, 0x03e0, 0x001f, 0 });
    put32le(&v4, 108, (31 << 10) | (16 << 5) | 1);
    img = try decodeDib(a, v4[0..112]);
    try testing.expectEqualSlices(u8, &.{ 255, 131, 8, 255 }, img.px);
    img.deinit(a);

    // Non-contiguous masks and BI_BITFIELDS at 24 bpp are refused.
    dibHeader(&v4, 108, 1, 1, 32, 3, .{ 0xff00_ff00, 0x00ff_0000, 0xff, 0 });
    try testing.expectError(error.BadImage, decodeDib(a, v4[0..112]));
    dibHeader(&v4, 108, 1, 1, 24, 3, .{ 0xff0000, 0xff00, 0xff, 0 });
    try testing.expectError(error.BadImage, decodeDib(a, v4[0..112]));
}

test "dib: 40-byte BI_BITFIELDS with the masks after the header" {
    const a = testing.allocator;
    var dib: [40 + 12 + 4]u8 = undefined;
    dibHeader(&dib, 40, 1, 1, 32, 3, .{ 0, 0, 0, 0 });
    put32le(&dib, 40, 0x0000_ff00); // red
    put32le(&dib, 44, 0x00ff_0000); // green
    put32le(&dib, 48, 0xff00_0000); // blue
    @memcpy(dib[52..56], &[_]u8{ 0x11, 0x22, 0x33, 0x44 });
    var img = try decodeDib(a, &dib);
    try testing.expectEqualSlices(u8, &.{ 0x22, 0x33, 0x44, 255 }, img.px);
    img.deinit(a);
    // The masks must be present.
    try testing.expectError(error.BadImage, decodeDib(a, dib[0..50]));
    try testing.expectError(error.BadImage, decodeDib(a, dib[0..55]));

    // BI_ALPHABITFIELDS: 4 masks after the header, the 4th is alpha.
    var dib6: [40 + 16 + 4]u8 = undefined;
    dibHeader(&dib6, 40, 1, 1, 32, 6, .{ 0, 0, 0, 0 });
    put32le(&dib6, 40, 0x0000_00ff);
    put32le(&dib6, 44, 0x0000_ff00);
    put32le(&dib6, 48, 0x00ff_0000);
    put32le(&dib6, 52, 0xff00_0000);
    @memcpy(dib6[56..60], &[_]u8{ 0x11, 0x22, 0x33, 0x44 });
    img = try decodeDib(a, &dib6);
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0x44 }, img.px);
    img.deinit(a);
}

test "dib: refused and odd headers" {
    const a = testing.allocator;
    var buf: [200]u8 = undefined;
    const Case = struct { size: u32 = 40, w: i32 = 1, h: i32 = 1, bpp: u16 = 32, comp: u32 = 0, err: Error };
    const cases = [_]Case{
        .{ .size = 12, .err = error.Unsupported },
        .{ .size = 64, .err = error.Unsupported },
        .{ .size = 41, .err = error.BadImage },
        .{ .bpp = 8, .err = error.Unsupported },
        .{ .bpp = 16, .err = error.Unsupported },
        .{ .bpp = 0, .err = error.Unsupported },
        .{ .bpp = 33, .err = error.BadImage },
        .{ .comp = 1, .bpp = 8, .err = error.Unsupported },
        .{ .comp = 2, .err = error.Unsupported },
        .{ .comp = 4, .err = error.Unsupported },
        .{ .comp = 9, .err = error.BadImage },
        .{ .w = 0, .err = error.BadImage },
        .{ .w = 0, .bpp = 8, .err = error.BadImage },
        .{ .h = 0, .bpp = 8, .err = error.BadImage },
        .{ .w = -1, .err = error.BadImage },
        .{ .h = 0, .err = error.BadImage },
        .{ .w = 16385, .err = error.TooLarge },
        .{ .h = -16385, .err = error.TooLarge },
        .{ .h = std.math.minInt(i32), .err = error.TooLarge },
        .{ .w = 100000, .h = 100000, .err = error.TooLarge },
        .{ .w = 4097, .h = -4096, .err = error.TooLarge },
    };
    for (cases) |c| {
        dibHeader(&buf, @max(c.size, 40), c.w, c.h, c.bpp, c.comp, .{ 0, 0, 0, 0 });
        put32le(&buf, 0, c.size);
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        try testing.expectError(c.err, decodeDib(fa.allocator(), &buf));
        try testing.expectError(c.err, bmpFile(fa.allocator(), &buf));
        try testing.expectEqual(@as(usize, 0), fa.allocations);
    }
    // biPlanes must be 1.
    dibHeader(&buf, 40, 1, 1, 32, 0, .{ 0, 0, 0, 0 });
    put16le(&buf, 12, 2);
    try testing.expectError(error.BadImage, decodeDib(a, buf[0..44]));
    put16le(&buf, 12, 1);
    // Shorter than its header.
    try testing.expectError(error.BadImage, decodeDib(a, buf[0..39]));
    try testing.expectError(error.BadImage, decodeDib(a, buf[0..3]));
    try testing.expectError(error.BadImage, decodeDib(a, buf[0..43]));
    // 4096 x 4096 is the largest square: it passes the check and reaches the allocator, but the
    // pixel data is missing.
    dibHeader(&buf, 40, 4096, 4096, 32, 0, .{ 0, 0, 0, 0 });
    try testing.expectError(error.BadImage, decodeDib(a, &buf));

    // biClrUsed: the entries are skipped when the pixels still fit after them, else ignored.
    dibHeader(&buf, 40, 1, 1, 24, 0, .{ 0, 0, 0, 0 });
    put32le(&buf, 32, 2);
    @memcpy(buf[40..44], &[_]u8{ 1, 2, 3, 0 });
    @memcpy(buf[48..52], &[_]u8{ 4, 5, 6, 0 });
    var img = try decodeDib(a, buf[0..52]);
    try testing.expectEqualSlices(u8, &.{ 6, 5, 4, 255 }, img.px);
    img.deinit(a);
    img = try decodeDib(a, buf[0..51]);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, img.px);
    img.deinit(a);
    const bmp = try bmpFile(a, buf[0..52]);
    defer a.free(bmp);
    try testing.expectEqual(@as(u32, 14 + 48), le32(bmp, 10));
    put32le(&buf, 32, 0xffff_ffff);
    img = try decodeDib(a, buf[0..52]);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, img.px);
    img.deinit(a);
}

test "bmp: file header fields" {
    const a = testing.allocator;
    var img = try testImage(2, 3, 9);
    defer img.deinit(a);
    const dib = try encodeDib(a, img);
    defer a.free(dib);
    const bmp = try bmpFile(a, dib);
    defer a.free(bmp);
    try testing.expectEqual(dib.len + 14, bmp.len);
    try testing.expectEqualSlices(u8, "BM", bmp[0..2]);
    try testing.expectEqual(@as(u32, @intCast(dib.len + 14)), le32(bmp, 2));
    try testing.expectEqual(@as(u32, 0), le32(bmp, 6));
    try testing.expectEqual(@as(u32, 54), le32(bmp, 10));
    try testing.expectEqualSlices(u8, dib, bmp[14..]);
    try testing.expectEqualStrings("image/bmp", sniffMime(bmp).?);

    var v5: [124 + 4]u8 = undefined;
    dibHeader(&v5, 124, 1, 1, 32, 3, .{ 0xff0000, 0xff00, 0xff, 0xff000000 });
    const b5 = try bmpFile(a, &v5);
    defer a.free(b5);
    try testing.expectEqual(@as(u32, 14 + 124), le32(b5, 10));
    try testing.expectEqual(@as(u32, 14 + 128), le32(b5, 2));

    var bf: [40 + 12 + 4]u8 = undefined;
    dibHeader(&bf, 40, 1, 1, 32, 3, .{ 0, 0, 0, 0 });
    put32le(&bf, 40, 0xff0000);
    put32le(&bf, 44, 0xff00);
    put32le(&bf, 48, 0xff);
    const b3 = try bmpFile(a, &bf);
    defer a.free(b3);
    try testing.expectEqual(@as(u32, 14 + 40 + 12), le32(b3, 10));

    // bmpFileDib takes these files back (the masks after a 40-byte header count), not others.
    try testing.expectEqualSlices(u8, dib, bmpFileDib(bmp).?);
    try testing.expectEqualSlices(u8, &v5, bmpFileDib(b5).?);
    try testing.expectEqualSlices(u8, &bf, bmpFileDib(b3).?);
    put32le(b3, 30, 6); // BI_ALPHABITFIELDS: 16 mask bytes expected
    try testing.expect(bmpFileDib(b3) == null);
    put32le(b3, 10, 14 + 40 + 16);
    try testing.expect(bmpFileDib(b3) != null);
    try testing.expect(bmpFileDib(b3[0..49]) == null);

    try testing.expectError(error.BadImage, bmpFile(a, dib[0 .. dib.len - 1]));
}

test "sniffMime" {
    const T = struct { []const u8, ?[]const u8 };
    const cases = [_]T{
        .{ &ref8_png, "image/png" },
        .{ "\xff\xd8\xff\xe0\x00\x10JFIF", "image/jpeg" },
        .{ "GIF87a\x01\x00", "image/gif" },
        .{ "GIF89a\x01\x00", "image/gif" },
        .{ "II*\x00\x08\x00\x00\x00", "image/tiff" },
        .{ "MM\x00*\x00\x00\x00\x08", "image/tiff" },
        .{ "RIFF\x24\x00\x00\x00WEBPVP8 ", "image/webp" },
        .{ "BM\x00\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00\x28\x00\x00\x00", "image/bmp" },
        .{ "BM\x00\x00\x00\x00\x00\x00\x00\x00\x8a\x00\x00\x00\x7c\x00\x00\x00", "image/bmp" },
        .{ "BM\x00\x00\x00\x00\x00\x00\x00\x00\x1a\x00\x00\x00\x0c\x00\x00\x00", "image/bmp" },
        // BMP: unknown header size, pixels inside the header, too short.
        .{ "BM\x00\x00\x00\x00\x00\x00\x00\x00\x40\x00\x00\x00\x29\x00\x00\x00", null },
        .{ "BM\x00\x00\x00\x00\x00\x00\x00\x00\x35\x00\x00\x00\x28\x00\x00\x00", null },
        .{ "BM\x00\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00\x28\x00\x00", null },
        .{ "BMP is a format", null },
        .{ "RIFF\x24\x00\x00\x00WAVEfmt ", null },
        .{ "RIFF\x24\x00\x00\x00WEB", null },
        .{ "GIF88a", null },
        .{ "\x89PNG\r\n\x1a", null },
        .{ "\xff\xd8", null },
        .{ "II*", null },
        .{ "MM*\x00", null },
        .{ "hello world", null },
        .{ "", null },
    };
    for (cases) |c| {
        const got = sniffMime(c[0]);
        if (c[1]) |want| {
            try testing.expectEqualStrings(want, got orelse return error.TestExpectedMime);
        } else try testing.expectEqual(@as(?[]const u8, null), got);
    }
}

/// Rewrites the CRC of every whole chunk so that mutations reach the parsers behind it.
fn fixCrcs(png: []u8) void {
    var p: usize = 8;
    while (p + 12 <= png.len) {
        const len = be32(png, p);
        if (len > png.len - p - 12) return;
        const end = p + 8 + len;
        put32be(png, end, Crc32.hash(png[p + 4 .. end]));
        p = end + 4;
    }
}

const Decoder = enum { png, dib };

/// Decodes `input`; an error is fine, a result must be consistent. Never panics.
fn fuzzOne(kind: Decoder, input: []const u8) !void {
    const a = testing.allocator;
    _ = sniffMime(input);
    const res = switch (kind) {
        .png => decodePng(a, input),
        .dib => decodeDib(a, input),
    };
    if (res) |img| {
        var m = img;
        defer m.deinit(a);
        try testing.expectEqual(@as(usize, m.w) * m.h * 4, m.px.len);
    } else |_| {}
    if (kind == .dib) {
        if (bmpFile(a, input)) |b| a.free(b) else |_| {}
    }
}

test "fuzz-ish: truncated and bit-flipped PNG and DIB inputs never panic" {
    const a = testing.allocator;
    var img = try testImage(3, 2, 77);
    defer img.deinit(a);
    const enc = try encodePng(a, img);
    defer a.free(enc);

    // A 4x3 2-bit palette PNG with tRNS and a Paeth row.
    var pal = try TestPng.init();
    defer pal.deinit();
    try pal.ihdr(4, 3, 2, 3, 0);
    try pal.chunk("PLTE", "\x00\x00\x00\xff\x00\x00\x00\xff\x00");
    try pal.chunk("tRNS", "\x80");
    const z = try testZlib(&.{ 4, 0x18, 1, 0x64, 3, 0xf2 }, 3);
    defer a.free(z);
    try pal.chunk("IDAT", z);
    try pal.chunk("IEND", "");
    var check = try decodePng(a, pal.buf.items);
    check.deinit(a);

    var dib24: [40 + 2 * 12]u8 = undefined;
    dibHeader(&dib24, 40, 3, 2, 24, 0, .{ 0, 0, 0, 0 });
    for (dib24[40..], 0..) |*x, i| x.* = @intCast(i * 7 % 256);
    var dib_v5: [124 + 2 * 8]u8 = undefined;
    dibHeader(&dib_v5, 124, 2, -2, 32, 3, .{ 0x3ff0_0000, 0x000f_fc00, 0x0000_03ff, 0xc000_0000 });
    for (dib_v5[124..], 0..) |*x, i| x.* = @intCast(i * 13 % 256);
    var dib_bf: [40 + 12 + 4]u8 = undefined;
    dibHeader(&dib_bf, 40, 1, 1, 32, 3, .{ 0, 0, 0, 0 });
    put32le(&dib_bf, 40, 0xff0000);
    put32le(&dib_bf, 44, 0xff00);
    put32le(&dib_bf, 48, 0xff);

    const inputs = [_]struct { Decoder, []const u8 }{
        .{ .png, enc },    .{ .png, pal.buf.items }, .{ .png, &ref8_png }, .{ .png, &ref16_png },
        .{ .dib, &dib24 }, .{ .dib, &dib_v5 },       .{ .dib, &dib_bf },
    };
    var ok: usize = 0;
    for (inputs) |in| {
        const kind = in[0];
        const orig = in[1];
        // Every prefix.
        for (0..orig.len + 1) |n| try fuzzOne(kind, orig[0..n]);
        const buf = try a.dupe(u8, orig);
        defer a.free(buf);
        for (0..orig.len) |i| for ([_]u8{ 0xff, 0x01, 0x80 }) |x| {
            @memcpy(buf, orig);
            buf[i] ^= x;
            try fuzzOne(kind, buf);
            if (kind == .png) {
                // With fixed CRCs the flip reaches IHDR, the zlib stream and the filters.
                fixCrcs(buf);
                try fuzzOne(kind, buf);
                if (decodePng(a, buf)) |r| {
                    var m = r;
                    m.deinit(a);
                    ok += 1;
                } else |_| {}
            }
        };
    }
    // Some flips (in pixel data of stored blocks) still decode.
    try testing.expect(ok > 0);

    // Random multi-byte damage to the dynamic-Huffman stream, CRCs fixed.
    var prng = std.Random.DefaultPrng.init(1234);
    const r = prng.random();
    const buf = try a.dupe(u8, &ref8_png);
    defer a.free(buf);
    for (0..20000) |_| {
        @memcpy(buf, &ref8_png);
        const n = r.intRangeAtMost(usize, 1, 4);
        for (0..n) |_| buf[r.intRangeLessThan(usize, 41, 41 + 0xc4)] = r.int(u8);
        fixCrcs(buf);
        try fuzzOne(.png, buf);
    }
}
