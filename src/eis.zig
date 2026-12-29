// SPDX-License-Identifier: GPL-3.0-or-later
//! Receiver-side client of the libei / EIS wire protocol ("ei" protocol). Pure Zig, no libc.
//!
//! The InputCapture portal's ConnectToEIS hands us a Unix stream socket to the compositor's EIS
//! implementation (KWin 6.8: libeis). On it we are a *receiver* context: the compositor creates a
//! seat, we bind it, it creates a "capture pointer" device (ei_pointer + ei_button + ei_scroll)
//! and a "capture keyboard" device (ei_keyboard, XKB keymap fd), and on portal activation it calls
//! eis_device_start_emulating(dev, activation_id) and sends the captured input as events.
//!
//! Protocol source: libei 1.6.0, proto/protocol.xml. Interfaces and versions this client speaks:
//! ei_handshake v1, ei_connection v1, ei_callback v1, ei_pingpong v1, ei_seat v2, ei_device v3,
//! ei_pointer v1, ei_scroll v1, ei_button v1, ei_keyboard v1. ei_pointer_absolute, ei_touchscreen
//! and ei_text are deliberately not announced and never bound (KWin would otherwise create its
//! absolute device). Opcodes are assigned by proto/ei-scanner as `len(interface.requests)`
//! (resp. `len(interface.events)`) at parse time, i.e. the position of the request (event) within
//! its interface in document order, from 0; requests and events have separate ranges. Every
//! message has a `since` version; the generated dispatcher (src/ei-proto.c.tmpl) rejects a message
//! whose `since` exceeds the object's version. Interface "indices" (used by libeis for the seat
//! capability masks, `bit(EIS_*_INTERFACE_INDEX)`) are the interface positions in protocol.xml.
//!
//! Wire format (doc/protocol/doc/overview.md, types.md): a 16-byte header
//!   [0..8] u64 object id   [8..12] u32 length incl. header   [12..16] u32 opcode
//! then the arguments, all in the EIS implementation's native byte order: u32/i32/f32 4 bytes,
//! u64/new_id/object_id 8 bytes, string = u32 length incl. the NUL (0 = null string) followed by
//! the bytes zero-padded to a multiple of 4, fd = no bytes (passed with SCM_RIGHTS).
//! Client object ids start at 1 (0 is ei_handshake); server ids are >= 0xff00000000000000.
//!
//! Behavior follows the libei client (src/libei*.c) except where marked "Deviation":
//! - Handshake: handshake_version(1), context_type(receiver), name, interface_version for each
//!   interface above (libei order), finish. Deviation: libei waits for the server's
//!   handshake_version event before sending; we queue it in `start()` because v1 is the only
//!   version and every valid server version is >= 1.
//! - On ei_handshake.connection we send ei_connection.sync like libei (the callback is dropped on
//!   ei_callback.done). ei_connection.ping is answered at once with ei_pingpong.done(0).
//! - On ei_seat.done we bind the OR of the advertised masks for ei_pointer, ei_button, ei_scroll
//!   and ei_keyboard only, then emit `.ready` (once, for the first seat).
//! - On ei_device.done of a device with version >= 3 we send ei_device.ready (libei does this when
//!   the DEVICE_ADDED event is released; libeis does not resume a v3 device before it).
//! - Received keymap fds are closed immediately; the keymap is not needed to forward evdev codes.
//!   An fd is kept only until every message starting in the read that delivered it has been
//!   handled (the sender attaches it to the first byte of its message): the fd of a skipped
//!   message is closed then, so it can never be taken for a later message.
//! - `onReadable` reads at most `max_read_per_call` bytes (the socket stays readable for the
//!   rest) and writes the automatic answers (pongs, sync, bind, ready) between reads, so a
//!   flood of pings cannot overflow the output buffer while the peer keeps reading.
//! - Versions: the version of each interface is min(ours, the server's interface_version event).
//!   A server-created object with version 0 or above that is a protocol error (libei:
//!   DISCONNECT_IF_INVALID_VERSION), as is a known event whose `since` exceeds the object version.
//! - Events for unknown or destroyed objects are skipped by length (libei: lookup ENOENT).
//!   Deviation: an unknown opcode on a known object is skipped by length (libei disconnects).
//! - Device state is checked like libei: start_emulating needs a resumed, non-emulating device;
//!   stop_emulating, frame and input events need an emulating device; otherwise protocol error.
//!   Deviation: if a device is paused or destroyed while emulating we emit `.stop_emulating`
//!   (libei emits DEVICE_PAUSED / DEVICE_REMOVED, which this API does not have).
//! - Deviation: ei_seat.capability and ei_device.interface for interfaces we do not use
//!   (pointer_absolute, touchscreen, text, unknown names) are ignored rather than rejected; such
//!   sub-objects are not registered, so their events are skipped as unknown objects.
//! - Deviation: non-finite floats in motion/scroll events are replaced by 0.
//! - Deviation (bounded memory): messages longer than `max_message_len` (libei: 1 MiB), more than
//!   `max_objects` live objects, more than `max_fds` unconsumed fds, or more than
//!   `out_buf_len` unsent bytes end the connection. Lengths that are not a multiple of 4 too.
//! - On a protocol error detected here we send ei_connection.disconnect (best effort), like
//!   ei_disconnect(); on EOF, transport errors or the server's disconnected event we do not.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

/// Size of the message header.
pub const header_len = 16;
/// Byte offsets in the header: object id (u64), length incl. header (u32), opcode (u32).
const header_off = struct {
    const object_id = 0;
    const length = object_id + @sizeOf(u64);
    const opcode = length + @sizeOf(u32);
};
/// Message lengths and padded strings are multiples of this.
const wire_align = 4;
/// Length field of the null string.
const null_string_len: u32 = 0;
/// Raw system calls return -errno in (-errno_max, 0).
const errno_max = 4096;
/// Longest message accepted or produced. The largest real message is a seat or device name.
pub const max_message_len: u32 = 4096;
/// Live protocol objects (connection, callbacks, seats, devices, device sub-interfaces).
pub const max_objects = 64;
/// Received fds waiting for a message that consumes them (only ei_keyboard.keymap does).
pub const max_fds = 8;
/// Longest client name sent in ei_handshake.name (longer names are truncated).
pub const max_name_len = 255;
const in_buf_len = 2 * max_message_len;
/// Bytes read per `onReadable` call.
pub const max_read_per_call = 64 * 1024;
const out_buf_len = 8192;
const event_capacity = 256;
/// Parsing pauses while fewer queue slots than this are free: one message can emit at most one
/// event per live device (seat destroyed while emulating) plus `.ready`.
const event_reserve = max_objects + 2;

/// First id of the server's object id range.
pub const server_id_base: u64 = 0xff00000000000000;

/// ei_handshake.context_type.receiver
pub const context_type_receiver: u32 = 1;
/// The ei_handshake version we support.
pub const handshake_version: u32 = 1;
/// ei_device.device_type.virtual
pub const device_type_virtual: u32 = 1;
/// ei_keyboard.keymap_type.xkb
pub const keymap_type_xkb: u32 = 1;
/// ei_connection.disconnect_reason.disconnected (on purpose)
pub const disconnect_reason_disconnected: u32 = 0;

/// Request opcodes (client to server), per interface.
pub const handshake_req = struct {
    pub const handshake_version: u32 = 0;
    pub const finish: u32 = 1;
    pub const context_type: u32 = 2;
    pub const name: u32 = 3;
    pub const interface_version: u32 = 4;
};
pub const connection_req = struct {
    pub const sync: u32 = 0;
    pub const disconnect: u32 = 1;
};
pub const pingpong_req = struct {
    pub const done: u32 = 0;
};
pub const seat_req = struct {
    pub const release: u32 = 0;
    pub const bind: u32 = 1;
    pub const request_device: u32 = 2;
};
pub const device_req = struct {
    pub const release: u32 = 0;
    pub const start_emulating: u32 = 1;
    pub const stop_emulating: u32 = 2;
    pub const frame: u32 = 3;
    /// Since ei_device version 3.
    pub const ready: u32 = 4;
    pub const ready_since: u32 = 3;
};

/// Event opcodes (server to client), per interface.
pub const handshake_ev = struct {
    pub const handshake_version: u32 = 0;
    pub const interface_version: u32 = 1;
    pub const connection: u32 = 2;
};
pub const connection_ev = struct {
    pub const disconnected: u32 = 0;
    pub const seat: u32 = 1;
    pub const invalid_object: u32 = 2;
    pub const ping: u32 = 3;
};
pub const callback_ev = struct {
    pub const done: u32 = 0;
};
pub const seat_ev = struct {
    pub const destroyed: u32 = 0;
    pub const name: u32 = 1;
    pub const capability: u32 = 2;
    pub const done: u32 = 3;
    pub const device: u32 = 4;
};
pub const device_ev = struct {
    pub const destroyed: u32 = 0;
    pub const name: u32 = 1;
    pub const device_type: u32 = 2;
    pub const dimensions: u32 = 3;
    pub const region: u32 = 4;
    pub const interface: u32 = 5;
    pub const done: u32 = 6;
    pub const resumed: u32 = 7;
    pub const paused: u32 = 8;
    pub const start_emulating: u32 = 9;
    pub const stop_emulating: u32 = 10;
    pub const frame: u32 = 11;
    /// Since ei_device version 2.
    pub const region_mapping_id: u32 = 12;
    pub const region_mapping_id_since: u32 = 2;
};
pub const pointer_ev = struct {
    pub const destroyed: u32 = 0;
    pub const motion_relative: u32 = 1;
};
pub const button_ev = struct {
    pub const destroyed: u32 = 0;
    pub const button: u32 = 1;
};
pub const scroll_ev = struct {
    pub const destroyed: u32 = 0;
    pub const scroll: u32 = 1;
    pub const scroll_discrete: u32 = 2;
    pub const scroll_stop: u32 = 3;
};
pub const keyboard_ev = struct {
    pub const destroyed: u32 = 0;
    pub const keymap: u32 = 1;
    pub const key: u32 = 2;
    pub const modifiers: u32 = 3;
};

/// Seat capability masks as libeis assigns them: bit(interface index in protocol.xml).
/// A client must use the masks from ei_seat.capability; these are for FakeEis and tests.
pub const libeis_cap = struct {
    pub const pointer: u64 = 1 << 6;
    pub const pointer_absolute: u64 = 1 << 7;
    pub const scroll: u64 = 1 << 8;
    pub const button: u64 = 1 << 9;
    pub const keyboard: u64 = 1 << 10;
    pub const touchscreen: u64 = 1 << 11;
    pub const text: u64 = 1 << 12;
};

/// Interface names of protocol.xml.
pub const iface_name = struct {
    pub const handshake = "ei_handshake";
    pub const connection = "ei_connection";
    pub const callback = "ei_callback";
    pub const pingpong = "ei_pingpong";
    pub const seat = "ei_seat";
    pub const device = "ei_device";
    pub const pointer = "ei_pointer";
    pub const pointer_absolute = "ei_pointer_absolute";
    pub const scroll = "ei_scroll";
    pub const button = "ei_button";
    pub const keyboard = "ei_keyboard";
    pub const touchscreen = "ei_touchscreen";
    pub const text = "ei_text";
};

/// The interfaces this client announces (and the only ones it registers objects for).
pub const Interface = enum(u8) { connection, callback, pingpong, seat, device, pointer, scroll, button, keyboard };
const iface_count = @typeInfo(Interface).@"enum".fields.len;

/// Wire names, indexed by `Interface`.
pub const interface_names = [iface_count][]const u8{
    iface_name.connection, iface_name.callback, iface_name.pingpong, iface_name.seat, iface_name.device,
    iface_name.pointer,    iface_name.scroll,   iface_name.button,   iface_name.keyboard,
};
/// Highest version of each interface this client implements (protocol.xml of libei 1.6.0),
/// indexed by `Interface`.
pub const client_versions = [iface_count]u32{ 1, 1, 1, 2, 3, 1, 1, 1, 1 };

fn interfaceFromName(name: []const u8) ?Interface {
    for (interface_names, 0..) |n, i| {
        if (std.mem.eql(u8, n, name)) return @enumFromInt(i);
    }
    return null;
}

/// The version every event exists since, unless it names another `since`.
const event_since_first: u32 = 1;

/// `destroyed(serial)` has the same opcode on all four input sub-interfaces.
const input_ev_destroyed: u32 = pointer_ev.destroyed;
comptime {
    std.debug.assert(button_ev.destroyed == input_ev_destroyed);
    std.debug.assert(scroll_ev.destroyed == input_ev_destroyed);
    std.debug.assert(keyboard_ev.destroyed == input_ev_destroyed);
}

/// ei_device.region(offset_x, offset_y, width, height, scale): four u32, then an f32.
const region_u32_args = 4;
/// ei_keyboard.modifiers(serial, depressed, locked, latched, group): the serial, then four u32.
const modifiers_state_args = 4;
/// callback_data of the ei_pingpong.done we send (libei sends 0 too).
const pong_data: u64 = 0;

/// `since` of a known event, or null for an opcode this client does not know. Event opcodes are
/// dense from 0, so an interface has its last opcode + 1 events; ei_pingpong has none.
fn eventSince(iface: Interface, opcode: u32) ?u32 {
    const count: u32 = switch (iface) {
        .connection => connection_ev.ping + 1,
        .callback => callback_ev.done + 1,
        .pingpong => 0,
        .seat => seat_ev.device + 1,
        .device => device_ev.region_mapping_id + 1,
        .pointer => pointer_ev.motion_relative + 1,
        .scroll => scroll_ev.scroll_stop + 1,
        .button => button_ev.button + 1,
        .keyboard => keyboard_ev.modifiers + 1,
    };
    if (opcode >= count) return null;
    if (iface == .device and opcode == device_ev.region_mapping_id) return device_ev.region_mapping_id_since;
    return event_since_first;
}

pub const Event = union(enum) {
    /// The connection is up and the seat is bound (devices may follow).
    ready,
    /// Per device; the sequence equals the portal activation_id.
    start_emulating: struct { sequence: u32 },
    /// Per device. Also emitted when an emulating device is paused or destroyed.
    stop_emulating,
    motion: struct { dx: f32, dy: f32 },
    /// evdev button code (BTN_LEFT = 0x110).
    button: struct { code: u32, pressed: bool },
    scroll: struct { dx: f32, dy: f32 },
    /// Multiples or fractions of 120 per detent.
    scroll_discrete: struct { dx: i32, dy: i32 },
    /// ei_scroll.scroll_stop with is_cancel == 0: scrolling on the axis stopped (kinetic end).
    scroll_stop: struct { x: bool, y: bool },
    /// ei_scroll.scroll_stop with is_cancel != 0: scrolling on the axis was cancelled.
    scroll_cancel: struct { x: bool, y: bool },
    /// evdev key code (KEY_A = 30).
    key: struct { code: u32, pressed: bool },
    frame: struct { timestamp_us: u64 },
    /// The server ended the connection (disconnected event or EOF or a protocol error). Last event.
    disconnected,
};

