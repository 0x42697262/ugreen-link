// SPDX-License-Identifier: GPL-3.0-or-later
//! Minimal Linux usbfs (/dev/bus/usb/BBB/DDD) bindings. No libusb, no libc.
//! Struct layouts and ioctl numbers follow <linux/usbdevice_fs.h>; the tests pin the x86_64
//! values (taken from the kernel UAPI header with `zig cc`).
//!
//! The public surface is deliberately narrow: `Port` exposes only what the Bulk-Only transport
//! and the driver detach/re-attach logic need, and every interface-level operation is hard-wired
//! to interface 0 (`storage_interface`). Interface 1 (HID: the other PC's input) cannot be named
//! through this module. Raw ioctl and control-transfer helpers are file-private.
//!
//! URB rule: `Port.bulk` never returns while its URB is still owned by the kernel. A URB that is
//! not reaped normally is discarded and reaped with the blocking USBDEVFS_REAPURB; if even that
//! fails, the fd is closed (which kills every URB synchronously) and the port is poisoned.
//!
//! System calls go through `Sys` so tests can script the kernel side (`FakeSys`).

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const IOCTL = linux.IOCTL;

/// The only interface this module ever names (Mass Storage, Bulk-Only).
pub const storage_interface: u8 = 0;

pub const CtrlTransfer = extern struct {
    bRequestType: u8,
    bRequest: u8,
    wValue: u16,
    wIndex: u16,
    wLength: u16,
    timeout: u32,
    data: ?*anyopaque,
};

pub const Urb = extern struct {
    type: u8,
    endpoint: u8,
    status: i32 = 0,
    flags: u32 = 0,
    buffer: ?*anyopaque,
    buffer_length: i32,
    actual_length: i32 = 0,
    start_frame: i32 = 0,
    /// Union with stream_id; unused for plain bulk.
    number_of_packets: i32 = 0,
    error_count: i32 = 0,
    signr: u32 = 0,
    usercontext: ?*anyopaque = null,
    // iso_frame_desc[] flexible array omitted: not used.
};

pub const IoctlReq = extern struct {
    ifno: i32,
    ioctl_code: i32,
    data: ?*anyopaque,
};

pub const max_driver_name = 255;

pub const GetDriver = extern struct {
    interface: u32,
    driver: [max_driver_name + 1]u8,
};

pub const urb_type_bulk: u8 = 3;

pub const CONTROL = IOCTL.IOWR('U', 0, CtrlTransfer);
pub const GETDRIVER = IOCTL.IOW('U', 8, GetDriver);
pub const SUBMITURB = IOCTL.IOR('U', 10, Urb);
pub const DISCARDURB = IOCTL.IO('U', 11);
pub const REAPURB = IOCTL.IOW('U', 12, ?*anyopaque);
pub const REAPURBNDELAY = IOCTL.IOW('U', 13, ?*anyopaque);
pub const CLAIMINTERFACE = IOCTL.IOR('U', 15, c_uint);
pub const RELEASEINTERFACE = IOCTL.IOR('U', 16, c_uint);
pub const IOCTL_ = IOCTL.IOWR('U', 18, IoctlReq);
pub const CLEAR_HALT = IOCTL.IOR('U', 21, c_uint);
pub const DISCONNECT = IOCTL.IO('U', 22);
pub const CONNECT = IOCTL.IO('U', 23);
pub const GET_CAPABILITIES = IOCTL.IOR('U', 26, u32);

comptime {
    std.debug.assert(@sizeOf(CtrlTransfer) == 24);
    std.debug.assert(@sizeOf(Urb) == 56);
    std.debug.assert(@offsetOf(Urb, "buffer") == 16);
    std.debug.assert(@offsetOf(Urb, "actual_length") == 28);
    std.debug.assert(@offsetOf(Urb, "usercontext") == 48);
    std.debug.assert(@sizeOf(IoctlReq) == 16);
    std.debug.assert(@sizeOf(GetDriver) == 260);
}

