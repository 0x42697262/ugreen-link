// SPDX-License-Identifier: GPL-3.0-or-later
//! Clipboard sharing: text, and images as the app's format 2 (a DIB) (docs/clipboard.md;
//! protocol.md 8.9; docs/clip-img-re.md).
//!
//! Pure: no I/O. The daemon feeds it the local clipboard (from `wayland_clip.zig`) and the peer's
//! clipboard streams (from the session's `ClipSink`), and does what it returns.
//!
//! Rules (the app's, plus the user's decision C2):
//! - Send only text (format 7: UTF-16LE + a 2-byte NUL), only while sharing is on, the link is
//!   Connected and this PC owns the cursor (`PollPasteboard` @0xeb3b). The caller checks link and
//!   owner; `localText` checks the rest.
//! - Never send an item the source marked `x-kde-passwordManagerHint: secret`.
//! - Do not echo: a text that came from the peer (or that we just sent) is not sent back
//!   (`SetClipboard` @0x70de records the change count for the same purpose).
//! - Apply a received text only while our own sharing flag is on (`SetClipboard` @0x7117).

const std = @import("std");
const packet = @import("packet.zig");

/// Format 5: image file bytes (PNG, JPEG, ..). The app receives it (`SetClipboard` @0x73db) but
/// never sends it; we accept it, and send format 2.
pub const clip_format_image_file: u8 = 5;

/// The seed of the text hash (echo detection).
const text_hash_seed = 0x75676c;

pub const Counters = struct {
    sent: u64 = 0,
    received: u64 = 0,
    skipped_secret: u64 = 0,
    skipped_echo: u64 = 0,
    skipped_other_format: u64 = 0,
    skipped_too_big: u64 = 0,
    skipped_bad_text: u64 = 0,
    images_sent: u64 = 0,
    images_received: u64 = 0,
};

/// A completed stream from the peer.
pub const Received = union(enum) {
    /// UTF-8.
    text: []const u8,
    /// Format 2 (a DIB) or 5 (image file bytes), still to be converted by the caller.
    image: struct { format: u8, bytes: []const u8 },
};

