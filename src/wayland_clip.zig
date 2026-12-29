// SPDX-License-Identifier: GPL-3.0-or-later
//! Minimal non-blocking Wayland clipboard client (ext-data-control-v1, fallback
//! zwlr_data_control_manager_v1). Pure Zig, no libc.
//!
//! Protocol sources: wayland.xml (core) and ext-data-control-v1.xml. Opcodes are the position of
//! the request (event) within its interface in document order, from 0; requests and events have
//! separate ranges. zwlr-data-control-unstable-v1 has the same requests and events in the same
//! order (its primary_selection parts are `since="2"`); we bind version 1 of either manager, so
//! with wlr no primary-selection events arrive at all.
//!
//!   wl_display   req: sync=0 get_registry=1            ev: error=0 delete_id=1
//!   wl_registry  req: bind=0                           ev: global=0 global_remove=1
//!   wl_callback                                        ev: done=0
//!   manager      req: create_data_source=0 get_data_device=1 destroy=2
//!   device       req: set_selection=0 destroy=1 set_primary_selection=2
//!                                                      ev: data_offer=0 selection=1 finished=2
//!                                                          primary_selection=3
//!   source       req: offer=0 destroy=1                ev: send=0 cancelled=1
//!   offer        req: receive=0 destroy=1              ev: offer=0
//!
//! Wire format: u32 object id, u32 (size << 16 | opcode), then the arguments in native byte
//! order, each a multiple of 4 bytes: uint/int/object/new_id 4 bytes, string = u32 length incl.
//! the NUL (0 = null string) + bytes + NUL + zero padding to 4, fd = no bytes (SCM_RIGHTS,
//! one per fd argument, in order). An untyped new_id (wl_registry.bind) is string interface,
//! uint version, new_id. Client ids are 1..0xfeffffff (1 = wl_display), server ids >= 0xff000000.
//!
//! Behavior (libwayland-client semantics unless marked "Deviation"):
//! - Startup: get_registry + wl_display.sync. When the sync callback is done every global is
//!   known: we bind the first wl_seat (v1) and ext_data_control_manager_v1 (v1), or
//!   zwlr_data_control_manager_v1 (v1) if only that exists, create the data device and emit
//!   `.ready`. No seat or no manager -> `.closed = .no_data_control`.
//! - Ids: the smallest free client id >= 2 is reused. A client object we destroy stays a
//!   "zombie" (its id is not reused, its events are skipped, fds of its `send` events closed)
//!   until wl_display.delete_id. Offers (server ids) are forgotten as soon as we destroy them.
//! - Offers: every selection event creates a new offer. On `selection(X)` every older offer
//!   is destroyed (the previous selection and orphans); offers of `primary_selection` are
//!   destroyed at once and never reported. The selection id reported to the owner is a counter
//!   (not the object id) so a stale id can never read a newer selection.
//! - Own selection ("echo") detection: each `setText` source additionally offers a private
//!   marker mime `application/x-ugreen-link-source-<nonce>-<n>` (random 64-bit nonce per
//!   Client, counter per setText). A selection whose offer lists the current marker while our
//!   source is alive (not cancelled) is ours and is not reported. Also, between our
//!   set_selection and its echo, foreign `selection` events are stale (the compositor sent
//!   them before it processed our request: a later foreign copy would cancel our source
//!   first, and compositors send `cancelled` before the new selection), so they are not
//!   reported either. This needs no timing assumption.
//! - The initial selection the compositor sends after get_data_device is reported like any
//!   other (`.selection`, or `.selection_cleared` when the clipboard is empty).
//! - Transfers: at most `max_pipes` concurrent pipes (reads + writes). readText/readHint use
//!   pipe2(O_CLOEXEC|O_NONBLOCK); the write end goes out with `receive` and our copy is
//!   closed as soon as the bytes carrying it were sent. For `send` events the received fd is
//!   made non-blocking and written from `dispatch`; if all pipe slots are busy the fd is
//!   closed at once (the requester sees empty data). Writes use send(MSG_NOSIGNAL) for
//!   sockets and write() for pipes (Zig's start code ignores SIGPIPE).
//! - Errors: wl_display.error -> `.closed = .protocol_error` (code/message kept in
//!   `error_code`/`errorMessage()`); EOF -> `.no_compositor`; transport errors, a full output
//!   buffer and the device's `finished` -> `.io_error`.
//! - Malformed input -> `.protocol_error`: size < 8, size not a multiple of 4 (every argument is
//!   4-aligned, so the next header would be misaligned), size > `max_message_len` (libwayland's
//!   classic limit), truncated arguments, a string without its NUL, an unknown opcode on a
//!   known object (libwayland: "no event"), a data_offer id outside the server range or
//!   already in use, a selection naming an unknown offer, a `send` without an fd, more than
//!   `max_fds` unconsumed fds, more than `max_objects` objects.
//!   Events for unknown object ids are skipped by size (libwayland does the same; like
//!   libwayland we cannot know whether such a message carried an fd). Trailing bytes after
//!   the last argument are ignored. Strings are cut at their first NUL (C semantics).
//!   Deviation: wl_seat events are ignored without checking their opcode.
//! - Deviation: WAYLAND_SOCKET is used but not removed from the environment (no setenv
//!   without libc).

const std = @import("std");
const image = @import("image.zig");
const Env = @import("env.zig").Env;
const linux = std.os.linux;
const posix = std.posix;
const Allocator = std.mem.Allocator;

/// Longest clipboard text read or set.
/// UTF-8 bytes of a clipboard text: the peer's largest text (4 MiB of UTF-16) is up to 6 MiB in
/// UTF-8 (3 bytes per BMP unit; gate P3 C-6).
pub const max_text = 6 * 1024 * 1024 + 16;
/// A read of the hint / of the text gets this long (gate P3 C-1: a source that never closes its
/// pipe must not hold a slot); a write to a paste target too.
pub const hint_deadline_ms: u64 = 2_000;
pub const text_deadline_ms: u64 = 10_000;
pub const write_deadline_ms: u64 = 10_000;
/// Longest x-kde-passwordManagerHint value read (longer -> `.hint` with null data).
pub const max_hint = 4096;
/// Longest message accepted or produced (libwayland's classic buffer size).
pub const max_message_len: usize = 4096;
/// Live (and zombie) protocol objects, display excluded.
pub const max_objects = 64;
/// Concurrent pipe transfers (readText/readHint reads and `send` writes together).
pub const max_pipes = 4;
/// Fds queued per direction (received and not yet consumed / waiting to be sent).
pub const max_fds = 8;
/// Socket bytes read per `dispatch` (the socket stays readable for the rest).
pub const max_read_per_dispatch = 64 * 1024;
const in_buf_len = 2 * max_message_len;
const out_buf_len = 16 * 1024;
const event_capacity = 32;
/// Free event slots needed to handle one more message (one event + the final `.closed`).
const event_reserve = 2;
const read_chunk = 64 * 1024;

pub const display_id: u32 = 1;
/// The first id a client creates an object with (the smallest after wl_display).
pub const first_client_id: u32 = display_id + 1;
pub const server_id_start: u32 = 0xff00_0000;
/// An object argument that names no object (a null `object`/`new_id`, or "none").
pub const null_id: u32 = 0;

/// Every argument is a whole number of 32-bit words.
pub const word_len = @sizeOf(u32);
/// The header: the object id, then the word `size << header_size_shift | opcode`.
pub const header_len = 2 * word_len;
const header_size_shift = 16;
/// The length word of a null string.
const null_string_len: u32 = 0;
/// The version of wl_seat and of the data-control manager we bind.
pub const bind_version: u32 = 1;
/// The socket protocol of an AF_UNIX stream socket (the default one).
pub const socket_protocol = 0;
/// The path of a `sockaddr_un`, NUL included.
pub const socket_path_len = @typeInfo(@FieldType(linux.sockaddr.un, "path")).array.len;
/// The socket name when WAYLAND_DISPLAY is unset or empty.
pub const default_display = "wayland-0";
/// The base of the fd number in WAYLAND_SOCKET.
const wayland_socket_radix = 10;
/// The raw syscall return values in (-errno_limit, 0) are -errno.
const errno_limit = 4096;

pub const seat_iface = "wl_seat";

/// Text mimes in reading preference order.
pub const text_mimes = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING", "TEXT" };
/// Text mimes offered by `setText`, in this order (then the marker mime).
pub const offer_mimes = [_][]const u8{ "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT" };
/// Image mimes read from other apps, in order of preference (phase 3b images).
pub const image_mimes = [_][]const u8{ png_mime, image.mime.bmp };
/// The image mime `setImage` offers.
pub const png_mime = image.mime.png;
/// Longest image read or set: the PNG cap of image.zig, which holds our own worst-case PNG at
/// the pixel limit (gate P3 r3 G3-I5).
pub const max_image = image.max_png_bytes;
comptime {
    if (max_image < image.max_png_encoded) @compileError("max_image must hold our own largest PNG");
}
/// KDE's password manager hint mime (value e.g. "secret").
pub const hint_mime = "x-kde-passwordManagerHint";
/// Prefix of the private mime that marks our own selections.
pub const marker_prefix = "application/x-ugreen-link-source-";

pub const ext_manager_iface = "ext_data_control_manager_v1";
pub const wlr_manager_iface = "zwlr_data_control_manager_v1";

/// Opcodes, per interface (`req_*` = requests, `ev_*` = events).
pub const op = struct {
    pub const display = struct {
        pub const req_sync = 0;
        pub const req_get_registry = 1;
        pub const ev_error = 0;
        pub const ev_delete_id = 1;
    };
    pub const registry = struct {
        pub const req_bind = 0;
        pub const ev_global = 0;
        pub const ev_global_remove = 1;
    };
    pub const callback = struct {
        pub const ev_done = 0;
    };
    pub const manager = struct {
        pub const req_create_data_source = 0;
        pub const req_get_data_device = 1;
        pub const req_destroy = 2;
    };
    pub const device = struct {
        pub const req_set_selection = 0;
        pub const req_destroy = 1;
        pub const req_set_primary_selection = 2;
        pub const ev_data_offer = 0;
        pub const ev_selection = 1;
        pub const ev_finished = 2;
        pub const ev_primary_selection = 3;
    };
    pub const source = struct {
        pub const req_offer = 0;
        pub const req_destroy = 1;
        pub const ev_send = 0;
        pub const ev_cancelled = 1;
    };
    pub const offer = struct {
        pub const req_receive = 0;
        pub const req_destroy = 1;
        pub const ev_offer = 0;
    };
};

pub const CloseReason = enum { no_compositor, no_data_control, io_error, protocol_error };

pub const Event = union(enum) {
    /// Globals bound, data device created; clipboard events follow.
    ready,
    /// The clipboard (regular selection, not primary) has new content from another client.
    /// `id` identifies it for `readText`. `has_text`: a text mime is offered. `secret_hint`:
    /// the offer includes the mime `x-kde-passwordManagerHint` (the owner then decides; see
    /// readHint).
    selection: struct { id: u32, has_text: bool, secret_hint: bool, has_image: bool = false },
    /// The clipboard was cleared.
    selection_cleared,
    /// Result of readText/readHint: the bytes (valid until the next dispatch) or null on
    /// failure/too big.
    text: struct { id: u32, data: ?[]const u8 },
    hint: struct { id: u32, data: ?[]const u8 },
    /// Result of readImage: the bytes and their mime (`image_mimes`), or null.
    image: struct { id: u32, data: ?[]const u8, mime: []const u8 },
    /// Our own selection (set with setText) was replaced by someone else.
    source_cancelled,
    /// The connection is gone (compositor exit, protocol error, missing globals). Last event.
    closed: CloseReason,
};

pub fn sysErr(rc: usize) linux.E {
    const signed: isize = @bitCast(rc);
    return if (signed > -errno_limit and signed < 0) @enumFromInt(-signed) else .SUCCESS;
}

pub fn closeFd(fd: posix.fd_t) void {
    if (fd >= 0) _ = linux.close(fd);
}

pub fn setNonBlockCloexec(fd: posix.fd_t) error{Fcntl}!void {
    if (sysErr(linux.fcntl(fd, posix.F.SETFD, linux.FD_CLOEXEC)) != .SUCCESS) return error.Fcntl;
    const fl = linux.fcntl(fd, posix.F.GETFL, 0);
    if (sysErr(fl) != .SUCCESS) return error.Fcntl;
    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    if (sysErr(linux.fcntl(fd, posix.F.SETFL, fl | nonblock)) != .SUCCESS) return error.Fcntl;
}

/// Encodes one message.
pub const Msg = struct {
    buf: [max_message_len]u8 = undefined,
    len: usize = header_len,
    opcode: u16 = 0,
    overflow: bool = false,

    pub fn init(id: u32, opcode: u16) Msg {
        var m = Msg{ .opcode = opcode };
        @memcpy(m.buf[0..word_len], &std.mem.toBytes(id));
        return m;
    }
    fn putBytes(m: *Msg, b: []const u8) void {
        if (m.overflow or m.buf.len - m.len < b.len) {
            m.overflow = true;
            return;
        }
        @memcpy(m.buf[m.len..][0..b.len], b);
        m.len += b.len;
    }
    pub fn putU32(m: *Msg, v: u32) void {
        m.putBytes(&std.mem.toBytes(v));
    }
    /// Length incl. NUL, bytes, NUL, zero padding to 4; null -> length 0. A string with an
    /// embedded NUL cannot be encoded (overflow).
    pub fn putString(m: *Msg, s: ?[]const u8) void {
        const str = s orelse return m.putU32(null_string_len);
        if (str.len >= max_message_len or std.mem.indexOfScalar(u8, str, 0) != null) {
            m.overflow = true;
            return;
        }
        m.putU32(@intCast(str.len + 1));
        m.putBytes(str);
        const zeros = [_]u8{0} ** word_len;
        const padded = std.mem.alignForward(usize, str.len + 1, word_len);
        m.putBytes(zeros[0 .. padded - str.len]);
    }
    /// The finished message, or null if it did not fit.
    pub fn bytes(m: *Msg) ?[]const u8 {
        if (m.overflow) return null;
        const word: u32 = (@as(u32, @intCast(m.len)) << header_size_shift) | m.opcode;
        @memcpy(m.buf[word_len..header_len], &std.mem.toBytes(word));
        return m.buf[0..m.len];
    }
};

/// Decodes the arguments of one message; never reads past `data`.
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn getU32(r: *Reader) error{Truncated}!u32 {
        if (r.data.len - r.pos < word_len) return error.Truncated;
        const v = std.mem.bytesToValue(u32, r.data[r.pos..][0..word_len]);
        r.pos += word_len;
        return v;
    }
    /// The string up to its first NUL, or null for the null string.
    pub fn getString(r: *Reader) error{Truncated}!?[]const u8 {
        const slen: usize = try r.getU32();
        if (slen == null_string_len) return null;
        const padded = std.mem.alignForward(usize, slen, word_len);
        if (r.data.len - r.pos < padded) return error.Truncated;
        const s = r.data[r.pos..][0..slen];
        if (s[slen - 1] != 0) return error.Truncated;
        r.pos += padded;
        return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse slen - 1];
    }
};