/// Bulk-Only Mass Storage Reset setup packet: bmRequestType 0x21 (class, interface),
/// bRequest 0xFF, wValue 0, wIndex = interface 0, wLength 0.
pub const mass_storage_reset_setup = [setup_len]u8{ 0x21, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
/// Control setup packet (USB 2.0 9.3): bmRequestType, bRequest, then u16 wValue, wIndex, wLength.
pub const setup_len = 8;
pub const setup_request_type_offset = 0;
pub const setup_request_offset = 1;
pub const setup_value_offset = 2;
pub const setup_index_offset = 4;
pub const setup_length_offset = 6;
/// The Mass Storage Reset's control timeout.
pub const mass_storage_reset_timeout_ms: u32 = 5000;
/// bEndpointAddress bit 7: an IN endpoint.
pub const endpoint_dir_in: u8 = 0x80;
/// The largest errno a negative URB status may carry (MAX_ERRNO in <linux/err.h>).
pub const max_errno = 4095;

fn readSetupU16(s: *const [setup_len]u8, offset: usize) u16 {
    return std.mem.readInt(u16, s[offset..][0..@sizeOf(u16)], .little);
}

fn writeSetupU16(s: *[setup_len]u8, offset: usize, v: u16) void {
    std.mem.writeInt(u16, s[offset..][0..@sizeOf(u16)], v, .little);
}

pub const Error = error{
    /// ENODEV / ESHUTDOWN: the device went away (re-enumeration after a switch, unplug).
    DeviceLost,
    /// EACCES / EPERM.
    PermissionDenied,
    /// EBUSY: interface claimed by another process / driver already bound.
    Busy,
    /// Timed out.
    Timeout,
    /// EPIPE on a control transfer.
    Stall,
    /// Babble / CRC / protocol errors on the bus (EOVERFLOW, EPROTO, EILSEQ, ETIME).
    TransferFailed,
    /// A URB could not be reaped; the fd was closed to kill it. No further I/O on this port.
    Poisoned,
    Unexpected,
};

fn mapErrno(e: linux.E) Error {
    return switch (e) {
        .NODEV, .SHUTDOWN, .NXIO => error.DeviceLost,
        .ACCES, .PERM => error.PermissionDenied,
        .BUSY => error.Busy,
        .TIMEDOUT => error.Timeout,
        .PIPE => error.Stall,
        .OVERFLOW, .PROTO, .ILSEQ, .TIME, .REMOTEIO => error.TransferFailed,
        else => error.Unexpected,
    };
}

// ---------------------------------------------------------------------------------------------
// System call indirection
// ---------------------------------------------------------------------------------------------

pub const Sys = struct {
    ctx: ?*anyopaque = null,
    /// Raw ioctl: returns the kernel result (negative errno encoded as in linux.ioctl).
    ioctl: *const fn (ctx: ?*anyopaque, fd: posix.fd_t, req: u32, arg: usize) usize,
    /// poll(POLLOUT): returns revents (0 on timeout).
    poll: *const fn (ctx: ?*anyopaque, fd: posix.fd_t, timeout_ms: i32) i16,
    /// open(path, O_RDWR|O_CLOEXEC): returns the fd or a negative errno as usize.
    open: *const fn (ctx: ?*anyopaque, path: [*:0]const u8) usize,
    close: *const fn (ctx: ?*anyopaque, fd: posix.fd_t) void,
};

fn realIoctl(_: ?*anyopaque, fd: posix.fd_t, req: u32, arg: usize) usize {
    return linux.ioctl(fd, req, arg);
}
fn realPoll(_: ?*anyopaque, fd: posix.fd_t, timeout_ms: i32) i16 {
    var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    const rc = linux.poll(&pfd, 1, timeout_ms);
    if (linux.E.init(rc) != .SUCCESS) return 0;
    return pfd[0].revents;
}
fn realOpen(_: ?*anyopaque, path: [*:0]const u8) usize {
    return linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
}
fn realClose(_: ?*anyopaque, fd: posix.fd_t) void {
    _ = linux.close(fd);
}

pub const real_sys = Sys{ .ioctl = realIoctl, .poll = realPoll, .open = realOpen, .close = realClose };

const IoctlResult = union(enum) { ok: usize, err: linux.E };

// ---------------------------------------------------------------------------------------------
// Port: one open usbfs node
// ---------------------------------------------------------------------------------------------

/// The port whose interface 0 is detached right now (one device per process), for crash-time
/// re-attach (`transport.panicReattach`). `Port.close` marks it closed, so the stale fd number
/// is never used; the node is reopened instead.
pub var crash_port: ?Port = null;

pub const BulkResult = struct {
    /// Bytes actually transferred (valid even when the endpoint stalled).
    actual: usize,
    /// The endpoint returned STALL (-EPIPE). The caller must clear the halt.
    stalled: bool,
};

pub const Port = struct {
    fd: posix.fd_t,
    sys: *const Sys = &real_sys,
    /// Set after a URB could not be reaped and the fd was closed. All I/O then fails.
    poisoned: bool = false,
    path_buf: [path_buf_len]u8 = [_]u8{0} ** path_buf_len,
    path_len: u8 = 0,

    /// The device node path, NUL-terminated ("/dev/bus/usb/BBB/DDD").
    pub const path_buf_len = 32;

    pub fn init(fd: posix.fd_t, node: []const u8, sys: *const Sys) Port {
        var p = Port{ .fd = fd, .sys = sys };
        const n = @min(node.len, p.path_buf.len - 1);
        @memcpy(p.path_buf[0..n], node[0..n]);
        p.path_len = @intCast(n);
        return p;
    }

    pub fn path(self: *const Port) [:0]const u8 {
        return self.path_buf[0..self.path_len :0];
    }

    fn ioctlRaw(self: *Port, req: u32, arg: usize) IoctlResult {
        if (self.poisoned) return .{ .err = .BADF };
        while (true) {
            const rc = self.sys.ioctl(self.sys.ctx, self.fd, req, arg);
            const e = linux.E.init(rc);
            if (e == .INTR) continue;
            if (e == .SUCCESS) return .{ .ok = rc };
            return .{ .err = e };
        }
    }

    fn ioctl(self: *Port, req: u32, arg: usize) Error!usize {
        if (self.poisoned) return error.Poisoned;
        return switch (self.ioctlRaw(req, arg)) {
            .ok => |v| v,
            .err => |e| mapErrno(e),
        };
    }

    pub fn claim(self: *Port) Error!void {
        var n: c_uint = storage_interface;
        _ = try self.ioctl(CLAIMINTERFACE, @intFromPtr(&n));
    }

    pub fn release(self: *Port) Error!void {
        var n: c_uint = storage_interface;
        _ = try self.ioctl(RELEASEINTERFACE, @intFromPtr(&n));
    }

    /// Name of the kernel driver bound to interface 0, or null when none is bound.
    pub fn getDriver(self: *Port, buf: *GetDriver) Error!?[]const u8 {
        if (self.poisoned) return error.Poisoned;
        buf.* = .{ .interface = storage_interface, .driver = [_]u8{0} ** (max_driver_name + 1) };
        return switch (self.ioctlRaw(GETDRIVER, @intFromPtr(buf))) {
            .ok => std.mem.sliceTo(&buf.driver, 0),
            .err => |e| if (e == .NODATA) null else mapErrno(e),
        };
    }

    /// Unbind the kernel driver from interface 0 only (USBDEVFS_IOCTL + USBDEVFS_DISCONNECT).
    /// Returns false when no driver was bound.
    pub fn disconnectDriver(self: *Port) Error!bool {
        if (self.poisoned) return error.Poisoned;
        var req = IoctlReq{ .ifno = storage_interface, .ioctl_code = @bitCast(DISCONNECT), .data = null };
        return switch (self.ioctlRaw(IOCTL_, @intFromPtr(&req))) {
            .ok => true,
            .err => |e| if (e == .NODATA) false else mapErrno(e),
        };
    }

    /// Ask the kernel to probe drivers for interface 0 again (USBDEVFS_IOCTL + USBDEVFS_CONNECT).
    /// error.Busy means a driver is already bound.
    pub fn connectDriver(self: *Port) Error!void {
        var req = IoctlReq{ .ifno = storage_interface, .ioctl_code = @bitCast(CONNECT), .data = null };
        _ = try self.ioctl(IOCTL_, @intFromPtr(&req));
    }

    pub fn clearHalt(self: *Port, ep: u8) Error!void {
        var n: c_uint = ep;
        _ = try self.ioctl(CLEAR_HALT, @intFromPtr(&n));
    }

    /// Bulk-Only Mass Storage Reset on interface 0 (setup `21 FF 0000 0000 0000`).
    /// The only control transfer this program sends.
    pub fn massStorageReset(self: *Port) Error!void {
        const s = mass_storage_reset_setup;
        var ct = CtrlTransfer{
            .bRequestType = s[setup_request_type_offset],
            .bRequest = s[setup_request_offset],
            .wValue = readSetupU16(&s, setup_value_offset),
            .wIndex = readSetupU16(&s, setup_index_offset),
            .wLength = readSetupU16(&s, setup_length_offset),
            .timeout = mass_storage_reset_timeout_ms,
            .data = null,
        };
        _ = try self.ioctl(CONTROL, @intFromPtr(&ct));
    }

    /// Close the fd (idempotent; a poisoned port is already closed). If this is the port in
    /// `crash_port`, mark that copy closed too, so a crash handler never uses the stale fd number.
    pub fn close(self: *Port) void {
        if (self.poisoned) return;
        if (crash_port) |*c| {
            if (c.fd == self.fd and c.sys == self.sys) c.poisoned = true;
        }
        self.sys.close(self.sys.ctx, self.fd);
        self.poisoned = true;
    }

    /// Move ownership of the fd out of this value: the returned copy owns it, and closing this
    /// one afterwards is a no-op (prevents a double close of a reused fd number).
    pub fn take(self: *Port) Port {
        const owned = self.*;
        self.poisoned = true;
        return owned;
    }

    /// Close the fd so the kernel kills every URB of this file synchronously.
    fn poison(self: *Port) void {
        self.close();
    }

    /// One bulk transfer as a single URB, so a STALL still reports the bytes that arrived before
    /// it (USBDEVFS_BULK drops them). Waits with poll() against a monotonic deadline.
    /// Never returns while the URB is still owned by the kernel.
    pub fn bulk(self: *Port, endpoint: u8, buf: []u8, timeout_ms: u32) Error!BulkResult {
        if (self.poisoned) return error.Poisoned;
        var urb = Urb{
            .type = urb_type_bulk,
            .endpoint = endpoint,
            .buffer = if (buf.len > 0) buf.ptr else null,
            .buffer_length = std.math.cast(i32, buf.len) orelse return error.Unexpected,
        };
        // A failed submit leaves nothing in flight.
        _ = try self.ioctl(SUBMITURB, @intFromPtr(&urb));

        const start = std.time.Instant.now() catch return self.abandon(&urb, error.Unexpected);
        const timeout_ns: u64 = @as(u64, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            var reaped: ?*Urb = null;
            switch (self.ioctlRaw(REAPURBNDELAY, @intFromPtr(&reaped))) {
                .ok => {
                    if (reaped != &urb) {
                        // Not ours: impossible while the one-URB invariant holds. Kill everything.
                        self.poison();
                        return error.Poisoned;
                    }
                    return finish(&urb);
                },
                .err => |e| switch (e) {
                    .AGAIN => {},
                    else => return self.abandon(&urb, mapErrno(e)),
                },
            }
            const now = std.time.Instant.now() catch return self.abandon(&urb, error.Unexpected);
            const elapsed = now.since(start);
            if (elapsed >= timeout_ns) return self.abandon(&urb, error.Timeout);
            const left_ms = (timeout_ns - elapsed + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
            _ = self.sys.poll(self.sys.ctx, self.fd, @intCast(@min(left_ms, std.math.maxInt(i32))));
        }
    }

    /// Discard the in-flight URB and reap it with the blocking USBDEVFS_REAPURB. If the URB
    /// completed normally before the discard (status 0 or a stall) and the reason was a
    /// timeout, its result is still valid and returned. If it cannot be reaped, the port is
    /// poisoned (fd closed). Either way the URB is no longer in flight when this returns.
    fn abandon(self: *Port, urb: *Urb, reason: Error) Error!BulkResult {
        _ = self.ioctlRaw(DISCARDURB, @intFromPtr(urb)); // EINVAL if it already completed
        var reaped: ?*Urb = null;
        switch (self.ioctlRaw(REAPURB, @intFromPtr(&reaped))) {
            .ok => if (reaped != urb) {
                self.poison();
                return error.Poisoned;
            },
            .err => {
                self.poison();
                return if (reason == error.DeviceLost) error.DeviceLost else error.Poisoned;
            },
        }
        if (reason == error.Timeout and (urb.status == 0 or urb.status == -@as(i32, @intFromEnum(linux.E.PIPE))))
            return finish(urb);
        return reason;
    }
};

fn finish(urb: *const Urb) Error!BulkResult {
    const actual: usize = @intCast(@max(urb.actual_length, 0));
    if (urb.status == 0) return .{ .actual = actual, .stalled = false };
    if (urb.status > 0 or urb.status < -max_errno) return error.Unexpected;
    const e: linux.E = @enumFromInt(@as(u16, @intCast(-urb.status)));
    return switch (e) {
        .PIPE => .{ .actual = actual, .stalled = true },
        .NOENT, .CONNRESET => error.Timeout, // discarded
        else => mapErrno(e),
    };
}

// ---------------------------------------------------------------------------------------------
// FakeSys: scripted kernel side for tests (also used by tests in other files)
// ---------------------------------------------------------------------------------------------

pub const FakeSys = struct {
    pub const Kind = enum { claim, release, getdriver, disconnect, connect, clear_halt, control, submit, discard, reap, reap_block, open, close, other };

    pub const Event = struct {
        kind: Kind,
        fd: posix.fd_t = -1,
        /// Interface number for claim/release/getdriver/disconnect/connect.
        ifno: i32 = -1,
        /// Endpoint for clear_halt/submit.
        ep: u8 = 0,
        /// Control setup packet.
        setup: [setup_len]u8 = [_]u8{0} ** setup_len,
        /// First bytes of a submitted OUT buffer (CBWs are 31 bytes).
        data: [data_prefix_len]u8 = [_]u8{0} ** data_prefix_len,
        len: usize = 0,
        /// Signals blocked when the event happened (sigprocmask snapshot).
        blocked: linux.sigset_t = std.mem.zeroes(linux.sigset_t),
    };

    pub const UrbReply = struct {
        /// When the URB completes on its own. `.never` = only after DISCARDURB.
        when: enum { now, never } = .now,
        status: i32 = 0,
        /// For IN: bytes copied into the buffer. For OUT: ignored (actual = len unless set).
        data: []const u8 = &.{},
        actual: ?usize = null,
        /// Status/actual reported after a discard (kernel: -ENOENT for a killed URB).
        discard_status: i32 = -@as(i32, @intFromEnum(linux.E.NOENT)),
        /// The non-blocking reap hands back a pointer that is not the submitted URB.
        stale: bool = false,
    };

    /// The events recorded, the OUT bytes kept per event, the fd `open` hands out, and the
    /// longest sleep of a poll that sees nothing complete.
    pub const max_events = 64;
    pub const data_prefix_len = 32;
    pub const fake_fd: isize = 42;
    const poll_sleep_max_ms = 2;

    events: [max_events]Event = undefined,
    n: usize = 0,
    replies: []const UrbReply = &.{},
    reply_pos: usize = 0,
    pending: ?*Urb = null,
    pending_reply: UrbReply = .{},
    discarded: bool = false,
    closed: bool = false,
    stale_urb: Urb = .{ .type = urb_type_bulk, .endpoint = 0, .buffer = null, .buffer_length = 0 },

    // Knobs (errno values; .SUCCESS = no error).
    driver: ?[]const u8 = "usb-storage",
    claim_err: linux.E = .SUCCESS,
    release_err: linux.E = .SUCCESS,
    connect_err: linux.E = .SUCCESS,
    disconnect_err: linux.E = .SUCCESS,
    control_err: linux.E = .SUCCESS,
    reap_block_err: linux.E = .SUCCESS,
    reap_err: linux.E = .SUCCESS,
    open_result: isize = fake_fd,

    pub fn sys(self: *FakeSys) Sys {
        return .{ .ctx = self, .ioctl = fakeIoctl, .poll = fakePoll, .open = fakeOpen, .close = fakeClose };
    }

    pub fn kinds(self: *const FakeSys, buf: []Kind) []Kind {
        for (self.events[0..self.n], 0..) |e, i| buf[i] = e.kind;
        return buf[0..self.n];
    }

    pub fn count(self: *const FakeSys, k: Kind) usize {
        var c: usize = 0;
        for (self.events[0..self.n]) |e| c += @intFromBool(e.kind == k);
        return c;
    }

    fn record(self: *FakeSys, ev: Event) void {
        var e = ev;
        _ = linux.sigprocmask(linux.SIG.BLOCK, null, &e.blocked);
        if (self.n < self.events.len) {
            self.events[self.n] = e;
            self.n += 1;
        }
    }

    fn errno(e: linux.E) usize {
        return @bitCast(-@as(isize, @intFromEnum(e)));
    }

    fn complete(self: *FakeSys, urb: *Urb, r: UrbReply) void {
        if (urb.endpoint & endpoint_dir_in != 0) {
            const n = @min(r.data.len, @as(usize, @intCast(urb.buffer_length)));
            if (n > 0) @memcpy(@as([*]u8, @ptrCast(urb.buffer.?))[0..n], r.data[0..n]);
            urb.actual_length = @intCast(r.actual orelse n);
        } else {
            urb.actual_length = @intCast(r.actual orelse @as(usize, @intCast(urb.buffer_length)));
        }
        urb.status = r.status;
        self.pending = null;
    }

    fn fakeIoctl(ctx: ?*anyopaque, fd: posix.fd_t, req: u32, arg: usize) usize {
        const self: *FakeSys = @ptrCast(@alignCast(ctx.?));
        if (self.closed) {
            // Recorded, so tests can assert that no ioctl ever hits a closed fd.
            self.record(.{ .kind = .other, .fd = fd });
            return errno(.BADF);
        }
        switch (req) {
            CLAIMINTERFACE, RELEASEINTERFACE => {
                const n: *const c_uint = @ptrFromInt(arg);
                const claim = req == CLAIMINTERFACE;
                self.record(.{ .kind = if (claim) .claim else .release, .fd = fd, .ifno = @intCast(n.*) });
                const e = if (claim) self.claim_err else self.release_err;
                return if (e == .SUCCESS) 0 else errno(e);
            },
            GETDRIVER => {
                const g: *GetDriver = @ptrFromInt(arg);
                self.record(.{ .kind = .getdriver, .fd = fd, .ifno = @intCast(g.interface) });
                const name = self.driver orelse return errno(.NODATA);
                @memcpy(g.driver[0..name.len], name);
                g.driver[name.len] = 0;
                return 0;
            },
            IOCTL_ => {
                const r: *const IoctlReq = @ptrFromInt(arg);
                const code: u32 = @bitCast(r.ioctl_code);
                if (code == DISCONNECT) {
                    self.record(.{ .kind = .disconnect, .fd = fd, .ifno = r.ifno });
                    if (self.disconnect_err != .SUCCESS) return errno(self.disconnect_err);
                    if (self.driver == null) return errno(.NODATA);
                    self.driver = null;
                    return 0;
                }
                if (code == CONNECT) {
                    self.record(.{ .kind = .connect, .fd = fd, .ifno = r.ifno });
                    if (self.connect_err != .SUCCESS) return errno(self.connect_err);
                    if (self.driver != null) return errno(.BUSY);
                    self.driver = "usb-storage";
                    return 0;
                }
                self.record(.{ .kind = .other, .fd = fd, .ifno = r.ifno });
                return errno(.INVAL);
            },
            CLEAR_HALT => {
                const n: *const c_uint = @ptrFromInt(arg);
                self.record(.{ .kind = .clear_halt, .fd = fd, .ep = @intCast(n.*) });
                return 0;
            },
            CONTROL => {
                const c: *const CtrlTransfer = @ptrFromInt(arg);
                var s: [setup_len]u8 = undefined;
                s[setup_request_type_offset] = c.bRequestType;
                s[setup_request_offset] = c.bRequest;
                writeSetupU16(&s, setup_value_offset, c.wValue);
                writeSetupU16(&s, setup_index_offset, c.wIndex);
                writeSetupU16(&s, setup_length_offset, c.wLength);
                self.record(.{ .kind = .control, .fd = fd, .setup = s });
                return if (self.control_err == .SUCCESS) 0 else errno(self.control_err);
            },
            SUBMITURB => {
                const urb: *Urb = @ptrFromInt(arg);
                var ev = Event{ .kind = .submit, .fd = fd, .ep = urb.endpoint, .len = @intCast(urb.buffer_length) };
                if (urb.endpoint & endpoint_dir_in == 0 and urb.buffer != null) {
                    const n = @min(ev.len, ev.data.len);
                    @memcpy(ev.data[0..n], @as([*]const u8, @ptrCast(urb.buffer.?))[0..n]);
                }
                self.record(ev);
                if (self.pending != null) @panic("FakeSys: second URB submitted while one is in flight");
                if (self.reply_pos >= self.replies.len) @panic("FakeSys: no scripted URB reply left");
                self.pending = urb;
                self.pending_reply = self.replies[self.reply_pos];
                self.reply_pos += 1;
                self.discarded = false;
                return 0;
            },
            DISCARDURB => {
                self.record(.{ .kind = .discard, .fd = fd });
                if (self.pending == null or @as(*Urb, @ptrFromInt(arg)) != self.pending.?) return errno(.INVAL);
                self.discarded = true;
                return 0;
            },
            REAPURBNDELAY => {
                self.record(.{ .kind = .reap, .fd = fd });
                if (self.reap_err != .SUCCESS) return errno(self.reap_err);
                const out: *?*Urb = @ptrFromInt(arg);
                const urb = self.pending orelse return errno(.AGAIN);
                const r = self.pending_reply;
                if (r.stale) {
                    out.* = &self.stale_urb;
                    return 0;
                }
                if (r.when == .never and !self.discarded) return errno(.AGAIN);
                if (self.discarded) {
                    self.complete(urb, .{ .status = r.discard_status, .actual = 0 });
                } else self.complete(urb, r);
                out.* = urb;
                return 0;
            },
            REAPURB => {
                self.record(.{ .kind = .reap_block, .fd = fd });
                if (self.reap_block_err != .SUCCESS) return errno(self.reap_block_err);
                const out: *?*Urb = @ptrFromInt(arg);
                const urb = self.pending orelse @panic("FakeSys: blocking reap with nothing in flight would hang");
                const r = self.pending_reply;
                if (r.when == .now and !self.discarded) self.complete(urb, r) else self.complete(urb, .{ .status = r.discard_status, .actual = 0 });
                out.* = urb;
                return 0;
            },
            else => {
                self.record(.{ .kind = .other, .fd = fd });
                return errno(.NOTTY);
            },
        }
    }

    fn fakePoll(ctx: ?*anyopaque, fd: posix.fd_t, timeout_ms: i32) i16 {
        _ = fd;
        const self: *FakeSys = @ptrCast(@alignCast(ctx.?));
        if (self.pending != null and self.pending_reply.when == .now) return posix.POLL.OUT;
        // Nothing will complete: sleep a little so timeout tests use real (monotonic) time.
        std.Thread.sleep(@as(u64, @intCast(@min(timeout_ms, poll_sleep_max_ms))) * std.time.ns_per_ms);
        return 0;
    }

    fn fakeOpen(ctx: ?*anyopaque, path: [*:0]const u8) usize {
        _ = path;
        const self: *FakeSys = @ptrCast(@alignCast(ctx.?));
        self.record(.{ .kind = .open });
        self.closed = false;
        return @bitCast(self.open_result);
    }

    fn fakeClose(ctx: ?*anyopaque, fd: posix.fd_t) void {
        const self: *FakeSys = @ptrCast(@alignCast(ctx.?));
        self.record(.{ .kind = .close, .fd = fd });
        // Closing a usbfs fd kills every URB of that file synchronously.
        self.pending = null;
        self.closed = true;
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "ioctl numbers match <linux/usbdevice_fs.h> on x86_64" {
    try testing.expectEqual(@as(u32, 0xc0185500), CONTROL);
    try testing.expectEqual(@as(u32, 0x41045508), GETDRIVER);
    try testing.expectEqual(@as(u32, 0x8038550a), SUBMITURB);
    try testing.expectEqual(@as(u32, 0x0000550b), DISCARDURB);
    try testing.expectEqual(@as(u32, 0x4008550c), REAPURB);
    try testing.expectEqual(@as(u32, 0x4008550d), REAPURBNDELAY);
    try testing.expectEqual(@as(u32, 0x8004550f), CLAIMINTERFACE);
    try testing.expectEqual(@as(u32, 0x80045510), RELEASEINTERFACE);
    try testing.expectEqual(@as(u32, 0xc0105512), IOCTL_);
    try testing.expectEqual(@as(u32, 0x80045515), CLEAR_HALT);
    try testing.expectEqual(@as(u32, 0x00005516), DISCONNECT);
    try testing.expectEqual(@as(u32, 0x00005517), CONNECT);
    try testing.expectEqual(@as(u32, 0x8004551a), GET_CAPABILITIES);
}

fn neg(e: linux.E) i32 {
    return -@as(i32, @intFromEnum(e));
}

test "URB status mapping" {
    var u = Urb{ .type = urb_type_bulk, .endpoint = 0x81, .buffer = null, .buffer_length = 72 };
    u.actual_length = 55;
    u.status = neg(.PIPE);
    const r = try finish(&u);
    try testing.expect(r.stalled);
    try testing.expectEqual(@as(usize, 55), r.actual);
    u.status = 0;
    try testing.expect(!(try finish(&u)).stalled);
    u.status = neg(.NODEV);
    try testing.expectError(error.DeviceLost, finish(&u));
    u.status = neg(.SHUTDOWN);
    try testing.expectError(error.DeviceLost, finish(&u));
    u.status = neg(.NOENT);
    try testing.expectError(error.Timeout, finish(&u));
    u.status = neg(.OVERFLOW);
    try testing.expectError(error.TransferFailed, finish(&u));
    u.status = 5; // garbage must not trip a safety panic
    try testing.expectError(error.Unexpected, finish(&u));
}

fn fakePort(f: *FakeSys, s: *Sys) Port {
    s.* = f.sys();
    return Port.init(7, "/dev/bus/usb/004/041", s);
}

test "bulk: normal completion and stall keep the byte count" {
    var f = FakeSys{ .replies = &.{
        .{ .data = "abc" },
        .{ .data = &([_]u8{1} ** 55), .status = neg(.PIPE) },
    } };
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    var buf: [72]u8 = undefined;
    const a = try p.bulk(0x81, buf[0..3], 1000);
    try testing.expectEqual(@as(usize, 3), a.actual);
    try testing.expectEqualStrings("abc", buf[0..3]);
    const b = try p.bulk(0x81, &buf, 1000);
    try testing.expect(b.stalled);
    try testing.expectEqual(@as(usize, 55), b.actual);
    try testing.expectEqual(@as(usize, 0), f.count(.discard));
}

test "bulk timeout: discard, blocking reap, report Timeout" {
    var f = FakeSys{ .replies = &.{.{ .when = .never }} };
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    var buf: [13]u8 = undefined;
    try testing.expectError(error.Timeout, p.bulk(0x81, &buf, 5));
    try testing.expectEqual(@as(usize, 1), f.count(.discard));
    try testing.expectEqual(@as(usize, 1), f.count(.reap_block));
    try testing.expect(f.pending == null); // nothing left in flight
    try testing.expect(!p.poisoned);
}

test "bulk timeout: a discarded URB with -ECONNRESET is still a timeout" {
    var f = FakeSys{ .replies = &.{.{ .when = .never, .discard_status = neg(.CONNRESET) }} };
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    var buf: [13]u8 = undefined;
    try testing.expectError(error.Timeout, p.bulk(0x81, &buf, 3));
}

test "bulk timeout: a URB that completed right before the discard keeps its result" {
    var f = FakeSys{ .replies = &.{.{ .when = .never, .discard_status = 0 }} };
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    var buf: [13]u8 = undefined;
    const r = try p.bulk(0x81, &buf, 3);
    try testing.expect(!r.stalled);
}

test "bulk: unreapable URB poisons the port (fd closed), never returns with it in flight" {
    var f = FakeSys{ .replies = &.{.{ .when = .never }}, .reap_block_err = .NODEV };
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    var buf: [13]u8 = undefined;
    try testing.expectError(error.Poisoned, p.bulk(0x81, &buf, 3));
    try testing.expect(p.poisoned);
    try testing.expectEqual(@as(usize, 1), f.count(.close));
    try testing.expect(f.pending == null);
    // No further I/O on a poisoned port.
    try testing.expectError(error.Poisoned, p.bulk(0x81, &buf, 3));
    try testing.expectError(error.Poisoned, p.clearHalt(0x81));
}

test "bulk: device gone during the wait -> discard, reap, DeviceLost" {
    var f = FakeSys{ .replies = &.{.{ .when = .never }}, .reap_err = .NODEV };
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    var buf: [13]u8 = undefined;
    try testing.expectError(error.DeviceLost, p.bulk(0x81, &buf, 1000));
    try testing.expectEqual(@as(usize, 1), f.count(.discard));
    try testing.expect(f.pending == null);
}

test "bulk: a stale URB from the reap is never taken as this transfer's result" {
    var f = FakeSys{ .replies = &.{.{ .stale = true }} };
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    var buf: [13]u8 = undefined;
    try testing.expectError(error.Poisoned, p.bulk(0x81, &buf, 1000));
    try testing.expect(p.poisoned);
    try testing.expect(f.pending == null); // killed by the close
}

test "interface operations name interface 0 only" {
    var f = FakeSys{};
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    var gd: GetDriver = undefined;
    try testing.expectEqualStrings("usb-storage", (try p.getDriver(&gd)).?);
    try testing.expect(try p.disconnectDriver());
    try testing.expect(!(try p.disconnectDriver())); // nothing bound any more
    try p.claim();
    try p.release();
    try p.connectDriver();
    try testing.expectError(error.Busy, p.connectDriver());
    try p.clearHalt(0x81);
    for (f.events[0..f.n]) |e| switch (e.kind) {
        .claim, .release, .getdriver, .disconnect, .connect => try testing.expectEqual(@as(i32, 0), e.ifno),
        else => {},
    };
    try testing.expectEqual(@as(usize, 8), f.n);
}

test "mass storage reset setup packet is 21 FF 0000 0000 0000" {
    var f = FakeSys{};
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    try p.massStorageReset();
    try testing.expectEqual(FakeSys.Kind.control, f.events[0].kind);
    try testing.expectEqualSlices(u8, &.{ 0x21, 0xFF, 0, 0, 0, 0, 0, 0 }, &f.events[0].setup);
}

test "bulk timeout: a URB that stalled right before the discard is a stall, not a timeout" {
    var f = FakeSys{ .replies = &.{.{ .when = .never, .discard_status = neg(.PIPE) }} };
    var s: Sys = undefined;
    var p = fakePort(&f, &s);
    var buf: [13]u8 = undefined;
    const r = try p.bulk(0x81, &buf, 3);
    try testing.expect(r.stalled);
}