/// Why the connection ended (see `Receiver.failure`).
pub const Failure = enum {
    /// The server closed the socket.
    eof,
    /// recvmsg/send failed.
    transport,
    /// ei_connection.disconnected; the reason is in `Receiver.server_reason`.
    server_disconnected,
    /// Header length < 16, > max_message_len or not a multiple of 4.
    bad_length,
    /// Arguments run past the message end, or a string is not NUL-terminated.
    truncated,
    /// Invalid id, duplicate object, wrong device state, invalid value.
    protocol,
    /// Object or event version not allowed by the negotiated interface version.
    version,
    too_many_objects,
    too_many_fds,
    output_overflow,
    event_overflow,
};

const ParseError = error{ Truncated, Protocol, Version, TooManyObjects, OutputOverflow, EventOverflow };

fn failureOf(err: ParseError) Failure {
    return switch (err) {
        error.Truncated => .truncated,
        error.Protocol => .protocol,
        error.Version => .version,
        error.TooManyObjects => .too_many_objects,
        error.OutputOverflow => .output_overflow,
        error.EventOverflow => .event_overflow,
    };
}

fn sysErr(rc: usize) linux.E {
    const signed: isize = @bitCast(rc);
    return if (signed > -errno_max and signed < 0) @enumFromInt(-signed) else .SUCCESS;
}

fn closeFd(fd: posix.fd_t) void {
    if (fd >= 0) _ = linux.close(fd);
}

/// Encodes one message (shared by the client and FakeEis).
pub const Msg = struct {
    buf: [max_message_len]u8 = undefined,
    len: usize = header_len,
    overflow: bool = false,

    pub fn init(id: u64, opcode: u32) Msg {
        var m = Msg{};
        @memcpy(m.buf[header_off.object_id..][0..@sizeOf(u64)], &std.mem.toBytes(id));
        @memcpy(m.buf[header_off.opcode..][0..@sizeOf(u32)], &std.mem.toBytes(opcode));
        return m;
    }

    pub fn putBytes(m: *Msg, b: []const u8) void {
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
    pub fn putI32(m: *Msg, v: i32) void {
        m.putBytes(&std.mem.toBytes(v));
    }
    pub fn putU64(m: *Msg, v: u64) void {
        m.putBytes(&std.mem.toBytes(v));
    }
    pub fn putF32(m: *Msg, v: f32) void {
        m.putBytes(&std.mem.toBytes(v));
    }
    /// Length incl. NUL, the bytes, NUL, zero padding to 4. null encodes as length 0.
    pub fn putString(m: *Msg, s: ?[]const u8) void {
        const str = s orelse return m.putU32(null_string_len);
        if (str.len >= max_message_len) {
            m.overflow = true;
            return;
        }
        const slen: u32 = @intCast(str.len + 1);
        m.putU32(slen);
        m.putBytes(str);
        const zeros = [_]u8{0} ** wire_align;
        const padded = std.mem.alignForward(usize, str.len + 1, wire_align);
        m.putBytes(zeros[0 .. padded - str.len]);
    }
    /// The finished message, or null if it did not fit.
    pub fn bytes(m: *Msg) ?[]const u8 {
        if (m.overflow) return null;
        @memcpy(m.buf[header_off.length..][0..@sizeOf(u32)], &std.mem.toBytes(@as(u32, @intCast(m.len))));
        return m.buf[0..m.len];
    }
};

/// Decodes the arguments of one message; never reads past `data`.
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn take(r: *Reader, n: usize) error{Truncated}![]const u8 {
        if (r.data.len - r.pos < n) return error.Truncated;
        const s = r.data[r.pos..][0..n];
        r.pos += n;
        return s;
    }
    pub fn getU32(r: *Reader) error{Truncated}!u32 {
        return std.mem.bytesToValue(u32, try r.take(@sizeOf(u32)));
    }
    pub fn getI32(r: *Reader) error{Truncated}!i32 {
        return std.mem.bytesToValue(i32, try r.take(@sizeOf(i32)));
    }
    pub fn getU64(r: *Reader) error{Truncated}!u64 {
        return std.mem.bytesToValue(u64, try r.take(@sizeOf(u64)));
    }
    pub fn getF32(r: *Reader) error{Truncated}!f32 {
        return std.mem.bytesToValue(f32, try r.take(@sizeOf(f32)));
    }
    /// The string without its NUL, or null for the null string.
    pub fn getString(r: *Reader) error{Truncated}!?[]const u8 {
        const slen: u64 = try r.getU32();
        if (slen == null_string_len) return null;
        const padded = std.mem.alignForward(u64, slen, wire_align);
        if (r.data.len - r.pos < padded) return error.Truncated;
        const s = r.data[r.pos..][0..@intCast(slen)];
        if (s[s.len - 1] != 0) return error.Truncated;
        r.pos += @intCast(padded);
        return s[0 .. s.len - 1];
    }
};

const Object = struct {
    live: bool = false,
    id: u64 = 0,
    iface: Interface = .connection,
    version: u32 = 0,
    /// Seat of a device, device of a sub-interface, connection of a callback/seat.
    parent: u64 = 0,
    // ei_seat
    seat_done: bool = false,
    cap_pointer: u64 = 0,
    cap_button: u64 = 0,
    cap_scroll: u64 = 0,
    cap_keyboard: u64 = 0,
    // ei_device
    dev_done: bool = false,
    resumed: bool = false,
    emulating: bool = false,
};

/// struct cmsghdr { size_t cmsg_len; int cmsg_level; int cmsg_type; }, then the fds.
const cmsg_level_off = @sizeOf(usize);
const cmsg_type_off = cmsg_level_off + @sizeOf(i32);
const cmsg_hdr_len = std.mem.alignForward(usize, cmsg_type_off + @sizeOf(i32), @sizeOf(usize));
/// Bytes of one fd in an SCM_RIGHTS payload.
const fd_size = @sizeOf(i32);
const scm_rights: i32 = 1;