pub const Header = struct { id: u32, opcode: u16, size: usize };

/// The header at the start of `buf`, null if fewer than 8 bytes, or error.Malformed.
pub fn peekHeader(buf: []const u8) error{Malformed}!?Header {
    if (buf.len < header_len) return null;
    const id = std.mem.bytesToValue(u32, buf[0..word_len]);
    const word = std.mem.bytesToValue(u32, buf[word_len..header_len]);
    const size: usize = word >> header_size_shift;
    if (size < header_len or size % word_len != 0 or size > max_message_len) return error.Malformed;
    return .{ .id = id, .opcode = @truncate(word), .size = size };
}

/// `struct cmsghdr`: cmsg_len (size_t), cmsg_level (int), cmsg_type (int), then the data.
const cmsg_level_off = @sizeOf(usize);
const cmsg_type_off = cmsg_level_off + @sizeOf(i32);
const cmsg_hdr_len = std.mem.alignForward(usize, cmsg_type_off + @sizeOf(i32), @sizeOf(usize));
const scm_rights: i32 = 1;
/// One fd in the data of an SCM_RIGHTS message.
const fd_len = @sizeOf(i32);

/// Writes an SCM_RIGHTS control message for `fds` into `cbuf`; returns the control length.
fn buildRights(cbuf: []u8, fds: []const posix.fd_t) usize {
    const len = cmsg_hdr_len + fd_len * fds.len;
    const space = std.mem.alignForward(usize, len, @sizeOf(usize));
    @memset(cbuf[0..space], 0);
    @memcpy(cbuf[0..cmsg_level_off], &std.mem.toBytes(len));
    @memcpy(cbuf[cmsg_level_off..][0..@sizeOf(i32)], &std.mem.toBytes(@as(i32, linux.SOL.SOCKET)));
    @memcpy(cbuf[cmsg_type_off..][0..@sizeOf(i32)], &std.mem.toBytes(scm_rights));
    for (fds, 0..) |f, i| @memcpy(cbuf[cmsg_hdr_len + fd_len * i ..][0..fd_len], &std.mem.toBytes(@as(i32, f)));
    return space;
}

/// Buffered, fd-carrying, non-blocking Unix stream socket (shared by Client and FakeCompositor).
pub const Wire = struct {
    fd: posix.fd_t = -1,
    in_buf: [in_buf_len]u8 = undefined,
    in_len: usize = 0,
    in_fds: [max_fds]posix.fd_t = undefined,
    in_fd_count: usize = 0,
    out_buf: [out_buf_len]u8 = undefined,
    out_len: usize = 0,
    /// Fds to attach to the next sendmsg; closed once sent (they are our copies).
    out_fds: [max_fds]posix.fd_t = undefined,
    out_fd_count: usize = 0,

    pub const Recv = union(enum) { data: usize, again, eof, err, fds };

    /// Appends `bytes` (and takes ownership of `fd`). On overflow the fd is closed.
    pub fn queue(w: *Wire, bytes: []const u8, fd: ?posix.fd_t) error{Overflow}!void {
        if (w.out_buf.len - w.out_len < bytes.len or (fd != null and w.out_fd_count == max_fds)) {
            if (fd) |f| closeFd(f);
            return error.Overflow;
        }
        @memcpy(w.out_buf[w.out_len..][0..bytes.len], bytes);
        w.out_len += bytes.len;
        if (fd) |f| {
            w.out_fds[w.out_fd_count] = f;
            w.out_fd_count += 1;
        }
    }

    /// Sends queued bytes without blocking. Queued fds go with the first sendmsg that
    /// transmits bytes, i.e. no later than the first byte of the message they belong to.
    pub fn flush(w: *Wire) error{Io}!void {
        while (w.out_len > 0) {
            const iov = [1]posix.iovec_const{.{ .base = &w.out_buf, .len = w.out_len }};
            var cbuf: [cmsg_hdr_len + fd_len * max_fds]u8 align(@alignOf(usize)) = undefined;
            const clen = if (w.out_fd_count > 0) buildRights(&cbuf, w.out_fds[0..w.out_fd_count]) else 0;
            const msg = linux.msghdr_const{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = if (clen > 0) &cbuf else null,
                .controllen = clen,
                .flags = 0,
            };
            const rc = linux.sendmsg(w.fd, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
            switch (sysErr(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.Io;
                    for (w.out_fds[0..w.out_fd_count]) |f| closeFd(f);
                    w.out_fd_count = 0;
                    std.mem.copyForwards(u8, w.out_buf[0 .. w.out_len - rc], w.out_buf[rc..w.out_len]);
                    w.out_len -= rc;
                },
                .INTR => continue,
                .AGAIN => return,
                else => return error.Io,
            }
        }
    }

    /// One recvmsg of at most `limit` bytes into the input buffer, collecting SCM_RIGHTS fds.
    pub fn recv(w: *Wire, limit: usize) Recv {
        const room = @min(w.in_buf.len - w.in_len, limit);
        if (room == 0) return .err;
        var iov = [1]posix.iovec{.{ .base = w.in_buf[w.in_len..].ptr, .len = room }};
        var cbuf: [cmsg_hdr_len + fd_len * max_fds]u8 align(@alignOf(usize)) = undefined;
        var msg = linux.msghdr{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &cbuf,
            .controllen = cbuf.len,
            .flags = 0,
        };
        const rc = while (true) {
            const r = linux.recvmsg(w.fd, &msg, linux.MSG.CMSG_CLOEXEC | linux.MSG.DONTWAIT);
            switch (sysErr(r)) {
                .SUCCESS => break r,
                .INTR => continue,
                .AGAIN => return .again,
                .CONNRESET => return .eof,
                else => return .err,
            }
        };
        var overflow = (msg.flags & linux.MSG.CTRUNC) != 0;
        var pos: usize = 0;
        const clen = @min(msg.controllen, cbuf.len);
        while (clen - pos >= cmsg_hdr_len) {
            const len = std.mem.bytesToValue(usize, cbuf[pos..][0..@sizeOf(usize)]);
            const level = std.mem.bytesToValue(i32, cbuf[pos + cmsg_level_off ..][0..@sizeOf(i32)]);
            const kind = std.mem.bytesToValue(i32, cbuf[pos + cmsg_type_off ..][0..@sizeOf(i32)]);
            if (len < cmsg_hdr_len or len > clen - pos) break;
            if (level == linux.SOL.SOCKET and kind == scm_rights) {
                var p = pos + cmsg_hdr_len;
                while (pos + len - p >= fd_len) : (p += fd_len) {
                    const new_fd = std.mem.bytesToValue(i32, cbuf[p..][0..fd_len]);
                    if (w.in_fd_count < max_fds) {
                        w.in_fds[w.in_fd_count] = new_fd;
                        w.in_fd_count += 1;
                    } else {
                        closeFd(new_fd);
                        overflow = true;
                    }
                }
            }
            pos += std.mem.alignForward(usize, len, @sizeOf(usize));
            if (pos > clen) break;
        }
        if (overflow) return .fds;
        if (rc == 0) return .eof;
        w.in_len += rc;
        return .{ .data = rc };
    }

    /// The oldest received fd not yet consumed by a message.
    pub fn takeFd(w: *Wire) ?posix.fd_t {
        if (w.in_fd_count == 0) return null;
        const f = w.in_fds[0];
        std.mem.copyForwards(posix.fd_t, w.in_fds[0 .. w.in_fd_count - 1], w.in_fds[1..w.in_fd_count]);
        w.in_fd_count -= 1;
        return f;
    }

    /// Drops `n` parsed bytes from the front of the input buffer.
    pub fn consume(w: *Wire, n: usize) void {
        std.mem.copyForwards(u8, w.in_buf[0 .. w.in_len - n], w.in_buf[n..w.in_len]);
        w.in_len -= n;
    }

    /// Closes the socket and every held fd.
    pub fn close(w: *Wire) void {
        closeFd(w.fd);
        w.fd = -1;
        for (w.in_fds[0..w.in_fd_count]) |f| closeFd(f);
        for (w.out_fds[0..w.out_fd_count]) |f| closeFd(f);
        w.in_fd_count = 0;
        w.out_fd_count = 0;
        w.in_len = 0;
        w.out_len = 0;
    }
};

/// Builds the socket path from WAYLAND_DISPLAY (default "wayland-0"; absolute paths are used
/// as is) and XDG_RUNTIME_DIR into `buf` (NUL-terminated, as sockaddr_un.path).
pub fn socketPath(buf: *[socket_path_len]u8, display: ?[]const u8, runtime_dir: ?[]const u8) error{ NoRuntimeDir, NameTooLong }![]const u8 {
    const name = if (display) |d| (if (d.len == 0) default_display else d) else default_display;
    @memset(buf, 0);
    const path = if (std.fs.path.isAbsolutePosix(name))
        std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}", .{name}) catch return error.NameTooLong
    else blk: {
        const dir = runtime_dir orelse return error.NoRuntimeDir;
        if (dir.len == 0) return error.NoRuntimeDir;
        break :blk std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/{s}", .{ dir, name }) catch return error.NameTooLong;
    };
    return path;
}

/// Refcounted copy of a setText text (shared by the source and its running writes).
const Shared = struct {
    refs: usize,
    bytes: []u8,

    fn create(gpa: Allocator, text: []const u8) error{OutOfMemory}!*Shared {
        const s = try gpa.create(Shared);
        s.* = .{ .refs = 1, .bytes = gpa.dupe(u8, text) catch {
            gpa.destroy(s);
            return error.OutOfMemory;
        } };
        return s;
    }
    fn unref(s: *Shared, gpa: Allocator) void {
        s.refs -= 1;
        if (s.refs == 0) {
            gpa.free(s.bytes);
            gpa.destroy(s);
        }
    }
};

const Kind = enum { registry, callback, seat, manager, device, source, offer };

const Object = struct {
    live: bool = false,
    id: u32 = 0,
    kind: Kind = .registry,
    /// Destroyed by us, waiting for wl_display.delete_id (client-created ids only).
    zombie: bool = false,
    /// Offers: bit i set = text_mimes[i] offered.
    text_mask: u8 = 0,
    /// Offers: bit i set = image_mimes[i] offered.
    image_mask: u8 = 0,
    hint: bool = false,
    marker: bool = false,
    /// Offers: creation order.
    seq: u32 = 0,
};

const Job = struct {
    state: enum { free, reading, writing, done } = .free,
    fd: posix.fd_t = -1,
    // reading / done
    id: u32 = 0,
    hint: bool = false,
    image: ?[]const u8 = null,
    limit: usize = 0,
    buf: std.ArrayList(u8) = .empty,
    /// The result event was returned by nextEvent; freed at the next dispatch.
    delivered: bool = false,
    // writing
    text: ?*Shared = null,
    off: usize = 0,
    use_write: bool = false,
    /// Monotonic ms after which a reading or writing job is abandoned.
    deadline: u64 = 0,
};

pub const Error = error{ Closed, NotReady, StaleSelection, NoText, NoHint, NoImage, Busy, TooBig, TooManyObjects, OutOfMemory, PipeFailed };

const HandleError = error{ Protocol, Io, NoDataControl };