pub const Clipboard = struct {
    gpa: std.mem.Allocator,
    /// Hash of the last text that crossed the link in either direction.
    last_hash: ?u64 = null,
    // Incoming stream.
    in_stream: u32 = 0,
    in_active: bool = false,
    in_total: u64 = 0,
    in_format: u8 = 0,
    in_buf: std.ArrayList(u8) = .empty,
    /// The text for the session to send (owned here until the send is over).
    out: []u8 = &.{},
    /// The last received text, as UTF-8, for the caller to put on the local clipboard.
    applied: []u8 = &.{},
    counters: Counters = .{},

    pub fn init(gpa: std.mem.Allocator) Clipboard {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Clipboard) void {
        self.in_buf.deinit(self.gpa);
        self.gpa.free(self.out);
        self.gpa.free(self.applied);
        self.* = .{ .gpa = self.gpa };
    }

    pub fn hashBytes(text: []const u8) u64 {
        return hash(text);
    }

    fn hash(text: []const u8) u64 {
        return std.hash.Wyhash.hash(text_hash_seed, text);
    }

    // ---- local -> peer -----------------------------------------------------------------------

    /// The local clipboard changed to `utf8` (`secret`: the source marked it as a password). Returns
    /// the bytes to send (UTF-16LE + NUL, valid until the next call or `sendDone`), or null.
    pub fn localText(self: *Clipboard, utf8: []const u8, secret: bool, sharing: bool) ?[]const u8 {
        if (!sharing) return null;
        if (secret) {
            self.counters.skipped_secret += 1;
            return null;
        }
        if (utf8.len == 0) return null;
        const h = hash(utf8);
        if (self.last_hash == h) {
            self.counters.skipped_echo += 1;
            return null;
        }
        if (!std.unicode.utf8ValidateSlice(utf8)) {
            self.counters.skipped_bad_text += 1;
            return null;
        }
        const units = std.unicode.calcUtf16LeLen(utf8) catch {
            self.counters.skipped_bad_text += 1;
            return null;
        };
        const bytes = (units + 1) * unit_bytes;
        if (bytes > packet.max_clip_bytes) {
            self.counters.skipped_too_big += 1;
            return null;
        }
        const buf = self.gpa.alloc(u8, bytes) catch return null;
        var i: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(utf8).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp >= supplementary_first) {
                const v = cp - supplementary_first;
                std.mem.writeInt(u16, buf[i..][0..2], @intCast(high_surrogate_first + (v >> surrogate_bits)), .little);
                std.mem.writeInt(u16, buf[i + unit_bytes ..][0..2], @intCast(low_surrogate_first + (v & surrogate_mask)), .little);
                i += 2 * unit_bytes;
            } else {
                std.mem.writeInt(u16, buf[i..][0..2], @intCast(cp), .little);
                i += unit_bytes;
            }
        }
        buf[i] = 0;
        buf[i + 1] = 0;
        self.gpa.free(self.out);
        self.out = buf;
        self.last_hash = h;
        self.counters.sent += 1;
        return buf;
    }

    /// The session no longer needs `out`.
    pub fn sendDone(self: *Clipboard) void {
        self.gpa.free(self.out);
        self.out = &.{};
    }

    // ---- peer -> local -----------------------------------------------------------------------

    pub fn peerBegin(self: *Clipboard, stream: u32, format: u8, total: u64) void {
        self.in_buf.clearRetainingCapacity();
        self.in_active = false;
        const cap: u64 = switch (format) {
            packet.clip_format_text => packet.max_clip_bytes,
            // An image: the app's DIB. Format 5 (image file bytes) is refused: the app never sends it,
            // and its bytes would go to local apps undecoded (gate P3 r3 G3-I3).
            packet.clip_format_dib => packet.max_clip_image,
            else => {
                self.counters.skipped_other_format += 1;
                return;
            },
        };
        if (total == 0 or total > cap) {
            self.counters.skipped_too_big += 1;
            return;
        }
        self.in_stream = stream;
        self.in_total = total;
        self.in_format = format;
        self.in_active = true;
    }

    /// A data packet of the stream. When the stream is complete and `sharing` is on, returns the
    /// text (UTF-8) or the image bytes, valid until the next call, for the local clipboard.
    pub fn peerData(self: *Clipboard, stream: u32, bytes: []const u8, last: bool, sharing: bool) ?Received {
        if (!self.in_active or stream != self.in_stream) return null;
        if (self.in_buf.items.len + bytes.len > self.in_total) {
            self.counters.skipped_too_big += 1;
            self.in_active = false;
            return null;
        }
        self.in_buf.appendSlice(self.gpa, bytes) catch {
            self.in_active = false;
            return null;
        };
        // The app's receiver ends at exactly TotalSize (@0x1790e); the last flag must agree.
        if (!last) return null;
        self.in_active = false;
        if (!sharing) return null;
        if (self.in_buf.items.len != self.in_total and self.in_format != packet.clip_format_text) return null;
        if (self.in_format != packet.clip_format_text) {
            self.last_hash = hash(self.in_buf.items);
            self.counters.images_received += 1;
            return .{ .image = .{ .format = self.in_format, .bytes = self.in_buf.items } };
        }
        const text = utf16LeToUtf8(self.gpa, self.in_buf.items) catch {
            self.counters.skipped_bad_text += 1;
            return null;
        };
        self.gpa.free(self.applied);
        self.applied = text;
        self.last_hash = hash(text);
        self.counters.received += 1;
        return .{ .text = text };
    }

    /// The local clipboard has a new image, already converted to the app's DIB (`dib`, allocated
    /// with `gpa`; owned here from now on). Returns the bytes to send, or null (sharing off, an
    /// echo of what came from the peer, too large).
    pub fn localImage(self: *Clipboard, dib: []u8, sharing: bool) ?[]const u8 {
        if (!sharing or dib.len == 0) {
            self.gpa.free(dib);
            return null;
        }
        if (dib.len > packet.max_clip_image) {
            self.counters.skipped_too_big += 1;
            self.gpa.free(dib);
            return null;
        }
        const h = hash(dib);
        if (self.last_hash == h) {
            self.counters.skipped_echo += 1;
            self.gpa.free(dib);
            return null;
        }
        self.gpa.free(self.out);
        self.out = dib;
        self.last_hash = h;
        self.counters.images_sent += 1;
        return dib;
    }
};