pub const Receiver = struct {
    sock: posix.fd_t,
    name_buf: [max_name_len]u8 = undefined,
    name_len: usize = 0,
    started: bool = false,
    dead: bool = false,
    /// Why the connection ended, once `.disconnected` has been queued.
    failure: ?Failure = null,
    /// disconnect_reason of ei_connection.disconnected (0 = on purpose), if one arrived.
    server_reason: ?u32 = null,
    in_buf: [in_buf_len]u8 = undefined,
    in_len: usize = 0,
    /// Stream offset of in_buf[0].
    in_base: u64 = 0,
    out_buf: [out_buf_len]u8 = undefined,
    out_len: usize = 0,
    fds: [max_fds]posix.fd_t = undefined,
    /// Stream offset just past the read that delivered each of `fds`.
    fd_end: [max_fds]u64 = undefined,
    fd_count: usize = 0,
    events: [event_capacity]Event = undefined,
    ev_head: usize = 0,
    ev_count: usize = 0,
    objects: [max_objects]Object = [_]Object{.{}} ** max_objects,
    handshake_alive: bool = true,
    /// Version from the server's ei_handshake.handshake_version event (0 = not seen yet).
    server_handshake_version: u32 = 0,
    /// Negotiated versions, indexed by `Interface`.
    versions: [iface_count]u32 = client_versions,
    connection_id: u64 = 0,
    next_id: u64 = 1,
    /// Most recent serial seen in a server event.
    last_serial: u32 = 0,
    ready_emitted: bool = false,

    /// Takes ownership of the (non-blocking) socket fd. `name` is copied (truncated to
    /// `max_name_len` bytes and at the first NUL).
    pub fn init(fd_: posix.fd_t, name: []const u8) Receiver {
        var self = Receiver{ .sock = fd_ };
        const n = std.mem.indexOfScalar(u8, name, 0) orelse name.len;
        self.name_len = @min(n, max_name_len);
        @memcpy(self.name_buf[0..self.name_len], name[0..self.name_len]);
        return self;
    }

    /// Queues the handshake: handshake_version, context_type receiver, name, interface_version
    /// for each interface we use, finish. Call `flush` (or poll for `wantWrite`) afterwards.
    pub fn start(self: *Receiver) !void {
        if (self.dead) return error.Disconnected;
        if (self.started) return error.AlreadyStarted;
        self.started = true;
        self.queueHandshake() catch |err| {
            self.fail(failureOf(err));
            return error.Disconnected;
        };
    }

    fn queueHandshake(self: *Receiver) ParseError!void {
        var m = Msg.init(0, handshake_req.handshake_version);
        m.putU32(handshake_version);
        try self.queue(&m);
        m = Msg.init(0, handshake_req.context_type);
        m.putU32(context_type_receiver);
        try self.queue(&m);
        m = Msg.init(0, handshake_req.name);
        m.putString(self.name_buf[0..self.name_len]);
        try self.queue(&m);
        // libei's order (ei_handshake_initialize), minus the interfaces we do not use.
        const order = [_]Interface{ .connection, .callback, .pingpong, .seat, .device, .pointer, .scroll, .button, .keyboard };
        for (order) |iface| {
            m = Msg.init(0, handshake_req.interface_version);
            m.putString(interface_names[@intFromEnum(iface)]);
            m.putU32(client_versions[@intFromEnum(iface)]);
            try self.queue(&m);
        }
        m = Msg.init(0, handshake_req.finish);
        try self.queue(&m);
    }

    /// The socket to poll, or -1 once the connection has ended (poll ignores negative fds).
    pub fn fd(self: *const Receiver) posix.fd_t {
        return if (self.dead) -1 else self.sock;
    }

    /// True while queued requests wait to be written (poll for POLLOUT, then `flush`).
    pub fn wantWrite(self: *const Receiver) bool {
        return !self.dead and self.out_len > 0;
    }

    /// Writes queued bytes without blocking. A write error ends the connection.
    pub fn flush(self: *Receiver) void {
        if (self.dead) return;
        self.writeOut() catch self.fail(.transport);
    }

    fn writeOut(self: *Receiver) error{Transport}!void {
        var off: usize = 0;
        defer {
            const rest = self.out_len - off;
            std.mem.copyForwards(u8, self.out_buf[0..rest], self.out_buf[off..self.out_len]);
            self.out_len = rest;
        }
        while (off < self.out_len) {
            const rc = linux.sendto(self.sock, self.out_buf[off..].ptr, self.out_len - off, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
            switch (sysErr(rc)) {
                .SUCCESS => off += rc,
                .INTR => continue,
                .AGAIN => return,
                else => return error.Transport,
            }
        }
    }

    /// Reads what is available (at most `max_read_per_call` bytes), parses it, sends the
    /// automatic answers (pingpong, bind, sync, device ready) as they are produced and queues
    /// the events. Errors end the connection with `.disconnected`. Stops early while the event
    /// queue is nearly full or the read budget is used up; `nextEvent` resumes parsing buffered
    /// bytes and the socket stays readable for the rest. Call `flush` after it as well (the
    /// last answers may still be queued when the socket was full).
    pub fn onReadable(self: *Receiver) void {
        var budget: usize = max_read_per_call;
        while (!self.dead) {
            self.parseBuffered();
            if (self.dead) return;
            if (self.out_len > 0) self.writeOut() catch return self.fail(.transport);
            if (self.eventRoom() < event_reserve or budget == 0) return;
            if (self.in_len == self.in_buf.len) return self.fail(.bad_length); // unreachable: a full message fits
            switch (self.readSome(budget)) {
                .data => |n| budget -= n,
                .again => return,
                .eof => return self.fail(.eof),
                .err => return self.fail(.transport),
                .fds => return self.fail(.too_many_fds),
            }
        }
    }

    fn readSome(self: *Receiver, limit: usize) union(enum) { data: usize, again, eof, err, fds } {
        var iov = [1]posix.iovec{.{ .base = self.in_buf[self.in_len..].ptr, .len = @min(self.in_buf.len - self.in_len, limit) }};
        var cbuf: [cmsg_hdr_len + fd_size * max_fds]u8 align(@alignOf(usize)) = undefined;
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
            const r = linux.recvmsg(self.sock, &msg, linux.MSG.CMSG_CLOEXEC | linux.MSG.DONTWAIT);
            switch (sysErr(r)) {
                .SUCCESS => break r,
                .INTR => continue,
                .AGAIN => return .again,
                // A Unix socket closed with unread data reports ECONNRESET: still a close.
                .CONNRESET => return .eof,
                else => return .err,
            }
        };
        var fd_overflow = (msg.flags & linux.MSG.CTRUNC) != 0;
        // Walk the control messages; keep SCM_RIGHTS fds, close the ones we cannot keep.
        var pos: usize = 0;
        const clen = @min(msg.controllen, cbuf.len);
        while (clen - pos >= cmsg_hdr_len) {
            const len = std.mem.bytesToValue(usize, cbuf[pos..][0..@sizeOf(usize)]);
            const level = std.mem.bytesToValue(i32, cbuf[pos + cmsg_level_off ..][0..@sizeOf(i32)]);
            const kind = std.mem.bytesToValue(i32, cbuf[pos + cmsg_type_off ..][0..@sizeOf(i32)]);
            if (len < cmsg_hdr_len or len > clen - pos) break;
            if (level == linux.SOL.SOCKET and kind == scm_rights) {
                var p = pos + cmsg_hdr_len;
                while (pos + len - p >= fd_size) : (p += fd_size) {
                    const new_fd = std.mem.bytesToValue(i32, cbuf[p..][0..fd_size]);
                    if (self.fd_count < max_fds) {
                        self.fds[self.fd_count] = new_fd;
                        self.fd_end[self.fd_count] = self.in_base + self.in_len + rc;
                        self.fd_count += 1;
                    } else {
                        closeFd(new_fd);
                        fd_overflow = true;
                    }
                }
            }
            pos += std.mem.alignForward(usize, len, @sizeOf(usize));
            if (pos > clen) break;
        }
        if (fd_overflow) return .fds;
        if (rc == 0) return .eof;
        self.in_len += rc;
        return .{ .data = rc };
    }

    fn eventRoom(self: *const Receiver) usize {
        return event_capacity - 1 - self.ev_count;
    }

    fn parseBuffered(self: *Receiver) void {
        var pos: usize = 0;
        defer {
            if (!self.dead) {
                const rest = self.in_len - pos;
                std.mem.copyForwards(u8, self.in_buf[0..rest], self.in_buf[pos..self.in_len]);
                self.in_len = rest;
                self.in_base += pos;
            }
        }
        while (!self.dead and self.in_len - pos >= header_len and self.eventRoom() >= event_reserve) {
            const head = self.in_buf[pos..][0..header_len];
            const id = std.mem.bytesToValue(u64, head[header_off.object_id..][0..@sizeOf(u64)]);
            const len = std.mem.bytesToValue(u32, head[header_off.length..][0..@sizeOf(u32)]);
            const opcode = std.mem.bytesToValue(u32, head[header_off.opcode..][0..@sizeOf(u32)]);
            if (len < header_len or len > max_message_len or len % wire_align != 0) return self.fail(.bad_length);
            if (self.in_len - pos < len) return;
            self.dispatch(id, opcode, self.in_buf[pos + header_len .. pos + len]) catch |err| {
                return self.fail(failureOf(err));
            };
            pos += len;
            self.closeFdsBefore(self.in_base + pos);
        }
    }

    /// Closes the held fds whose read ended at or before stream offset `off`: every message
    /// starting in that read has been handled, and none took them.
    fn closeFdsBefore(self: *Receiver, off: u64) void {
        var n: usize = 0;
        while (n < self.fd_count and self.fd_end[n] <= off) : (n += 1) closeFd(self.fds[n]);
        if (n == 0) return;
        const rest = self.fd_count - n;
        std.mem.copyForwards(posix.fd_t, self.fds[0..rest], self.fds[n..self.fd_count]);
        std.mem.copyForwards(u64, self.fd_end[0..rest], self.fd_end[n..self.fd_count]);
        self.fd_count = rest;
    }

    /// The next queued event; `.disconnected` is the last one.
    pub fn nextEvent(self: *Receiver) ?Event {
        if (self.ev_count == 0 and !self.dead) self.parseBuffered();
        if (self.ev_count == 0) return null;
        const ev = self.events[self.ev_head];
        self.ev_head = (self.ev_head + 1) % event_capacity;
        self.ev_count -= 1;
        return ev;
    }

    /// Sends ei_connection.disconnect if connected (best effort) and closes the socket and any
    /// held fds.
    pub fn deinit(self: *Receiver) void {
        if (!self.dead and self.connection_id != 0) {
            var m = Msg.init(self.connection_id, connection_req.disconnect);
            if (self.queue(&m)) |_| {
                self.writeOut() catch {};
            } else |_| {}
        }
        self.dead = true;
        self.closeHeldFds();
        closeFd(self.sock);
        self.sock = -1;
    }

    fn closeHeldFds(self: *Receiver) void {
        for (self.fds[0..self.fd_count]) |f| closeFd(f);
        self.fd_count = 0;
    }

    fn takeFd(self: *Receiver) ?posix.fd_t {
        if (self.fd_count == 0) return null;
        const f = self.fds[0];
        std.mem.copyForwards(posix.fd_t, self.fds[0 .. self.fd_count - 1], self.fds[1..self.fd_count]);
        std.mem.copyForwards(u64, self.fd_end[0 .. self.fd_count - 1], self.fd_end[1..self.fd_count]);
        self.fd_count -= 1;
        return f;
    }

    fn fail(self: *Receiver, reason: Failure) void {
        if (self.dead) return;
        const courtesy = switch (reason) {
            .eof, .transport, .server_disconnected, .output_overflow => false,
            else => true,
        };
        if (courtesy and self.connection_id != 0) {
            var m = Msg.init(self.connection_id, connection_req.disconnect);
            if (self.queue(&m)) |_| {
                self.writeOut() catch {};
            } else |_| {}
        }
        self.dead = true;
        self.failure = reason;
        self.out_len = 0;
        self.in_len = 0;
        self.closeHeldFds();
        // The last queue slot is reserved for this event.
        self.events[(self.ev_head + self.ev_count) % event_capacity] = .disconnected;
        self.ev_count += 1;
    }

    fn push(self: *Receiver, ev: Event) ParseError!void {
        if (self.ev_count >= event_capacity - 1) return error.EventOverflow;
        self.events[(self.ev_head + self.ev_count) % event_capacity] = ev;
        self.ev_count += 1;
    }

    fn queue(self: *Receiver, m: *Msg) ParseError!void {
        const b = m.bytes() orelse return error.OutputOverflow;
        if (self.out_buf.len - self.out_len < b.len) return error.OutputOverflow;
        @memcpy(self.out_buf[self.out_len..][0..b.len], b);
        self.out_len += b.len;
    }

    fn find(self: *const Receiver, id: u64) ?usize {
        for (self.objects, 0..) |o, i| {
            if (o.live and o.id == id) return i;
        }
        return null;
    }

    fn findChild(self: *const Receiver, parent: u64, iface: Interface) ?usize {
        for (self.objects, 0..) |o, i| {
            if (o.live and o.parent == parent and o.iface == iface) return i;
        }
        return null;
    }

    fn addObject(self: *Receiver, id: u64, iface: Interface, version: u32, parent: u64) ParseError!usize {
        if (version == 0 or version > self.versions[@intFromEnum(iface)]) return error.Version;
        if (self.find(id) != null) return error.Protocol;
        for (&self.objects, 0..) |*o, i| {
            if (!o.live) {
                o.* = .{ .live = true, .id = id, .iface = iface, .version = version, .parent = parent };
                return i;
            }
        }
        return error.TooManyObjects;
    }

    fn addServerObject(self: *Receiver, id: u64, iface: Interface, version: u32, parent: u64) ParseError!usize {
        if (id < server_id_base) return error.Protocol;
        return self.addObject(id, iface, version, parent);
    }

    /// Removes an object and everything created through it.
    fn removeTree(self: *Receiver, idx: usize) ParseError!void {
        const obj = self.objects[idx];
        if (obj.iface == .device and obj.emulating) try self.push(.stop_emulating);
        for (&self.objects, 0..) |*o, i| {
            if (i == idx or !o.live or o.parent != obj.id) continue;
            if (o.iface == .device) try self.removeTree(i) else o.live = false;
        }
        self.objects[idx].live = false;
    }

    fn dispatch(self: *Receiver, id: u64, opcode: u32, payload: []const u8) ParseError!void {
        var r = Reader{ .data = payload };
        if (id == 0) {
            // ei_handshake is destroyed by ei_handshake.connection; later messages are skipped.
            if (!self.handshake_alive) return;
            if (opcode > handshake_ev.connection) return; // unknown opcode: skip
            return self.onHandshake(opcode, &r);
        }
        // Unknown or destroyed object: skip the message (libei: lookup_object ENOENT).
        const idx = self.find(id) orelse return;
        const iface = self.objects[idx].iface;
        const since = eventSince(iface, opcode) orelse return; // unknown opcode: skip
        if (self.objects[idx].version < since) return error.Version;
        switch (iface) {
            .connection => try self.onConnection(opcode, &r),
            .callback => {
                _ = try r.getU64(); // callback_data
                self.objects[idx].live = false; // destructor
            },
            .pingpong => {},
            .seat => try self.onSeat(idx, opcode, &r),
            .device => try self.onDevice(idx, opcode, &r),
            .pointer, .scroll, .button, .keyboard => try self.onInput(idx, opcode, &r),
        }
    }

    fn onHandshake(self: *Receiver, opcode: u32, r: *Reader) ParseError!void {
        switch (opcode) {
            handshake_ev.handshake_version => {
                const v = try r.getU32();
                if (v == 0) return error.Protocol;
                self.server_handshake_version = v;
            },
            handshake_ev.interface_version => {
                const name = (try r.getString()) orelse return error.Protocol;
                const v = try r.getU32();
                if (interfaceFromName(name)) |iface| {
                    const i = @intFromEnum(iface);
                    self.versions[i] = @min(self.versions[i], v);
                }
            },
            handshake_ev.connection => {
                const serial = try r.getU32();
                const id = try r.getU64();
                const v = try r.getU32();
                self.last_serial = serial;
                _ = try self.addServerObject(id, .connection, v, 0);
                self.handshake_alive = false;
                self.connection_id = id;
                try self.sync();
            },
            else => {},
        }
    }

    /// ei_connection.sync, as libei sends right after the connection event.
    fn sync(self: *Receiver) ParseError!void {
        const v = self.versions[@intFromEnum(Interface.callback)];
        if (v == 0) return;
        if (self.next_id >= server_id_base) return error.Protocol;
        const id = self.next_id;
        self.next_id += 1;
        _ = try self.addObject(id, .callback, v, self.connection_id);
        var m = Msg.init(self.connection_id, connection_req.sync);
        m.putU64(id);
        m.putU32(v);
        try self.queue(&m);
    }

    fn onConnection(self: *Receiver, opcode: u32, r: *Reader) ParseError!void {
        switch (opcode) {
            connection_ev.disconnected => {
                // Disconnect even if the arguments are malformed.
                if (r.getU32()) |serial| self.last_serial = serial else |_| {}
                self.server_reason = r.getU32() catch null;
                self.fail(.server_disconnected);
            },
            connection_ev.seat => {
                const id = try r.getU64();
                const v = try r.getU32();
                _ = try self.addServerObject(id, .seat, v, self.connection_id);
            },
            connection_ev.invalid_object => {
                self.last_serial = try r.getU32();
                _ = try r.getU64(); // we never use destroyed objects; nothing to unwind
            },
            connection_ev.ping => {
                const id = try r.getU64();
                const v = try r.getU32();
                if (id < server_id_base) return error.Protocol;
                if (v == 0 or v > self.versions[@intFromEnum(Interface.pingpong)]) return error.Version;
                // ei_pingpong.done is a destructor: the object is never registered.
                var m = Msg.init(id, pingpong_req.done);
                m.putU64(pong_data);
                try self.queue(&m);
            },
            else => {},
        }
    }

    fn onSeat(self: *Receiver, idx: usize, opcode: u32, r: *Reader) ParseError!void {
        const seat = &self.objects[idx];
        switch (opcode) {
            seat_ev.destroyed => {
                self.last_serial = try r.getU32();
                try self.removeTree(idx);
            },
            seat_ev.name => _ = try r.getString(),
            seat_ev.capability => {
                const mask = try r.getU64();
                const name = (try r.getString()) orelse return error.Protocol;
                const iface = interfaceFromName(name) orelse return; // not ours: ignore
                switch (iface) {
                    .pointer => seat.cap_pointer = mask,
                    .button => seat.cap_button = mask,
                    .scroll => seat.cap_scroll = mask,
                    .keyboard => seat.cap_keyboard = mask,
                    else => {},
                }
            },
            seat_ev.done => {
                if (seat.seat_done) return;
                seat.seat_done = true;
                var m = Msg.init(seat.id, seat_req.bind);
                m.putU64(seat.cap_pointer | seat.cap_button | seat.cap_scroll | seat.cap_keyboard);
                try self.queue(&m);
                if (!self.ready_emitted) {
                    self.ready_emitted = true;
                    try self.push(.ready);
                }
            },
            seat_ev.device => {
                const id = try r.getU64();
                const v = try r.getU32();
                _ = try self.addServerObject(id, .device, v, seat.id);
            },
            else => {},
        }
    }

    fn onDevice(self: *Receiver, idx: usize, opcode: u32, r: *Reader) ParseError!void {
        const dev = &self.objects[idx];
        switch (opcode) {
            device_ev.destroyed => {
                self.last_serial = try r.getU32();
                try self.removeTree(idx);
            },
            device_ev.name, device_ev.region_mapping_id => _ = try r.getString(),
            device_ev.device_type => _ = try r.getU32(),
            device_ev.dimensions => {
                _ = try r.getU32();
                _ = try r.getU32();
            },
            device_ev.region => {
                for (0..region_u32_args) |_| _ = try r.getU32();
                _ = try r.getF32();
            },
            device_ev.interface => {
                const id = try r.getU64();
                const name = (try r.getString()) orelse return error.Protocol;
                const v = try r.getU32();
                const iface = interfaceFromName(name) orelse return; // not ours: ignore
                switch (iface) {
                    .pointer, .button, .scroll, .keyboard => {},
                    else => return error.Protocol,
                }
                if (self.findChild(dev.id, iface) != null) return error.Protocol;
                _ = try self.addServerObject(id, iface, v, dev.id);
            },
            device_ev.done => {
                if (dev.dev_done) return;
                dev.dev_done = true;
                if (dev.version >= device_req.ready_since) {
                    var m = Msg.init(dev.id, device_req.ready);
                    try self.queue(&m);
                }
            },
            device_ev.resumed => {
                self.last_serial = try r.getU32();
                dev.resumed = true;
            },
            device_ev.paused => {
                self.last_serial = try r.getU32();
                if (dev.emulating) try self.push(.stop_emulating);
                dev.emulating = false;
                dev.resumed = false;
            },
            device_ev.start_emulating => {
                self.last_serial = try r.getU32();
                const sequence = try r.getU32();
                if (!dev.resumed or dev.emulating) return error.Protocol;
                dev.emulating = true;
                try self.push(.{ .start_emulating = .{ .sequence = sequence } });
            },
            device_ev.stop_emulating => {
                self.last_serial = try r.getU32();
                if (!dev.emulating) return error.Protocol;
                dev.emulating = false;
                try self.push(.stop_emulating);
            },
            device_ev.frame => {
                self.last_serial = try r.getU32();
                const ts = try r.getU64();
                if (!dev.emulating) return error.Protocol;
                try self.push(.{ .frame = .{ .timestamp_us = ts } });
            },
            else => {},
        }
    }

    fn onInput(self: *Receiver, idx: usize, opcode: u32, r: *Reader) ParseError!void {
        const obj = self.objects[idx];
        // Opcode 0 is `destroyed(serial)` on all four sub-interfaces.
        if (opcode == input_ev_destroyed) {
            self.last_serial = try r.getU32();
            self.objects[idx].live = false;
            return;
        }
        const dev_idx = self.find(obj.parent) orelse return;
        const emulating = self.objects[dev_idx].emulating;
        const ev: ?Event = switch (obj.iface) {
            .pointer => blk: {
                const x = finite(try r.getF32());
                const y = finite(try r.getF32());
                break :blk .{ .motion = .{ .dx = x, .dy = y } };
            },
            .button => blk: {
                const code = try r.getU32();
                const state = try r.getU32();
                break :blk .{ .button = .{ .code = code, .pressed = state != 0 } };
            },
            .scroll => switch (opcode) {
                scroll_ev.scroll => blk: {
                    const x = finite(try r.getF32());
                    const y = finite(try r.getF32());
                    break :blk .{ .scroll = .{ .dx = x, .dy = y } };
                },
                scroll_ev.scroll_discrete => blk: {
                    const x = try r.getI32();
                    const y = try r.getI32();
                    break :blk .{ .scroll_discrete = .{ .dx = x, .dy = y } };
                },
                else => blk: { // scroll_stop(x, y, is_cancel)
                    const x = (try r.getU32()) != 0;
                    const y = (try r.getU32()) != 0;
                    const is_cancel = (try r.getU32()) != 0;
                    break :blk if (is_cancel)
                        .{ .scroll_cancel = .{ .x = x, .y = y } }
                    else
                        .{ .scroll_stop = .{ .x = x, .y = y } };
                },
            },
            .keyboard => switch (opcode) {
                keyboard_ev.keymap => {
                    _ = try r.getU32(); // keymap_type
                    _ = try r.getU32(); // size
                    if (self.takeFd()) |kfd| closeFd(kfd);
                    return;
                },
                keyboard_ev.key => blk: {
                    const code = try r.getU32();
                    const state = try r.getU32();
                    break :blk .{ .key = .{ .code = code, .pressed = state != 0 } };
                },
                else => { // modifiers(serial, depressed, locked, latched, group)
                    self.last_serial = try r.getU32();
                    for (0..modifiers_state_args) |_| _ = try r.getU32();
                    return;
                },
            },
            else => null,
        };
        if (ev) |e| {
            if (!emulating) return error.Protocol;
            try self.push(e);
        }
    }
};