pub const Client = struct {
    gpa: Allocator,
    wire: Wire = .{},
    started: bool = false,
    dead: bool = false,
    close_reason: ?CloseReason = null,
    objects: [max_objects]Object = [_]Object{.{}} ** max_objects,
    registry: u32 = 0,
    sync_cb: u32 = 0,
    seat: u32 = 0,
    manager: u32 = 0,
    device: u32 = 0,
    seat_name: ?u32 = null,
    ext_name: ?u32 = null,
    wlr_name: ?u32 = null,
    /// Which manager interface was bound.
    bound: enum { none, ext, wlr } = .none,
    ready: bool = false,
    offer_seq: u32 = 0,
    /// Object id of the current clipboard offer (0 = none).
    sel_offer: u32 = 0,
    /// Id of the last reported, still current `.selection` (0 = nothing readable).
    sel_gen: u32 = 0,
    gen_counter: u32 = 0,
    /// Our live data source (0 = none) and its text.
    source: u32 = 0,
    source_text: ?*Shared = null,
    /// Our source offers an image (`setImage`, image/png) instead of text.
    source_image: bool = false,
    pending_image: bool = false,
    /// set_selection sent, its echo not seen yet.
    echo_pending: bool = false,
    nonce: u64,
    marker_counter: u32 = 0,
    marker_buf: [marker_max_len]u8 = undefined,
    marker_len: usize = 0,
    jobs: [max_pipes]Job = [_]Job{.{}} ** max_pipes,
    /// Tests set the clock (monotonic ms); else CLOCK_MONOTONIC.
    fake_now: ?u64 = null,
    /// Jobs abandoned at their deadline, and reads refused for want of a slot.
    expired: u64 = 0,
    busy: u64 = 0,
    events: [event_capacity]Event = undefined,
    ev_head: usize = 0,
    ev_count: usize = 0,
    /// From wl_display.error.
    error_object: u32 = 0,
    error_code: u32 = 0,
    error_msg_buf: [error_message_max]u8 = undefined,
    error_msg_len: usize = 0,

    /// The longest marker mime (`marker_prefix`, 16 hex digits, `-`, a u32).
    const marker_max_len = 64;
    /// The longest `wl_display.error` message kept.
    const error_message_max = 128;
    /// How far the fallback nonce shifts the seconds before mixing them in.
    const nonce_sec_shift = 30;

    pub fn init(gpa: Allocator) Client {
        var nonce: u64 = 0;
        const grnd_nonblock = 1;
        if (linux.getrandom(@ptrCast(&nonce), @sizeOf(u64), grnd_nonblock) != @sizeOf(u64)) {
            var ts: linux.timespec = undefined;
            _ = linux.clock_gettime(.MONOTONIC, &ts);
            nonce = @as(u64, @bitCast(@as(i64, ts.nsec))) ^ (@as(u64, @bitCast(@as(i64, ts.sec))) << nonce_sec_shift) ^ @as(u64, @intCast(linux.getpid()));
        }
        return .{ .gpa = gpa, .nonce = nonce };
    }

    /// Connects to the compositor named by WAYLAND_SOCKET, or $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY
    /// (absolute WAYLAND_DISPLAY used as is, default wayland-0). On failure `.closed =
    /// .no_compositor` is queued as well. The variables come from `e`.
    pub fn connect(self: *Client, e: Env) !void {
        if (self.started or self.dead) return error.AlreadyConnected;
        if (e.wayland_socket) |s| {
            const fd = std.fmt.parseInt(i32, s, wayland_socket_radix) catch return self.connectFailed();
            return self.connectFd(fd);
        }
        var path_buf: [socket_path_len]u8 = undefined;
        _ = socketPath(&path_buf, e.wayland_display, e.xdg_runtime_dir) catch return self.connectFailed();
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, socket_protocol);
        if (sysErr(rc) != .SUCCESS) return self.connectFailed();
        const fd: posix.fd_t = @intCast(rc);
        var addr = linux.sockaddr.un{ .path = path_buf };
        while (true) {
            switch (sysErr(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un)))) {
                .SUCCESS => break,
                .INTR => continue,
                else => {
                    closeFd(fd);
                    return self.connectFailed();
                },
            }
        }
        return self.connectFd(fd);
    }

    fn connectFailed(self: *Client) error{NoCompositor} {
        self.fail(.no_compositor);
        return error.NoCompositor;
    }

    /// Starts the protocol on an already connected stream socket (takes ownership; it is made
    /// CLOEXEC and non-blocking): get_registry, sync.
    pub fn connectFd(self: *Client, fd: posix.fd_t) !void {
        if (self.started or self.dead) {
            closeFd(fd);
            return error.AlreadyConnected;
        }
        self.started = true;
        self.wire.fd = fd;
        setNonBlockCloexec(fd) catch {
            self.fail(.io_error);
            return error.Closed;
        };
        self.startup() catch {
            self.fail(.io_error);
            return error.Closed;
        };
        self.wire.flush() catch {
            self.fail(.io_error);
            return error.Closed;
        };
    }

    fn startup(self: *Client) error{ Io, Full }!void {
        self.registry = try self.newObject(.registry);
        var m = Msg.init(display_id, op.display.req_get_registry);
        m.putU32(self.registry);
        try self.send(&m, null);
        self.sync_cb = try self.newObject(.callback);
        m = Msg.init(display_id, op.display.req_sync);
        m.putU32(self.sync_cb);
        try self.send(&m, null);
    }

    /// Closes everything (best effort: destroys our source first so the compositor drops it).
    pub fn deinit(self: *Client) void {
        if (!self.dead and self.source != 0) {
            var m = Msg.init(self.source, op.source.req_destroy);
            if (self.send(&m, null)) |_| {
                self.wire.flush() catch {};
            } else |_| {}
        }
        self.wire.close();
        for (&self.jobs) |*j| self.freeJob(j);
        if (self.source_text) |t| t.unref(self.gpa);
        self.source_text = null;
        self.source = 0;
        self.dead = true;
    }

    /// Fills `out` with the socket (POLLIN, plus POLLOUT while output is queued) and the pipes
    /// being read (POLLIN) or written (POLLOUT). Returns the number of entries used.
    pub fn pollFds(self: *Client, out: []posix.pollfd) usize {
        var n: usize = 0;
        if (self.dead or self.wire.fd < 0) return 0;
        if (n < out.len) {
            out[n] = .{ .fd = self.wire.fd, .events = linux.POLL.IN | (if (self.wire.out_len > 0) @as(i16, linux.POLL.OUT) else 0), .revents = 0 };
            n += 1;
        }
        for (&self.jobs) |*j| {
            if (n == out.len) break;
            const ev: i16 = switch (j.state) {
                .reading => linux.POLL.IN,
                .writing => linux.POLL.OUT,
                else => continue,
            };
            out[n] = .{ .fd = j.fd, .events = ev, .revents = 0 };
            n += 1;
        }
        return n;
    }

    /// Non-blocking: frees delivered text results, writes queued requests, reads and handles
    /// socket messages, reads/writes the transfer pipes, flushes.
    pub fn dispatch(self: *Client) void {
        for (&self.jobs) |*j| {
            if (j.state == .done and j.delivered) self.freeJob(j);
        }
        if (self.dead) return;
        self.wire.flush() catch return self.fail(.io_error);
        self.readSocket();
        if (self.dead) return;
        for (&self.jobs) |*j| switch (j.state) {
            .reading => self.runRead(j),
            .writing => self.runWrite(j),
            else => {},
        };
        self.wire.flush() catch return self.fail(.io_error);
    }

    pub fn nextEvent(self: *Client) ?Event {
        if (self.ev_count == 0 and !self.dead and self.wire.in_len > 0) {
            self.parseBuffered();
            self.wire.flush() catch self.fail(.io_error);
        }
        if (self.ev_count == 0) return null;
        const ev = self.events[self.ev_head];
        self.ev_head = (self.ev_head + 1) % event_capacity;
        self.ev_count -= 1;
        const data: ?[]const u8 = switch (ev) {
            .text => |t| t.data,
            .hint => |t| t.data,
            // Image reads too, or their slots are never freed (gate P3 r3 G3-C1).
            .image => |t| t.data,
            else => null,
        };
        if (data) |d| {
            if (d.len > 0) for (&self.jobs) |*j| {
                if (j.state == .done and j.buf.items.ptr == d.ptr) j.delivered = true;
            };
        }
        return ev;
    }

    /// Asks for the current selection's text (UTF-8; prefers text/plain;charset=utf-8, then
    /// UTF8_STRING, text/plain, STRING, TEXT): receive(mime, pipe write end), then reads the
    /// pipe until EOF (more than max_text -> data null). Answered by `.text`.
    pub fn readText(self: *Client, id: u32) Error!void {
        const obj = try self.currentOffer(id);
        const mask = obj.text_mask;
        if (mask == 0) return error.NoText;
        const mime = text_mimes[@ctz(mask)];
        return self.startRead(obj.id, id, mime, false, max_text);
    }

    /// Same for the mime x-kde-passwordManagerHint (at most `max_hint` bytes). Answered by `.hint`.
    pub fn readHint(self: *Client, id: u32) Error!void {
        const obj = try self.currentOffer(id);
        if (!obj.hint) return error.NoHint;
        return self.startRead(obj.id, id, hint_mime, true, max_hint);
    }

    /// Asks for the current selection's image (image/png, else image/bmp; at most `max_image`
    /// bytes). Answered by `.image`.
    pub fn readImage(self: *Client, id: u32) Error!void {
        const obj = try self.currentOffer(id);
        if (obj.image_mask == 0) return error.NoImage;
        const mime = image_mimes[@ctz(obj.image_mask)];
        try self.startRead(obj.id, id, mime, false, max_image);
        for (&self.jobs) |*j| if (j.state == .reading and j.id == id and j.image == null and j.limit == max_image) {
            j.image = mime;
        };
    }

    fn currentOffer(self: *Client, id: u32) Error!*Object {
        if (self.dead) return error.Closed;
        if (id == 0 or id != self.sel_gen) return error.StaleSelection;
        const i = self.find(self.sel_offer) orelse return error.StaleSelection;
        return &self.objects[i];
    }

    fn startRead(self: *Client, offer_id: u32, id: u32, mime: []const u8, hint: bool, limit: usize) Error!void {
        self.expire();
        const j = self.freeSlot() orelse {
            self.busy += 1;
            return error.Busy;
        };
        var fds: [2]i32 = undefined;
        if (sysErr(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.PipeFailed;
        var m = Msg.init(offer_id, op.offer.req_receive);
        m.putString(mime);
        // The write end is closed by the wire once sent (or on failure).
        self.send(&m, fds[1]) catch {
            closeFd(fds[0]);
            self.fail(.io_error);
            return error.Closed;
        };
        j.* = .{ .state = .reading, .fd = fds[0], .id = id, .hint = hint, .limit = limit, .deadline = self.nowMs() + (if (hint) hint_deadline_ms else text_deadline_ms) };
        self.wire.flush() catch {
            self.fail(.io_error);
            return error.Closed;
        };
    }

    /// Becomes the clipboard owner with this UTF-8 text (copied): create_data_source, offer
    /// the text mimes and the marker mime, set_selection; a previous source is destroyed.
    /// `send` requests are served from `dispatch`.
    /// Becomes the clipboard owner with this PNG (copied), offered as image/png.
    pub fn setImage(self: *Client, png: []const u8) Error!void {
        if (png.len > max_image) return error.TooBig;
        self.pending_image = true;
        defer self.pending_image = false;
        return self.setSource(png, max_image);
    }

    pub fn setText(self: *Client, text: []const u8) Error!void {
        if (text.len > max_text) return error.TooBig;
        return self.setSource(text, max_text);
    }

    fn setSource(self: *Client, text: []const u8, limit: usize) Error!void {
        if (self.dead) return error.Closed;
        if (!self.ready) return error.NotReady;
        if (text.len > limit) return error.TooBig;
        const shared = try Shared.create(self.gpa, text);
        const id = self.newObject(.source) catch {
            shared.unref(self.gpa);
            return error.TooManyObjects;
        };
        self.marker_counter +%= 1;
        const marker = std.fmt.bufPrint(&self.marker_buf, marker_prefix ++ "{x:0>16}-{d}", .{ self.nonce, self.marker_counter }) catch unreachable;
        self.marker_len = marker.len;
        self.queueSource(id) catch {
            shared.unref(self.gpa);
            self.fail(.io_error);
            return error.Closed;
        };
        if (self.source_text) |t| t.unref(self.gpa);
        self.source = id;
        self.source_text = shared;
        self.source_image = self.pending_image;
        self.echo_pending = true;
        self.wire.flush() catch {
            self.fail(.io_error);
            return error.Closed;
        };
    }

    fn queueSource(self: *Client, id: u32) error{Io}!void {
        var m = Msg.init(self.manager, op.manager.req_create_data_source);
        m.putU32(id);
        try self.send(&m, null);
        const mimes: []const []const u8 = if (self.pending_image) &.{png_mime} else &offer_mimes;
        for (mimes) |mime| {
            m = Msg.init(id, op.source.req_offer);
            m.putString(mime);
            try self.send(&m, null);
        }
        m = Msg.init(id, op.source.req_offer);
        m.putString(self.marker_buf[0..self.marker_len]);
        try self.send(&m, null);
        m = Msg.init(self.device, op.device.req_set_selection);
        m.putU32(id);
        try self.send(&m, null);
        if (self.source != 0) try self.destroyClientObject(self.source, op.source.req_destroy);
    }

    /// The `wl_display.error` message, if one arrived.
    pub fn errorMessage(self: *const Client) []const u8 {
        return self.error_msg_buf[0..self.error_msg_len];
    }

    // ---- internals ----

    fn send(self: *Client, m: *Msg, fd: ?posix.fd_t) error{Io}!void {
        const b = m.bytes() orelse {
            if (fd) |f| closeFd(f);
            return error.Io;
        };
        self.wire.queue(b, fd) catch return error.Io;
    }

    fn room(self: *const Client) usize {
        return event_capacity - self.ev_count;
    }

    /// Queues an event; the last slot is kept for `.closed`.
    fn push(self: *Client, ev: Event) void {
        if (ev != .closed and self.room() <= 1) return; // unreachable: callers check room first
        if (self.room() == 0) return;
        self.events[(self.ev_head + self.ev_count) % event_capacity] = ev;
        self.ev_count += 1;
    }

    fn fail(self: *Client, reason: CloseReason) void {
        if (self.dead) return;
        self.dead = true;
        self.close_reason = reason;
        self.wire.close();
        // Results already queued stay valid; running transfers are aborted.
        for (&self.jobs) |*j| {
            if (j.state != .done) self.freeJob(j);
        }
        if (self.source_text) |t| t.unref(self.gpa);
        self.source_text = null;
        self.source = 0;
        self.sel_gen = 0;
        self.ready = false;
        self.push(.{ .closed = reason });
    }

    fn nowMs(self: *const Client) u64 {
        if (self.fake_now) |n| return n;
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ms_per_s + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
    }

    /// Abandon reads and writes past their deadline (a source or paste target that never closes
    /// its pipe). A read answers with data null. Call it from the owner's loop.
    pub fn expire(self: *Client) void {
        const now = self.nowMs();
        for (&self.jobs) |*j| switch (j.state) {
            .reading => if (now >= j.deadline) {
                self.expired += 1;
                self.finishRead(j, false);
            },
            .writing => if (now >= j.deadline) {
                self.expired += 1;
                self.freeJob(j);
            },
            else => {},
        };
    }

    /// The selection changed: reads of the old one are no longer wanted.
    fn dropStaleReads(self: *Client) void {
        for (&self.jobs) |*j| if (j.state == .reading and j.id != self.sel_gen) self.freeJob(j);
    }

    fn freeJob(self: *Client, j: *Job) void {
        closeFd(j.fd);
        j.buf.deinit(self.gpa);
        if (j.text) |t| t.unref(self.gpa);
        j.* = .{};
    }

    fn freeSlot(self: *Client) ?*Job {
        for (&self.jobs) |*j| if (j.state == .free) return j;
        return null;
    }

    fn find(self: *const Client, id: u32) ?usize {
        if (id == 0) return null;
        for (self.objects, 0..) |o, i| if (o.live and o.id == id) return i;
        return null;
    }

    /// Registers a client-created object with the smallest free id >= 2.
    fn newObject(self: *Client, kind: Kind) error{Full}!u32 {
        var slot: ?usize = null;
        for (self.objects, 0..) |o, i| if (!o.live) {
            slot = i;
            break;
        };
        const s = slot orelse return error.Full;
        var id: u32 = first_client_id;
        while (self.find(id) != null) id += 1;
        self.objects[s] = .{ .live = true, .id = id, .kind = kind };
        return id;
    }

    /// Sends a destructor request for a client-created object and keeps it as a zombie.
    fn destroyClientObject(self: *Client, id: u32, opcode: u16) error{Io}!void {
        const i = self.find(id) orelse return;
        var m = Msg.init(id, opcode);
        try self.send(&m, null);
        self.objects[i].zombie = true;
    }

    /// Destroys an offer (server id: forgotten at once).
    fn destroyOffer(self: *Client, i: usize) error{Io}!void {
        var m = Msg.init(self.objects[i].id, op.offer.req_destroy);
        try self.send(&m, null);
        if (self.objects[i].id == self.sel_offer) {
            self.sel_offer = 0;
            self.sel_gen = 0;
        }
        self.objects[i] = .{};
    }

    fn readSocket(self: *Client) void {
        var budget: usize = max_read_per_dispatch;
        while (!self.dead) {
            self.parseBuffered();
            if (self.dead) return;
            self.wire.flush() catch return self.fail(.io_error);
            if (self.room() < event_reserve or budget == 0) return;
            switch (self.wire.recv(budget)) {
                .data => |n| budget -= n,
                .again => return,
                .eof => return self.fail(.no_compositor),
                .err => return self.fail(.io_error),
                .fds => return self.fail(.protocol_error),
            }
        }
    }

    fn parseBuffered(self: *Client) void {
        var pos: usize = 0;
        defer if (!self.dead) self.wire.consume(pos);
        while (!self.dead and self.room() >= event_reserve) {
            const h = (peekHeader(self.wire.in_buf[pos..self.wire.in_len]) catch return self.fail(.protocol_error)) orelse return;
            if (self.wire.in_len - pos < h.size) return;
            const payload = self.wire.in_buf[pos + header_len .. pos + h.size];
            pos += h.size;
            self.handle(h.id, h.opcode, payload) catch |err| return self.fail(switch (err) {
                error.Protocol => .protocol_error,
                error.Io => .io_error,
                error.NoDataControl => .no_data_control,
            });
        }
    }

    fn handle(self: *Client, id: u32, opcode: u16, payload: []const u8) HandleError!void {
        var r = Reader{ .data = payload };
        self.handleMsg(id, opcode, &r) catch |err| return switch (err) {
            error.Truncated => error.Protocol,
            else => |e| e,
        };
    }

    fn handleMsg(self: *Client, id: u32, opcode: u16, r: *Reader) (HandleError || error{Truncated})!void {
        if (id == display_id) return self.onDisplay(opcode, r);
        const i = self.find(id) orelse return; // unknown object: skipped
        const obj = &self.objects[i];
        if (obj.zombie) {
            // Like libwayland: close the fds of messages to zombies.
            if (obj.kind == .source and opcode == op.source.ev_send) closeFd(self.wire.takeFd() orelse return error.Protocol);
            return;
        }
        switch (obj.kind) {
            .registry => try self.onRegistry(opcode, r),
            .callback => {
                if (opcode != op.callback.ev_done) return error.Protocol;
                _ = try r.getU32();
                obj.zombie = true; // done is a destructor event; delete_id follows
                if (id == self.sync_cb) try self.onRoundtrip();
            },
            .seat => {}, // capabilities/name: not needed
            .manager => return error.Protocol, // no events
            .device => try self.onDevice(opcode, r),
            .source => try self.onSource(i, opcode, r),
            .offer => {
                if (opcode != op.offer.ev_offer) return error.Protocol;
                const mime = (try r.getString()) orelse return error.Protocol;
                for (text_mimes, 0..) |t, b| {
                    if (std.mem.eql(u8, mime, t)) obj.text_mask |= @as(u8, 1) << @intCast(b);
                }
                if (std.mem.eql(u8, mime, hint_mime)) obj.hint = true;
                for (image_mimes, 0..) |t, b| {
                    if (std.mem.eql(u8, mime, t)) obj.image_mask |= @as(u8, 1) << @intCast(b);
                }
                if (self.marker_len > 0 and std.mem.eql(u8, mime, self.marker_buf[0..self.marker_len])) obj.marker = true;
            },
        }
    }

    fn onDisplay(self: *Client, opcode: u16, r: *Reader) (HandleError || error{Truncated})!void {
        switch (opcode) {
            op.display.ev_error => {
                self.error_object = try r.getU32();
                self.error_code = try r.getU32();
                const msg = (try r.getString()) orelse "";
                self.error_msg_len = @min(msg.len, self.error_msg_buf.len);
                @memcpy(self.error_msg_buf[0..self.error_msg_len], msg[0..self.error_msg_len]);
                return error.Protocol;
            },
            op.display.ev_delete_id => {
                const id = try r.getU32();
                if (self.find(id)) |i| {
                    if (self.objects[i].zombie) self.objects[i] = .{};
                }
            },
            else => return error.Protocol,
        }
    }

    fn onRegistry(self: *Client, opcode: u16, r: *Reader) (HandleError || error{Truncated})!void {
        switch (opcode) {
            op.registry.ev_global => {
                const name = try r.getU32();
                const iface = (try r.getString()) orelse return error.Protocol;
                const version = try r.getU32();
                if (version == 0) return;
                if (std.mem.eql(u8, iface, seat_iface)) {
                    if (self.seat_name == null) self.seat_name = name;
                } else if (std.mem.eql(u8, iface, ext_manager_iface)) {
                    if (self.ext_name == null) self.ext_name = name;
                } else if (std.mem.eql(u8, iface, wlr_manager_iface)) {
                    if (self.wlr_name == null) self.wlr_name = name;
                }
            },
            op.registry.ev_global_remove => _ = try r.getU32(), // the device reports `finished`
            else => return error.Protocol,
        }
    }

    /// All globals are known: bind seat + manager, create the data device.
    fn onRoundtrip(self: *Client) HandleError!void {
        if (self.ready) return;
        const seat_name = self.seat_name orelse return error.NoDataControl;
        var mgr_name: u32 = undefined;
        var iface: []const u8 = undefined;
        if (self.ext_name) |n| {
            mgr_name = n;
            iface = ext_manager_iface;
        } else if (self.wlr_name) |n| {
            mgr_name = n;
            iface = wlr_manager_iface;
        } else return error.NoDataControl;
        self.seat = self.newObject(.seat) catch return error.Protocol;
        try self.bind(seat_name, seat_iface, self.seat);
        self.manager = self.newObject(.manager) catch return error.Protocol;
        try self.bind(mgr_name, iface, self.manager);
        self.bound = if (self.ext_name != null) .ext else .wlr;
        self.device = self.newObject(.device) catch return error.Protocol;
        var m = Msg.init(self.manager, op.manager.req_get_data_device);
        m.putU32(self.device);
        m.putU32(self.seat);
        try self.send(&m, null);
        self.ready = true;
        self.push(.ready);
    }

    fn bind(self: *Client, name: u32, iface: []const u8, id: u32) error{Io}!void {
        var m = Msg.init(self.registry, op.registry.req_bind);
        m.putU32(name);
        m.putString(iface);
        m.putU32(bind_version);
        m.putU32(id);
        try self.send(&m, null);
    }

    fn onDevice(self: *Client, opcode: u16, r: *Reader) (HandleError || error{Truncated})!void {
        switch (opcode) {
            op.device.ev_data_offer => {
                const id = try r.getU32();
                if (id < server_id_start or self.find(id) != null) return error.Protocol;
                const slot = for (self.objects, 0..) |o, i| {
                    if (!o.live) break i;
                } else return error.Protocol;
                self.offer_seq +%= 1;
                self.objects[slot] = .{ .live = true, .id = id, .kind = .offer, .seq = self.offer_seq };
            },
            op.device.ev_selection => {
                const id = try r.getU32();
                if (id == 0) return self.onSelection(null);
                const i = self.find(id) orelse return error.Protocol;
                if (self.objects[i].kind != .offer) return error.Protocol;
                return self.onSelection(i);
            },
            op.device.ev_finished => return error.Io,
            op.device.ev_primary_selection => {
                const id = try r.getU32();
                if (id == 0) return;
                const i = self.find(id) orelse return error.Protocol;
                if (self.objects[i].kind != .offer) return error.Protocol;
                if (id != self.sel_offer) try self.destroyOffer(i);
            },
            else => return error.Protocol,
        }
    }

    fn onSelection(self: *Client, idx: ?usize) HandleError!void {
        // Older offers (the previous selection, orphans) are no longer needed.
        const keep_seq: u32 = if (idx) |i| self.objects[i].seq else self.offer_seq +% 1;
        for (&self.objects, 0..) |*o, i| {
            if (o.live and o.kind == .offer and (idx == null or i != idx.?) and o.seq < keep_seq) try self.destroyOffer(i);
        }
        self.sel_gen = 0;
        // Any new selection (also ours, a stale one, a clear) ends the reads of the old one (gate
        // P3 r2 C2-1).
        self.dropStaleReads();
        const own_alive = self.source != 0;
        const i = idx orelse {
            self.sel_offer = 0;
            if (self.echo_pending and own_alive) return; // stale: ours replaced it
            self.push(.selection_cleared);
            return;
        };
        const o = &self.objects[i];
        self.sel_offer = o.id;
        if (own_alive and o.marker) {
            self.echo_pending = false;
            return;
        }
        if (self.echo_pending and own_alive) return; // stale: sent before our set_selection
        self.gen_counter +%= 1;
        if (self.gen_counter == 0) self.gen_counter = 1;
        self.sel_gen = self.gen_counter;
        self.push(.{ .selection = .{ .id = self.sel_gen, .has_text = o.text_mask != 0, .secret_hint = o.hint, .has_image = o.image_mask != 0 } });
    }

    fn onSource(self: *Client, i: usize, opcode: u16, r: *Reader) (HandleError || error{Truncated})!void {
        const id = self.objects[i].id;
        switch (opcode) {
            op.source.ev_send => {
                const mime = (try r.getString()) orelse return error.Protocol;
                const fd = self.wire.takeFd() orelse return error.Protocol;
                const text = self.source_text orelse {
                    closeFd(fd);
                    return;
                };
                const is_text = if (self.source_image) std.mem.eql(u8, mime, png_mime) else for (offer_mimes) |t| {
                    if (std.mem.eql(u8, mime, t)) break true;
                } else false;
                const j = self.freeSlot() orelse {
                    closeFd(fd);
                    return;
                };
                if (id != self.source or !is_text) {
                    closeFd(fd);
                    return;
                }
                setNonBlockCloexec(fd) catch {
                    closeFd(fd);
                    return;
                };
                text.refs += 1;
                j.* = .{ .state = .writing, .fd = fd, .text = text, .deadline = self.nowMs() + write_deadline_ms };
                self.runWrite(j);
            },
            op.source.ev_cancelled => {
                try self.destroyClientObject(id, op.source.req_destroy);
                if (id == self.source) {
                    self.source = 0;
                    self.echo_pending = false;
                    if (self.source_text) |t| t.unref(self.gpa);
                    self.source_text = null;
                    self.push(.source_cancelled);
                }
            },
            else => return error.Protocol,
        }
    }

    fn runRead(self: *Client, j: *Job) void {
        while (true) {
            if (self.room() < event_reserve) return;
            if (j.buf.items.len > j.limit) return self.finishRead(j, false);
            const want = @min(read_chunk, j.limit + 1 - j.buf.items.len);
            j.buf.ensureUnusedCapacity(self.gpa, want) catch return self.finishRead(j, false);
            const dst = j.buf.unusedCapacitySlice()[0..want];
            const rc = linux.read(j.fd, dst.ptr, dst.len);
            switch (sysErr(rc)) {
                .SUCCESS => {
                    if (rc == 0) return self.finishRead(j, true);
                    j.buf.items.len += rc;
                },
                .INTR => continue,
                .AGAIN => return,
                else => return self.finishRead(j, false),
            }
        }
    }

    fn finishRead(self: *Client, j: *Job, ok: bool) void {
        closeFd(j.fd);
        j.fd = -1;
        const id = j.id;
        const hint = j.hint;
        const j_image = j.image;
        var data: ?[]const u8 = null;
        if (ok and j.buf.items.len > 0) {
            j.state = .done;
            j.delivered = false;
            data = j.buf.items;
        } else {
            if (ok) data = "";
            self.freeJob(j);
        }
        if (j_image) |mime| {
            self.push(.{ .image = .{ .id = id, .data = data, .mime = mime } });
        } else self.push(if (hint) .{ .hint = .{ .id = id, .data = data } } else .{ .text = .{ .id = id, .data = data } });
    }

    fn runWrite(self: *Client, j: *Job) void {
        const text = j.text.?.bytes;
        while (j.off < text.len) {
            const rest = text[j.off..];
            const rc = if (j.use_write)
                linux.write(j.fd, rest.ptr, rest.len)
            else
                linux.sendto(j.fd, rest.ptr, rest.len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
            switch (sysErr(rc)) {
                .SUCCESS => {
                    if (rc == 0) break;
                    j.off += rc;
                },
                .INTR => continue,
                .AGAIN => return,
                .NOTSOCK => j.use_write = true,
                else => break, // EPIPE etc.: the reader is gone
            }
        }
        self.freeJob(j);
    }
};

// ---------------------------------------------------------------------------------------------
// Test helper

/// A non-blocking stream socket pair (CLOEXEC); [0] for the client, [1] for the fake.
fn newSocketPair() ![2]posix.fd_t {
    var fds: [2]i32 = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, socket_protocol, &fds);
    if (sysErr(rc) != .SUCCESS) return error.SocketPair;
    return fds;
}

/// Test helper playing the compositor on the server end of a socket pair. Pump it with
/// `serve()`; it never blocks. Globals: 1 = wl_seat, 2 = zwlr_data_control_manager_v1 (if
/// `wlr`), 3 = ext_data_control_manager_v1 (if `ext`). Like KWin/wlroots it sends the current
/// selection when the data device is created, sends `cancelled` to the replaced client source
/// before announcing a new selection, and announces the client's own selection back to it.
/// Client violations are returned as `error.ClientViolation` (reason in `violation`).
pub const FakeCompositor = struct {
    gpa: Allocator,
    wire: Wire = .{},
    opts: Options,
    objects: [max_objects]FObj = [_]FObj{.{}} ** max_objects,
    next_server_id: u32 = server_id_start,
    serial: u32 = 0,
    device: u32 = 0,
    /// Client source holding the selection (0 = none or foreign).
    client_source: u32 = 0,
    foreign_mimes: []const []const u8 = &.{},
    foreign_contents: []const []const u8 = &.{},
    writers: [max_writers]FWriter = [_]FWriter{.{}} ** max_writers,
    /// Manager interface the client bound.
    bound_manager: ?[]const u8 = null,
    /// Mime of the last `receive` request.
    received_mime: [max_mime_len]u8 = undefined,
    received_len: usize = 0,
    receives: u32 = 0,
    offer_destroys: u32 = 0,
    source_destroys: u32 = 0,
    eof: bool = false,
    violation: ?[]const u8 = null,
    /// Foreign sources hang: they keep the pipe write ends open and write nothing.
    hang: bool = false,
    hung: [max_hung]posix.fd_t = undefined,
    n_hung: usize = 0,

    pub const Options = struct { ext: bool = true, wlr: bool = false };

    const max_writers = 8;
    const max_mime_len = 128;
    const max_hung = 16;
    /// The globals: their names and versions.
    const global = struct {
        const seat = 1;
        const wlr = 2;
        const ext = 3;
        const seat_version = 7;
        const wlr_version = 2;
        const ext_version = 1;
    };
    /// The code and message `protocolError` sends.
    const error_code = 1;
    const error_message = "fake protocol error";

    const FObj = struct {
        live: bool = false,
        id: u32 = 0,
        kind: Kind = .registry,
        /// Sources: offered mimes (owned).
        mimes: std.ArrayList([]u8) = .empty,
        /// Offers: backed by foreign content (else by `source`).
        foreign: bool = false,
        source: u32 = 0,
    };
    const FWriter = struct { fd: posix.fd_t = -1, data: []const u8 = "", off: usize = 0 };

    /// A non-blocking CLOEXEC stream socket pair: [0] for the Client, [1] for the fake.
    pub fn socketPair() ![2]posix.fd_t {
        return newSocketPair();
    }

    /// Takes ownership of the server end `sock`.
    pub fn init(gpa: Allocator, sock: posix.fd_t, opts: Options) FakeCompositor {
        return .{ .gpa = gpa, .wire = .{ .fd = sock }, .opts = opts };
    }

    pub fn deinit(self: *FakeCompositor) void {
        for (self.hung[0..self.n_hung]) |fd| closeFd(fd);
        self.wire.close();
        for (&self.objects) |*o| self.freeObj(o);
        for (&self.writers) |*w| closeFd(w.fd);
    }

    fn freeObj(self: *FakeCompositor, o: *FObj) void {
        for (o.mimes.items) |m| self.gpa.free(m);
        o.mimes.deinit(self.gpa);
        o.* = .{};
    }

    fn violate(self: *FakeCompositor, what: []const u8) error{ClientViolation} {
        self.violation = what;
        return error.ClientViolation;
    }

    fn find(self: *FakeCompositor, id: u32) ?*FObj {
        if (id == 0) return null;
        for (&self.objects) |*o| if (o.live and o.id == id) return o;
        return null;
    }

    fn add(self: *FakeCompositor, id: u32, kind: Kind) !*FObj {
        if (self.find(id) != null) return self.violate("id in use");
        for (&self.objects) |*o| if (!o.live) {
            o.* = .{ .live = true, .id = id, .kind = kind };
            return o;
        };
        return self.violate("too many objects");
    }

    fn emit(self: *FakeCompositor, m: *Msg, fd: ?posix.fd_t) !void {
        self.wire.queue(m.bytes() orelse return error.Io, fd) catch return error.Io;
    }

    fn deleteId(self: *FakeCompositor, id: u32) !void {
        var m = Msg.init(display_id, op.display.ev_delete_id);
        m.putU32(id);
        try self.emit(&m, null);
    }

    /// Reads and handles every complete request, advances content writes, flushes.
    pub fn serve(self: *FakeCompositor) !void {
        if (self.wire.fd < 0) return;
        while (true) {
            switch (self.wire.recv(in_buf_len)) {
                .data => {},
                .again => break,
                .eof => {
                    self.eof = true;
                    break;
                },
                .err, .fds => return error.Io,
            }
            var pos: usize = 0;
            while (true) {
                const h = (peekHeader(self.wire.in_buf[pos..self.wire.in_len]) catch return self.violate("bad header")) orelse break;
                if (self.wire.in_len - pos < h.size) break;
                var r = Reader{ .data = self.wire.in_buf[pos + header_len .. pos + h.size] };
                pos += h.size;
                self.handle(h.id, h.opcode, &r) catch |err| switch (err) {
                    error.Truncated => return self.violate("truncated request"),
                    else => |e| return e,
                };
            }
            self.wire.consume(pos);
        }
        self.pumpWriters();
        self.wire.flush() catch return error.Io;
    }

    fn pumpWriters(self: *FakeCompositor) void {
        for (&self.writers) |*w| {
            if (w.fd < 0) continue;
            while (w.off < w.data.len) {
                const rc = linux.write(w.fd, w.data[w.off..].ptr, w.data.len - w.off);
                switch (sysErr(rc)) {
                    .SUCCESS => w.off += rc,
                    .INTR => continue,
                    .AGAIN => break,
                    else => w.off = w.data.len,
                }
            }
            if (w.off >= w.data.len) {
                closeFd(w.fd);
                w.* = .{};
            }
        }
    }

    fn handle(self: *FakeCompositor, id: u32, opcode: u16, r: *Reader) !void {
        if (id == display_id) {
            const new_id = try r.getU32();
            switch (opcode) {
                op.display.req_sync => {
                    var m = Msg.init(new_id, op.callback.ev_done);
                    self.serial += 1;
                    m.putU32(self.serial);
                    try self.emit(&m, null);
                    try self.deleteId(new_id);
                },
                op.display.req_get_registry => {
                    _ = try self.add(new_id, .registry);
                    try self.announceGlobal(new_id, global.seat, seat_iface, global.seat_version);
                    if (self.opts.wlr) try self.announceGlobal(new_id, global.wlr, wlr_manager_iface, global.wlr_version);
                    if (self.opts.ext) try self.announceGlobal(new_id, global.ext, ext_manager_iface, global.ext_version);
                },
                else => return self.violate("display opcode"),
            }
            return;
        }
        const o = self.find(id) orelse return self.violate("unknown object");
        switch (o.kind) {
            .registry => {
                if (opcode != op.registry.req_bind) return self.violate("registry opcode");
                const name = try r.getU32();
                const iface = (try r.getString()) orelse return self.violate("null interface");
                const version = try r.getU32();
                const new_id = try r.getU32();
                if (version != bind_version) return self.violate("bind version");
                if (name == global.seat and std.mem.eql(u8, iface, seat_iface)) {
                    _ = try self.add(new_id, .seat);
                } else if ((name == global.wlr and self.opts.wlr and std.mem.eql(u8, iface, wlr_manager_iface)) or
                    (name == global.ext and self.opts.ext and std.mem.eql(u8, iface, ext_manager_iface)))
                {
                    self.bound_manager = if (name == global.wlr) wlr_manager_iface else ext_manager_iface;
                    _ = try self.add(new_id, .manager);
                } else return self.violate("bad bind");
            },
            .seat => {},
            .manager => switch (opcode) {
                op.manager.req_create_data_source => _ = try self.add(try r.getU32(), .source),
                op.manager.req_get_data_device => {
                    const new_id = try r.getU32();
                    const seat = self.find(try r.getU32()) orelse return self.violate("no seat");
                    if (seat.kind != .seat) return self.violate("not a seat");
                    _ = try self.add(new_id, .device);
                    self.device = new_id;
                    try self.announce();
                },
                op.manager.req_destroy => try self.removeClientObj(o),
                else => return self.violate("manager opcode"),
            },
            .device => switch (opcode) {
                op.device.req_set_selection => {
                    const src_id = try r.getU32();
                    if (src_id == 0) return self.clear();
                    const src = self.find(src_id) orelse return self.violate("unknown source");
                    if (src.kind != .source) return self.violate("not a source");
                    if (self.client_source != 0 and self.client_source != src_id) try self.cancelSource();
                    self.client_source = src_id;
                    try self.announce();
                },
                op.device.req_destroy => {
                    self.device = 0;
                    try self.removeClientObj(o);
                },
                op.device.req_set_primary_selection => _ = try r.getU32(),
                else => return self.violate("device opcode"),
            },
            .source => switch (opcode) {
                op.source.req_offer => {
                    const mime = (try r.getString()) orelse return self.violate("null mime");
                    try o.mimes.append(self.gpa, try self.gpa.dupe(u8, mime));
                },
                op.source.req_destroy => {
                    self.source_destroys += 1;
                    const was_selection = o.id == self.client_source;
                    try self.removeClientObj(o);
                    if (was_selection) {
                        self.client_source = 0;
                        try self.sendSelection(0);
                    }
                },
                else => return self.violate("source opcode"),
            },
            .offer => switch (opcode) {
                op.offer.req_receive => {
                    const mime = (try r.getString()) orelse return self.violate("null mime");
                    const fd = self.wire.takeFd() orelse return self.violate("receive without fd");
                    self.receives += 1;
                    self.received_len = @min(mime.len, self.received_mime.len);
                    @memcpy(self.received_mime[0..self.received_len], mime[0..self.received_len]);
                    if (o.foreign and self.hang) {
                        // A source that never writes nor closes its pipe (a hung app).
                        if (self.n_hung < self.hung.len) {
                            self.hung[self.n_hung] = fd;
                            self.n_hung += 1;
                        } else closeFd(fd);
                    } else if (o.foreign) {
                        const idx = for (self.foreign_mimes, 0..) |m, k| {
                            if (std.mem.eql(u8, m, mime)) break k;
                        } else null;
                        const k = idx orelse {
                            closeFd(fd);
                            return;
                        };
                        for (&self.writers) |*w| {
                            if (w.fd < 0) {
                                w.* = .{ .fd = fd, .data = self.foreign_contents[k] };
                                break;
                            }
                        } else closeFd(fd);
                        self.pumpWriters();
                    } else if (self.find(o.source)) |src| {
                        var m = Msg.init(src.id, op.source.ev_send);
                        m.putString(mime);
                        try self.emit(&m, fd);
                    } else closeFd(fd);
                },
                op.offer.req_destroy => {
                    self.offer_destroys += 1;
                    self.freeObj(o);
                },
                else => return self.violate("offer opcode"),
            },
            .callback => return self.violate("request on callback"),
        }
    }

    fn removeClientObj(self: *FakeCompositor, o: *FObj) !void {
        const id = o.id;
        self.freeObj(o);
        try self.deleteId(id);
    }

    fn announceGlobal(self: *FakeCompositor, registry: u32, name: u32, iface: []const u8, version: u32) !void {
        var m = Msg.init(registry, op.registry.ev_global);
        m.putU32(name);
        m.putString(iface);
        m.putU32(version);
        try self.emit(&m, null);
    }

    /// Sends the current selection (client source, foreign or none) to the device.
    fn announce(self: *FakeCompositor) !void {
        if (self.device == 0) return;
        if (self.client_source != 0) {
            const src = self.find(self.client_source) orelse return self.sendSelection(0);
            const id = try self.newOffer(src.mimes.items, false);
            self.find(id).?.source = src.id;
            return self.sendSelection(id);
        }
        if (self.foreign_mimes.len > 0) {
            const id = try self.newOffer(self.foreign_mimes, true);
            return self.sendSelection(id);
        }
        try self.sendSelection(0);
    }

    fn newOffer(self: *FakeCompositor, mimes: anytype, foreign: bool) !u32 {
        const id = self.next_server_id;
        self.next_server_id += 1;
        const o = try self.add(id, .offer);
        o.foreign = foreign;
        var m = Msg.init(self.device, op.device.ev_data_offer);
        m.putU32(id);
        try self.emit(&m, null);
        for (mimes) |mime| {
            m = Msg.init(id, op.offer.ev_offer);
            m.putString(mime);
            try self.emit(&m, null);
        }
        return id;
    }

    fn sendSelection(self: *FakeCompositor, offer_id: u32) !void {
        if (self.device == 0) return;
        var m = Msg.init(self.device, op.device.ev_selection);
        m.putU32(offer_id);
        try self.emit(&m, null);
        self.wire.flush() catch return error.Io;
    }

    /// Another app copied: `contents[i]` is served for `mimes[i]` (borrowed, keep them alive).
    pub fn setSelection(self: *FakeCompositor, mimes: []const []const u8, contents: []const []const u8) !void {
        std.debug.assert(mimes.len == contents.len);
        if (self.client_source != 0) try self.cancelSource();
        self.foreign_mimes = mimes;
        self.foreign_contents = contents;
        try self.announce();
    }

    /// Another app set the primary selection (the client must destroy that offer).
    pub fn setPrimary(self: *FakeCompositor, mimes: []const []const u8) !void {
        const id = try self.newOffer(mimes, true);
        var m = Msg.init(self.device, op.device.ev_primary_selection);
        m.putU32(id);
        try self.emit(&m, null);
        self.wire.flush() catch return error.Io;
    }

    /// Asks the client's selection source for `mime`; returns the (non-blocking) read end.
    pub fn requestSend(self: *FakeCompositor, mime: []const u8) !posix.fd_t {
        const src = self.client_source;
        if (src == 0) return error.NoClientSource;
        var fds: [2]i32 = undefined;
        if (sysErr(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.Pipe;
        var m = Msg.init(src, op.source.ev_send);
        m.putString(mime);
        self.emit(&m, fds[1]) catch |e| {
            closeFd(fds[0]);
            return e;
        };
        self.wire.flush() catch return error.Io;
        return fds[0];
    }

    /// Sends `cancelled` to the client's selection source.
    pub fn cancelSource(self: *FakeCompositor) !void {
        if (self.client_source == 0) return;
        var m = Msg.init(self.client_source, op.source.ev_cancelled);
        try self.emit(&m, null);
        self.client_source = 0;
        self.wire.flush() catch return error.Io;
    }

    /// The selection is cleared (the client's source, if any, is cancelled first).
    pub fn clear(self: *FakeCompositor) !void {
        try self.cancelSource();
        self.foreign_mimes = &.{};
        self.foreign_contents = &.{};
        try self.sendSelection(0);
    }

    /// Sends wl_display.error and closes the connection.
    pub fn protocolError(self: *FakeCompositor) !void {
        var m = Msg.init(display_id, op.display.ev_error);
        m.putU32(display_id);
        m.putU32(error_code);
        m.putString(error_message);
        try self.emit(&m, null);
        self.wire.flush() catch return error.Io;
        self.disconnect();
    }

    pub fn disconnect(self: *FakeCompositor) void {
        self.wire.close();
    }

    /// Mimes the client's selection source offered (empty if none).
    pub fn clientMimes(self: *FakeCompositor) []const []u8 {
        const src = self.find(self.client_source) orelse return &.{};
        return src.mimes.items;
    }

    pub fn receivedMime(self: *const FakeCompositor) []const u8 {
        return self.received_mime[0..self.received_len];
    }
};

// ---------------------------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn w32(comptime v: u32) [4]u8 {
    return std.mem.toBytes(v);
}

fn hdr(comptime id: u32, comptime size: u16, comptime opcode: u16) [8]u8 {
    return w32(id) ++ w32((@as(u32, size) << 16) | opcode);
}

fn wstr(comptime s: []const u8) [4 + (s.len + 1 + 3) / 4 * 4]u8 {
    var out = [_]u8{0} ** (4 + (s.len + 1 + 3) / 4 * 4);
    @memcpy(out[0..4], &w32(s.len + 1));
    @memcpy(out[4..][0..s.len], s);
    return out;
}

/// An event message with the size computed from `args`.
fn evm(comptime id: u32, comptime opcode: u16, comptime args: anytype) [8 + args.len]u8 {
    var out: [8 + args.len]u8 = undefined;
    @memcpy(out[0..8], &hdr(id, 8 + args.len, opcode));
    @memcpy(out[8..], args[0..]);
    return out;
}

/// The client's startup output: get_registry(2), sync(3).
const golden_startup = hdr(1, 12, 1) ++ w32(2) ++ hdr(1, 12, 0) ++ w32(3);
/// The server's answer: seat (name 1), ext manager (name 3), done, delete_id(3).
const startup_events = evm(2, 0, w32(1) ++ wstr("wl_seat") ++ w32(7)) ++
    evm(2, 0, w32(3) ++ wstr(ext_manager_iface) ++ w32(1)) ++
    evm(3, 0, w32(77)) ++ evm(1, 1, w32(3));
/// The client's binds: seat -> 4, manager -> 5, get_data_device(6, seat 4).
const golden_binds = hdr(2, 32, 0) ++ w32(1) ++ wstr("wl_seat") ++ w32(1) ++ w32(4) ++
    hdr(2, 52, 0) ++ w32(3) ++ wstr("ext_data_control_manager_v1") ++ w32(1) ++ w32(5) ++
    hdr(5, 16, 1) ++ w32(6) ++ w32(4);
const offer_a: u32 = 0xff00_0000;
const offer_b: u32 = 0xff00_0001;

/// A Client on one end of a socket pair, the test on the other (raw bytes).
const RawPair = struct {
    c: Client,
    peer: posix.fd_t,

    fn init(self: *RawPair) !void {
        const sp = try FakeCompositor.socketPair();
        self.* = .{ .c = Client.init(testing.allocator), .peer = sp[1] };
        self.c.nonce = 0xabc;
        try self.c.connectFd(sp[0]);
    }
    fn deinit(self: *RawPair) void {
        self.c.deinit();
        closeFd(self.peer);
    }
    fn feed(self: *RawPair, bytes: []const u8) !void {
        try sendFds(self.peer, bytes, &.{});
    }
    /// Reads what the client wrote; received fds go to `fds_out` (count in the result).
    fn output(self: *RawPair, buf: []u8, fds_out: []posix.fd_t) !struct { bytes: []u8, nfds: usize } {
        var len: usize = 0;
        var nfds: usize = 0;
        while (true) {
            var w = Wire{ .fd = self.peer };
            switch (w.recv(in_buf_len)) {
                .data => |n| {
                    if (len + n > buf.len) return error.TooMuch;
                    @memcpy(buf[len..][0..n], w.in_buf[0..n]);
                    len += n;
                    for (w.in_fds[0..w.in_fd_count]) |f| {
                        fds_out[nfds] = f;
                        nfds += 1;
                    }
                },
                .again => break,
                else => return error.Io,
            }
        }
        return .{ .bytes = buf[0..len], .nfds = nfds };
    }
    fn expectOutput(self: *RawPair, expected: []const u8) !void {
        var buf: [4096]u8 = undefined;
        var fds: [8]posix.fd_t = undefined;
        const out = try self.output(&buf, &fds);
        for (fds[0..out.nfds]) |f| closeFd(f);
        try testing.expectEqualSlices(u8, expected, out.bytes);
        try testing.expectEqual(@as(usize, 0), out.nfds);
    }
    /// Startup handshake up to `.ready` (client output drained).
    fn ready(self: *RawPair) !void {
        try self.expectOutput(&golden_startup);
        try self.feed(&startup_events);
        self.c.dispatch();
        try self.expectOutput(&golden_binds);
        try testing.expectEqual(@as(?Event, .ready), self.c.nextEvent());
    }
    fn events(self: *RawPair, out: []Event) usize {
        self.c.dispatch();
        var n: usize = 0;
        while (self.c.nextEvent()) |e| {
            if (n < out.len) out[n] = e;
            n += 1;
        }
        return n;
    }
};

fn sendFds(sock: posix.fd_t, bytes: []const u8, fds: []const posix.fd_t) !void {
    var cbuf: [cmsg_hdr_len + 4 * max_fds]u8 align(@alignOf(usize)) = undefined;
    const clen = if (fds.len > 0) buildRights(&cbuf, fds) else 0;
    const iov = [1]posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const msg = linux.msghdr_const{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = if (clen > 0) &cbuf else null, .controllen = clen, .flags = 0 };
    if (linux.sendmsg(sock, &msg, linux.MSG.NOSIGNAL) != bytes.len) return error.Io;
}

/// One non-blocking read (error.WouldBlock instead of hanging when nothing was written).
fn readNow(fd: posix.fd_t, buf: []u8) ![]u8 {
    const rc = linux.read(fd, buf.ptr, buf.len);
    if (sysErr(rc) != .SUCCESS) return error.WouldBlock;
    return buf[0..rc];
}

fn expectEventTags(expected: []const std.meta.Tag(Event), got: []const Event) !void {
    var tags: [64]std.meta.Tag(Event) = undefined;
    for (got, 0..) |e, i| tags[i] = e;
    try testing.expectEqualSlices(std.meta.Tag(Event), expected, tags[0..got.len]);
}

/// Foreign selection `offer_a` with the given mimes.
fn selectionBytes(comptime id: u32, comptime mimes: []const []const u8) []const u8 {
    return comptime blk: {
        var b: []const u8 = &evm(6, 0, w32(id));
        for (mimes) |m| b = b ++ &evm(id, 0, wstr(m));
        b = b ++ &evm(6, 1, w32(id));
        break :blk b;
    };
}

test "golden: connect sends get_registry(2) then sync(3)" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.expectOutput(&golden_startup);
}

test "golden: binds (untyped new_id) and get_data_device after the sync callback; ready" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.expectOutput(&golden_startup);
    // Globals alone do not bind: we wait for the roundtrip.
    try p.feed(startup_events[0 .. startup_events.len - 24]);
    var evs: [8]Event = undefined;
    try testing.expectEqual(@as(usize, 0), p.events(&evs));
    try p.expectOutput("");
    try p.feed(startup_events[startup_events.len - 24 ..]);
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(@as(Event, .ready), evs[0]);
    try p.expectOutput(&golden_binds);
    try testing.expect(p.c.bound == .ext);
    // The callback id 3 was freed by delete_id: the next new object reuses it.
    try testing.expectEqual(@as(?usize, null), p.c.find(3));
}

