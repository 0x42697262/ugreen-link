//! Clipboard sharing, text only (docs/clipboard.md; protocol.md 8.9).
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

pub const Counters = struct {
    sent: u64 = 0,
    received: u64 = 0,
    skipped_secret: u64 = 0,
    skipped_echo: u64 = 0,
    skipped_other_format: u64 = 0,
    skipped_too_big: u64 = 0,
    skipped_bad_text: u64 = 0,
};

pub const Clipboard = struct {
    gpa: std.mem.Allocator,
    /// Hash of the last text that crossed the link in either direction.
    last_hash: ?u64 = null,
    // Incoming stream.
    in_stream: u32 = 0,
    in_active: bool = false,
    in_total: u64 = 0,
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

    fn hash(text: []const u8) u64 {
        return std.hash.Wyhash.hash(0x75676c, text);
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
        const bytes = (units + 1) * 2;
        if (bytes > packet.max_clip_bytes) {
            self.counters.skipped_too_big += 1;
            return null;
        }
        const buf = self.gpa.alloc(u8, bytes) catch return null;
        var i: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(utf8).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp >= 0x10000) {
                const v = cp - 0x10000;
                std.mem.writeInt(u16, buf[i..][0..2], @intCast(0xD800 + (v >> 10)), .little);
                std.mem.writeInt(u16, buf[i + 2 ..][0..2], @intCast(0xDC00 + (v & 0x3FF)), .little);
                i += 4;
            } else {
                std.mem.writeInt(u16, buf[i..][0..2], @intCast(cp), .little);
                i += 2;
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
        if (format != packet.clip_format_text) {
            self.counters.skipped_other_format += 1;
            return;
        }
        if (total == 0 or total > packet.max_clip_bytes) {
            self.counters.skipped_too_big += 1;
            return;
        }
        self.in_stream = stream;
        self.in_total = total;
        self.in_active = true;
    }

    /// A data packet of the stream. When the stream is complete and `sharing` is on, returns the
    /// text (UTF-8, valid until the next call) to put on the local clipboard.
    pub fn peerData(self: *Clipboard, stream: u32, bytes: []const u8, last: bool, sharing: bool) ?[]const u8 {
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
        if (!last) return null;
        self.in_active = false;
        if (!sharing) return null;
        const text = utf16LeToUtf8(self.gpa, self.in_buf.items) catch {
            self.counters.skipped_bad_text += 1;
            return null;
        };
        self.gpa.free(self.applied);
        self.applied = text;
        self.last_hash = hash(text);
        self.counters.received += 1;
        return text;
    }
};

/// UTF-16LE (an odd trailing byte and trailing NULs dropped) to UTF-8; unpaired surrogates become
/// U+FFFD.
pub fn utf16LeToUtf8(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var n = bytes.len / 2;
    while (n > 0 and std.mem.readInt(u16, bytes[(n - 1) * 2 ..][0..2], .little) == 0) n -= 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    var tmp: [4]u8 = undefined;
    while (i < n) : (i += 1) {
        const u = std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little);
        var cp: u21 = u;
        if (u >= 0xD800 and u <= 0xDBFF and i + 1 < n) {
            const lo = std.mem.readInt(u16, bytes[(i + 1) * 2 ..][0..2], .little);
            if (lo >= 0xDC00 and lo <= 0xDFFF) {
                cp = 0x10000 + ((@as(u21, u) - 0xD800) << 10) + (lo - 0xDC00);
                i += 1;
            } else cp = 0xFFFD;
        } else if (u >= 0xD800 and u <= 0xDFFF) cp = 0xFFFD;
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
    const t = c.peerData(9, wire[4..], true, true).?;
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