fn finite(v: f32) f32 {
    return if (std.math.isFinite(v)) v else 0;
}

/// A connected, non-blocking, close-on-exec Unix stream socket pair.
pub fn socketPair() ![2]posix.fd_t {
    var fds: [2]i32 = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &fds);
    if (sysErr(rc) != .SUCCESS) return error.SocketPair;
    return fds;
}

/// Test helper playing KWin's role on the server end of a socket pair (libeis behavior as
/// used by KWin 6.8.2 eisinputcapture.cpp). Pump it with `serve()`; it never blocks.
/// Differences from libeis: the seat advertises pointer_absolute and touchscreen even though
/// the client did not announce those interfaces (worst case for the bind mask check), and
/// client violations are returned as `error.ClientViolation` instead of a disconnect.
pub const FakeEis = struct {
    sock: posix.fd_t,
    in_buf: [serve_buf_len]u8 = undefined,
    in_len: usize = 0,
    /// Server ei_device version: 2 like KWin (libeis without EIS_FLAG_DEVICE_READY); 3 makes
    /// devices wait for ei_device.ready before they are resumed.
    device_version: u32 = kwin_device_version,
    serial: u32 = 0,
    next_id: u64 = server_id_base,
    eof: bool = false,
    violation: []const u8 = "",

    // What the client sent.
    handshake_version: ?u32 = null,
    context_type: ?u32 = null,
    name_buf: [max_name_len]u8 = undefined,
    name_len: usize = 0,
    /// Versions announced by the client, indexed like `all_names`.
    client_versions: [all_names.len]u32 = [_]u32{0} ** all_names.len,
    finished: bool = false,
    pongs: u32 = 0,
    syncs: u32 = 0,
    binds: u32 = 0,
    bound_caps: ?u64 = null,
    readies: u32 = 0,
    client_disconnected: bool = false,

    // Server objects.
    connection_id: u64 = 0,
    seat_id: u64 = 0,
    pointer_dev: u64 = 0,
    keyboard_dev: u64 = 0,
    abs_dev: u64 = 0,
    pointer_id: u64 = 0,
    scroll_id: u64 = 0,
    button_id: u64 = 0,
    keyboard_id: u64 = 0,
    awaiting_ready: [device_slots]u64 = [_]u64{0} ** device_slots,
    initial_ping: u64 = 0,
    /// Outstanding pings sent with `ping()`.
    pings: [max_pings]u64 = [_]u64{0} ** max_pings,
    /// Our end of the socket pair whose other end was sent as the keymap fd: reads EOF once
    /// every copy of the sent fd is closed.
    keymap_peer: posix.fd_t = -1,

    /// Room for the requests that one `serve` call reads.
    const serve_buf_len = 16384;
    /// ei_device version of KWin (libeis without EIS_FLAG_DEVICE_READY).
    const kwin_device_version: u32 = 2;
    /// The devices that may wait for ei_device.ready, one `awaiting_ready` slot each.
    const DeviceSlot = enum { pointer, keyboard, absolute };
    const device_slots = @typeInfo(DeviceSlot).@"enum".fields.len;
    /// Pings that may be outstanding at once.
    const max_pings = 8;
    /// Version of the device sub-interfaces and of the ping objects this server creates.
    const sub_interface_version: u32 = 1;
    const ping_version: u32 = 1;
    /// callback_data of the ei_callback.done this server sends.
    const callback_data: u64 = 0;
    /// Region and scale of the absolute device.
    const abs_region = [region_u32_args]u32{ 0, 0, 1920, 1080 };
    const abs_scale: f32 = 1.0;
    /// Keymap size announced with the keymap fd.
    const keymap_size: u32 = 4096;

    pub const all_names = [_][]const u8{
        iface_name.connection,  iface_name.callback, iface_name.pingpong,         iface_name.seat,   iface_name.device,
        iface_name.pointer,     iface_name.scroll,   iface_name.pointer_absolute, iface_name.button, iface_name.keyboard,
        iface_name.touchscreen, iface_name.text,
    };
    /// KWin's allowed capabilities: everything (pointer, absolute, keyboard, touch, scroll, button).
    pub const advertised: u64 = libeis_cap.pointer | libeis_cap.pointer_absolute | libeis_cap.scroll |
        libeis_cap.button | libeis_cap.keyboard | libeis_cap.touchscreen;

    fn serverVersion(self: *const FakeEis, i: usize) u32 {
        const v = [all_names.len]u32{ 1, 1, 1, 2, self.device_version, 1, 1, 1, 1, 1, 2, 1 };
        return v[i];
    }
    fn nameIndex(name: []const u8) ?usize {
        for (all_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
        return null;
    }
    fn negotiated(self: *const FakeEis, name: []const u8) u32 {
        const i = nameIndex(name) orelse return 0;
        return @min(self.client_versions[i], self.serverVersion(i));
    }

    /// Sends ei_handshake.handshake_version(1) at once, as libeis does on a new client.
    pub fn init(sock: posix.fd_t, device_version: u32) !FakeEis {
        var self = FakeEis{ .sock = sock, .device_version = device_version };
        var m = Msg.init(0, handshake_ev.handshake_version);
        m.putU32(handshake_version);
        try self.send(&m);
        return self;
    }

    pub fn deinit(self: *FakeEis) void {
        closeFd(self.sock);
        closeFd(self.keymap_peer);
        self.sock = -1;
        self.keymap_peer = -1;
    }

    fn newId(self: *FakeEis) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }
    fn nextSerial(self: *FakeEis) u32 {
        self.serial +%= 1;
        return self.serial;
    }

    pub fn sendRaw(self: *FakeEis, bytes: []const u8) !void {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = linux.sendto(self.sock, bytes[off..].ptr, bytes.len - off, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
            switch (sysErr(rc)) {
                .SUCCESS => off += rc,
                .INTR => continue,
                else => return error.Io,
            }
        }
    }

    fn send(self: *FakeEis, m: *Msg) !void {
        try self.sendRaw(m.bytes() orelse return error.Io);
    }

    /// Sends `bytes` with `fd_` attached via SCM_RIGHTS.
    pub fn sendWithFd(self: *FakeEis, bytes: []const u8, fd_: posix.fd_t) !void {
        var iov = [1]posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
        const space = comptime cmsg_hdr_len + std.mem.alignForward(usize, fd_size, @sizeOf(usize));
        var cbuf: [space]u8 align(@alignOf(usize)) = [_]u8{0} ** space;
        @memcpy(cbuf[0..@sizeOf(usize)], &std.mem.toBytes(@as(usize, cmsg_hdr_len + fd_size)));
        @memcpy(cbuf[cmsg_level_off..][0..@sizeOf(i32)], &std.mem.toBytes(@as(i32, linux.SOL.SOCKET)));
        @memcpy(cbuf[cmsg_type_off..][0..@sizeOf(i32)], &std.mem.toBytes(scm_rights));
        @memcpy(cbuf[cmsg_hdr_len..][0..fd_size], &std.mem.toBytes(@as(i32, fd_)));
        const msg = linux.msghdr_const{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &cbuf,
            .controllen = cbuf.len,
            .flags = 0,
        };
        const rc = linux.sendmsg(self.sock, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        if (sysErr(rc) != .SUCCESS or rc != bytes.len) return error.Io;
    }

    fn violate(self: *FakeEis, what: []const u8) error{ClientViolation} {
        self.violation = what;
        return error.ClientViolation;
    }

    /// Reads and handles every complete request that is available. Never blocks.
    pub fn serve(self: *FakeEis) !void {
        while (true) {
            if (self.in_len == self.in_buf.len) return self.violate("input buffer full");
            const rc = linux.recvfrom(self.sock, self.in_buf[self.in_len..].ptr, self.in_buf.len - self.in_len, linux.MSG.DONTWAIT, null, null);
            switch (sysErr(rc)) {
                .SUCCESS => {
                    if (rc == 0) {
                        self.eof = true;
                        break;
                    }
                    self.in_len += rc;
                },
                .INTR => continue,
                .AGAIN => break,
                else => return error.Io,
            }
        }
        var pos: usize = 0;
        while (self.in_len - pos >= header_len) {
            const id = std.mem.bytesToValue(u64, self.in_buf[pos + header_off.object_id ..][0..@sizeOf(u64)]);
            const len = std.mem.bytesToValue(u32, self.in_buf[pos + header_off.length ..][0..@sizeOf(u32)]);
            const opcode = std.mem.bytesToValue(u32, self.in_buf[pos + header_off.opcode ..][0..@sizeOf(u32)]);
            if (len < header_len or len > max_message_len or len % wire_align != 0) return self.violate("bad length");
            if (self.in_len - pos < len) break;
            var r = Reader{ .data = self.in_buf[pos + header_len .. pos + len] };
            pos += len;
            self.handle(id, opcode, &r) catch |err| switch (err) {
                error.Truncated => return self.violate("truncated request"),
                else => |e| return e,
            };
        }
        std.mem.copyForwards(u8, self.in_buf[0 .. self.in_len - pos], self.in_buf[pos..self.in_len]);
        self.in_len -= pos;
    }

    fn handle(self: *FakeEis, id: u64, opcode: u32, r: *Reader) !void {
        if (id == 0 and !self.finished) return self.onHandshake(opcode, r);
        if (self.client_disconnected) return self.violate("request after disconnect");
        if (id != 0 and id == self.connection_id) {
            switch (opcode) {
                connection_req.sync => {
                    const cb = try r.getU64();
                    const v = try r.getU32();
                    if (cb == 0 or cb >= server_id_base) return self.violate("sync: bad callback id");
                    if (v == 0 or v > self.negotiated(iface_name.callback)) return self.violate("sync: bad version");
                    self.syncs += 1;
                    var m = Msg.init(cb, callback_ev.done);
                    m.putU64(callback_data);
                    return self.send(&m);
                },
                connection_req.disconnect => {
                    self.client_disconnected = true;
                    return;
                },
                else => return self.violate("unknown connection request"),
            }
        }
        if (id != 0 and id == self.initial_ping) {
            if (opcode != pingpong_req.done) return self.violate("unknown pingpong request");
            _ = try r.getU64();
            self.pongs += 1;
            self.initial_ping = 0;
            return self.connect();
        }
        for (&self.pings) |*p| {
            if (id != 0 and id == p.*) {
                if (opcode != pingpong_req.done) return self.violate("unknown pingpong request");
                _ = try r.getU64();
                self.pongs += 1;
                p.* = 0;
                return;
            }
        }
        if (id != 0 and id == self.seat_id) {
            if (opcode != seat_req.bind) return self.violate("unexpected seat request");
            const caps = try r.getU64();
            if (caps & ~advertised != 0) return self.violate("bind: invalid capabilities");
            self.binds += 1;
            self.bound_caps = caps;
            if (self.binds == 1) try self.createDevices(caps);
            return;
        }
        for (&self.awaiting_ready) |*dev| {
            if (id != 0 and id == dev.*) {
                if (opcode != device_req.ready) return self.violate("unexpected device request");
                self.readies += 1;
                dev.* = 0;
                var m = Msg.init(id, device_ev.resumed);
                m.putU32(self.nextSerial());
                return self.send(&m);
            }
        }
        if (id != 0 and (id == self.pointer_dev or id == self.keyboard_dev or id == self.abs_dev)) {
            return self.violate("unexpected device request (ready twice or sender request)");
        }
        return self.violate("request on unknown object");
    }

    fn onHandshake(self: *FakeEis, opcode: u32, r: *Reader) !void {
        if (self.handshake_version == null and opcode != handshake_req.handshake_version)
            return self.violate("handshake_version must come first");
        switch (opcode) {
            handshake_req.handshake_version => {
                if (self.handshake_version != null) return self.violate("duplicate handshake_version");
                const v = try r.getU32();
                if (v == 0 or v > handshake_version) return self.violate("bad handshake version");
                self.handshake_version = v;
            },
            handshake_req.context_type => {
                if (self.context_type != null) return self.violate("duplicate context_type");
                self.context_type = try r.getU32();
                if (self.context_type.? != context_type_receiver) return self.violate("not a receiver");
            },
            handshake_req.name => {
                const n = (try r.getString()) orelse return self.violate("null name");
                self.name_len = @min(n.len, self.name_buf.len);
                @memcpy(self.name_buf[0..self.name_len], n[0..self.name_len]);
            },
            handshake_req.interface_version => {
                const n = (try r.getString()) orelse return self.violate("null interface name");
                const v = try r.getU32();
                if (std.mem.eql(u8, n, iface_name.handshake)) return self.violate("interface_version for ei_handshake");
                if (v == 0) return self.violate("interface version 0");
                const i = nameIndex(n) orelse return;
                if (self.client_versions[i] != 0) return self.violate("duplicate interface_version");
                self.client_versions[i] = v;
            },
            handshake_req.finish => try self.finish(),
            else => return self.violate("unknown handshake request"),
        }
    }

    fn finish(self: *FakeEis) !void {
        self.finished = true;
        for ([_][]const u8{ iface_name.connection, iface_name.callback, iface_name.pingpong }) |n| {
            if (self.negotiated(n) == 0) return self.violate("missing required interface");
        }
        // libeis order (client_msg_finish).
        const order = [_][]const u8{
            iface_name.callback, iface_name.connection, iface_name.pingpong,
            iface_name.seat, iface_name.device, iface_name.pointer,
            iface_name.pointer_absolute, iface_name.button, iface_name.scroll,
            iface_name.keyboard, iface_name.touchscreen, iface_name.text,
        };
        for (order) |n| {
            const v = self.negotiated(n);
            if (v == 0) continue;
            var m = Msg.init(0, handshake_ev.interface_version);
            m.putString(n);
            m.putU32(v);
            try self.send(&m);
        }
        self.connection_id = self.newId();
        var m = Msg.init(0, handshake_ev.connection);
        m.putU32(self.nextSerial());
        m.putU64(self.connection_id);
        m.putU32(self.negotiated(iface_name.connection));
        try self.send(&m);
        if (self.negotiated(iface_name.seat) == 0 or self.negotiated(iface_name.device) == 0) return self.disconnect();
        // libeis forces a ping before it reports the client as connected.
        self.initial_ping = self.newId();
        m = Msg.init(self.connection_id, connection_ev.ping);
        m.putU64(self.initial_ping);
        m.putU32(self.negotiated(iface_name.pingpong));
        try self.send(&m);
    }

    /// KWin: on EIS_EVENT_CLIENT_CONNECT it creates the seat with the allowed capabilities.
    fn connect(self: *FakeEis) !void {
        self.seat_id = self.newId();
        var m = Msg.init(self.connection_id, connection_ev.seat);
        m.putU64(self.seat_id);
        m.putU32(self.negotiated(iface_name.seat));
        try self.send(&m);
        m = Msg.init(self.seat_id, seat_ev.name);
        m.putString("ugreen-link input capture seat");
        try self.send(&m);
        const caps = [_]struct { u64, []const u8 }{
            .{ libeis_cap.pointer, iface_name.pointer },
            .{ libeis_cap.pointer_absolute, iface_name.pointer_absolute },
            .{ libeis_cap.scroll, iface_name.scroll },
            .{ libeis_cap.button, iface_name.button },
            .{ libeis_cap.keyboard, iface_name.keyboard },
            .{ libeis_cap.touchscreen, iface_name.touchscreen },
        };
        for (caps) |c| {
            m = Msg.init(self.seat_id, seat_ev.capability);
            m.putU64(c[0]);
            m.putString(c[1]);
            try self.send(&m);
        }
        m = Msg.init(self.seat_id, seat_ev.done);
        try self.send(&m);
    }

    fn deviceHeader(self: *FakeEis, name: []const u8) !u64 {
        const dev = self.newId();
        var m = Msg.init(self.seat_id, seat_ev.device);
        m.putU64(dev);
        m.putU32(self.negotiated(iface_name.device));
        try self.send(&m);
        m = Msg.init(dev, device_ev.name);
        m.putString(name);
        try self.send(&m);
        m = Msg.init(dev, device_ev.device_type);
        m.putU32(device_type_virtual);
        try self.send(&m);
        return dev;
    }

    fn deviceInterface(self: *FakeEis, dev: u64, name: []const u8) !u64 {
        const id = self.newId();
        var m = Msg.init(dev, device_ev.interface);
        m.putU64(id);
        m.putString(name);
        m.putU32(sub_interface_version);
        try self.send(&m);
        return id;
    }

    /// ei_device.done, then resumed (v2) or wait for ei_device.ready (v3).
    fn deviceDone(self: *FakeEis, dev: u64, slot: DeviceSlot) !void {
        var m = Msg.init(dev, device_ev.done);
        try self.send(&m);
        if (self.negotiated(iface_name.device) >= device_req.ready_since) {
            self.awaiting_ready[@intFromEnum(slot)] = dev;
            return;
        }
        m = Msg.init(dev, device_ev.resumed);
        m.putU32(self.nextSerial());
        try self.send(&m);
    }

    /// KWin EIS_EVENT_SEAT_BIND: createPointer, createAbsoluteDevice, createKeyboard.
    fn createDevices(self: *FakeEis, caps: u64) !void {
        if (caps & libeis_cap.pointer != 0) {
            self.pointer_dev = try self.deviceHeader("capture pointer");
            self.pointer_id = try self.deviceInterface(self.pointer_dev, iface_name.pointer);
            self.scroll_id = try self.deviceInterface(self.pointer_dev, iface_name.scroll);
            self.button_id = try self.deviceInterface(self.pointer_dev, iface_name.button);
            try self.deviceDone(self.pointer_dev, .pointer);
        }
        if (caps & (libeis_cap.pointer_absolute | libeis_cap.touchscreen) != 0) {
            self.abs_dev = try self.deviceHeader("capture absolute device");
            var m = Msg.init(self.abs_dev, device_ev.region);
            for (abs_region) |v| m.putU32(v);
            m.putF32(abs_scale);
            try self.send(&m);
            _ = try self.deviceInterface(self.abs_dev, iface_name.pointer_absolute);
            _ = try self.deviceInterface(self.abs_dev, iface_name.touchscreen);
            try self.deviceDone(self.abs_dev, .absolute);
        }
        if (caps & libeis_cap.keyboard != 0) {
            self.keyboard_dev = try self.deviceHeader("capture keyboard");
            self.keyboard_id = try self.deviceInterface(self.keyboard_dev, iface_name.keyboard);
            const pair = try socketPair();
            var m = Msg.init(self.keyboard_id, keyboard_ev.keymap);
            m.putU32(keymap_type_xkb);
            m.putU32(keymap_size);
            const sent = self.sendWithFd(m.bytes().?, pair[0]);
            closeFd(pair[0]);
            closeFd(self.keymap_peer);
            self.keymap_peer = pair[1];
            try sent;
            try self.deviceDone(self.keyboard_dev, .keyboard);
        }
    }

    fn devices(self: *const FakeEis) [2]u64 {
        return .{ self.pointer_dev, self.keyboard_dev };
    }

    pub fn startEmulating(self: *FakeEis, sequence: u32) !void {
        for (self.devices()) |dev| {
            if (dev == 0) continue;
            var m = Msg.init(dev, device_ev.start_emulating);
            m.putU32(self.nextSerial());
            m.putU32(sequence);
            try self.send(&m);
        }
    }

    pub fn stopEmulating(self: *FakeEis) !void {
        for (self.devices()) |dev| {
            if (dev == 0) continue;
            var m = Msg.init(dev, device_ev.stop_emulating);
            m.putU32(self.nextSerial());
            try self.send(&m);
        }
    }

    pub fn pause(self: *FakeEis) !void {
        for (self.devices()) |dev| {
            if (dev == 0) continue;
            var m = Msg.init(dev, device_ev.paused);
            m.putU32(self.nextSerial());
            try self.send(&m);
        }
    }

    pub fn motion(self: *FakeEis, dx: f32, dy: f32) !void {
        var m = Msg.init(self.pointer_id, pointer_ev.motion_relative);
        m.putF32(dx);
        m.putF32(dy);
        try self.send(&m);
    }

    pub fn button(self: *FakeEis, code: u32, pressed: bool) !void {
        var m = Msg.init(self.button_id, button_ev.button);
        m.putU32(code);
        m.putU32(@intFromBool(pressed));
        try self.send(&m);
    }

    pub fn scroll(self: *FakeEis, dx: f32, dy: f32) !void {
        var m = Msg.init(self.scroll_id, scroll_ev.scroll);
        m.putF32(dx);
        m.putF32(dy);
        try self.send(&m);
    }

    pub fn scrollDiscrete(self: *FakeEis, dx: i32, dy: i32) !void {
        var m = Msg.init(self.scroll_id, scroll_ev.scroll_discrete);
        m.putI32(dx);
        m.putI32(dy);
        try self.send(&m);
    }

    pub fn scrollStop(self: *FakeEis, x: bool, y: bool, is_cancel: bool) !void {
        var m = Msg.init(self.scroll_id, scroll_ev.scroll_stop);
        m.putU32(@intFromBool(x));
        m.putU32(@intFromBool(y));
        m.putU32(@intFromBool(is_cancel));
        try self.send(&m);
    }

    pub fn key(self: *FakeEis, code: u32, pressed: bool) !void {
        var m = Msg.init(self.keyboard_id, keyboard_ev.key);
        m.putU32(code);
        m.putU32(@intFromBool(pressed));
        try self.send(&m);
    }

    pub fn modifiers(self: *FakeEis, depressed: u32, locked: u32, latched: u32, group: u32) !void {
        var m = Msg.init(self.keyboard_id, keyboard_ev.modifiers);
        m.putU32(self.nextSerial());
        for ([_]u32{ depressed, locked, latched, group }) |v| m.putU32(v);
        try self.send(&m);
    }

    /// ei_device.frame on the pointer device.
    pub fn frame(self: *FakeEis, timestamp_us: u64) !void {
        return self.frameOn(self.pointer_dev, timestamp_us);
    }

    /// ei_device.frame on the keyboard device.
    pub fn keyboardFrame(self: *FakeEis, timestamp_us: u64) !void {
        return self.frameOn(self.keyboard_dev, timestamp_us);
    }

    fn frameOn(self: *FakeEis, dev: u64, timestamp_us: u64) !void {
        var m = Msg.init(dev, device_ev.frame);
        m.putU32(self.nextSerial());
        m.putU64(timestamp_us);
        try self.send(&m);
    }

    /// ei_connection.ping; `pongs` goes up when the client's ei_pingpong.done arrives.
    pub fn ping(self: *FakeEis) !void {
        const slot = std.mem.indexOfScalar(u64, &self.pings, 0) orelse return error.TooManyPings;
        self.pings[slot] = self.newId();
        var m = Msg.init(self.connection_id, connection_ev.ping);
        m.putU64(self.pings[slot]);
        m.putU32(ping_version);
        try self.send(&m);
    }

    /// ei_connection.disconnected(last_serial, disconnected, null).
    pub fn disconnect(self: *FakeEis) !void {
        var m = Msg.init(self.connection_id, connection_ev.disconnected);
        m.putU32(self.serial);
        m.putU32(disconnect_reason_disconnected);
        m.putString(null);
        try self.send(&m);
    }
};

const testing = std.testing;

fn isLittle() bool {
    return std.mem.toBytes(@as(u32, 1))[0] == 1;
}

// Hand-derived golden bytes (little-endian hosts only).
fn le32(comptime v: u32) [4]u8 {
    return .{ @truncate(v), @truncate(v >> 8), @truncate(v >> 16), @truncate(v >> 24) };
}
fn le64(comptime v: u64) [8]u8 {
    return le32(@truncate(v)) ++ le32(@truncate(v >> 32));
}
fn hdr(comptime id: u64, comptime len: u32, comptime opcode: u32) [16]u8 {
    return le64(id) ++ le32(len) ++ le32(opcode);
}

const CONN: u64 = 0xff00000000000000;
const SEAT: u64 = 0xff00000000000001;
const PDEV: u64 = 0xff00000000000002;
const PTR: u64 = 0xff00000000000003;
const SCR: u64 = 0xff00000000000004;
const BTN: u64 = 0xff00000000000005;
const KDEV: u64 = 0xff00000000000006;
const KBD: u64 = 0xff00000000000007;

/// Client handshake for name "ugreen", byte for byte.
const golden_handshake =
    // handshake_version(1): 16 + 4 = 20
    hdr(0, 20, 0) ++ le32(1) ++
    // context_type(receiver = 1)
    hdr(0, 20, 2) ++ le32(1) ++
    // name("ugreen"): length 7 incl. NUL, padded to 8: 16 + 4 + 8 = 28
    hdr(0, 28, 3) ++ le32(7) ++ "ugreen\x00\x00".* ++
    // interface_version("ei_connection" 14 -> 16, 1): 16 + 4 + 16 + 4 = 40
    hdr(0, 40, 4) ++ le32(14) ++ "ei_connection\x00\x00\x00".* ++ le32(1) ++
    // "ei_callback" 12 -> 12: 36
    hdr(0, 36, 4) ++ le32(12) ++ "ei_callback\x00".* ++ le32(1) ++
    hdr(0, 36, 4) ++ le32(12) ++ "ei_pingpong\x00".* ++ le32(1) ++
    // "ei_seat" 8 -> 8: 32, version 2
    hdr(0, 32, 4) ++ le32(8) ++ "ei_seat\x00".* ++ le32(2) ++
    // "ei_device" 10 -> 12: 36, version 3
    hdr(0, 36, 4) ++ le32(10) ++ "ei_device\x00\x00\x00".* ++ le32(3) ++
    // "ei_pointer" 11 -> 12
    hdr(0, 36, 4) ++ le32(11) ++ "ei_pointer\x00\x00".* ++ le32(1) ++
    hdr(0, 36, 4) ++ le32(10) ++ "ei_scroll\x00\x00\x00".* ++ le32(1) ++
    hdr(0, 36, 4) ++ le32(10) ++ "ei_button\x00\x00\x00".* ++ le32(1) ++
    hdr(0, 36, 4) ++ le32(12) ++ "ei_keyboard\x00".* ++ le32(1) ++
    // finish: header only
    hdr(0, 16, 1);

/// Server side up to two resumed devices, ei_device v2 (like KWin).
const golden_setup =
    // ei_handshake.handshake_version(1)
    hdr(0, 20, 0) ++ le32(1) ++
    // interface_version("ei_device", 2)
    hdr(0, 36, 1) ++ le32(10) ++ "ei_device\x00\x00\x00".* ++ le32(2) ++
    // connection(serial 1, CONN, v1): 16 + 4 + 8 + 4 = 32
    hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
    // ei_connection.seat(SEAT, v2): 16 + 8 + 4 = 28
    hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2) ++
    // ei_seat.name("seat0")
    hdr(SEAT, 28, 1) ++ le32(6) ++ "seat0\x00\x00\x00".* ++
    // ei_seat.capability(mask, name): 16 + 8 + 4 + padded name
    hdr(SEAT, 40, 2) ++ le64(0x40) ++ le32(11) ++ "ei_pointer\x00\x00".* ++
    hdr(SEAT, 48, 2) ++ le64(0x80) ++ le32(20) ++ "ei_pointer_absolute\x00".* ++
    hdr(SEAT, 40, 2) ++ le64(0x100) ++ le32(10) ++ "ei_scroll\x00\x00\x00".* ++
    hdr(SEAT, 40, 2) ++ le64(0x200) ++ le32(10) ++ "ei_button\x00\x00\x00".* ++
    hdr(SEAT, 40, 2) ++ le64(0x400) ++ le32(12) ++ "ei_keyboard\x00".* ++
    hdr(SEAT, 44, 2) ++ le64(0x800) ++ le32(15) ++ "ei_touchscreen\x00\x00".* ++
    // ei_seat.done
    hdr(SEAT, 16, 3) ++
    // ei_seat.device(PDEV, v2)
    hdr(SEAT, 28, 4) ++ le64(PDEV) ++ le32(2) ++
    hdr(PDEV, 24, 1) ++ le32(4) ++ "ptr\x00".* ++
    hdr(PDEV, 20, 2) ++ le32(1) ++
    // ei_device.interface(id, name, 1): 16 + 8 + 4 + 12 + 4 = 44
    hdr(PDEV, 44, 5) ++ le64(PTR) ++ le32(11) ++ "ei_pointer\x00\x00".* ++ le32(1) ++
    hdr(PDEV, 44, 5) ++ le64(SCR) ++ le32(10) ++ "ei_scroll\x00\x00\x00".* ++ le32(1) ++
    hdr(PDEV, 44, 5) ++ le64(BTN) ++ le32(10) ++ "ei_button\x00\x00\x00".* ++ le32(1) ++
    hdr(PDEV, 16, 6) ++
    hdr(PDEV, 20, 7) ++ le32(2) ++
    hdr(SEAT, 28, 4) ++ le64(KDEV) ++ le32(2) ++
    hdr(KDEV, 44, 5) ++ le64(KBD) ++ le32(12) ++ "ei_keyboard\x00".* ++ le32(1) ++
    hdr(KDEV, 16, 6) ++
    hdr(KDEV, 20, 7) ++ le32(3) ++
    // ei_device.start_emulating(serial, sequence 7): 16 + 4 + 4 = 24
    hdr(PDEV, 24, 9) ++ le32(4) ++ le32(7) ++
    hdr(KDEV, 24, 9) ++ le32(5) ++ le32(7);