test "golden: zwlr fallback binds the wlr manager; ext preferred when both exist" {
    {
        var p: RawPair = undefined;
        try p.init();
        defer p.deinit();
        try p.expectOutput(&golden_startup);
        try p.feed(&(evm(2, 0, w32(1) ++ wstr("wl_seat") ++ w32(9)) ++ evm(2, 0, w32(2) ++ wstr(wlr_manager_iface) ++ w32(2)) ++ evm(3, 0, w32(0))));
        var evs: [4]Event = undefined;
        try testing.expectEqual(@as(usize, 1), p.events(&evs));
        try p.expectOutput(&(hdr(2, 32, 0) ++ w32(1) ++ wstr("wl_seat") ++ w32(1) ++ w32(4) ++
            hdr(2, 56, 0) ++ w32(2) ++ wstr(wlr_manager_iface) ++ w32(1) ++ w32(5) ++
            hdr(5, 16, 1) ++ w32(6) ++ w32(4)));
        try testing.expect(p.c.bound == .wlr);
    }
    {
        var p: RawPair = undefined;
        try p.init();
        defer p.deinit();
        try p.expectOutput(&golden_startup);
        try p.feed(&(evm(2, 0, w32(2) ++ wstr(wlr_manager_iface) ++ w32(2)) ++ startup_events));
        var evs: [4]Event = undefined;
        try testing.expectEqual(@as(usize, 1), p.events(&evs));
        try p.expectOutput(&golden_binds);
    }
}

