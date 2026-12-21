//! Minimal Linux usbfs (/dev/bus/usb/BBB/DDD) bindings. No libusb, no libc.
//! Struct layouts and ioctl numbers follow <linux/usbdevice_fs.h>; the tests pin the x86_64
//! values (taken from the kernel UAPI header with `zig cc`).

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const IOCTL = linux.IOCTL;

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

pub const Error = error{
    /// ENODEV / ESHUTDOWN: the device went away (re-enumeration after a switch, unplug).
    DeviceLost,
    /// EACCES / EPERM.
    PermissionDenied,
    /// EBUSY: interface claimed by another process.
    Busy,
    /// Timed out.
    Timeout,
    /// EPIPE on a control transfer.
    Stall,
    /// Babble / CRC / protocol errors on the bus (EOVERFLOW, EPROTO, EILSEQ, ETIME).
    TransferFailed,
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

/// ioctl that retries on EINTR. Returns the raw (non-negative) result or the errno.
fn ioctlRaw(fd: posix.fd_t, req: u32, arg: usize) union(enum) { ok: usize, err: linux.E } {
    while (true) {
        const rc = linux.ioctl(fd, req, arg);
        const e = linux.E.init(rc);
        if (e == .INTR) continue;
        if (e == .SUCCESS) return .{ .ok = rc };
        return .{ .err = e };
    }
}

fn ioctl(fd: posix.fd_t, req: u32, arg: usize) Error!usize {
    return switch (ioctlRaw(fd, req, arg)) {
        .ok => |v| v,
        .err => |e| mapErrno(e),
    };
}

pub fn claimInterface(fd: posix.fd_t, iface: u8) Error!void {
    var n: c_uint = iface;
    _ = try ioctl(fd, CLAIMINTERFACE, @intFromPtr(&n));
}

pub fn releaseInterface(fd: posix.fd_t, iface: u8) Error!void {
    var n: c_uint = iface;
    _ = try ioctl(fd, RELEASEINTERFACE, @intFromPtr(&n));
}

pub fn clearHalt(fd: posix.fd_t, ep: u8) Error!void {
    var n: c_uint = ep;
    _ = try ioctl(fd, CLEAR_HALT, @intFromPtr(&n));
}

/// Name of the kernel driver bound to `iface`, or null when none is bound.
pub fn getDriver(fd: posix.fd_t, iface: u8, buf: *GetDriver) Error!?[]const u8 {
    buf.* = .{ .interface = iface, .driver = [_]u8{0} ** (max_driver_name + 1) };
    return switch (ioctlRaw(fd, GETDRIVER, @intFromPtr(buf))) {
        .ok => std.mem.sliceTo(&buf.driver, 0),
        .err => |e| if (e == .NODATA) null else mapErrno(e),
    };
}

/// Unbind the kernel driver from one interface only (USBDEVFS_IOCTL + USBDEVFS_DISCONNECT).
/// Returns false when no driver was bound.
pub fn disconnectDriver(fd: posix.fd_t, iface: u8) Error!bool {
    var req = IoctlReq{ .ifno = iface, .ioctl_code = @bitCast(DISCONNECT), .data = null };
    return switch (ioctlRaw(fd, IOCTL_, @intFromPtr(&req))) {
        .ok => true,
        .err => |e| if (e == .NODATA) false else mapErrno(e),
    };
}

/// Ask the kernel to probe drivers for one interface again (USBDEVFS_IOCTL + USBDEVFS_CONNECT).
pub fn connectDriver(fd: posix.fd_t, iface: u8) Error!void {
    var req = IoctlReq{ .ifno = iface, .ioctl_code = @bitCast(CONNECT), .data = null };
    _ = try ioctl(fd, IOCTL_, @intFromPtr(&req));
}

/// Synchronous control transfer. Returns the number of bytes transferred.
pub fn control(fd: posix.fd_t, setup: struct {
    request_type: u8,
    request: u8,
    value: u16 = 0,
    index: u16 = 0,
}, data: []u8, timeout_ms: u32) Error!usize {
    var ct = CtrlTransfer{
        .bRequestType = setup.request_type,
        .bRequest = setup.request,
        .wValue = setup.value,
        .wIndex = setup.index,
        .wLength = @intCast(data.len),
        .timeout = timeout_ms,
        .data = if (data.len > 0) data.ptr else null,
    };
    return ioctl(fd, CONTROL, @intFromPtr(&ct));
}

pub const BulkResult = struct {
    /// Bytes actually transferred (valid even when the endpoint stalled).
    actual: usize,
    /// The endpoint returned STALL (-EPIPE). The caller must clear the halt.
    stalled: bool,
};

/// One bulk transfer as a single URB, so a STALL still reports the bytes that arrived before
/// it (USBDEVFS_BULK drops them). Waits with poll(); on timeout the URB is discarded.
pub fn bulk(fd: posix.fd_t, endpoint: u8, buf: []u8, timeout_ms: u32) Error!BulkResult {
    var urb = Urb{
        .type = urb_type_bulk,
        .endpoint = endpoint,
        .buffer = if (buf.len > 0) buf.ptr else null,
        .buffer_length = std.math.cast(i32, buf.len) orelse return error.Unexpected,
    };
    _ = try ioctl(fd, SUBMITURB, @intFromPtr(&urb));

    const deadline = std.time.milliTimestamp() + timeout_ms;
    while (true) {
        var reaped: ?*Urb = null;
        switch (ioctlRaw(fd, REAPURBNDELAY, @intFromPtr(&reaped))) {
            .ok => {
                if (reaped != &urb) return error.Unexpected; // only one URB is ever in flight
                return finish(&urb);
            },
            .err => |e| switch (e) {
                .AGAIN => {},
                .NODEV => {
                    // Disconnected: the kernel kills the URB; reap it so the buffer is released.
                    _ = discardAndReap(fd, &urb);
                    return error.DeviceLost;
                },
                else => {
                    _ = discardAndReap(fd, &urb);
                    return mapErrno(e);
                },
            },
        }
        const left = deadline - std.time.milliTimestamp();
        if (left <= 0) {
            // The URB may have completed just before the discard; then keep its result.
            if (discardAndReap(fd, &urb) and urb.status != -@as(i32, @intFromEnum(linux.E.NOENT)) and
                urb.status != -@as(i32, @intFromEnum(linux.E.CONNRESET))) return finish(&urb);
            return error.Timeout;
        }
        var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        _ = posix.poll(&pfd, @intCast(@min(left, std.math.maxInt(i32)))) catch return error.Unexpected;
        if (pfd[0].revents & posix.POLL.HUP != 0 and pfd[0].revents & posix.POLL.OUT == 0) {
            _ = discardAndReap(fd, &urb);
            return error.DeviceLost;
        }
    }
}

fn finish(urb: *const Urb) Error!BulkResult {
    const actual: usize = @intCast(@max(urb.actual_length, 0));
    if (urb.status == 0) return .{ .actual = actual, .stalled = false };
    const e: linux.E = @enumFromInt(@as(u16, @intCast(-urb.status)));
    return switch (e) {
        .PIPE => .{ .actual = actual, .stalled = true },
        .NOENT, .CONNRESET => error.Timeout, // discarded
        else => mapErrno(e),
    };
}

/// Returns true when the URB was reaped (its status and length are then valid).
fn discardAndReap(fd: posix.fd_t, urb: *Urb) bool {
    _ = ioctlRaw(fd, DISCARDURB, @intFromPtr(urb));
    // The kernel completes a discarded URB promptly; poll for it for up to ~100 ms.
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        var reaped: ?*Urb = null;
        switch (ioctlRaw(fd, REAPURBNDELAY, @intFromPtr(&reaped))) {
            .ok => if (reaped == urb) return true,
            .err => |e| if (e != .AGAIN) return false,
        }
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
    return false;
}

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

test "URB status mapping" {
    var u = Urb{ .type = urb_type_bulk, .endpoint = 0x81, .buffer = null, .buffer_length = 72 };
    u.actual_length = 55;
    u.status = -@as(i32, @intFromEnum(linux.E.PIPE));
    const r = try finish(&u);
    try testing.expect(r.stalled);
    try testing.expectEqual(@as(usize, 55), r.actual);
    u.status = 0;
    try testing.expect(!(try finish(&u)).stalled);
    u.status = -@as(i32, @intFromEnum(linux.E.NODEV));
    try testing.expectError(error.DeviceLost, finish(&u));
    u.status = -@as(i32, @intFromEnum(linux.E.SHUTDOWN));
    try testing.expectError(error.DeviceLost, finish(&u));
    u.status = -@as(i32, @intFromEnum(linux.E.NOENT));
    try testing.expectError(error.Timeout, finish(&u));
    u.status = -@as(i32, @intFromEnum(linux.E.OVERFLOW));
    try testing.expectError(error.TransferFailed, finish(&u));
}