/// UTF-16 (the Unicode standard, 3.9): code units, surrogate ranges, the 10 bits each surrogate
/// carries, and the first code point that needs a pair.
const unit_bytes = @sizeOf(u16);
const high_surrogate_first = 0xD800;
const high_surrogate_last = 0xDBFF;
const low_surrogate_first = 0xDC00;
const low_surrogate_last = 0xDFFF;
const surrogate_bits = 10;
const surrogate_mask = (1 << surrogate_bits) - 1;
const supplementary_first = 0x10000;

/// UTF-16LE (an odd trailing byte and trailing NULs dropped) to UTF-8; unpaired surrogates become
/// U+FFFD.
pub fn utf16LeToUtf8(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var n = bytes.len / unit_bytes;
    while (n > 0 and std.mem.readInt(u16, bytes[(n - 1) * unit_bytes ..][0..2], .little) == 0) n -= 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    var tmp: [4]u8 = undefined;
    while (i < n) : (i += 1) {
        const u = std.mem.readInt(u16, bytes[i * unit_bytes ..][0..2], .little);
        var cp: u21 = u;
        if (u >= high_surrogate_first and u <= high_surrogate_last and i + 1 < n) {
            const lo = std.mem.readInt(u16, bytes[(i + 1) * unit_bytes ..][0..2], .little);
            if (lo >= low_surrogate_first and lo <= low_surrogate_last) {
                cp = supplementary_first + ((@as(u21, u) - high_surrogate_first) << surrogate_bits) + (lo - low_surrogate_first);
                i += 1;
            } else cp = std.unicode.replacement_character;
        } else if (u >= high_surrogate_first and u <= low_surrogate_last) cp = std.unicode.replacement_character;
        const k = std.unicode.utf8Encode(cp, &tmp) catch unreachable;
        try out.appendSlice(gpa, tmp[0..k]);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "clipboard: local text goes out as UTF-16LE + NUL; surrogate pairs; not twice" {
    var c = Clipboard.init(testing.allocator);
    defer c.deinit();
    const out = c.localText("hé😀", false, true).?;
    try testing.expectEqualSlices(u8, "h\x00\xe9\x00\x3d\xd8\x00\xde\x00\x00", out);
    // The same text again (e.g. our own selection echoed back): nothing.
    try testing.expect(c.localText("hé😀", false, true) == null);
    try testing.expectEqual(@as(u64, 1), c.counters.skipped_echo);
    c.sendDone();
    try testing.expect(c.localText("other", false, true) != null);
}

test "clipboard: secret items, sharing off, empty and invalid text are not sent" {
    var c = Clipboard.init(testing.allocator);
    defer c.deinit();
    try testing.expect(c.localText("hunter2", true, true) == null);
    try testing.expectEqual(@as(u64, 1), c.counters.skipped_secret);
    try testing.expect(c.localText("hello", false, false) == null);
    try testing.expect(c.localText("", false, true) == null);
    try testing.expect(c.localText("\xff\xfe", false, true) == null);
    try testing.expectEqual(@as(u64, 1), c.counters.skipped_bad_text);
}

test "clipboard: a text over 4 MiB of UTF-16 is not sent" {
    var c = Clipboard.init(testing.allocator);
    defer c.deinit();
    const big = try testing.allocator.alloc(u8, 2 * 1024 * 1024 + 1);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    try testing.expect(c.localText(big, false, true) == null);
    try testing.expectEqual(@as(u64, 1), c.counters.skipped_too_big);
    try testing.expect(c.localText(big[0 .. 2 * 1024 * 1024 - 1], false, true) != null);
}

test "clipboard: a received stream becomes local UTF-8 text, and is then not sent back" {
    var c = Clipboard.init(testing.allocator);
    defer c.deinit();
    const wire = "h\x00\xe9\x00\x3d\xd8\x00\xde\x00\x00";
    c.peerBegin(9, packet.clip_format_text, wire.len);
    try testing.expect(c.peerData(9, wire[0..4], false, true) == null);
    try testing.expect(c.peerData(8, wire[4..6], false, true) == null); // another stream: ignored
    const t = c.peerData(9, wire[4..], true, true).?.text;
    try testing.expectEqualStrings("hé😀", t);
    try testing.expect(c.localText("hé😀", false, true) == null); // our clipboard reports it back
    try testing.expectEqual(@as(u64, 1), c.counters.received);
}

test "clipboard: received streams that are not text, too big, longer than announced, or arrive with sharing off" {
    var c = Clipboard.init(testing.allocator);
    defer c.deinit();
    c.peerBegin(1, 1, 0); // files placeholder
    try testing.expect(c.peerData(1, "x", true, true) == null);
    try testing.expectEqual(@as(u64, 1), c.counters.skipped_other_format);
    c.peerBegin(2, packet.clip_format_text, packet.max_clip_bytes + 1);
    try testing.expect(c.peerData(2, "a\x00", true, true) == null);
    c.peerBegin(3, packet.clip_format_text, 2);
    try testing.expect(c.peerData(3, "a\x00b\x00", true, true) == null);
    try testing.expectEqual(@as(u64, 2), c.counters.skipped_too_big);
    c.peerBegin(4, packet.clip_format_text, 4);
    try testing.expect(c.peerData(4, "a\x00\x00\x00", true, false) == null);
    try testing.expectEqual(@as(u64, 0), c.counters.received);
}

test "clipboard: UTF-16LE decoding: trailing NULs, odd byte, lone surrogates" {
    const a = testing.allocator;
    const t1 = try utf16LeToUtf8(a, "a\x00\x00\x00\x00\x00");
    defer a.free(t1);
    try testing.expectEqualStrings("a", t1);
    const t2 = try utf16LeToUtf8(a, "a\x00b");
    defer a.free(t2);
    try testing.expectEqualStrings("a", t2);
    const t3 = try utf16LeToUtf8(a, "\x00\xd8a\x00\x00\xdc");
    defer a.free(t3);
    try testing.expectEqualStrings("\u{FFFD}a\u{FFFD}", t3);
}

test "clipboard images: a DIB stream (format 2) and image bytes (format 5) come back whole; caps; echo; sharing" {
    var c = Clipboard.init(testing.allocator);
    defer c.deinit();
    // Format 2, two packets, exactly TotalSize.
    c.peerBegin(7, packet.clip_format_dib, 6);
    try testing.expect(c.peerData(7, "ab", false, true) == null);
    const r = c.peerData(7, "cdef", true, true).?;
    try testing.expectEqual(packet.clip_format_dib, r.image.format);
    try testing.expectEqualStrings("abcdef", r.image.bytes);
    try testing.expectEqual(@as(u64, 1), c.counters.images_received);
    // Format 5 is not taken (gate P3 r3 G3-I3); nor others.
    c.peerBegin(8, clip_format_image_file, 3);
    try testing.expect(c.peerData(8, "png", true, true) == null);
    c.peerBegin(9, 3, 3);
    try testing.expect(c.peerData(9, "abc", true, true) == null);
    // An image may be larger than text, up to max_clip_image.
    c.peerBegin(10, packet.clip_format_dib, packet.max_clip_bytes + 10);
    try testing.expect(c.in_active);
    c.peerBegin(11, packet.clip_format_dib, packet.max_clip_image + 1);
    try testing.expect(!c.in_active);
    c.peerBegin(12, packet.clip_format_text, packet.max_clip_bytes + 10);
    try testing.expect(!c.in_active);
    // A short image stream (last flag before TotalSize) is not applied; sharing off: nothing.
    c.peerBegin(13, packet.clip_format_dib, 10);
    try testing.expect(c.peerData(13, "abc", true, true) == null);
    c.peerBegin(14, packet.clip_format_dib, 3);
    try testing.expect(c.peerData(14, "abc", true, false) == null);
    // Local images: sent once; an echo of what came in is not sent back.
    const dib = try testing.allocator.dupe(u8, "DIBDATA");
    try testing.expectEqualStrings("DIBDATA", c.localImage(dib, true).?);
    try testing.expectEqual(@as(u64, 1), c.counters.images_sent);
    c.sendDone();
    const again = try testing.allocator.dupe(u8, "DIBDATA");
    try testing.expect(c.localImage(again, true) == null);
    c.peerBegin(15, packet.clip_format_dib, 3);
    _ = c.peerData(15, "xyz", true, true).?;
    const echo = try testing.allocator.dupe(u8, "xyz");
    try testing.expect(c.localImage(echo, true) == null);
    const off = try testing.allocator.dupe(u8, "other");
    try testing.expect(c.localImage(off, false) == null);
}