test "parse: data_offer + offer + selection -> .selection with has_text and secret_hint" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.feed(selectionBytes(offer_a, &.{ "text/plain", hint_mime }));
    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(Event{ .selection = .{ .id = 1, .has_text = true, .secret_hint = true } }, evs[0]);
    try p.feed(selectionBytes(offer_b, &.{"image/png"}));
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(Event{ .selection = .{ .id = 2, .has_text = false, .secret_hint = false, .has_image = true } }, evs[0]);
    // The replaced offer was destroyed.
    try p.expectOutput(&(hdr(offer_a, 8, 1)));
    try testing.expectError(error.StaleSelection, p.c.readText(1));
    try testing.expectError(error.NoText, p.c.readText(2));
    try testing.expectError(error.NoHint, p.c.readHint(2));
}

test "golden: receive(mime, fd) picks the preferred text mime and sends the pipe write end" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.feed(selectionBytes(offer_a, &.{ "TEXT", "text/plain", "UTF8_STRING", "STRING" }));
    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try p.c.readText(1);
    var buf: [256]u8 = undefined;
    var fds: [8]posix.fd_t = undefined;
    const out = try p.output(&buf, &fds);
    try testing.expectEqualSlices(u8, &(hdr(offer_a, 24, 0) ++ wstr("UTF8_STRING")), out.bytes);
    try testing.expectEqual(@as(usize, 1), out.nfds);
    // It is the write end of the pipe the client reads: write the text, close, dispatch.
    try testing.expectEqual(@as(usize, 5), linux.write(fds[0], "hello", 5));
    closeFd(fds[0]);
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(@as(u32, 1), evs[0].text.id);
    try testing.expectEqualStrings("hello", evs[0].text.data.?);

    // text/plain;charset=utf-8 wins when offered.
    try p.feed(selectionBytes(offer_b, &.{ "STRING", "text/plain;charset=utf-8" }));
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    _ = try p.output(&buf, &fds); // destroy of offer_a
    try p.c.readText(2);
    const out2 = try p.output(&buf, &fds);
    defer closeFd(fds[0]);
    try testing.expectEqualSlices(u8, &(hdr(offer_b, 40, 0) ++ wstr("text/plain;charset=utf-8")), out2.bytes);
    try testing.expectEqual(@as(usize, 1), out2.nfds);
}