const golden_events =
    // ei_pointer.motion_relative(1.5 = 0x3fc00000, -2.0 = 0xc0000000)
    hdr(PTR, 24, 1) ++ le32(0x3fc00000) ++ le32(0xc0000000) ++
    // ei_button.button(BTN_LEFT 0x110, press)
    hdr(BTN, 24, 1) ++ le32(0x110) ++ le32(1) ++
    hdr(BTN, 24, 1) ++ le32(0x110) ++ le32(0) ++
    // ei_scroll.scroll(0.5 = 0x3f000000, -3.25 = 0xc0500000)
    hdr(SCR, 24, 1) ++ le32(0x3f000000) ++ le32(0xc0500000) ++
    // ei_scroll.scroll_discrete(120, -240)
    hdr(SCR, 24, 2) ++ le32(120) ++ le32(@bitCast(@as(i32, -240))) ++
    // ei_scroll.scroll_stop(x 1, y 0, is_cancel 0) and (0, 1, cancel 1): 16 + 12 = 28
    hdr(SCR, 28, 3) ++ le32(1) ++ le32(0) ++ le32(0) ++
    hdr(SCR, 28, 3) ++ le32(0) ++ le32(1) ++ le32(1) ++
    // ei_device.frame(serial, 123456789): 16 + 4 + 8 = 28
    hdr(PDEV, 28, 11) ++ le32(6) ++ le64(123456789) ++
    // ei_keyboard.modifiers(serial, depressed, locked, latched, group): ignored
    hdr(KBD, 36, 3) ++ le32(7) ++ le32(1) ++ le32(2) ++ le32(0) ++ le32(0) ++
    // ei_keyboard.key(KEY_A 30, press)
    hdr(KBD, 24, 2) ++ le32(30) ++ le32(1) ++
    hdr(KDEV, 28, 11) ++ le32(8) ++ le64(123456790) ++
    // ei_device.stop_emulating(serial)
    hdr(PDEV, 20, 10) ++ le32(9) ++
    hdr(KDEV, 20, 10) ++ le32(10);

const golden_expected = [_]Event{
    .ready,
    .{ .start_emulating = .{ .sequence = 7 } },
    .{ .start_emulating = .{ .sequence = 7 } },
    .{ .motion = .{ .dx = 1.5, .dy = -2.0 } },
    .{ .button = .{ .code = 0x110, .pressed = true } },
    .{ .button = .{ .code = 0x110, .pressed = false } },
    .{ .scroll = .{ .dx = 0.5, .dy = -3.25 } },
    .{ .scroll_discrete = .{ .dx = 120, .dy = -240 } },
    .{ .scroll_stop = .{ .x = true, .y = false } },
    .{ .scroll_cancel = .{ .x = false, .y = true } },
    .{ .frame = .{ .timestamp_us = 123456789 } },
    .{ .key = .{ .code = 30, .pressed = true } },
    .{ .frame = .{ .timestamp_us = 123456790 } },
    .stop_emulating,
    .stop_emulating,
};

/// A receiver on one end of a socket pair, the raw peer on the other.
const RawPair = struct {
    r: Receiver,
    peer: posix.fd_t,

    fn init(self: *RawPair) !void {
        const fds = try socketPair();
        self.r = Receiver.init(fds[0], "ugreen");
        self.peer = fds[1];
        try self.r.start();
        self.r.flush();
    }
    fn deinit(self: *RawPair) void {
        self.r.deinit();
        closeFd(self.peer);
    }
    fn feed(self: *RawPair, bytes: []const u8) !void {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = linux.sendto(self.peer, bytes[off..].ptr, bytes.len - off, linux.MSG.NOSIGNAL, null, 0);
            if (sysErr(rc) != .SUCCESS) return error.Io;
            off += rc;
        }
    }
    /// Everything the client has written so far.
    fn output(self: *RawPair, buf: []u8) ![]u8 {
        self.r.flush();
        var n: usize = 0;
        while (n < buf.len) {
            const rc = linux.recvfrom(self.peer, buf[n..].ptr, buf.len - n, linux.MSG.DONTWAIT, null, null);
            switch (sysErr(rc)) {
                .SUCCESS => {
                    if (rc == 0) break;
                    n += rc;
                },
                .AGAIN => break,
                else => return error.Io,
            }
        }
        return buf[0..n];
    }
    fn collect(self: *RawPair, out: []Event) usize {
        var n: usize = 0;
        while (self.r.nextEvent()) |e| {
            if (n < out.len) out[n] = e;
            n += 1;
        }
        return n;
    }
};

fn expectEvents(expected: []const Event, got: []const Event) !void {
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try testing.expectEqualDeep(e, g);
}

test "Msg string encoding: null, empty, padding (types.md examples)" {
    if (!isLittle()) return error.SkipZigTest;
    var m = Msg.init(0, 0);
    m.putString(null);
    m.putString("");
    m.putString("hello");
    m.putString("abc");
    const b = m.bytes().?;
    const expected = hdr(0, 16 + 4 + 8 + 12 + 8, 0) ++ le32(0) ++
        le32(1) ++ [_]u8{ 0, 0, 0, 0 } ++
        le32(6) ++ "hello\x00\x00\x00".* ++
        le32(4) ++ "abc\x00".*;
    try testing.expectEqualSlices(u8, &expected, b);
}

test "Reader rejects truncated and unterminated strings and never reads past the end" {
    var r = Reader{ .data = &(le32(100) ++ "abcd".*) };
    try testing.expectError(error.Truncated, r.getString());
    r = Reader{ .data = &(le32(4) ++ "abcd".*) };
    try testing.expectError(error.Truncated, r.getString());
    r = Reader{ .data = &(le32(0xffffffff) ++ "abcd".*) };
    try testing.expectError(error.Truncated, r.getString());
    r = Reader{ .data = &(le32(5) ++ "abcd\x00\x00\x00".*) }; // padded to 8, only 7 present
    try testing.expectError(error.Truncated, r.getString());
    r = Reader{ .data = &le32(1)[0..3].* };
    try testing.expectError(error.Truncated, r.getU32());
    r = Reader{ .data = &(le32(5) ++ "abcd\x00\x00\x00\x00".* ++ le32(9)) };
    try testing.expectEqualStrings("abcd", (try r.getString()).?);
    try testing.expectEqual(@as(u32, 9), try r.getU32());
}

test "opcodes match protocol.xml order" {
    try testing.expectEqual(@as(u32, 4), handshake_req.interface_version);
    try testing.expectEqual(@as(u32, 1), handshake_req.finish);
    try testing.expectEqual(@as(u32, 2), handshake_ev.connection);
    try testing.expectEqual(@as(u32, 3), connection_ev.ping);
    try testing.expectEqual(@as(u32, 1), seat_req.bind);
    try testing.expectEqual(@as(u32, 4), seat_ev.device);
    try testing.expectEqual(@as(u32, 9), device_ev.start_emulating);
    try testing.expectEqual(@as(u32, 11), device_ev.frame);
    try testing.expectEqual(@as(u32, 4), device_req.ready);
    try testing.expectEqual(@as(u32, 3), scroll_ev.scroll_stop);
    try testing.expectEqual(@as(u32, 2), keyboard_ev.key);
}

test "client handshake golden bytes" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var buf: [2048]u8 = undefined;
    try testing.expectEqualSlices(u8, &golden_handshake, try p.output(&buf));
    try testing.expectError(error.AlreadyStarted, p.r.start());
}

test "client name is truncated at NUL and to max_name_len" {
    const fds = try socketPair();
    defer closeFd(fds[1]);
    var r = Receiver.init(fds[0], "ab\x00cd");
    defer r.deinit();
    try testing.expectEqualStrings("ab", r.name_buf[0..r.name_len]);
    var long: [400]u8 = undefined;
    @memset(&long, 'x');
    var r2 = Receiver.init(-1, &long);
    try testing.expectEqual(@as(usize, max_name_len), r2.name_len);
    try r2.start(); // a 255-byte name still fits in one message
}

test "parse every event type from golden server bytes; answers sync and bind" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var buf: [2048]u8 = undefined;
    _ = try p.output(&buf); // drop the handshake
    try p.feed(&(golden_setup ++ golden_events));
    p.r.onReadable();
    var got: [32]Event = undefined;
    const n = p.collect(&got);
    try expectEvents(&golden_expected, got[0..n]);
    // sync(callback id 1, v1) on the connection, bind(pointer|scroll|button|keyboard), no ready (v2)
    const expected_out = hdr(CONN, 28, 0) ++ le64(1) ++ le32(1) ++
        hdr(SEAT, 24, 1) ++ le64(0x740);
    try testing.expectEqualSlices(u8, &expected_out, try p.output(&buf));
    try testing.expect(p.r.failure == null);
}

test "split reads: one byte at a time gives the same events" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    const all = golden_setup ++ golden_events;
    var got: [32]Event = undefined;
    var n: usize = 0;
    for (0..all.len) |i| {
        try p.feed(all[i .. i + 1]);
        p.r.onReadable();
        while (p.r.nextEvent()) |e| {
            got[n] = e;
            n += 1;
        }
    }
    try expectEvents(&golden_expected, got[0..n]);
}

test "several messages per read, split at odd offsets" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    const all = golden_setup ++ golden_events;
    var got: [32]Event = undefined;
    var n: usize = 0;
    var off: usize = 0;
    while (off < all.len) {
        const end = @min(all.len, off + 37);
        try p.feed(all[off..end]);
        off = end;
        p.r.onReadable();
        while (p.r.nextEvent()) |e| {
            got[n] = e;
            n += 1;
        }
    }
    try expectEvents(&golden_expected, got[0..n]);
}

test "ping is answered with ei_pingpong.done(0) on the ping object" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var buf: [2048]u8 = undefined;
    _ = try p.output(&buf);
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 3) ++ le64(0xff000000000000aa) ++ le32(1)));
    p.r.onReadable();
    const expected = hdr(CONN, 28, 0) ++ le64(1) ++ le32(1) ++ // sync
        hdr(0xff000000000000aa, 24, 0) ++ le64(0);
    try testing.expectEqualSlices(u8, &expected, try p.output(&buf));
    try testing.expect(p.r.nextEvent() == null);
}

test "bind uses the advertised masks of pointer, button, scroll, keyboard only" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var buf: [2048]u8 = undefined;
    _ = try p.output(&buf);
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(1) ++
        hdr(SEAT, 40, 2) ++ le64(0x1) ++ le32(11) ++ "ei_pointer\x00\x00".* ++
        hdr(SEAT, 48, 2) ++ le64(0x2) ++ le32(20) ++ "ei_pointer_absolute\x00".* ++
        hdr(SEAT, 40, 2) ++ le64(0x4) ++ le32(12) ++ "ei_keyboard\x00".* ++
        hdr(SEAT, 44, 2) ++ le64(0x8) ++ le32(15) ++ "ei_touchscreen\x00\x00".* ++
        hdr(SEAT, 40, 2) ++ le64(0x10) ++ le32(10) ++ "ei_scroll\x00\x00\x00".* ++
        hdr(SEAT, 36, 2) ++ le64(0x20) ++ le32(8) ++ "ei_text\x00".* ++
        hdr(SEAT, 40, 2) ++ le64(0x40) ++ le32(10) ++ "ei_button\x00\x00\x00".* ++
        hdr(SEAT, 16, 3)));
    p.r.onReadable();
    const expected = hdr(CONN, 28, 0) ++ le64(1) ++ le32(1) ++
        hdr(SEAT, 24, 1) ++ le64(0x1 | 0x4 | 0x10 | 0x40);
    try testing.expectEqualSlices(u8, &expected, try p.output(&buf));
    try testing.expectEqualDeep(@as(?Event, .ready), p.r.nextEvent());
    try testing.expect(p.r.nextEvent() == null);
}

test "ei_device v3: ready is sent after done, once" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var buf: [2048]u8 = undefined;
    _ = try p.output(&buf);
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2) ++
        hdr(SEAT, 28, 4) ++ le64(PDEV) ++ le32(3) ++
        hdr(PDEV, 16, 6) ++ hdr(PDEV, 16, 6)));
    p.r.onReadable();
    const expected = hdr(CONN, 28, 0) ++ le64(1) ++ le32(1) ++ hdr(PDEV, 16, 4);
    try testing.expectEqualSlices(u8, &expected, try p.output(&buf));
}

test "version negotiation: server ei_device 2 means no ready and a v3 device is rejected" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var buf: [2048]u8 = undefined;
    _ = try p.output(&buf);
    try p.feed(&(hdr(0, 36, 1) ++ le32(10) ++ "ei_device\x00\x00\x00".* ++ le32(2) ++
        hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2) ++
        hdr(SEAT, 28, 4) ++ le64(PDEV) ++ le32(3)));
    p.r.onReadable();
    try testing.expectEqualDeep(@as(?Event, .disconnected), p.r.nextEvent());
    try testing.expectEqual(@as(?Failure, .version), p.r.failure);
}

test "version negotiation: a v2 device after ei_device 2 sends no ready" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var buf: [2048]u8 = undefined;
    _ = try p.output(&buf);
    try p.feed(&(hdr(0, 36, 1) ++ le32(10) ++ "ei_device\x00\x00\x00".* ++ le32(2) ++
        hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2) ++
        hdr(SEAT, 28, 4) ++ le64(PDEV) ++ le32(2) ++
        hdr(PDEV, 16, 6)));
    p.r.onReadable();
    const expected = hdr(CONN, 28, 0) ++ le64(1) ++ le32(1);
    try testing.expectEqualSlices(u8, &expected, try p.output(&buf));
    try testing.expect(p.r.failure == null);
}

test "version negotiation: ei_seat lowered to 1 rejects a v2 seat" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&(hdr(0, 32, 1) ++ le32(8) ++ "ei_seat\x00".* ++ le32(1) ++
        hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2)));
    p.r.onReadable();
    try testing.expectEqual(@as(?Failure, .version), p.r.failure);
}

test "event since > object version is a protocol error (region_mapping_id on a v1 device)" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2) ++
        hdr(SEAT, 28, 4) ++ le64(PDEV) ++ le32(1) ++
        hdr(PDEV, 24, 12) ++ le32(2) ++ "m\x00\x00\x00".*));
    p.r.onReadable();
    try testing.expectEqual(@as(?Failure, .version), p.r.failure);
}