test "golden: setText -> create_data_source, offers, set_selection; replacing destroys the old source" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.c.setText("hi");
    const marker = marker_prefix ++ "0000000000000abc-1";
    try p.expectOutput(&(hdr(5, 12, 0) ++ w32(3) ++
        hdr(3, 40, 0) ++ wstr("text/plain;charset=utf-8") ++
        hdr(3, 24, 0) ++ wstr("text/plain") ++
        hdr(3, 24, 0) ++ wstr("UTF8_STRING") ++
        hdr(3, 20, 0) ++ wstr("STRING") ++
        hdr(3, 20, 0) ++ wstr("TEXT") ++
        hdr(3, 64, 0) ++ wstr(marker) ++
        hdr(6, 12, 0) ++ w32(3)));
    try p.c.setText("again");
    var buf: [1024]u8 = undefined;
    var fds: [8]posix.fd_t = undefined;
    const out = try p.output(&buf, &fds);
    try testing.expectEqualSlices(u8, &(hdr(5, 12, 0) ++ w32(7)), out.bytes[0..12]);
    try testing.expectEqualSlices(u8, &(hdr(6, 12, 0) ++ w32(7) ++ hdr(3, 8, 1)), out.bytes[out.bytes.len - 20 ..]);
    try testing.expect(std.mem.indexOf(u8, out.bytes, marker_prefix ++ "0000000000000abc-2") != null);
    // Old source 3 is a zombie: its id is not reused until delete_id.
    try testing.expect(p.c.objects[p.c.find(3).?].zombie);
    try p.feed(&evm(1, 1, w32(3)));
    var evs: [2]Event = undefined;
    _ = p.events(&evs);
    try testing.expectEqual(@as(?usize, null), p.c.find(3));
}

test "parse: send(mime, fd) on our source writes the text; other mimes get an empty pipe" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.c.setText("clip text");
    var buf: [1024]u8 = undefined;
    var fds: [8]posix.fd_t = undefined;
    _ = try p.output(&buf, &fds);
    var pipe: [2]i32 = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer closeFd(pipe[0]);
    try sendFds(p.peer, &evm(3, 0, wstr("UTF8_STRING")), &.{pipe[1]});
    closeFd(pipe[1]);
    var evs: [2]Event = undefined;
    try testing.expectEqual(@as(usize, 0), p.events(&evs));
    var rbuf: [64]u8 = undefined;
    const got = try readNow(pipe[0], &rbuf);
    try testing.expectEqualStrings("clip text", got);
    try testing.expectEqual(@as(usize, 0), (try readNow(pipe[0], &rbuf)).len); // closed by the client

    var pipe2: [2]i32 = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe2(&pipe2, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer closeFd(pipe2[0]);
    try sendFds(p.peer, &evm(3, 0, wstr("image/png")), &.{pipe2[1]});
    closeFd(pipe2[1]);
    _ = p.events(&evs);
    try testing.expectEqual(@as(usize, 0), (try readNow(pipe2[0], &rbuf)).len);
}

test "parse: cancelled -> .source_cancelled and the source is destroyed" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.c.setText("x");
    var buf: [1024]u8 = undefined;
    var fds: [8]posix.fd_t = undefined;
    _ = try p.output(&buf, &fds);
    try p.feed(&evm(3, 1, ""));
    var evs: [2]Event = undefined;
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(@as(Event, .source_cancelled), evs[0]);
    try p.expectOutput(&hdr(3, 8, 1));
    try testing.expectEqual(@as(u32, 0), p.c.source);
    // A send to the zombie source: the fd is closed, nothing written.
    var pipe: [2]i32 = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer closeFd(pipe[0]);
    try sendFds(p.peer, &evm(3, 0, wstr("TEXT")), &.{pipe[1]});
    closeFd(pipe[1]);
    try testing.expectEqual(@as(usize, 0), p.events(&evs));
    var rbuf: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), (try readNow(pipe[0], &rbuf)).len);
    try testing.expectEqual(@as(usize, 0), p.c.wire.in_fd_count);
}

test "parse: wl_display.error -> closed(protocol_error) with code and message" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.feed(&evm(1, 0, w32(6) ++ w32(1) ++ wstr("used source")));
    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(Event{ .closed = .protocol_error }, evs[0]);
    try testing.expectEqual(@as(u32, 1), p.c.error_code);
    try testing.expectEqual(@as(u32, 6), p.c.error_object);
    try testing.expectEqualStrings("used source", p.c.errorMessage());
    var pfd: [4]posix.pollfd = undefined;
    try testing.expectEqual(@as(usize, 0), p.c.pollFds(&pfd));
    try testing.expectError(error.Closed, p.c.setText("x"));
}

test "parse: selection(null) -> selection_cleared, the old offer destroyed" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.feed(selectionBytes(offer_a, &.{"text/plain"}));
    var evs: [4]Event = undefined;
    _ = p.events(&evs);
    try p.feed(&evm(6, 1, w32(0)));
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(@as(Event, .selection_cleared), evs[0]);
    try p.expectOutput(&hdr(offer_a, 8, 1));
    try testing.expectError(error.StaleSelection, p.c.readText(1));
}

test "parse: primary_selection offers are destroyed and never reported" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.feed(&(evm(6, 0, w32(offer_a)) ++ evm(offer_a, 0, wstr("text/plain")) ++ evm(6, 3, w32(offer_a)) ++ evm(6, 3, w32(0))));
    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 0), p.events(&evs));
    try p.expectOutput(&hdr(offer_a, 8, 1));
    try testing.expectEqual(@as(?usize, null), p.c.find(offer_a));
}

test "parse: device finished -> closed(io_error)" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.feed(&evm(6, 2, ""));
    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(Event{ .closed = .io_error }, evs[0]);
}

test "parse: no data control global -> closed(no_data_control); no seat too" {
    inline for (.{
        evm(2, 0, w32(1) ++ wstr("wl_seat") ++ w32(7)) ++ evm(3, 0, w32(0)),
        evm(2, 0, w32(3) ++ wstr(ext_manager_iface) ++ w32(1)) ++ evm(3, 0, w32(0)),
    }) |bytes| {
        var p: RawPair = undefined;
        try p.init();
        defer p.deinit();
        try p.expectOutput(&golden_startup);
        try p.feed(&bytes);
        var evs: [4]Event = undefined;
        try testing.expectEqual(@as(usize, 1), p.events(&evs));
        try testing.expectEqual(Event{ .closed = .no_data_control }, evs[0]);
    }
}

test "split reads: one byte at a time gives the same events as one read" {
    const bytes = comptime (&startup_events ++ selectionBytes(offer_a, &.{ "text/plain", hint_mime }) ++ &evm(6, 1, w32(0)));
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.expectOutput(&golden_startup);
    var got: [8]Event = undefined;
    var n: usize = 0;
    for (0..bytes.len) |i| {
        try p.feed(bytes[i .. i + 1]);
        n += p.events(got[n..]);
    }
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqual(@as(Event, .ready), got[0]);
    try testing.expectEqual(Event{ .selection = .{ .id = 1, .has_text = true, .secret_hint = true } }, got[1]);
    try testing.expectEqual(@as(Event, .selection_cleared), got[2]);
}

test "many messages per read: a burst of selections is parsed completely" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    // 100 selections (offer + mime + selection each) in one write.
    var buf: [100 * 48]u8 = undefined;
    var len: usize = 0;
    for (0..100) |k| {
        const id: u32 = offer_a + @as(u32, @intCast(k));
        var m = Msg.init(6, 0);
        m.putU32(id);
        @memcpy(buf[len..][0..12], m.bytes().?);
        len += 12;
        m = Msg.init(id, 0);
        m.putString("TEXT");
        @memcpy(buf[len..][0..m.bytes().?.len], m.bytes().?);
        len += m.bytes().?.len;
        m = Msg.init(6, 1);
        m.putU32(id);
        @memcpy(buf[len..][0..12], m.bytes().?);
        len += 12;
    }
    try p.feed(buf[0..len]);
    var count: usize = 0;
    var last: u32 = 0;
    var rounds: usize = 0;
    while (count < 100 and rounds < 50) : (rounds += 1) {
        p.c.dispatch();
        while (p.c.nextEvent()) |e| {
            count += 1;
            last = e.selection.id;
        }
        var out: [4096]u8 = undefined;
        var fds: [8]posix.fd_t = undefined;
        _ = try p.output(&out, &fds);
    }
    try testing.expectEqual(@as(usize, 100), count);
    try testing.expectEqual(@as(u32, 100), last);
    // Only the current offer is kept.
    var offers: usize = 0;
    for (p.c.objects) |o| offers += @intFromBool(o.live and o.kind == .offer);
    try testing.expectEqual(@as(usize, 1), offers);
}

fn expectClosedBy(bytes: []const u8, reason: CloseReason) !void {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.feed(bytes);
    var evs: [4]Event = undefined;
    const n = p.events(&evs);
    try testing.expect(n >= 1);
    try testing.expectEqual(Event{ .closed = reason }, evs[n - 1]);
}

test "malformed: size < 8, size not a multiple of 4, size > max -> closed(protocol_error)" {
    try expectClosedBy(&(w32(6) ++ w32((4 << 16) | 1)), .protocol_error);
    try expectClosedBy(&(w32(6) ++ w32((14 << 16) | 1) ++ w32(0) ++ w32(0)), .protocol_error);
    try expectClosedBy(&(w32(6) ++ w32((4100 << 16) | 1)), .protocol_error);
}

test "malformed: bad arguments -> closed(protocol_error)" {
    // Truncated string (length past the message).
    try expectClosedBy(&(evm(6, 0, w32(offer_a)) ++ evm(offer_a, 0, w32(40) ++ w32(0))), .protocol_error);
    // String without its NUL.
    try expectClosedBy(&(evm(6, 0, w32(offer_a)) ++ evm(offer_a, 0, w32(4) ++ "TEXT".*)), .protocol_error);
    // Missing argument.
    try expectClosedBy(&evm(6, 1, ""), .protocol_error);
    // Unknown opcode on a known object.
    try expectClosedBy(&evm(6, 9, ""), .protocol_error);
    // data_offer with a client-range id, or an id in use.
    try expectClosedBy(&evm(6, 0, w32(50)), .protocol_error);
    try expectClosedBy(&(evm(6, 0, w32(offer_a)) ++ evm(6, 0, w32(offer_a))), .protocol_error);
    // selection naming an unknown offer, or a non-offer.
    try expectClosedBy(&evm(6, 1, w32(offer_b)), .protocol_error);
    try expectClosedBy(&evm(6, 1, w32(4)), .protocol_error);
}

test "malformed: events for unknown objects are skipped by size" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.feed(comptime (&(evm(0x1234, 5, w32(1) ++ w32(2)) ++ evm(0xff00_0099, 0, wstr("TEXT"))) ++ selectionBytes(offer_a, &.{"TEXT"})));
    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(std.meta.Tag(Event).selection, std.meta.activeTag(evs[0]));
}

test "EOF -> closed(no_compositor)" {
    var p: RawPair = undefined;
    try p.init();
    defer p.c.deinit();
    try p.ready();
    closeFd(p.peer);
    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(Event{ .closed = .no_compositor }, evs[0]);
    try testing.expectEqual(@as(?Event, null), p.c.nextEvent());
}

test "echo: a foreign selection sent before our set_selection was processed is not reported" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.c.setText("mine");
    var buf: [1024]u8 = undefined;
    var fds: [8]posix.fd_t = undefined;
    _ = try p.output(&buf, &fds);
    const marker = marker_prefix ++ "0000000000000abc-1";
    // In flight: a foreign selection, then the echo of ours.
    try p.feed(comptime (selectionBytes(offer_a, &.{"TEXT"}) ++ selectionBytes(offer_b, &.{ "text/plain", marker })));
    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 0), p.events(&evs));
    try testing.expect(!p.c.echo_pending);
    // After the echo, a foreign selection is reported again (source cancelled first).
    try p.feed(comptime (&evm(3, 1, "") ++ selectionBytes(offer_b + 1, &.{"TEXT"})));
    try testing.expectEqual(@as(usize, 2), p.events(&evs));
    try expectEventTags(&.{ .source_cancelled, .selection }, evs[0..2]);
}

test "echo: an offer listing an old marker or arriving after cancel is foreign" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.c.setText("one");
    try p.c.setText("two");
    var buf: [2048]u8 = undefined;
    var fds: [8]posix.fd_t = undefined;
    _ = try p.output(&buf, &fds);
    // Echo of the current source (marker -2) is ours.
    try p.feed(selectionBytes(offer_a, &.{ "TEXT", marker_prefix ++ "0000000000000abc-2" }));
    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 0), p.events(&evs));
    // An offer with the stale marker -1 (e.g. a clipboard manager's copy) is foreign.
    try p.feed(selectionBytes(offer_b, &.{ "TEXT", marker_prefix ++ "0000000000000abc-1" }));
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(std.meta.Tag(Event).selection, std.meta.activeTag(evs[0]));
}

test "socketPath: runtime dir + name, absolute name, default, errors" {
    var buf: [108]u8 = undefined;
    try testing.expectEqualStrings("/run/user/1/wayland-1", try socketPath(&buf, "wayland-1", "/run/user/1"));
    try testing.expectEqual(@as(u8, 0), buf[21]);
    try testing.expectEqualStrings("/tmp/w", try socketPath(&buf, "/tmp/w", null));
    try testing.expectEqualStrings("/r/wayland-0", try socketPath(&buf, null, "/r"));
    try testing.expectError(error.NoRuntimeDir, socketPath(&buf, "wayland-0", null));
    try testing.expectError(error.NameTooLong, socketPath(&buf, "x" ** 120, "/r"));
}

// ---- full flows against FakeCompositor ----

const Flow = struct {
    c: Client,
    f: FakeCompositor,
    seen: [256]std.meta.Tag(Event) = undefined,
    n_seen: usize = 0,

    fn init(self: *Flow, opts: FakeCompositor.Options) !void {
        const sp = try FakeCompositor.socketPair();
        self.* = .{ .c = Client.init(testing.allocator), .f = FakeCompositor.init(testing.allocator, sp[1], opts) };
        try self.c.connectFd(sp[0]);
    }
    fn deinit(self: *Flow) void {
        self.c.deinit();
        self.f.deinit();
    }
    /// Pumps both sides until an event with `tag` arrives (other events are logged in `seen`).
    fn waitFor(self: *Flow, tag: std.meta.Tag(Event)) !Event {
        for (0..20000) |_| {
            try self.f.serve();
            self.c.dispatch();
            while (self.c.nextEvent()) |e| {
                if (self.n_seen < self.seen.len) {
                    self.seen[self.n_seen] = e;
                    self.n_seen += 1;
                }
                if (e == tag) return e;
            }
        }
        return error.Timeout;
    }
    /// Pumps a few rounds and returns the tags of the events seen.
    fn settle(self: *Flow) ![]const std.meta.Tag(Event) {
        const start = self.n_seen;
        for (0..20) |_| {
            try self.f.serve();
            self.c.dispatch();
            while (self.c.nextEvent()) |e| {
                if (self.n_seen == self.seen.len) return error.TooManyEvents;
                self.seen[self.n_seen] = e;
                self.n_seen += 1;
            }
        }
        return self.seen[start..self.n_seen];
    }
    /// Reads `fd` to EOF while pumping.
    fn readAll(self: *Flow, fd: posix.fd_t, out: *std.ArrayList(u8)) !void {
        defer closeFd(fd);
        for (0..20000) |_| {
            try self.f.serve();
            self.c.dispatch();
            var buf: [65536]u8 = undefined;
            const rc = linux.read(fd, &buf, buf.len);
            switch (sysErr(rc)) {
                .SUCCESS => {
                    if (rc == 0) return;
                    try out.appendSlice(testing.allocator, buf[0..rc]);
                },
                .AGAIN => {},
                else => return error.Io,
            }
        }
        return error.Timeout;
    }
};

test "flow: ready, foreign selection -> .selection -> readText -> .text; readHint" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    _ = try fl.waitFor(.ready);
    // Empty clipboard at startup.
    _ = try fl.waitFor(.selection_cleared);
    try fl.f.setSelection(&.{ "text/plain;charset=utf-8", hint_mime, "TEXT" }, &.{ "pässword", "secret", "wrong" });
    const sel = (try fl.waitFor(.selection)).selection;
    try testing.expect(sel.has_text and sel.secret_hint);
    try fl.c.readHint(sel.id);
    const h = (try fl.waitFor(.hint)).hint;
    try testing.expectEqual(sel.id, h.id);
    try testing.expectEqualStrings("secret", h.data.?);
    try fl.c.readText(sel.id);
    const t = (try fl.waitFor(.text)).text;
    try testing.expectEqualStrings("pässword", t.data.?);
    try testing.expectEqualStrings("text/plain;charset=utf-8", fl.f.receivedMime());
}

test "flow: large content across many pipe reads; exactly max_text; too big -> null" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    _ = try fl.waitFor(.ready);
    const big = try testing.allocator.alloc(u8, max_text + 1);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 12));
    inline for (.{ 300_000, max_text }) |len| {
        try fl.f.setSelection(&.{"UTF8_STRING"}, &.{big[0..len]});
        const sel = (try fl.waitFor(.selection)).selection;
        try fl.c.readText(sel.id);
        const t = (try fl.waitFor(.text)).text;
        try testing.expectEqual(@as(usize, len), t.data.?.len);
        try testing.expect(std.mem.eql(u8, big[0..len], t.data.?));
    }
    try fl.f.setSelection(&.{"UTF8_STRING"}, &.{big});
    const sel = (try fl.waitFor(.selection)).selection;
    try fl.c.readText(sel.id);
    const t = (try fl.waitFor(.text)).text;
    try testing.expectEqual(@as(?[]const u8, null), t.data);
}

test "flow: setText -> compositor requests send -> exact text; own selection not reported" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    _ = try fl.waitFor(.ready);
    try fl.c.setText("from the other machine ✓");
    const before = fl.n_seen;
    _ = try fl.settle();
    // Nothing is reported: the startup selection(null) was sent before the compositor
    // processed our set_selection (stale, suppressed) and our echo is ours.
    try testing.expectEqual(before, fl.n_seen);
    // The compositor saw our mimes and announced our selection back: not reported.
    const mimes = fl.f.clientMimes();
    try testing.expectEqual(@as(usize, 6), mimes.len);
    for (offer_mimes, 0..) |m, i| try testing.expectEqualStrings(m, mimes[i]);
    try testing.expect(std.mem.startsWith(u8, mimes[5], marker_prefix));
    inline for (.{ "text/plain;charset=utf-8", "TEXT" }) |mime| {
        const fd = try fl.f.requestSend(mime);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try fl.readAll(fd, &out);
        try testing.expectEqualStrings("from the other machine ✓", out.items);
    }
    // A large text is written across many non-blocking writes.
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'z');
    big[big.len - 1] = '!';
    try fl.c.setText(big);
    _ = try fl.settle();
    const fd = try fl.f.requestSend("UTF8_STRING");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try fl.readAll(fd, &out);
    try testing.expect(std.mem.eql(u8, big, out.items));
    try testing.expectEqual(@as(u32, 1), fl.f.source_destroys); // the first source was replaced
}

test "flow: source_cancelled when another app copies; then that selection is reported" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    _ = try fl.waitFor(.ready);
    try fl.c.setText("ours");
    _ = try fl.settle();
    try fl.f.setSelection(&.{"text/plain"}, &.{"theirs"});
    _ = try fl.waitFor(.source_cancelled);
    const sel = (try fl.waitFor(.selection)).selection;
    try fl.c.readText(sel.id);
    try testing.expectEqualStrings("theirs", (try fl.waitFor(.text)).text.data.?);
    try testing.expectEqual(@as(u32, 1), fl.f.source_destroys);
}