test "the same event on a v2 device is accepted" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2) ++
        hdr(SEAT, 28, 4) ++ le64(PDEV) ++ le32(2) ++
        hdr(PDEV, 24, 12) ++ le32(2) ++ "m\x00\x00\x00".*));
    p.r.onReadable();
    try testing.expect(p.r.failure == null);
}

fn expectFailure(bytes: []const u8, expected: Failure) !void {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(bytes);
    p.r.onReadable();
    var got: [64]Event = undefined;
    const n = p.collect(&got);
    try testing.expect(n >= 1);
    try testing.expectEqualDeep(Event.disconnected, got[n - 1]);
    try testing.expectEqual(@as(?Failure, expected), p.r.failure);
    try testing.expectEqual(@as(posix.fd_t, -1), p.r.fd());
    try testing.expect(!p.r.wantWrite());
    p.r.onReadable(); // no-op once dead
    p.r.flush();
    try testing.expect(p.r.nextEvent() == null);
}

test "malformed: length < 16" {
    if (!isLittle()) return error.SkipZigTest;
    try expectFailure(&(le64(0) ++ le32(8) ++ le32(0)), .bad_length);
    try expectFailure(&(le64(0) ++ le32(15) ++ le32(0)), .bad_length);
}

test "malformed: length > max_message_len" {
    if (!isLittle()) return error.SkipZigTest;
    try expectFailure(&(le64(0) ++ le32(max_message_len + 4) ++ le32(0)), .bad_length);
    try expectFailure(&(le64(0) ++ le32(0xfffffffc) ++ le32(0)), .bad_length);
}

test "malformed: length not a multiple of 4" {
    if (!isLittle()) return error.SkipZigTest;
    try expectFailure(&(le64(0) ++ le32(18) ++ le32(0) ++ [_]u8{ 1, 0 }), .bad_length);
}

test "max_message_len itself is accepted" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    // An unknown opcode on ei_handshake, max length, skipped; then a valid message.
    var big: [max_message_len]u8 = [_]u8{0} ** max_message_len;
    big[0..16].* = hdr(0, max_message_len, 77);
    try p.feed(&big);
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1)));
    p.r.onReadable();
    try testing.expect(p.r.failure == null);
    try testing.expectEqual(CONN, p.r.connection_id);
}

test "malformed: truncated arguments and strings" {
    if (!isLittle()) return error.SkipZigTest;
    // connection event with the version missing
    try expectFailure(&(hdr(0, 28, 2) ++ le32(1) ++ le64(CONN)), .truncated);
    // interface_version whose string length runs past the message
    try expectFailure(&(hdr(0, 28, 1) ++ le32(100) ++ "ei_s".* ++ le32(1)), .truncated);
    // string without its NUL
    try expectFailure(&(hdr(0, 28, 1) ++ le32(4) ++ "ei_s".* ++ le32(1)), .truncated);
}

test "unknown objects and unknown opcodes are skipped by length" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&(hdr(0xff0000000000abcd, 24, 1) ++ le32(1) ++ le32(2) ++ // unknown server object
        hdr(5, 20, 0) ++ le32(0) ++ // unknown client object
        hdr(0, 20, 9) ++ le32(0) ++ // unknown handshake opcode
        hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 24, 42) ++ le64(0) ++ // unknown connection opcode
        hdr(0, 20, 0) ++ le32(0) ++ // handshake is gone: skipped, not a protocol error
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2) ++
        hdr(SEAT, 16, 3)));
    p.r.onReadable();
    try testing.expectEqualDeep(@as(?Event, .ready), p.r.nextEvent());
    try testing.expect(p.r.nextEvent() == null);
    try testing.expect(p.r.failure == null);
}

test "events of a destroyed device are skipped" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&(golden_setup ++
        hdr(PDEV, 20, 0) ++ le32(20) ++ // ei_device.destroyed while emulating
        hdr(PTR, 24, 1) ++ le32(0) ++ le32(0) ++ // its pointer is gone too
        hdr(PDEV, 28, 11) ++ le32(21) ++ le64(5)));
    p.r.onReadable();
    var got: [16]Event = undefined;
    const n = p.collect(&got);
    try expectEvents(&[_]Event{
        .ready,
        .{ .start_emulating = .{ .sequence = 7 } },
        .{ .start_emulating = .{ .sequence = 7 } },
        .stop_emulating,
    }, got[0..n]);
    try testing.expect(p.r.failure == null);
}

test "server ids are required for server-created objects" {
    if (!isLittle()) return error.SkipZigTest;
    try expectFailure(&(hdr(0, 32, 2) ++ le32(1) ++ le64(7) ++ le32(1)), .protocol);
    try expectFailure(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 3) ++ le64(9) ++ le32(1)), .protocol);
    try expectFailure(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 1) ++ le64(CONN) ++ le32(1)), .protocol); // duplicate id
}

test "object versions above ours or zero are rejected" {
    if (!isLittle()) return error.SkipZigTest;
    try expectFailure(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(2)), .version);
    try expectFailure(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(0)), .version);
    try expectFailure(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 3) ++ le64(0xff000000000000aa) ++ le32(2)), .version);
}

test "input while not emulating is a protocol error (like libei)" {
    if (!isLittle()) return error.SkipZigTest;
    const setup_no_start = golden_setup[0 .. golden_setup.len - 48];
    try expectFailure(setup_no_start ++ hdr(PTR, 24, 1) ++ le32(0) ++ le32(0), .protocol);
    try expectFailure(setup_no_start ++ hdr(PDEV, 20, 10) ++ le32(9), .protocol);
    try expectFailure(setup_no_start ++ hdr(PDEV, 28, 11) ++ le32(9) ++ le64(1), .protocol);
    // start twice
    try expectFailure(&(golden_setup ++ hdr(PDEV, 24, 9) ++ le32(9) ++ le32(8)), .protocol);
}

test "EOF ends the connection" {
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    closeFd(p.peer);
    p.peer = -1;
    p.r.onReadable();
    try testing.expectEqualDeep(@as(?Event, .disconnected), p.r.nextEvent());
    try testing.expect(p.r.nextEvent() == null);
    try testing.expectEqual(@as(?Failure, .eof), p.r.failure);
    try testing.expectEqual(@as(posix.fd_t, -1), p.r.fd());
}

test "EOF after complete messages delivers them first" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&golden_setup);
    closeFd(p.peer);
    p.peer = -1;
    p.r.onReadable();
    var got: [16]Event = undefined;
    const n = p.collect(&got);
    try testing.expectEqual(@as(usize, 4), n);
    try testing.expectEqualDeep(Event.ready, got[0]);
    try testing.expectEqualDeep(Event.disconnected, got[3]);
}

test "object table overflow ends the connection" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1)));
    // connection + sync callback + 62 seats = 64 objects: fits.
    var i: u64 = 1;
    while (i <= 62) : (i += 1) {
        var m = Msg.init(CONN, connection_ev.seat);
        m.putU64(server_id_base + i);
        m.putU32(1);
        try p.feed(m.bytes().?);
    }
    p.r.onReadable();
    try testing.expect(p.r.failure == null);
    var m = Msg.init(CONN, connection_ev.seat);
    m.putU64(server_id_base + 100);
    m.putU32(1);
    try p.feed(m.bytes().?);
    p.r.onReadable();
    try testing.expectEqualDeep(@as(?Event, .disconnected), p.r.nextEvent());
    try testing.expectEqual(@as(?Failure, .too_many_objects), p.r.failure);
}

test "destroyed objects free their slots" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(1, 24, 0) ++ le64(0))); // ei_callback.done frees the callback
    var i: u64 = 1;
    while (i <= 200) : (i += 1) {
        var m = Msg.init(CONN, connection_ev.seat);
        m.putU64(server_id_base + i);
        m.putU32(1);
        try p.feed(m.bytes().?);
        m = Msg.init(server_id_base + i, seat_ev.destroyed);
        m.putU32(1);
        try p.feed(m.bytes().?);
        p.r.onReadable();
    }
    try testing.expect(p.r.failure == null);
    try testing.expect(p.r.find(1) == null);
}

test "server disconnected event ends the connection without a disconnect request" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var buf: [2048]u8 = undefined;
    _ = try p.output(&buf);
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1)));
    p.r.onReadable();
    _ = try p.output(&buf); // sync
    try p.feed(&(hdr(CONN, 32, 0) ++ le32(9) ++ le32(3) ++ le32(4) ++ "bad\x00".* ++
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2)));
    p.r.onReadable();
    try testing.expectEqualDeep(@as(?Event, .disconnected), p.r.nextEvent());
    try testing.expect(p.r.nextEvent() == null);
    try testing.expectEqual(@as(?Failure, .server_disconnected), p.r.failure);
    try testing.expectEqual(@as(?u32, 3), p.r.server_reason);
    try testing.expectEqual(@as(u32, 9), p.r.last_serial);
    try testing.expectEqual(@as(usize, 0), (try p.output(&buf)).len);
}

test "event queue backpressure loses nothing" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&golden_setup);
    const count = 1000;
    var i: usize = 0;
    var batch: [50 * 24]u8 = undefined;
    while (i < count) : (i += 50) {
        for (0..50) |j| batch[j * 24 ..][0..24].* = hdr(PTR, 24, 1) ++ le32(0x3f800000) ++ le32(0);
        try p.feed(&batch);
    }
    var motions: usize = 0;
    var other: usize = 0;
    var rounds: usize = 0;
    while (rounds < 100) : (rounds += 1) {
        p.r.onReadable();
        var any = false;
        while (p.r.nextEvent()) |e| {
            any = true;
            switch (e) {
                .motion => |m| {
                    try testing.expectEqual(@as(f32, 1.0), m.dx);
                    motions += 1;
                },
                else => other += 1,
            }
        }
        if (!any) break;
    }
    try testing.expectEqual(@as(usize, count), motions);
    try testing.expectEqual(@as(usize, 3), other);
    try testing.expect(p.r.failure == null);
}

test "nextEvent resumes parsing input buffered during backpressure" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    const count = 280; // more than the free event slots, and all of it fits in one read
    var batch: [count * 24]u8 = undefined;
    for (0..count) |j| batch[j * 24 ..][0..24].* = hdr(PTR, 24, 1) ++ le32(0x3f800000) ++ le32(0);
    try p.feed(&golden_setup);
    try p.feed(&batch);
    p.r.onReadable(); // exactly once
    var buf: [4]u8 = undefined;
    try testing.expectEqual(linux.E.AGAIN, sysErr(linux.recvfrom(p.r.sock, &buf, buf.len, linux.MSG.DONTWAIT | linux.MSG.PEEK, null, null)));
    var motions: usize = 0;
    while (p.r.nextEvent()) |e| {
        if (e == .motion) motions += 1;
    }
    try testing.expectEqual(@as(usize, count), motions);
    try testing.expect(p.r.failure == null);
}

fn pingFlood(comptime n: usize) [n * 28]u8 {
    var pings: [n * 28]u8 = undefined;
    for (0..n) |i| {
        var m = Msg.init(CONN, connection_ev.ping);
        m.putU64(0xff00000000001000 + @as(u64, i));
        m.putU32(1);
        @memcpy(pings[i * 28 ..][0..28], m.bytes().?);
    }
    return pings;
}

test "output overflow ends the connection when the socket takes nothing more" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    // The smallest send buffer: the pongs cannot all be written, the peer never reads.
    try posix.setsockopt(p.r.sock, posix.SOL.SOCKET, posix.SO.SNDBUF, &std.mem.toBytes(@as(c_int, 1)));
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1)));
    // 1000 pings in one send (many small sends would fill the socket's skb budget).
    try p.feed(&pingFlood(1000));
    p.r.onReadable();
    try testing.expectEqual(@as(?Failure, .output_overflow), p.r.failure);
}

test "a ping flood in one onReadable: pongs are written between reads" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var buf: [2048]u8 = undefined;
    _ = try p.output(&buf); // the handshake
    try p.feed(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1)));
    // 1000 pings: 24000 bytes of pongs, three times out_buf.
    try p.feed(&pingFlood(1000));
    p.r.onReadable(); // once, and no flush by the caller
    try testing.expect(p.r.failure == null);
    var got: [32 * 1024]u8 = undefined;
    var n: usize = 0;
    while (n < got.len) {
        const rc = linux.recvfrom(p.peer, got[n..].ptr, got.len - n, linux.MSG.DONTWAIT, null, null);
        if (sysErr(rc) != .SUCCESS or rc == 0) break;
        n += rc;
    }
    // sync (28) and 1000 pongs (24 each); maybe a last part still queued.
    try testing.expect(n + p.r.out_len == 28 + 1000 * 24);
    try testing.expect(p.r.out_len < out_buf_len);
}

test "onReadable reads at most max_read_per_call bytes" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    // 96 KiB of messages for an unknown object: skipped, no events, no answers.
    var junk: [96 * 1024]u8 = undefined;
    var i: usize = 0;
    while (i < junk.len) : (i += 16) junk[i..][0..16].* = hdr(0xff0000000000abcd, 16, 1);
    try p.feed(&junk);
    p.r.onReadable();
    var b: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), linux.recvfrom(p.r.sock, &b, 1, linux.MSG.DONTWAIT | linux.MSG.PEEK, null, null));
    p.r.onReadable();
    try testing.expectEqual(linux.E.AGAIN, sysErr(linux.recvfrom(p.r.sock, &b, 1, linux.MSG.DONTWAIT | linux.MSG.PEEK, null, null)));
    try testing.expect(p.r.failure == null);
    try testing.expectEqual(@as(usize, 0), p.r.in_len);
}

test "non-finite floats become 0" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&(golden_setup ++ hdr(PTR, 24, 1) ++ le32(0x7fc00000) ++ le32(0xff800000)));
    p.r.onReadable();
    var got: [8]Event = undefined;
    const n = p.collect(&got);
    try testing.expectEqualDeep(Event{ .motion = .{ .dx = 0, .dy = 0 } }, got[n - 1]);
}

fn pump(r: *Receiver, f: *FakeEis) !void {
    for (0..8) |_| {
        r.flush();
        try f.serve();
        r.onReadable();
    }
}

const Flow = struct {
    r: Receiver,
    f: FakeEis,

    fn init(self: *Flow, device_version: u32) !void {
        const fds = try socketPair();
        self.r = Receiver.init(fds[0], "ugreen-link");
        self.f = try FakeEis.init(fds[1], device_version);
        try self.r.start();
        try pump(&self.r, &self.f);
    }
    fn deinit(self: *Flow) void {
        self.r.deinit();
        self.f.deinit();
    }
    fn drain(self: *Flow, out: []Event) usize {
        var n: usize = 0;
        while (self.r.nextEvent()) |e| {
            if (n < out.len) out[n] = e;
            n += 1;
        }
        return n;
    }
};