test "flow: selection_cleared; cancelSource; missing manager; protocol error; disconnect" {
    {
        var fl: Flow = undefined;
        try fl.init(.{});
        defer fl.deinit();
        _ = try fl.waitFor(.ready);
        try fl.f.setSelection(&.{"TEXT"}, &.{"x"});
        _ = try fl.waitFor(.selection);
        try fl.f.clear();
        _ = try fl.waitFor(.selection_cleared);
        try fl.c.setText("y");
        _ = try fl.settle();
        try fl.f.cancelSource();
        _ = try fl.waitFor(.source_cancelled);
        try testing.expectEqual(@as(u32, 0), fl.c.source);
    }
    {
        var fl: Flow = undefined;
        try fl.init(.{ .ext = false });
        defer fl.deinit();
        try testing.expectEqual(Event{ .closed = .no_data_control }, try fl.waitFor(.closed));
    }
    {
        var fl: Flow = undefined;
        try fl.init(.{ .ext = false, .wlr = true });
        defer fl.deinit();
        _ = try fl.waitFor(.ready);
        _ = try fl.settle();
        try testing.expectEqualStrings(wlr_manager_iface, fl.f.bound_manager.?);
        try fl.f.protocolError();
        try testing.expectEqual(Event{ .closed = .protocol_error }, try fl.waitFor(.closed));
        try testing.expectEqualStrings("fake protocol error", fl.c.errorMessage());
    }
    {
        var fl: Flow = undefined;
        try fl.init(.{ .ext = true, .wlr = true });
        defer fl.deinit();
        _ = try fl.waitFor(.ready);
        _ = try fl.settle();
        try testing.expectEqualStrings(ext_manager_iface, fl.f.bound_manager.?);
        fl.f.disconnect();
        try testing.expectEqual(Event{ .closed = .no_compositor }, try fl.waitFor(.closed));
    }
}

test "flow: primary selection offers are destroyed, not reported" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    _ = try fl.waitFor(.ready);
    _ = try fl.settle();
    try fl.f.setPrimary(&.{"TEXT"});
    const tags = try fl.settle();
    try testing.expectEqual(@as(usize, 0), tags.len);
    try testing.expectEqual(@as(u32, 1), fl.f.offer_destroys);
}

test "transfers: busy beyond max_pipes, stale ids, setText before ready / too big" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    try testing.expectError(error.NotReady, fl.c.setText("x"));
    _ = try fl.waitFor(.ready);
    const huge = try testing.allocator.alloc(u8, max_text + 1);
    defer testing.allocator.free(huge);
    try testing.expectError(error.TooBig, fl.c.setText(huge));
    try fl.f.setSelection(&.{"TEXT"}, &.{"abc"});
    const sel = (try fl.waitFor(.selection)).selection;
    for (0..max_pipes) |_| try fl.c.readText(sel.id);
    try testing.expectError(error.Busy, fl.c.readText(sel.id));
    var pfd: [8]posix.pollfd = undefined;
    try testing.expectEqual(@as(usize, 1 + max_pipes), fl.c.pollFds(&pfd));
    try testing.expectEqual(@as(i16, linux.POLL.IN), pfd[1].events);
    for (0..max_pipes) |_| try testing.expectEqualStrings("abc", (try fl.waitFor(.text)).text.data.?);
    // Delivered results are freed at the next dispatch: all slots are usable again.
    fl.c.dispatch();
    for (0..max_pipes) |_| try fl.c.readText(sel.id);
    for (0..max_pipes) |_| try testing.expectEqualStrings("abc", (try fl.waitFor(.text)).text.data.?);
    try testing.expectError(error.StaleSelection, fl.c.readText(sel.id + 1));
    try testing.expectError(error.StaleSelection, fl.c.readText(0));
}

fn countFds() !usize {
    var dir = try std.fs.openDirAbsolute("/proc/self/fd", .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next()) |_| n += 1;
    return n;
}

test "fds: no leaks across a full flow (reads, writes, cancel, close)" {
    const before = try countFds();
    {
        var fl: Flow = undefined;
        try fl.init(.{});
        defer fl.deinit();
        _ = try fl.waitFor(.ready);
        try fl.f.setSelection(&.{ "TEXT", hint_mime }, &.{ "a", "secret" });
        const sel = (try fl.waitFor(.selection)).selection;
        try fl.c.readText(sel.id);
        try fl.c.readHint(sel.id);
        _ = try fl.waitFor(.text);
        _ = try fl.waitFor(.hint);
        try fl.c.setText("b");
        _ = try fl.settle();
        const fd = try fl.f.requestSend("TEXT");
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try fl.readAll(fd, &out);
        // A read in progress when the connection dies is aborted.
        try fl.f.setSelection(&.{"TEXT"}, &.{"c"});
        const sel2 = (try fl.waitFor(.selection)).selection;
        try fl.c.readText(sel2.id);
        fl.f.disconnect();
        _ = try fl.waitFor(.closed);
        // The aborted read's pipe is closed at once (not only at deinit).
        for (fl.c.jobs) |j| try testing.expectEqual(@as(posix.fd_t, -1), j.fd);
    }
    {
        // deinit while transfers are pending.
        var fl: Flow = undefined;
        try fl.init(.{});
        defer fl.deinit();
        _ = try fl.waitFor(.ready);
        try fl.f.setSelection(&.{"TEXT"}, &.{"a"});
        const sel = (try fl.waitFor(.selection)).selection;
        try fl.c.readText(sel.id);
        try fl.c.setText("zz");
    }
    try testing.expectEqual(before, try countFds());
}

test "connect: no compositor -> error and closed(no_compositor)" {
    var c = Client.init(testing.allocator);
    defer c.deinit();
    // An fd that cannot be configured: closed(io_error).
    try testing.expectError(error.Closed, c.connectFd(-1));
    try testing.expectEqual(@as(?Event, .{ .closed = .io_error }), c.nextEvent());
    var c2 = Client.init(testing.allocator);
    defer c2.deinit();
    try testing.expectEqual(error.NoCompositor, c2.connectFailed());
    try testing.expectEqual(@as(?Event, .{ .closed = .no_compositor }), c2.nextEvent());
}

test "malformed: send without an fd -> closed(protocol_error)" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    try p.c.setText("x");
    var buf: [1024]u8 = undefined;
    var fds: [8]posix.fd_t = undefined;
    _ = try p.output(&buf, &fds);
    try p.feed(&evm(3, 0, wstr("TEXT")));
    var evs: [2]Event = undefined;
    try testing.expectEqual(@as(usize, 1), p.events(&evs));
    try testing.expectEqual(Event{ .closed = .protocol_error }, evs[0]);
}

test "pollFds: a write blocked on a full pipe is polled for POLLOUT and finishes later" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.ready();
    const big = try testing.allocator.alloc(u8, 300_000);
    defer testing.allocator.free(big);
    @memset(big, 'q');
    try p.c.setText(big);
    var buf: [1024]u8 = undefined;
    var fds: [8]posix.fd_t = undefined;
    _ = try p.output(&buf, &fds);
    var pipe: [2]i32 = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer closeFd(pipe[0]);
    try sendFds(p.peer, &evm(3, 0, wstr("text/plain")), &.{pipe[1]});
    closeFd(pipe[1]);
    var evs: [2]Event = undefined;
    _ = p.events(&evs);
    var pfd: [4]posix.pollfd = undefined;
    try testing.expectEqual(@as(usize, 2), p.c.pollFds(&pfd));
    try testing.expectEqual(@as(i16, linux.POLL.OUT), pfd[1].events);
    // Received fds are CLOEXEC from recvmsg on (MSG_CMSG_CLOEXEC): one waiting in the queue.
    var pipe2: [2]i32 = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe2(&pipe2, .{}));
    defer closeFd(pipe2[0]);
    try sendFds(p.peer, evm(3, 0, wstr("text/plain"))[0..8], &.{pipe2[1]});
    closeFd(pipe2[1]);
    _ = p.events(&evs);
    try testing.expectEqual(@as(usize, 1), p.c.wire.in_fd_count);
    try testing.expect(linux.fcntl(p.c.wire.in_fds[0], posix.F.GETFD, 0) & linux.FD_CLOEXEC != 0);
    var total: usize = 0;
    var rbuf: [65536]u8 = undefined;
    for (0..1000) |_| {
        const rc = linux.read(pipe[0], &rbuf, rbuf.len);
        if (sysErr(rc) == .SUCCESS) {
            if (rc == 0) break;
            total += rc;
        }
        _ = p.events(&evs);
    }
    try testing.expectEqual(big.len, total);
    try testing.expectEqual(@as(usize, 1), p.c.pollFds(&pfd));
}

test "transfers (gate P3 C-1): a source that never closes its pipe does not hold a slot: a new selection drops old reads, a deadline ends the rest" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    _ = try fl.waitFor(.ready);
    fl.c.fake_now = 1000;
    fl.f.hang = true;
    // Five copies in a hung app: each new selection drops the read of the one before.
    var last: u32 = 0;
    for (0..5) |i| {
        var nb: [8]u8 = undefined;
        try fl.f.setSelection(&.{"TEXT"}, &.{std.fmt.bufPrint(&nb, "t{d}", .{i}) catch unreachable});
        last = (try fl.waitFor(.selection)).selection.id;
        try fl.c.readText(last);
    }
    try testing.expectEqual(@as(u64, 0), fl.c.busy);
    // The same selection read max_pipes times: full; past the deadline the slots come back.
    for (0..max_pipes - 1) |_| try fl.c.readText(last);
    try testing.expectError(error.Busy, fl.c.readText(last));
    try testing.expectEqual(@as(u64, 1), fl.c.busy);
    fl.c.fake_now = 1000 + text_deadline_ms;
    fl.c.expire();
    try testing.expectEqual(@as(u64, max_pipes), fl.c.expired);
    for (0..max_pipes) |_| try testing.expect((try fl.waitFor(.text)).text.data == null);
    try fl.c.readText(last);
    // A hint read gets 2 s.
    fl.f.hang = false;
    try fl.f.setSelection(&.{ "TEXT", hint_mime }, &.{ "x", "secret" });
    const s2 = (try fl.waitFor(.selection)).selection;
    fl.f.hang = true;
    try fl.f.setSelection(&.{ "TEXT", hint_mime }, &.{ "y", "secret" });
    const s3 = (try fl.waitFor(.selection)).selection;
    _ = s2;
    try fl.c.readHint(s3.id);
    fl.c.fake_now = 1000 + text_deadline_ms + hint_deadline_ms;
    fl.c.expire();
    try testing.expect((try fl.waitFor(.hint)).hint.data == null);
}

test "images: an image offer is read as image/png first; setImage offers image/png and serves it" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    _ = try fl.waitFor(.ready);
    try fl.f.setSelection(&.{ "image/bmp", "image/png" }, &.{ "BMDATA", "PNGDATA" });
    const sel = (try fl.waitFor(.selection)).selection;
    try testing.expect(sel.has_image and !sel.has_text);
    try testing.expectError(error.NoText, fl.c.readText(sel.id));
    try fl.c.readImage(sel.id);
    const im = (try fl.waitFor(.image)).image;
    try testing.expectEqualStrings("PNGDATA", im.data.?);
    try testing.expectEqualStrings("image/png", im.mime);
    try testing.expectEqualStrings("image/png", fl.f.receivedMime());
    // BMP only.
    try fl.f.setSelection(&.{"image/bmp"}, &.{"BMDATA"});
    const s2 = (try fl.waitFor(.selection)).selection;
    try fl.c.readImage(s2.id);
    const im2 = (try fl.waitFor(.image)).image;
    try testing.expectEqualStrings("BMDATA", im2.data.?);
    try testing.expectEqualStrings("image/bmp", im2.mime);
    // Text only: no image.
    try fl.f.setSelection(&.{"TEXT"}, &.{"x"});
    const s3 = (try fl.waitFor(.selection)).selection;
    try testing.expectError(error.NoImage, fl.c.readImage(s3.id));
    // Our image: offered as image/png (+ the marker), served on request.
    try fl.c.setImage("\x89PNGfake");
    _ = try fl.settle();
    const mimes = fl.f.clientMimes();
    try testing.expectEqualStrings("image/png", mimes[0]);
    try testing.expectEqual(@as(usize, 2), mimes.len);
    const fd = try fl.f.requestSend("image/png");
    defer posix.close(fd);
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        _ = try fl.settle();
        const k = posix.read(fd, buf[n..]) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => return e,
        };
        if (k == 0) break;
        n += k;
    }
    try testing.expectEqualStrings("\x89PNGfake", buf[0..n]);
    // Text is not served from an image source: the pipe closes empty.
    const fd2 = try fl.f.requestSend("text/plain");
    defer posix.close(fd2);
    var got: usize = 0;
    var rounds: usize = 0;
    while (rounds < 100) : (rounds += 1) {
        _ = try fl.settle();
        const k = posix.read(fd2, buf[0..]) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => return e,
        };
        if (k == 0) break;
        got += k;
    }
    try testing.expectEqual(@as(usize, 0), got);
}

test "transfers (gate P3 r2 C2-1): our own new selection also ends the reads of the old one" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    _ = try fl.waitFor(.ready);
    fl.f.hang = true;
    try fl.f.setSelection(&.{"TEXT"}, &.{"old"});
    const s = (try fl.waitFor(.selection)).selection;
    try fl.c.readText(s.id);
    var reading: usize = 0;
    for (fl.c.jobs) |j| reading += @intFromBool(j.state == .reading);
    try testing.expectEqual(@as(usize, 1), reading);
    try fl.c.setText("ours");
    _ = try fl.settle();
    reading = 0;
    for (fl.c.jobs) |j| reading += @intFromBool(j.state == .reading);
    try testing.expectEqual(@as(usize, 0), reading);
}

test "images (gate P3 r3 G3-C1): many image reads in a row free their slots; text reads and pastes still work" {
    var fl: Flow = undefined;
    try fl.init(.{});
    defer fl.deinit();
    _ = try fl.waitFor(.ready);
    for (0..max_pipes + 3) |i| {
        var nb: [16]u8 = undefined;
        try fl.f.setSelection(&.{"image/png"}, &.{std.fmt.bufPrint(&nb, "PNG{d}", .{i}) catch unreachable});
        const s = (try fl.waitFor(.selection)).selection;
        try fl.c.readImage(s.id);
        _ = (try fl.waitFor(.image)).image;
    }
    try testing.expectEqual(@as(u64, 0), fl.c.busy);
    try fl.f.setSelection(&.{"TEXT"}, &.{"after"});
    const s = (try fl.waitFor(.selection)).selection;
    try fl.c.readText(s.id);
    try testing.expectEqualStrings("after", (try fl.waitFor(.text)).text.data.?);
    // Our own source can still serve a paste (it needs a free slot).
    try fl.c.setText("ours");
    _ = try fl.settle();
    const fd = try fl.f.requestSend("text/plain");
    defer posix.close(fd);
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        _ = try fl.settle();
        const k = posix.read(fd, buf[n..]) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => return e,
        };
        if (k == 0) break;
        n += k;
    }
    try testing.expectEqualStrings("ours", buf[0..n]);
}