test "FakeEis: handshake as KWin sees it" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.deinit();
    try testing.expectEqual(@as(?u32, 1), t.f.handshake_version);
    try testing.expectEqual(@as(?u32, context_type_receiver), t.f.context_type);
    try testing.expectEqualStrings("ugreen-link", t.f.name_buf[0..t.f.name_len]);
    const expect_versions = [FakeEis.all_names.len]u32{ 1, 1, 1, 2, 3, 1, 1, 0, 1, 1, 0, 0 };
    try testing.expectEqualSlices(u32, &expect_versions, &t.f.client_versions);
    try testing.expectEqual(@as(u32, 1), t.f.pongs); // libeis' forced initial ping
    try testing.expectEqual(@as(u32, 1), t.f.syncs);
    try testing.expectEqual(@as(u32, 2), t.r.versions[@intFromEnum(Interface.device)]);
}

test "FakeEis: bind sends only pointer|button|scroll|keyboard, no absolute device" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.deinit();
    try testing.expectEqual(@as(?u64, libeis_cap.pointer | libeis_cap.button | libeis_cap.scroll | libeis_cap.keyboard), t.f.bound_caps);
    try testing.expectEqual(@as(u32, 1), t.f.binds);
    try testing.expectEqual(@as(u64, 0), t.f.abs_dev);
    try testing.expect(t.f.pointer_dev != 0 and t.f.keyboard_dev != 0);
}

test "FakeEis: full flow" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.deinit();
    try t.f.startEmulating(42);
    try t.f.modifiers(0, 0x10, 0, 0);
    try t.f.motion(3, -4);
    try t.f.button(0x111, true);
    try t.f.frame(1000);
    try t.f.scrollDiscrete(0, -120);
    try t.f.scroll(0, 2.5);
    try t.f.scrollStop(false, true, false);
    try t.f.scrollStop(true, false, true);
    try t.f.frame(2000);
    try t.f.key(30, true);
    try t.f.keyboardFrame(3000);
    try t.f.key(30, false);
    try t.f.keyboardFrame(4000);
    try t.f.button(0x111, false);
    try t.f.frame(5000);
    try t.f.stopEmulating();
    try pump(&t.r, &t.f);
    var got: [32]Event = undefined;
    const n = t.drain(&got);
    try expectEvents(&[_]Event{
        .ready,
        .{ .start_emulating = .{ .sequence = 42 } },
        .{ .start_emulating = .{ .sequence = 42 } },
        .{ .motion = .{ .dx = 3, .dy = -4 } },
        .{ .button = .{ .code = 0x111, .pressed = true } },
        .{ .frame = .{ .timestamp_us = 1000 } },
        .{ .scroll_discrete = .{ .dx = 0, .dy = -120 } },
        .{ .scroll = .{ .dx = 0, .dy = 2.5 } },
        .{ .scroll_stop = .{ .x = false, .y = true } },
        .{ .scroll_cancel = .{ .x = true, .y = false } },
        .{ .frame = .{ .timestamp_us = 2000 } },
        .{ .key = .{ .code = 30, .pressed = true } },
        .{ .frame = .{ .timestamp_us = 3000 } },
        .{ .key = .{ .code = 30, .pressed = false } },
        .{ .frame = .{ .timestamp_us = 4000 } },
        .{ .button = .{ .code = 0x111, .pressed = false } },
        .{ .frame = .{ .timestamp_us = 5000 } },
        .stop_emulating,
        .stop_emulating,
    }, got[0..n]);
    // A second activation works too.
    try t.f.startEmulating(43);
    try pump(&t.r, &t.f);
    try testing.expectEqualDeep(@as(?Event, .{ .start_emulating = .{ .sequence = 43 } }), t.r.nextEvent());
    try testing.expect(t.r.failure == null);
}

test "FakeEis: ping is answered" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.deinit();
    try t.f.ping();
    try pump(&t.r, &t.f);
    try testing.expectEqual(@as(u32, 2), t.f.pongs);
    try t.f.ping();
    try t.f.ping();
    try pump(&t.r, &t.f);
    try testing.expectEqual(@as(u32, 4), t.f.pongs);
    try testing.expectEqualSlices(u64, &([_]u64{0} ** 8), &t.f.pings);
    try testing.expect(t.r.failure == null);
}

test "FakeEis: keymap fd is closed by the receiver" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.deinit();
    try testing.expect(t.f.keymap_peer >= 0);
    var b: [1]u8 = undefined;
    const rc = linux.read(t.f.keymap_peer, &b, 1);
    try testing.expectEqual(linux.E.SUCCESS, sysErr(rc));
    try testing.expectEqual(@as(usize, 0), rc); // EOF: no copy of the sent end is open
    try testing.expectEqual(@as(usize, 0), t.r.fd_count);
}

test "unconsumed fds are closed on deinit" {
    if (!isLittle()) return error.SkipZigTest;
    const fds = try socketPair();
    var r = Receiver.init(fds[0], "x");
    var f = FakeEis{ .sock = fds[1] };
    defer f.deinit();
    const pair = try socketPair();
    defer closeFd(pair[1]);
    // With the first half of a message, which never completes.
    try f.sendWithFd(hdr(0, 20, 0)[0..8], pair[0]);
    closeFd(pair[0]);
    r.onReadable();
    try testing.expectEqual(@as(usize, 1), r.fd_count);
    var b: [1]u8 = undefined;
    try testing.expectEqual(linux.E.AGAIN, sysErr(linux.read(pair[1], &b, 1)));
    r.deinit();
    try testing.expectEqual(@as(usize, 0), linux.read(pair[1], &b, 1));
}

test "too many unconsumed fds end the connection and are closed" {
    if (!isLittle()) return error.SkipZigTest;
    const fds = try socketPair();
    var r = Receiver.init(fds[0], "x");
    defer r.deinit();
    var f = FakeEis{ .sock = fds[1] };
    defer f.deinit();
    var peers: [max_fds + 1]posix.fd_t = undefined;
    // One fd with each of the first bytes of a message: all held until it completes.
    const head = hdr(0, 20, 0);
    for (&peers, 0..) |*peer, i| {
        const pair = try socketPair();
        try f.sendWithFd(head[i..][0..1], pair[0]);
        closeFd(pair[0]);
        peer.* = pair[1];
    }
    defer for (peers) |peer| closeFd(peer);
    r.onReadable();
    try testing.expectEqual(@as(?Failure, .too_many_fds), r.failure);
    var b: [1]u8 = undefined;
    for (peers) |peer| try testing.expectEqual(@as(usize, 0), linux.read(peer, &b, 1));
}

/// sendmsg `bytes` with `fds` attached.
fn sendFds(sock: posix.fd_t, bytes: []const u8, fds: []const posix.fd_t) !void {
    var cbuf: [cmsg_hdr_len + 4 * 16]u8 align(@alignOf(usize)) = [_]u8{0} ** (cmsg_hdr_len + 4 * 16);
    @memcpy(cbuf[0..@sizeOf(usize)], &std.mem.toBytes(@as(usize, cmsg_hdr_len + 4 * fds.len)));
    @memcpy(cbuf[@sizeOf(usize)..][0..4], &std.mem.toBytes(@as(i32, linux.SOL.SOCKET)));
    @memcpy(cbuf[@sizeOf(usize) + 4 ..][0..4], &std.mem.toBytes(scm_rights));
    for (fds, 0..) |f, i| @memcpy(cbuf[cmsg_hdr_len + 4 * i ..][0..4], &std.mem.toBytes(@as(i32, f)));
    const iov = [1]posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const clen = std.mem.alignForward(usize, cmsg_hdr_len + 4 * fds.len, @sizeOf(usize));
    const msg = linux.msghdr_const{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &cbuf, .controllen = clen, .flags = 0 };
    if (linux.sendmsg(sock, &msg, linux.MSG.NOSIGNAL) != bytes.len) return error.Io;
}

/// True once every copy of the other end of `peer`'s socket pair is closed.
fn peerClosed(peer: posix.fd_t) bool {
    var b: [1]u8 = undefined;
    return linux.recvfrom(peer, &b, 1, linux.MSG.DONTWAIT, null, null) == 0;
}

test "fds the kernel truncated (MSG_CTRUNC) end the connection" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    var ends: [max_fds + 1]posix.fd_t = undefined;
    var peers: [max_fds + 1]posix.fd_t = undefined;
    for (&ends, &peers) |*e, *peer| {
        const pair = try socketPair();
        e.* = pair[0];
        peer.* = pair[1];
    }
    defer for (peers) |peer| closeFd(peer);
    // One send with more fds than the control buffer holds; the first bytes of a message.
    try sendFds(p.peer, hdr(0, 20, 0)[0..8], &ends);
    for (ends) |e| closeFd(e);
    p.r.onReadable();
    try testing.expectEqual(@as(?Failure, .too_many_fds), p.r.failure);
    for (peers) |peer| try testing.expect(peerClosed(peer));
}

test "the fd of a skipped message is closed and not given to a later keymap" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&golden_setup);
    p.r.onReadable();
    const a = try socketPair();
    defer closeFd(a[1]);
    const b = try socketPair();
    defer closeFd(b[1]);
    // A keymap for an unknown keyboard (skipped) with fd a, then the real keymap with fd b.
    try sendFds(p.peer, &(hdr(0xff0000000000abcd, 24, keyboard_ev.keymap) ++ le32(1) ++ le32(4096)), &.{a[0]});
    try sendFds(p.peer, &(hdr(KBD, 24, keyboard_ev.keymap) ++ le32(1) ++ le32(4096)), &.{b[0]});
    closeFd(a[0]);
    closeFd(b[0]);
    p.r.onReadable();
    try testing.expect(p.r.failure == null);
    try testing.expectEqual(@as(usize, 0), p.r.fd_count);
    try testing.expect(peerClosed(a[1]));
    try testing.expect(peerClosed(b[1]));
}

test "seat destroyed: its devices and their interfaces go with it" {
    if (!isLittle()) return error.SkipZigTest;
    var p: RawPair = undefined;
    try p.init();
    defer p.deinit();
    try p.feed(&(golden_setup ++
        hdr(SEAT, 20, seat_ev.destroyed) ++ le32(30) ++
        hdr(PTR, 24, 1) ++ le32(0) ++ le32(0) ++ // skipped: the pointer is gone
        hdr(PDEV, 28, 11) ++ le32(31) ++ le64(5)));
    p.r.onReadable();
    var got: [16]Event = undefined;
    const n = p.collect(&got);
    try expectEvents(&[_]Event{
        .ready,
        .{ .start_emulating = .{ .sequence = 7 } },
        .{ .start_emulating = .{ .sequence = 7 } },
        .stop_emulating,
        .stop_emulating,
    }, got[0..n]);
    try testing.expect(p.r.failure == null);
    for ([_]u64{ SEAT, PDEV, PTR, SCR, BTN, KDEV, KBD }) |id| try testing.expect(p.r.find(id) == null);
}

test "a device announcing the same interface twice is a protocol error" {
    if (!isLittle()) return error.SkipZigTest;
    try expectFailure(&(hdr(0, 32, 2) ++ le32(1) ++ le64(CONN) ++ le32(1) ++
        hdr(CONN, 28, 1) ++ le64(SEAT) ++ le32(2) ++
        hdr(SEAT, 28, 4) ++ le64(PDEV) ++ le32(2) ++
        hdr(PDEV, 44, 5) ++ le64(PTR) ++ le32(11) ++ "ei_pointer\x00\x00".* ++ le32(1) ++
        hdr(PDEV, 44, 5) ++ le64(SCR) ++ le32(11) ++ "ei_pointer\x00\x00".* ++ le32(1)), .protocol);
}

test "FakeEis: ei_device v3 sends ready and devices resume after it" {
    var t: Flow = undefined;
    try t.init(3);
    defer t.deinit();
    try testing.expectEqual(@as(u32, 2), t.f.readies);
    try t.f.startEmulating(5);
    try t.f.motion(1, 1);
    try pump(&t.r, &t.f);
    var got: [8]Event = undefined;
    const n = t.drain(&got);
    try expectEvents(&[_]Event{
        .ready,
        .{ .start_emulating = .{ .sequence = 5 } },
        .{ .start_emulating = .{ .sequence = 5 } },
        .{ .motion = .{ .dx = 1, .dy = 1 } },
    }, got[0..n]);
}

test "FakeEis: ei_device v2 (KWin) gets no ready" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.deinit();
    try testing.expectEqual(@as(u32, 0), t.f.readies);
}

test "FakeEis: pause while emulating emits stop_emulating" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.deinit();
    try t.f.startEmulating(1);
    try t.f.pause();
    try pump(&t.r, &t.f);
    var got: [8]Event = undefined;
    const n = t.drain(&got);
    try expectEvents(&[_]Event{
        .ready,
        .{ .start_emulating = .{ .sequence = 1 } },
        .{ .start_emulating = .{ .sequence = 1 } },
        .stop_emulating,
        .stop_emulating,
    }, got[0..n]);
    // Paused devices may not start emulating.
    try t.f.startEmulating(2);
    try pump(&t.r, &t.f);
    try testing.expectEqualDeep(@as(?Event, .disconnected), t.r.nextEvent());
    try testing.expectEqual(@as(?Failure, .protocol), t.r.failure);
}

test "FakeEis: server disconnect" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.deinit();
    try t.f.disconnect();
    try pump(&t.r, &t.f);
    var got: [4]Event = undefined;
    const n = t.drain(&got);
    try testing.expectEqualDeep(Event.disconnected, got[n - 1]);
    try testing.expectEqual(@as(?Failure, .server_disconnected), t.r.failure);
    try testing.expectEqual(@as(?u32, 0), t.r.server_reason);
    try testing.expect(!t.f.client_disconnected);
}

test "FakeEis: a protocol error sends ei_connection.disconnect" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.deinit();
    try t.f.motion(1, 1); // not emulating
    try pump(&t.r, &t.f);
    var got: [4]Event = undefined;
    const n = t.drain(&got);
    try testing.expectEqualDeep(Event.disconnected, got[n - 1]);
    try testing.expectEqual(@as(?Failure, .protocol), t.r.failure);
    try t.f.serve();
    try testing.expect(t.f.client_disconnected);
}

test "FakeEis: deinit sends ei_connection.disconnect" {
    var t: Flow = undefined;
    try t.init(2);
    t.r.deinit();
    try t.f.serve();
    try testing.expect(t.f.client_disconnected);
    try testing.expect(t.f.eof);
    t.f.deinit();
}

test "FakeEis: EOF from the server" {
    var t: Flow = undefined;
    try t.init(2);
    defer t.r.deinit();
    t.f.deinit();
    t.r.onReadable();
    var got: [4]Event = undefined;
    const n = t.drain(&got);
    try testing.expectEqualDeep(Event.disconnected, got[n - 1]);
    try testing.expectEqual(@as(?Failure, .eof), t.r.failure);
}

test "start after disconnect fails" {
    const fds = try socketPair();
    closeFd(fds[1]);
    var r = Receiver.init(fds[0], "x");
    defer r.deinit();
    r.onReadable();
    try testing.expectError(error.Disconnected, r.start());
}
