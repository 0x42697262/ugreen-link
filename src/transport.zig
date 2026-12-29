// SPDX-License-Identifier: GPL-3.0-or-later
//! Bulk-Only Transport state machine over an abstract bus, plus the usbfs-backed `Device`.
//!
//! Every command goes through `protocol.checkAllowed` right before its CBW is written; there is
//! no other path to the wire. Error handling follows the BOT spec (section 6.7):
//!   - data-phase STALL           -> clear halt on that endpoint, then read the CSW
//!   - CSW STALL                  -> clear halt on bulk-in, read the CSW once more
//!   - phase error / bad CSW / CBW failure / timeout -> Reset Recovery
//!     (Bulk-Only Mass Storage Reset + clear halt on bulk-in and bulk-out)
//! The device stalls bulk-in after a short INQUIRY data phase (55 of 72 bytes, seen in the
//! real-app capture); that path returns the 55 bytes and the CSW normally.

const std = @import("std");
const posix = std.posix;
const protocol = @import("protocol.zig");
const bot = @import("bot.zig");
const usbfs = @import("usbfs.zig");
const device = @import("device.zig");
const gate = @import("gate.zig");
const limits = @import("limits.zig");

/// The driver name of an interface claimed through usbfs (another process holds the bridge).
const usbfs_driver = "usbfs";

pub const Error = usbfs.Error || gate.Error || protocol.EncodeError || error{
    /// A data buffer is missing or too small for the command.
    BufferTooSmall,
    /// The CBW could not be written in full (stall or short write).
    CbwFailed,
    /// CSW missing, malformed, stalled twice, or with the wrong tag.
    InvalidCsw,
    /// CSW status 1. No REQUEST SENSE follows: it is not in the app's command set.
    CommandFailed,
    /// CSW status 2.
    PhaseError,
    /// A Reset Recovery is owed (the pipes are in an unknown phase) and the rate limit holds it:
    /// no CBW goes out until it has run (gate P3 r6 G6-T1).
    RecoveryPending,
    /// The command passed but returned fewer data bytes than the response needs.
    ShortData,
};

pub const Completion = struct {
    /// Bytes received in the data-in phase.
    actual_in: usize,
    /// dCSWDataResidue.
    residue: u32,
};

pub const Io = struct {
    /// Data-in buffer; must hold the command's transfer length.
    in: ?[]u8 = null,
    /// Data-out payload for commands whose payload the encoder does not fix (type 0 transmit).
    /// It goes through the same gate as every other byte on the wire.
    out: ?[]const u8 = null,
};

/// Optional observer of every transfer, for `daemon --trace`. Called only with bytes that passed
/// the gate (CBW, data-out) or came from the device (data-in, CSW); it cannot change them.
pub const Trace = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, ev: Event) void,

    pub const Event = union(enum) {
        cbw: *const [bot.cbw_len]u8,
        data_out: []const u8,
        data_in: []const u8,
        csw: struct { status: u8, residue: u32 },
        failed: anyerror,
    };

    fn emit(self: ?Trace, ev: Event) void {
        if (self) |t| t.func(t.ctx, ev);
    }
};

/// The gate refused the bytes (nothing reached the bus).
fn isRefusal(e: anyerror) bool {
    inline for (@typeInfo(gate.Error).error_set.?) |x| {
        if (e == @field(anyerror, x.name)) return true;
    }
    return false;
}

/// HID piggyback (protocol.md 3.4, `GlIssueScsiCommand` @0x8d22..0x8dfd): before a type 0, 1 or 4
/// command is encoded into its CBW, `take` may hand over a report to ride in the CDB (byte 3 = 8,
/// bytes 8..15). `done` is called exactly once for every report taken, after the command:
/// `cbw_sent` false when nothing reached the bus (the report must be offered again), `ok` true when
/// the command completed without error. If the gate refuses the CDB with the report, the command
/// goes without it.
pub const Piggyback = struct {
    ctx: *anyopaque,
    take: *const fn (ctx: *anyopaque, ty: protocol.CommandType) ?protocol.HidReport,
    done: *const fn (ctx: *anyopaque, r: protocol.HidReport, cbw_sent: bool, ok: bool) void,
};

/// A millisecond clock (monotonic). Null in a `Transport` = CLOCK_MONOTONIC.
pub const Clock = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque) u64,

    pub fn now(self: Clock) u64 {
        return self.func(self.ctx);
    }
};

pub fn monotonicMs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ms_per_s + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

/// At most one Bulk-Only Reset Recovery per this many ms per transport (filetest-1: a reset
/// storm, every few seconds on both PCs, after the bridge firmware wedged; the macOS app never
/// resets the bridge itself, jobpace-findings 5).
pub const reset_min_gap_ms: u64 = 10_000;
/// The owed reset before a key release (G7-T2): this long after the last reset, once per episode.
pub const release_reset_gap_ms: u64 = 500;
/// Reads of a CSW: a stalled first read clears the halt and reads once more.
pub const csw_read_attempts: usize = 2;

/// Bulk-Only state machine. `Bus` provides:
///   fn bulk(*Bus, ep: u8, buf: []u8, timeout_ms: u32) usbfs.Error!usbfs.BulkResult
///   fn clearHalt(*Bus, ep: u8) usbfs.Error!void
///   fn massStorageReset(*Bus) usbfs.Error!void      (interface 0)
pub fn Transport(comptime Bus: type) type {
    return struct {
        const Self = @This();

        bus: Bus,
        ep_in: u8,
        ep_out: u8,
        tag: u32 = 0,
        /// Allowlist opt-ins (default: exactly the macOS app's command set).
        policy: protocol.Policy = .{},
        trace: ?Trace = null,
        /// Bulk-Only Reset Recoveries sent (Mass Storage Reset + clear halts), and why the last one
        /// was: they can race a hardware switch, so the session logs them (bridge-vanish incident).
        recoveries: u64 = 0,
        recovery_cause: ?anyerror = null,
        /// Reset Recoveries not sent: one went out less than `reset_min_gap_ms` ago, or the last
        /// one failed and no command passed since. The command's own error is returned as is.
        resets_skipped: u64 = 0,
        last_reset_at: ?u64 = null,
        /// A Reset Recovery is owed: one was skipped by the rate limit, or failed. Until it has run
        /// (at most one per `reset_min_gap_ms`), no CBW goes out: the next one could be taken as
        /// the tail of a half-sent data stage (G6-T1).
        owed_reset: bool = false,
        /// A key or button is held on the other PC and its release waits for the owed reset: the
        /// reset may run after `release_reset_gap_ms` instead of `reset_min_gap_ms` (gate P3 r7
        /// G7-T2: the other PC auto-repeats a held key). Only for the release itself
        /// (`sendHidRelease`), and at most once per `reset_min_gap_ms` (gate P3 r8 G8-T1: a wedged
        /// bridge must not get a reset storm).
        release_waiting: bool = false,
        /// The command running now is that release (`sendHidRelease`).
        release_call: bool = false,
        /// When the last early reset ran.
        last_early_at: ?u64 = null,
        /// Owed resets run early for a release (within `reset_min_gap_ms` of the last one).
        early_resets: u64 = 0,
        /// Owed resets that ran at the top of a command (I4: logged by the session).
        owed_resets_run: u64 = 0,
        /// Time source for the rate limit (tests); null = CLOCK_MONOTONIC.
        clock: ?Clock = null,
        /// Our last type 5 passed and no 0x85 code 0 or 2 went out since: one 0x85 code 0 may go
        /// (docs/safety.md "Receiver pacing: 0x85 code 0": the app sends code 0 only after its
        /// `GlAbortTransfer`, @0x542c -> @0x4cbe, @0x5034 -> @0x19b1d, @0x12dec -> @0x12e0e).
        resume_armed: bool = false,
        /// Asked for a HID report before every type 0, 1 and 4 command (null: none ride).
        piggy: ?Piggyback = null,

        pub fn execute(self: *Self, cmd: protocol.Command, io: Io) Error!Completion {
            const req = try protocol.encode(cmd);
            return self.run(&req, io);
        }

        pub fn run(self: *Self, req: *const protocol.Request, io: Io) Error!Completion {
            const c = self.runInner(req, io) catch |e| {
                Trace.emit(self.trace, .{ .failed = e });
                return e;
            };
            return c;
        }

        /// Send an encoded request. `gate.checkCbw` on the final CBW bytes and the data-out
        /// slice is the last check before the wire; the data phases use what it returns.
        fn runInner(self: *Self, req: *const protocol.Request, io: Io) Error!Completion {
            // The pipes may be out of phase: run the owed Reset Recovery first, or send nothing.
            if (self.owed_reset) {
                const now = self.nowMs();
                const early_ok = if (self.last_early_at) |e| now -| e >= reset_min_gap_ms else true;
                const early = self.release_waiting and self.release_call and early_ok;
                const gap = if (early) release_reset_gap_ms else reset_min_gap_ms;
                if (self.last_reset_at) |l| if (now -| l < gap) return error.RecoveryPending;
                if (early) if (self.last_reset_at) |l| if (now -| l < reset_min_gap_ms) {
                    self.early_resets += 1;
                    self.last_early_at = now;
                };
                self.last_reset_at = now;
                self.owed_resets_run += 1;
                self.resetRecovery() catch |e| {
                    if (e == error.DeviceLost) return e;
                    return error.RecoveryPending;
                };
                self.owed_reset = false;
                self.release_waiting = false;
            }
            // After the owed-reset check (nothing is taken while no CBW can go out), before the CBW
            // is built and gated.
            const p = self.piggy orelse return self.runWire(req, io, null);
            const ty = protocol.piggybackSlot(req) orelse return self.runWire(req, io, null);
            const r = p.take(p.ctx, ty) orelse return self.runWire(req, io, null);
            var with = req.*;
            protocol.attachPiggyback(&with, r);
            var cbw_sent = false;
            const c = self.runWire(&with, io, &cbw_sent) catch |e| {
                p.done(p.ctx, r, cbw_sent, false);
                // A report the gate refuses never fails the command itself: it goes without it.
                if (!cbw_sent and isRefusal(e)) return self.runWire(req, io, null);
                return e;
            };
            p.done(p.ctx, r, true, true);
            return c;
        }

        /// The CBW, data and status phases of `req`. `cbw_sent` is set once the CBW is handed to the
        /// bus (it may have reached the device from then on, whatever the result).
        fn runWire(self: *Self, req: *const protocol.Request, io: Io, cbw_sent: ?*bool) Error!Completion {
            const out: ?[]const u8 = if (req.direction == .out)
                (req.fixedOut() orelse io.out orelse return error.BufferTooSmall)
            else
                null;

            self.tag +%= 1;
            const tag = self.tag;
            const t = req.timeout_ms;
            var cbw = bot.encodeCbw(.{
                .tag = tag,
                .data_len = req.data_len,
                .direction = switch (req.direction) {
                    .none => .none,
                    .in => .in,
                    .out => .out,
                },
                .cb = req.cdb(),
            }) catch return error.CbwNotAllowed;

            // Final gate on the exact bytes that go out.
            const chk = try gate.checkCbwWith(self.policy, &cbw, out);
            // The order on top of the shape: an 0x85 code 0 only right after our own type 5 that
            // passed, one per type 5; an 0x85 code 0 or 2 (the abort's answer) uses it up.
            const cb = cbw[bot.cbw_cb_offset..][0..cbw[bot.cbw_cb_len_offset]];
            const ty = protocol.cdb_type_offset;
            const is_abort = cb[0] == protocol.vendor_opcode and cb[ty] == @intFromEnum(protocol.CommandType.abort_transfer);
            if (out) |o| if (cb[0] == protocol.vendor_opcode and cb[ty] == @intFromEnum(protocol.CommandType.transmit_packet) and o.len >= packet.header_len and
                o[packet.type_offset] == @intFromEnum(packet.Type.response))
            {
                const code = o[packet.resp_offset];
                if (code == packet.resp_resume and !self.resume_armed) return error.PacketNotAllowed;
                if (code == packet.resp_resume or code == packet.resp_cancel) self.resume_armed = false;
            };
            if (is_abort) self.resume_armed = false;
            Trace.emit(self.trace, .{ .cbw = &cbw });

            var in_buf: []u8 = &.{};
            if (chk.direction == .in) {
                const b = io.in orelse return error.BufferTooSmall;
                if (b.len < chk.data_len) return error.BufferTooSmall;
                in_buf = b[0..chk.data_len];
            }

            // Command phase.
            if (cbw_sent) |f| f.* = true;
            const c = self.bus.bulk(self.ep_out, &cbw, t) catch |e| return self.recoverAfter(e);
            if (c.stalled or c.actual != bot.cbw_len) {
                try self.recover(error.CbwFailed);
                return error.CbwFailed;
            }

            // Data phase.
            var actual_in: usize = 0;
            switch (chk.direction) {
                .none => {},
                .in => {
                    const d = self.bus.bulk(self.ep_in, in_buf, t) catch |e| return self.recoverAfter(e);
                    actual_in = d.actual;
                    Trace.emit(self.trace, .{ .data_in = in_buf[0..@min(d.actual, in_buf.len)] });
                    if (d.stalled) try self.clearHaltOrRecover(self.ep_in);
                },
                .out => {
                    Trace.emit(self.trace, .{ .data_out = out.? });
                    // usbfs only reads an OUT buffer; the cast does not lead to a write.
                    const d = self.bus.bulk(self.ep_out, @constCast(out.?), t) catch |e| return self.recoverAfter(e);
                    if (d.stalled) try self.clearHaltOrRecover(self.ep_out);
                },
            }

            // Status phase.
            const csw = try self.readCsw(t);
            Trace.emit(self.trace, .{ .csw = .{ .status = @intFromEnum(csw.status), .residue = csw.residue } });
            // Valid: tag matches. Meaningful (BOT 6.3): phase error, or residue <= dCBWDataTransferLength.
            if (csw.tag != tag or (csw.status != .phase_error and csw.residue > chk.data_len)) {
                try self.recover(error.InvalidCsw);
                return error.InvalidCsw;
            }
            switch (csw.status) {
                .passed => {
                    if (is_abort) self.resume_armed = true;
                    return .{ .actual_in = actual_in, .residue = csw.residue };
                },
                .failed => return error.CommandFailed,
                .phase_error => {
                    try self.recover(error.PhaseError);
                    return error.PhaseError;
                },
            }
        }

        fn readCsw(self: *Self, t: u32) Error!bot.Csw {
            var buf: [bot.csw_len]u8 = undefined;
            var attempt: usize = 0;
            while (attempt < csw_read_attempts) : (attempt += 1) {
                const r = self.bus.bulk(self.ep_in, &buf, t) catch |e| return self.recoverAfter(e);
                if (r.stalled) {
                    try self.clearHaltOrRecover(self.ep_in);
                    continue;
                }
                if (r.actual != bot.csw_len) break;
                return bot.decodeCsw(&buf) catch break;
            }
            try self.recover(error.InvalidCsw);
            return error.InvalidCsw;
        }

        /// A clear-halt that fails leaves the endpoint state unknown: Reset Recovery.
        fn clearHaltOrRecover(self: *Self, ep: u8) Error!void {
            self.bus.clearHalt(ep) catch |e| return self.recoverAfter(e);
        }

        /// Timeouts and bus errors leave the device in an unknown phase: reset it, then report
        /// the original error. A lost device is reported as is.
        fn recoverAfter(self: *Self, e: usbfs.Error) Error {
            switch (e) {
                error.DeviceLost, error.PermissionDenied, error.Busy, error.Poisoned => return e,
                else => {
                    self.recover(e) catch |re| if (re == error.DeviceLost) return re;
                    return e;
                },
            }
        }

        fn nowMs(self: *const Self) u64 {
            return if (self.clock) |c| c.now() else monotonicMs();
        }

        /// Reset Recovery, rate-limited (T1): at most one per `reset_min_gap_ms`. A skipped or failed
        /// one is owed: the next command runs it first once the gap has passed, and sends nothing
        /// before (G6-T1). The caller returns the command's own error.
        fn recover(self: *Self, cause: anyerror) usbfs.Error!void {
            const now = self.nowMs();
            self.recovery_cause = cause;
            if (self.last_reset_at) |l| if (now -| l < reset_min_gap_ms) {
                self.resets_skipped += 1;
                self.owed_reset = true;
                return;
            };
            self.last_reset_at = now;
            self.resetRecovery() catch |e| {
                if (e != error.DeviceLost) self.owed_reset = true;
                return e;
            };
            self.owed_reset = false;
        }

        /// Bulk-Only Mass Storage Reset + clear-halt on both endpoints, unconditionally.
        pub fn resetRecovery(self: *Self) usbfs.Error!void {
            self.recoveries += 1;
            try self.bus.massStorageReset();
            try self.bus.clearHalt(self.ep_in);
            try self.bus.clearHalt(self.ep_out);
        }

        // ---- Commands -------------------------------------------------------------------

        pub const Inquiry = struct {
            buf: [protocol.vendor_inquiry_len]u8,
            len: usize,
            residue: u32,

            pub fn data(self: *const Inquiry) []const u8 {
                return self.buf[0..self.len];
            }
            pub fn info(self: *const Inquiry) protocol.InquiryInfo {
                return protocol.parseInquiry(self.data());
            }
        };

        pub fn inquiry(self: *Self) Error!Inquiry {
            var r = Inquiry{ .buf = [_]u8{0} ** protocol.vendor_inquiry_len, .len = 0, .residue = 0 };
            const c = try self.execute(.vendor_inquiry, .{ .in = &r.buf });
            r.len = c.actual_in;
            r.residue = c.residue;
            return r;
        }

        pub fn getState(self: *Self) Error!protocol.State {
            var b = [_]u8{0};
            const c = try self.execute(.get_state, .{ .in = &b });
            if (c.actual_in != 1) return error.ShortData;
            return .{ .raw = b[0] };
        }

        pub fn flushCmdReq(self: *Self) Error!void {
            _ = try self.execute(.flush_cmd_req, .{});
        }

        /// Type 5 GlAbortTransfer (@0x19689): the peer's packet now on its way fails, so it
        /// waits for our 0x85 (cancel of a received file job).
        pub fn abortTransfer(self: *Self) Error!void {
            _ = try self.execute(.abort_transfer, .{});
        }

        pub fn switchUfp(self: *Self, arg: protocol.SwitchUfpArg) Error!void {
            _ = try self.execute(.{ .switch_ufp = arg }, .{});
        }

        pub fn setKmKey(self: *Self, key: protocol.KmKey) Error!void {
            _ = try self.execute(.{ .switch_km_key = key }, .{});
        }

        /// GetState with the HID report `00 01 00..` piggybacked in the CDB (protocol.md 3.4).
        pub fn getStateHid(self: *Self) Error!protocol.State {
            var b = [_]u8{0};
            const c = try self.execute(.get_state_hid, .{ .in = &b });
            if (c.actual_in != 1) return error.ShortData;
            return .{ .raw = b[0] };
        }

        /// Type 2: one mouse or keyboard report (the gate checks its shape).
        pub fn sendHidReport(self: *Self, r: protocol.HidReport) Error!void {
            _ = try self.execute(.{ .hid_report = r }, .{});
        }

        /// `sendHidReport` for a release of what the other PC holds: the one command that may
        /// run an owed reset early (`release_waiting`).
        pub fn sendHidRelease(self: *Self, r: protocol.HidReport) Error!void {
            self.release_call = true;
            defer self.release_call = false;
            return self.sendHidReport(r);
        }

        /// SendCmd(0x10): request to transmit (type 3).
        pub fn sendCmd(self: *Self) Error!void {
            _ = try self.execute(.send_cmd, .{});
        }

        /// Type 0: one 0x800-byte link packet (the gate checks it with `packet.checkOutbound`).
        pub fn transmitPacket(self: *Self, pkt: *const packet.Packet) Error!void {
            _ = try self.execute(.transmit_packet, .{ .out = pkt });
        }

        /// Type 0 with a longer packet (clipboard data, a multiple of 0x800 up to 0x80000).
        pub fn transmitLong(self: *Self, pkt: []const u8) Error!void {
            const len = std.math.cast(u32, pkt.len) orelse return error.BufferTooSmall;
            _ = try self.execute(.{ .transmit_long = len }, .{ .out = pkt });
        }

        /// Type 1: read `buf.len` bytes of peer data. Returns the bytes received.
        pub fn receiveData(self: *Self, buf: []u8) Error!usize {
            const len = std.math.cast(u32, buf.len) orelse return error.BufferTooSmall;
            const c = try self.execute(.{ .receive_data = len }, .{ .in = buf });
            return c.actual_in;
        }
    };
}

// ---------------------------------------------------------------------------------------------
// usbfs-backed device
// ---------------------------------------------------------------------------------------------

pub const OpenError = device.FindError || device.DescriptorError || usbfs.Error || error{
    /// Another process (another ugreen-link, or anything using usbfs) owns interface 0.
    InterfaceBusy,
    OpenFailed,
};

/// The bus type of a real `Device` (for code outside this file that is generic over buses).
pub const DeviceBus = usbfs.Port;

pub const Device = struct {
    transport: Transport(usbfs.Port),
    location: device.Location,
    endpoints: device.StorageEndpoints,
    /// The kernel driver that was bound to interface 0 before we took it ("usb-storage").
    detached_driver_buf: [usbfs.max_driver_name + 1]u8 = undefined,
    detached_driver_len: usize = 0,

    pub fn detachedDriver(self: *const Device) ?[]const u8 {
        if (self.detached_driver_len == 0) return null;
        return self.detached_driver_buf[0..self.detached_driver_len];
    }

    fn port(self: *Device) *usbfs.Port {
        return &self.transport.bus;
    }

    /// Find 05e3:0627 by sysfs, open its usbfs node, read its descriptors, unbind the kernel
    /// driver from interface 0 only, and claim interface 0. Interface 1 (HID) is never touched.
    pub fn open() OpenError!Device {
        const loc = try device.find(device.vendor_id, device.product_id);
        var pbuf: [device.Location.dev_path_bytes]u8 = undefined;
        const path = loc.devPath(&pbuf) catch return error.OpenFailed;
        const fd = posix.openZ(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch |e| return switch (e) {
            error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
            // The node vanished between the sysfs walk and open(): re-enumeration.
            error.FileNotFound, error.NoDevice => error.DeviceLost,
            else => error.OpenFailed,
        };
        var p = usbfs.Port.init(fd, path, &usbfs.real_sys);
        errdefer p.close();

        // usbfs read() returns the device descriptor plus all configuration descriptors.
        var blob: [limits.usb_descriptors_max_bytes]u8 = undefined;
        var n: usize = 0;
        while (n < blob.len) {
            const rc = std.os.linux.read(fd, blob[n..].ptr, blob.len - n);
            switch (std.os.linux.E.init(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .NODEV => return error.DeviceLost,
                else => return error.OpenFailed,
            }
            if (rc == 0) break;
            n += rc;
        }
        const eps = try device.parseStorageEndpoints(blob[0..n], device.vendor_id, device.product_id, loc.configuration, device.storage_interface);
        return attach(&p, loc, eps);
    }

    /// Take interface 0 on an open port: detach its kernel driver, claim it. On failure the
    /// driver is re-attached and the port closed.
    /// Takes ownership of `p` (success or failure): the caller's copy no longer closes the fd.
    pub fn attach(p: *usbfs.Port, loc: device.Location, eps: device.StorageEndpoints) OpenError!Device {
        var dev = Device{
            .transport = .{ .bus = p.take(), .ep_in = eps.bulk_in, .ep_out = eps.bulk_out },
            .location = loc,
            .endpoints = eps,
        };
        const pt = dev.port();
        errdefer pt.close();
        errdefer usbfs.crash_port = null;
        // Any failure after this point re-attaches the kernel driver (EBUSY if still bound).
        errdefer reattach(pt) catch {};

        var gd: usbfs.GetDriver = undefined;
        if (try pt.getDriver(&gd)) |name| {
            if (std.mem.eql(u8, name, usbfs_driver)) return error.InterfaceBusy;
            // From here on a panic re-attaches the driver (see panicReattach).
            usbfs.crash_port = pt.*;
            if (try pt.disconnectDriver()) {
                @memcpy(dev.detached_driver_buf[0..name.len], name);
                dev.detached_driver_len = name.len;
            }
        }
        usbfs.crash_port = pt.*;

        pt.claim() catch |e| return switch (e) {
            error.Busy => error.InterfaceBusy,
            else => e,
        };
        return dev;
    }

    /// Release interface 0 and ask the kernel to bind its driver (usb-storage) again.
    /// CONNECT is sent even when this process detached nothing: another process may have
    /// detached it and lost the claim race to us (it then leaves re-attaching to the owner).
    /// EBUSY (a driver is already bound) and a lost device count as success. The fd is closed
    /// either way. A poisoned port (fd already closed) is reopened just to re-attach.
    pub fn close(self: *Device) usbfs.Error!void {
        const pt = self.port();
        defer pt.close();
        defer usbfs.crash_port = null;
        pt.release() catch {};
        try reattach(pt);
    }

    /// `daemon --no-reattach`: release interface 0 and close the fd, leaving usb-storage
    /// unbound (cli-spec.md 3.1). The crash handler no longer re-attaches either.
    pub fn closeKeepDetached(self: *Device) void {
        const pt = self.port();
        defer pt.close();
        defer usbfs.crash_port = null;
        pt.release() catch {};
    }
};

/// Best-effort re-attach of usb-storage from a panic handler: release interface 0 and CONNECT,
/// reopening the node if the fd is no longer usable. Never fails, never panics.
pub fn panicReattach() void {
    var p = usbfs.crash_port orelse return;
    usbfs.crash_port = null;
    p.release() catch {};
    p.connectDriver() catch |e| switch (e) {
        error.Busy, error.DeviceLost => {},
        else => {
            // fd closed (poisoned) or otherwise unusable: reopen just to re-attach.
            p.poisoned = true;
            reattach(&p) catch {};
        },
    };
}

/// CONNECT on interface 0. Uses a fresh fd when the port was poisoned.
fn reattach(pt: *usbfs.Port) usbfs.Error!void {
    var target = pt;
    var fresh: usbfs.Port = undefined;
    if (pt.poisoned) {
        const rc = pt.sys.open(pt.sys.ctx, pt.path().ptr);
        switch (std.os.linux.E.init(rc)) {
            .SUCCESS => {},
            .NOENT, .NODEV, .NXIO => return, // re-enumerated: the new device gets its drivers
            else => return error.Unexpected,
        }
        fresh = usbfs.Port.init(@intCast(rc), pt.path(), pt.sys);
        target = &fresh;
    }
    defer if (target != pt) target.close();
    target.connectDriver() catch |e| switch (e) {
        error.Busy, error.DeviceLost => {},
        else => return e,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests: scripted fake bus
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// Scripted bus for tests (also used by tests/golden_test.zig).
pub const FakeBus = struct {
    pub const reset_mark: u16 = 0xFFFF;

    pub fn recoveryLog(self: *const FakeBus) []const u16 {
        return self.recovery[0..self.n_recovery];
    }

    pub fn outPayload(self: *const FakeBus, i: usize) []const u8 {
        return self.out_payloads[i][0..self.out_lens[i]];
    }

    pub const Step = union(enum) {
        /// Expect an OUT transfer; reply with this result.
        out: struct { stall: bool = false, short: bool = false },
        /// Expect an IN transfer; fill `data`, optionally stall after it.
        in: struct { data: []const u8, stall: bool = false },
        /// Expect an IN transfer for the CSW; reply with a CSW for the last CBW's tag (+ offset).
        csw: struct {
            status: bot.Status = .passed,
            residue: u32 = 0,
            tag_offset: u32 = 0,
            stall: bool = false,
            /// Report 12 bytes instead of 13.
            short: bool = false,
            /// Corrupt the signature.
            bad_signature: bool = false,
            /// Raw status byte (overrides `status`), e.g. 3.
            raw_status: ?u8 = null,
        },
        /// Expect a transfer that fails with this error.
        fail: usbfs.Error,
    };

    script: []const Step,
    pos: usize = 0,
    last_tag: u32 = 0,
    cbws: [8][bot.cbw_len]u8 = undefined,
    n_cbw: usize = 0,
    /// Every non-CBW OUT transfer, recorded in full (payloads here are at most 0x800 bytes).
    out_payloads: [8][0x800]u8 = undefined,
    out_lens: [8]usize = undefined,
    n_out: usize = 0,
    halts: [8]u8 = undefined,
    n_halt: usize = 0,
    /// Resets and clear-halts in the order they happened: `reset_mark` or the endpoint.
    recovery: [16]u16 = undefined,
    n_recovery: usize = 0,
    /// Buffer length of every data-in transfer (not the CSW reads).
    in_lens: [8]usize = undefined,
    n_in: usize = 0,
    resets: usize = 0,
    /// The next clearHalt fails with this error.
    clear_halt_err: ?usbfs.Error = null,

    fn next(self: *FakeBus) Step {
        if (self.pos >= self.script.len) @panic("fake bus: script exhausted");
        defer self.pos += 1;
        return self.script[self.pos];
    }

    pub fn bulk(self: *FakeBus, ep: u8, buf: []u8, _: u32) usbfs.Error!usbfs.BulkResult {
        const s = self.next();
        switch (s) {
            .fail => |e| return e,
            .out => |o| {
                if (ep & 0x80 != 0) @panic("fake bus: expected OUT");
                if (buf.len == bot.cbw_len and std.mem.eql(u8, buf[0..4], "USBC")) {
                    self.cbws[self.n_cbw] = buf[0..bot.cbw_len].*;
                    self.n_cbw += 1;
                    self.last_tag = std.mem.readInt(u32, buf[4..8], .little);
                } else {
                    if (buf.len > 0x800) @panic("fake bus: OUT payload larger than the recorder");
                    @memcpy(self.out_payloads[self.n_out][0..buf.len], buf);
                    self.out_lens[self.n_out] = buf.len;
                    self.n_out += 1;
                }
                return .{ .actual = if (o.short) buf.len - 1 else if (o.stall) 0 else buf.len, .stalled = o.stall };
            },
            .in => |i| {
                if (ep & 0x80 == 0) @panic("fake bus: expected IN");
                self.in_lens[self.n_in] = buf.len;
                self.n_in += 1;
                const n = @min(buf.len, i.data.len);
                @memcpy(buf[0..n], i.data[0..n]);
                return .{ .actual = n, .stalled = i.stall };
            },
            .csw => |c| {
                if (ep & 0x80 == 0) @panic("fake bus: expected IN");
                if (c.stall) return .{ .actual = 0, .stalled = true };
                var b = bot.encodeCsw(.{ .tag = self.last_tag +% c.tag_offset, .residue = c.residue, .status = c.status });
                if (c.bad_signature) b[3] = 'C';
                if (c.raw_status) |rs| b[12] = rs;
                @memcpy(buf[0..bot.csw_len], &b);
                return .{ .actual = if (c.short) bot.csw_len - 1 else bot.csw_len, .stalled = false };
            },
        }
    }
    pub fn clearHalt(self: *FakeBus, ep: u8) usbfs.Error!void {
        if (self.clear_halt_err) |e| {
            self.clear_halt_err = null;
            return e;
        }
        self.halts[self.n_halt] = ep;
        self.n_halt += 1;
        self.recovery[self.n_recovery] = ep;
        self.n_recovery += 1;
    }
    pub fn massStorageReset(self: *FakeBus) usbfs.Error!void {
        self.resets += 1;
        self.recovery[self.n_recovery] = reset_mark;
        self.n_recovery += 1;
    }
};

fn fake(script: []const FakeBus.Step) Transport(FakeBus) {
    return .{ .bus = .{ .script = script }, .ep_in = 0x81, .ep_out = 0x02 };
}

const inquiry_55 = [_]u8{ 0x05, 0x80, 0x00, 0x21, 0x32, 0, 0, 0 } ++ "Virtual CD-ROM DEVICE   0000".* ++
    [_]u8{ 0x05, 0xe3, 0x06, 0x27 } ++ "GENE".* ++ [_]u8{ 0x00, 0x2a, 'H', 0x02, 0x4a, 0x02, 0x78, 0, 0, 0, 0 };

test "INQUIRY: short data + bulk-in stall, as in the capture" {
    comptime std.debug.assert(inquiry_55.len == 55);
    var t = fake(&.{ .{ .out = .{} }, .{ .in = .{ .data = &inquiry_55, .stall = true } }, .{ .csw = .{ .residue = 17 } } });
    const r = try t.inquiry();
    try testing.expectEqual(@as(usize, 55), r.len);
    try testing.expectEqual(@as(u32, 17), r.residue);
    try testing.expectEqual(protocol.Role.master, r.info().role.?);
    try testing.expectEqualSlices(u8, &.{0x81}, t.bus.halts[0..t.bus.n_halt]);
    try testing.expectEqual(@as(usize, 0), t.bus.resets);
    // CBW as the app sent it (CB length 6, data-in 72).
    const cbw = t.bus.cbws[0];
    try testing.expectEqual(@as(u8, 0x80), cbw[12]);
    try testing.expectEqual(@as(u8, 6), cbw[14]);
    try testing.expectEqualSlices(u8, &protocol.vendor_inquiry_cdb, cbw[15..21]);
}

test "GetState, Flush, SwitchUFP, KmKey round trips" {
    var t = fake(&.{
        .{ .out = .{} }, .{ .in = .{ .data = &.{0x90} } }, .{ .csw = .{} }, // GetState
        .{ .out = .{} }, .{ .csw = .{} }, // Flush
        .{ .out = .{} }, .{ .csw = .{} }, // SwitchUFP 0x80
        .{ .out = .{} }, .{ .out = .{} }, .{ .csw = .{} }, // KmKey
    });
    const s = try t.getState();
    try testing.expect(s.grantSend() and s.peerData());
    try t.flushCmdReq();
    try t.switchUfp(.invoke);
    try t.setKmKey(.R_ALT);
    try testing.expectEqual(@as(usize, 4), t.bus.n_cbw);
    try testing.expectEqualSlices(u8, &.{ 0xF2, 0x87, 0x07, 0x80 }, t.bus.cbws[2][15..19]);
    try testing.expectEqual(@as(usize, 1), t.bus.n_out);
    try testing.expectEqual(@as(usize, 11), t.bus.out_lens[0]);
    try testing.expectEqual(@as(u8, 0x40), t.bus.out_payloads[0][0]);
    // Tags increase per command.
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, t.bus.cbws[3][4..8], .little));
}

test "disallowed commands never reach the bus" {
    var t = fake(&.{});
    var req = try protocol.encode(.{ .switch_ufp = .invoke });
    req.cdb_buf[3] = 0x02; // port number the app never sends
    req.cdb_buf[1] = protocol.checksum(&req.cdb_buf);
    try testing.expectError(error.ArgumentNotAllowed, t.run(&req, .{}));
    req.cdb_buf[2] = 0x0a;
    req.cdb_buf[1] = protocol.checksum(&req.cdb_buf);
    try testing.expectError(error.UnknownCommandType, t.run(&req, .{}));
    var raw = try protocol.encode(.get_state);
    raw.cdb_buf[1] +%= 1; // broken checksum
    var b = [_]u8{0};
    try testing.expectError(error.BadChecksum, t.run(&raw, .{ .in = &b }));
    try testing.expectEqual(@as(usize, 0), t.bus.pos);
}

test "CSW stall: clear halt and retry once" {
    var t = fake(&.{ .{ .out = .{} }, .{ .csw = .{ .stall = true } }, .{ .csw = .{} } });
    try t.flushCmdReq();
    try testing.expectEqualSlices(u8, &.{0x81}, t.bus.halts[0..t.bus.n_halt]);
    try testing.expectEqual(@as(usize, 0), t.bus.resets);
}

test "CSW stalled twice: reset recovery" {
    var t = fake(&.{ .{ .out = .{} }, .{ .csw = .{ .stall = true } }, .{ .csw = .{ .stall = true } } });
    try testing.expectError(error.InvalidCsw, t.flushCmdReq());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
    try testing.expectEqualSlices(u8, &.{ 0x81, 0x81, 0x81, 0x02 }, t.bus.halts[0..t.bus.n_halt]);
}

test "phase error: reset recovery" {
    var t = fake(&.{ .{ .out = .{} }, .{ .csw = .{ .status = .phase_error } } });
    try testing.expectError(error.PhaseError, t.switchUfp(.init));
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
    try testing.expectEqualSlices(u8, &.{ 0x81, 0x02 }, t.bus.halts[0..t.bus.n_halt]);
}

test "command failed: no reset, no REQUEST SENSE" {
    var t = fake(&.{ .{ .out = .{} }, .{ .csw = .{ .status = .failed } } });
    try testing.expectError(error.CommandFailed, t.flushCmdReq());
    try testing.expectEqual(@as(usize, 0), t.bus.resets);
    try testing.expectEqual(@as(usize, 1), t.bus.n_cbw);
}

test "wrong CSW tag: reset recovery" {
    var t = fake(&.{ .{ .out = .{} }, .{ .csw = .{ .tag_offset = 1 } } });
    try testing.expectError(error.InvalidCsw, t.flushCmdReq());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
}

test "data-out stall: clear halt on bulk-out" {
    var t = fake(&.{ .{ .out = .{} }, .{ .out = .{ .stall = true } }, .{ .csw = .{ .status = .failed } } });
    try testing.expectError(error.CommandFailed, t.setKmKey(.L_SHIFT));
    try testing.expectEqualSlices(u8, &.{0x02}, t.bus.halts[0..t.bus.n_halt]);
}

test "CBW stall: reset recovery" {
    var t = fake(&.{.{ .out = .{ .stall = true } }});
    try testing.expectError(error.CbwFailed, t.flushCmdReq());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
}

test "timeout: reset recovery, then report the timeout" {
    var t = fake(&.{ .{ .out = .{} }, .{ .fail = error.Timeout } });
    try testing.expectError(error.Timeout, t.flushCmdReq());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
}

test "lost device: clean error, no recovery attempt" {
    var t = fake(&.{.{ .fail = error.DeviceLost }});
    try testing.expectError(error.DeviceLost, t.getState());
    try testing.expectEqual(@as(usize, 0), t.bus.resets);
}

test "buffers are checked before sending" {
    var t = fake(&.{});
    var small: [8]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, t.execute(.vendor_inquiry, .{ .in = &small }));
    try testing.expectError(error.BufferTooSmall, t.execute(.get_state, .{}));
    try testing.expectEqual(@as(usize, 0), t.bus.pos);
}

// ---------------------------------------------------------------------------------------------
// Tests: Device detach / claim / release / re-attach sequences against a scripted kernel
// ---------------------------------------------------------------------------------------------

const Kind = usbfs.FakeSys.Kind;

const test_loc = device.Location{ .busnum = 4, .devnum = 41, .configuration = 1 };
const test_eps = device.StorageEndpoints{ .interface = 0, .bulk_in = 0x81, .bulk_out = 0x02, .max_packet_in = 1024, .max_packet_out = 1024 };

fn fakeDevicePort(f: *usbfs.FakeSys, s: *usbfs.Sys) usbfs.Port {
    s.* = f.sys();
    return usbfs.Port.init(7, "/dev/bus/usb/004/041", s);
}

fn attachTestDevice(f: *usbfs.FakeSys, s: *usbfs.Sys) OpenError!Device {
    var p = fakeDevicePort(f, s);
    return Device.attach(&p, test_loc, test_eps);
}

fn expectKinds(f: *const usbfs.FakeSys, want: []const Kind) !void {
    var buf: [64]Kind = undefined;
    try testing.expectEqualSlices(Kind, want, f.kinds(&buf));
    // Interface 1 (HID) is never named.
    for (f.events[0..f.n]) |e| switch (e.kind) {
        .claim, .release, .getdriver, .disconnect, .connect => try testing.expectEqual(@as(i32, 0), e.ifno),
        else => {},
    };
}

test "Device: detach usb-storage, claim, then release and re-attach" {
    var f = usbfs.FakeSys{};
    var s: usbfs.Sys = undefined;
    var dev = try attachTestDevice(&f, &s);
    try testing.expectEqualStrings("usb-storage", dev.detachedDriver().?);
    try expectKinds(&f, &.{ .getdriver, .disconnect, .claim });
    try dev.close();
    try expectKinds(&f, &.{ .getdriver, .disconnect, .claim, .release, .connect, .close });
    try testing.expectEqualStrings("usb-storage", f.driver.?);
}

test "Device: claim failure after detach re-attaches the driver" {
    var f = usbfs.FakeSys{ .claim_err = .BUSY };
    var s: usbfs.Sys = undefined;
    try testing.expectError(error.InterfaceBusy, attachTestDevice(&f, &s));
    try expectKinds(&f, &.{ .getdriver, .disconnect, .claim, .connect, .close });
    try testing.expectEqualStrings("usb-storage", f.driver.?);
}

test "Device: other claim errors after detach also re-attach" {
    var f = usbfs.FakeSys{ .claim_err = .NODEV };
    var s: usbfs.Sys = undefined;
    try testing.expectError(error.DeviceLost, attachTestDevice(&f, &s));
    try expectKinds(&f, &.{ .getdriver, .disconnect, .claim, .connect, .close });
}

test "Device: interface held through usbfs by another process -> busy, no detach" {
    var f = usbfs.FakeSys{ .driver = "usbfs" };
    var s: usbfs.Sys = undefined;
    try testing.expectError(error.InterfaceBusy, attachTestDevice(&f, &s));
    try testing.expectEqual(@as(usize, 0), f.count(.disconnect));
    try testing.expectEqual(@as(usize, 0), f.count(.claim));
    try testing.expectEqualStrings("usbfs", f.driver.?);
}

test "Device: close re-attaches even when this process detached nothing (claim race)" {
    var f = usbfs.FakeSys{ .driver = null };
    var s: usbfs.Sys = undefined;
    var dev = try attachTestDevice(&f, &s);
    try testing.expectEqual(@as(?[]const u8, null), dev.detachedDriver());
    try dev.close();
    try expectKinds(&f, &.{ .getdriver, .claim, .release, .connect, .close });
    try testing.expectEqualStrings("usb-storage", f.driver.?);
}

test "Device: EBUSY and a lost device on re-attach count as success" {
    var f = usbfs.FakeSys{};
    var s: usbfs.Sys = undefined;
    var dev = try attachTestDevice(&f, &s);
    f.connect_err = .BUSY;
    try dev.close();
    var g = usbfs.FakeSys{};
    var dev2 = try attachTestDevice(&g, &s);
    g.connect_err = .NODEV;
    try dev2.close();
    var h = usbfs.FakeSys{};
    var dev3 = try attachTestDevice(&h, &s);
    h.connect_err = .PERM;
    try testing.expectError(error.PermissionDenied, dev3.close());
    try testing.expectEqual(@as(usize, 1), h.count(.close));
}

test "Device: a poisoned port is reopened to re-attach the driver" {
    var f = usbfs.FakeSys{ .replies = &.{.{ .when = .never }}, .reap_block_err = .NODEV, .open_result = 9 };
    var s: usbfs.Sys = undefined;
    var dev = try attachTestDevice(&f, &s);
    try testing.expectError(error.Poisoned, dev.transport.bus.bulk(0x81, @constCast(&[_]u8{0} ** 13), 2));
    f.reap_block_err = .SUCCESS;
    try dev.close();
    var buf: [64]Kind = undefined;
    const k = f.kinds(&buf);
    try testing.expectEqualSlices(Kind, &.{ .open, .connect, .close }, k[k.len - 3 ..]);
    try testing.expectEqual(@as(posix.fd_t, 9), f.events[f.n - 2].fd); // CONNECT on the fresh fd
    try testing.expectEqualStrings("usb-storage", f.driver.?);
}

test "only transport.zig drives the bus (bulk, clear halt, reset, raw ioctls)" {
    // Every src/*.zig file (listed by build.zig), so new files are covered automatically.
    const files = @import("lint_files").src_files;
    comptime var checked = 0;
    const forbidden = [_][]const u8{ ".bulk(", ".clearHalt(", ".massStorageReset(", "linux.ioctl(", "usbfs.Port", ".bus." };
    inline for (files) |name| {
        if (comptime std.mem.eql(u8, name, "transport.zig") or std.mem.eql(u8, name, "usbfs.zig")) continue;
        checked += 1;
        const src = @embedFile(name);
        for (forbidden) |needle| {
            if (std.mem.indexOf(u8, src, needle) != null) {
                std.debug.print("{s} contains '{s}': only transport.zig may drive the bus\n", .{ name, needle });
                return error.TestUnexpectedResult;
            }
        }
    }
    // Guard against an empty or stale list: the files known today must be in it.
    inline for (.{ "main.zig", "protocol.zig", "bot.zig", "device.zig", "root.zig", "gate.zig", "config.zig" }) |want| {
        comptime var found = false;
        inline for (files) |name| found = found or comptime std.mem.eql(u8, name, want);
        try testing.expect(found);
    }
    try testing.expectEqual(files.len - 2, checked);
}

test "panicReattach: release + CONNECT on interface 0 while a device is attached, then nothing" {
    usbfs.crash_port = null; // independent of earlier tests
    var f = usbfs.FakeSys{};
    var s: usbfs.Sys = undefined;
    var dev = try attachTestDevice(&f, &s);
    _ = &dev;
    panicReattach();
    try expectKinds(&f, &.{ .getdriver, .disconnect, .claim, .release, .connect });
    try testing.expectEqualStrings("usb-storage", f.driver.?);
    panicReattach(); // second call: nothing left to do
    try testing.expectEqual(@as(usize, 5), f.n);
}

test "panicReattach: reopens the node when the fd is gone" {
    usbfs.crash_port = null; // independent of earlier tests
    var f = usbfs.FakeSys{ .open_result = 11 };
    var s: usbfs.Sys = undefined;
    var dev = try attachTestDevice(&f, &s);
    dev.transport.bus.close(); // fd closed behind the global's back
    panicReattach();
    var buf: [64]Kind = undefined;
    const k = f.kinds(&buf);
    try testing.expectEqualSlices(Kind, &.{ .open, .connect, .close }, k[k.len - 3 ..]);
    try testing.expectEqualStrings("usb-storage", f.driver.?);
}

test "panicReattach: no-op after a clean close" {
    usbfs.crash_port = null; // independent of earlier tests
    var f = usbfs.FakeSys{};
    var s: usbfs.Sys = undefined;
    var dev = try attachTestDevice(&f, &s);
    try dev.close();
    const n = f.n;
    panicReattach();
    try testing.expectEqual(n, f.n);
}

/// Test support: a Device on a scripted kernel (`usbfs.FakeSys`), as if found at 4-2.
pub fn attachFake(f: *usbfs.FakeSys, s: *usbfs.Sys) OpenError!Device {
    var loc = test_loc;
    @memcpy(loc.name_buf[0..3], "4-2");
    loc.name_len = 3;
    var p = fakeDevicePort(f, s);
    return Device.attach(&p, loc, test_eps);
}

/// Test support: a Device on any `usbfs.Sys` (e.g. a wrapper around `FakeSys`).
pub fn attachWithSys(s: *const usbfs.Sys) OpenError!Device {
    var loc = test_loc;
    @memcpy(loc.name_buf[0..3], "4-2");
    loc.name_len = 3;
    var p = usbfs.Port.init(7, "/dev/bus/usb/004/041", s);
    return Device.attach(&p, loc, test_eps);
}

test "invalid CSWs trigger Reset Recovery: short, bad signature, status 3" {
    const cases = [_]FakeBus.Step{
        .{ .csw = .{ .short = true } },
        .{ .csw = .{ .bad_signature = true } },
        .{ .csw = .{ .raw_status = 3 } },
    };
    for (cases) |c| {
        const script = [_]FakeBus.Step{ .{ .out = .{} }, c };
        var t = fake(&script);
        try testing.expectError(error.InvalidCsw, t.flushCmdReq());
        try testing.expectEqual(@as(usize, 1), t.bus.resets);
        try testing.expectEqualSlices(u8, &.{ 0x81, 0x02 }, t.bus.halts[0..t.bus.n_halt]);
    }
}

test "CSW residue larger than the transfer length is not meaningful: Reset Recovery" {
    var t = fake(&.{ .{ .out = .{} }, .{ .in = .{ .data = &.{0} } }, .{ .csw = .{ .residue = 2 } } });
    try testing.expectError(error.InvalidCsw, t.getState());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
    // residue == length is fine (nothing transferred).
    var v = fake(&.{ .{ .out = .{} }, .{ .in = .{ .data = &.{} } }, .{ .csw = .{ .residue = 1 } } });
    _ = try v.execute(.get_state, .{ .in = @constCast(&[_]u8{0}) });
    try testing.expectEqual(@as(usize, 0), v.bus.resets);
}

test "a failed clear-halt in the data phase triggers Reset Recovery" {
    var t = fake(&.{ .{ .out = .{} }, .{ .in = .{ .data = &inquiry_55, .stall = true } } });
    t.bus.clear_halt_err = error.TransferFailed;
    try testing.expectError(error.TransferFailed, t.inquiry());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
    var u = fake(&.{ .{ .out = .{} }, .{ .out = .{ .stall = true } } });
    u.bus.clear_halt_err = error.Stall;
    try testing.expectError(error.Stall, u.setKmKey(.L_SHIFT));
    try testing.expectEqual(@as(usize, 1), u.bus.resets);
}

test "GetState with no data byte: ShortData, no Reset Recovery" {
    var t = fake(&.{ .{ .out = .{} }, .{ .in = .{ .data = &.{} } }, .{ .csw = .{ .residue = 1 } } });
    try testing.expectError(error.ShortData, t.getState());
    try testing.expectEqual(@as(usize, 0), t.bus.resets);
}

test "0x85 code 0 (receiver pacing R5): only right after our own type 5 that passed, once; a code 2 uses the type 5 up, a code 4 does not" {
    const pass = [_]FakeBus.Step{ .{ .out = .{} }, .{ .csw = .{} } };
    const pass_out = [_]FakeBus.Step{ .{ .out = .{} }, .{ .out = .{} }, .{ .csw = .{} } };
    const resume_pkt = packet.response(9, packet.resp_resume, 5);
    // Without a type 5: refused before the bus.
    var t = fake(&.{});
    try testing.expectError(error.PacketNotAllowed, t.transmitPacket(&resume_pkt));
    try testing.expectEqual(@as(usize, 0), t.bus.pos);
    // Type 5 passed: one code 0 goes (the code 4 ack in between does not use it up); a second is refused.
    var u = fake(&(pass ++ pass_out ++ pass_out));
    try u.abortTransfer();
    try u.transmitPacket(&packet.ackEndOfStream(8, 5));
    try u.transmitPacket(&resume_pkt);
    try testing.expectEqualSlices(u8, &resume_pkt, u.bus.outPayload(1));
    try testing.expectError(error.PacketNotAllowed, u.transmitPacket(&resume_pkt));
    try testing.expectEqual(@as(usize, 8), u.bus.pos);
    // A failed type 5 (CSW 1): no code 0 (the app sends no 0x85 then, @0x5034..0x503e).
    var v = fake(&.{ .{ .out = .{} }, .{ .csw = .{ .status = .failed } } });
    try testing.expectError(error.CommandFailed, v.abortTransfer());
    try testing.expectError(error.PacketNotAllowed, v.transmitPacket(&resume_pkt));
    // Type 5 then the cancel (code 2): the code 0 after it is refused.
    var w = fake(&(pass ++ pass_out));
    try w.abortTransfer();
    try w.transmitPacket(&packet.response(10, packet.resp_cancel, 5));
    try testing.expectError(error.PacketNotAllowed, w.transmitPacket(&resume_pkt));
    // A code 0 whose type 0 failed still used the type 5 up (no second try without a new one).
    var x = fake(&(pass ++ [_]FakeBus.Step{ .{ .out = .{} }, .{ .out = .{} }, .{ .csw = .{ .status = .failed } } }));
    try x.abortTransfer();
    try testing.expectError(error.CommandFailed, x.transmitPacket(&resume_pkt));
    try testing.expectError(error.PacketNotAllowed, x.transmitPacket(&resume_pkt));
    // G7-M1 T-abortdisarm: a type 5 that passed, then one that failed: no code 0 armed.
    var y = fake(&(pass ++ [_]FakeBus.Step{ .{ .out = .{} }, .{ .csw = .{ .status = .failed } } }));
    try y.abortTransfer();
    try testing.expectError(error.CommandFailed, y.abortTransfer());
    try testing.expectError(error.PacketNotAllowed, y.transmitPacket(&resume_pkt));
}

test "extended KM keys are refused by the transport unless the policy opts in" {
    var t = fake(&.{});
    try testing.expectError(error.KmKeyNotEnabled, t.setKmKey(.F1));
    try testing.expectEqual(@as(usize, 0), t.bus.pos); // never reached the bus
    var u = fake(&.{ .{ .out = .{} }, .{ .out = .{} }, .{ .csw = .{} } });
    u.policy = .{ .extended_km_keys = true };
    try u.setKmKey(.F1);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0x3A }, u.bus.out_payloads[0][0..3]);
}

const R = FakeBus.reset_mark;

test "Reset Recovery order: Mass Storage Reset, then clear-halt bulk-in, then bulk-out (BOT 5.3.4)" {
    var t = fake(&.{ .{ .out = .{} }, .{ .csw = .{ .status = .phase_error } } });
    try testing.expectError(error.PhaseError, t.switchUfp(.init));
    try testing.expectEqualSlices(u16, &.{ R, 0x81, 0x02 }, t.bus.recoveryLog());
    // CSW stalled twice: two clear-halts on bulk-in first, then the recovery sequence.
    var u = fake(&.{ .{ .out = .{} }, .{ .csw = .{ .stall = true } }, .{ .csw = .{ .stall = true } } });
    try testing.expectError(error.InvalidCsw, u.flushCmdReq());
    try testing.expectEqualSlices(u16, &.{ 0x81, 0x81, R, 0x81, 0x02 }, u.bus.recoveryLog());
}

test "short CBW write (no stall): Reset Recovery, no data or status phase" {
    var t = fake(&.{.{ .out = .{ .short = true } }});
    try testing.expectError(error.CbwFailed, t.flushCmdReq());
    try testing.expectEqualSlices(u16, &.{ R, 0x81, 0x02 }, t.bus.recoveryLog());
    try testing.expectEqual(@as(usize, 1), t.bus.pos);
}

test "data-in transfer is cut to dCBWDataTransferLength even with a bigger buffer" {
    var t = fake(&.{ .{ .out = .{} }, .{ .in = .{ .data = &([_]u8{0x10} ** 72) } }, .{ .csw = .{} } });
    var big: [72]u8 = undefined;
    const c = try t.execute(.get_state, .{ .in = &big });
    try testing.expectEqual(@as(usize, 1), t.bus.in_lens[0]);
    try testing.expectEqual(@as(usize, 1), c.actual_in);
}

test "attach takes ownership: the caller's Port never closes the fd a second time" {
    var s: usbfs.Sys = undefined;
    // Failure: attach closes the fd; open()'s errdefer on its own copy must not close it again.
    var f = usbfs.FakeSys{ .claim_err = .BUSY };
    var p = fakeDevicePort(&f, &s);
    try testing.expectError(error.InterfaceBusy, Device.attach(&p, test_loc, test_eps));
    p.close();
    try testing.expectEqual(@as(usize, 1), f.count(.close));
    // Success: only the Device closes it.
    var g = usbfs.FakeSys{};
    var s2: usbfs.Sys = undefined;
    var q = fakeDevicePort(&g, &s2);
    var dev = try Device.attach(&q, test_loc, test_eps);
    q.close();
    try testing.expectEqual(@as(usize, 0), g.count(.close));
    try dev.close();
    try testing.expectEqual(@as(usize, 1), g.count(.close));
}

test "panicReattach never uses the old fd number after the port was closed (poisoned)" {
    usbfs.crash_port = null;
    var f = usbfs.FakeSys{ .open_result = 11 };
    var s: usbfs.Sys = undefined;
    var dev = try attachTestDevice(&f, &s);
    dev.transport.bus.close(); // what poisoning does
    const before = f.n;
    panicReattach();
    for (f.events[before..f.n]) |e| if (e.fd == 7) {
        std.debug.print("event {s} on the closed fd 7\n", .{@tagName(e.kind)});
        return error.TestUnexpectedResult;
    };
    var buf: [64]Kind = undefined;
    const k = f.kinds(&buf);
    try testing.expectEqualSlices(Kind, &.{ .open, .connect, .close }, k[before..]);
    try testing.expectEqual(@as(posix.fd_t, 11), f.events[before + 1].fd);
}

const packet = @import("packet.zig");

test "transmitPacket: the gated 0x800-byte packet is what goes on the wire; others never reach the bus" {
    var t = fake(&.{ .{ .out = .{} }, .{ .out = .{} }, .{ .csw = .{} } });
    const p = packet.dpConnect(1, .{ .clipboard = true, .arrangement = 0 });
    try t.transmitPacket(&p);
    try testing.expectEqualSlices(u8, &p, t.bus.outPayload(0));
    try testing.expectEqualSlices(u8, &.{ 0xF2, 0x06, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00 }, t.bus.cbws[0][15..23]);
    try testing.expectEqual(@as(u32, 0x800), std.mem.readInt(u32, t.bus.cbws[0][8..12], .little));
    // A packet type phase 2 never sends: refused before the CBW.
    var u = fake(&.{});
    var bad = packet.dpAlive(2);
    bad[0x0C] = 0x41;
    try testing.expectError(error.PacketNotAllowed, u.transmitPacket(&bad));
    try testing.expectEqual(@as(usize, 0), u.bus.pos);
}

test "receiveData and getStateHid round trips" {
    const pk = packet.dpAlive(4);
    var t = fake(&.{
        .{ .out = .{} }, .{ .in = .{ .data = &pk } },  .{ .csw = .{} },
        .{ .out = .{} }, .{ .in = .{ .data = &.{0x80} } }, .{ .csw = .{} },
    });
    var buf: [0x800]u8 = undefined;
    try testing.expectEqual(@as(usize, 0x800), try t.receiveData(&buf));
    try testing.expectEqualSlices(u8, &pk, &buf);
    try testing.expect((try t.getStateHid()).grantSend());
    try testing.expectEqualSlices(u8, &.{ 0xF2, 0x05, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00 }, t.bus.cbws[0][15..23]);
    try testing.expectEqualSlices(u8, &.{ 0xF2, 0x00, 0x04, 0x08, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0 }, t.bus.cbws[1][15..31]);
}

/// A `Piggyback` for the transport tests: hands out `report` while `give` > 0, records every call.
const TestPiggy = struct {
    report: protocol.HidReport = protocol.mouseReport(0, 0, 4, -4),
    give: usize = 0,
    takes: [8]protocol.CommandType = undefined,
    n_take: usize = 0,
    dones: [8]struct { r: protocol.HidReport, cbw_sent: bool, ok: bool } = undefined,
    n_done: usize = 0,

    fn hook(self: *TestPiggy) Piggyback {
        return .{ .ctx = self, .take = take, .done = done };
    }
    fn take(ctx: *anyopaque, ty: protocol.CommandType) ?protocol.HidReport {
        const self: *TestPiggy = @ptrCast(@alignCast(ctx));
        self.takes[self.n_take] = ty;
        self.n_take += 1;
        if (self.give == 0) return null;
        self.give -= 1;
        return self.report;
    }
    fn done(ctx: *anyopaque, r: protocol.HidReport, cbw_sent: bool, ok: bool) void {
        const self: *TestPiggy = @ptrCast(@alignCast(ctx));
        self.dones[self.n_done] = .{ .r = r, .cbw_sent = cbw_sent, .ok = ok };
        self.n_done += 1;
    }
};

test "piggyback hook: asked before types 0, 1 and 4 only; the report rides in the gated CDB; done once per report, with the result" {
    var pg = TestPiggy{ .give = 3 };
    const pk = packet.dpAlive(4);
    var t = fake(&.{
        .{ .out = .{} }, .{ .in = .{ .data = &.{0x10} } }, .{ .csw = .{} }, // GetState
        .{ .out = .{} }, .{ .in = .{ .data = &pk } }, .{ .csw = .{ .status = .failed } }, // receive, CSW 1
        .{ .out = .{} }, .{ .out = .{} }, .{ .csw = .{} }, // transmit
        .{ .out = .{} }, .{ .out = .{} }, .{ .csw = .{} }, // type 2
        .{ .out = .{} }, .{ .out = .{} }, .{ .csw = .{} }, // SendCmd
        .{ .out = .{} }, .{ .csw = .{} }, // Flush
        .{ .out = .{} }, .{ .in = .{ .data = &.{0} } }, .{ .csw = .{} }, // GetState with the DpConnect report
        .{ .out = .{} }, .{ .in = .{ .data = &.{0} } }, .{ .csw = .{} }, // GetState, nothing to take
    });
    t.piggy = pg.hook();
    _ = try t.getState();
    var buf: [0x800]u8 = undefined;
    try testing.expectError(error.CommandFailed, t.receiveData(&buf));
    try t.transmitPacket(&pk);
    try t.sendHidReport(protocol.keyReport(0, 4));
    try t.sendCmd();
    try t.flushCmdReq();
    _ = try t.getStateHid();
    _ = try t.getState();
    // Asked for types 4, 1, 0 and the last GetState; not for 2, 3, 6, nor the DpConnect GetState.
    try testing.expectEqualSlices(protocol.CommandType, &.{ .get_state, .receive_data, .transmit_packet, .get_state }, pg.takes[0..pg.n_take]);
    const r = pg.report;
    var want = try protocol.encode(.get_state);
    protocol.attachPiggyback(&want, r);
    try testing.expectEqualSlices(u8, want.cdb(), t.bus.cbws[0][15..31]);
    try testing.expectEqualSlices(u8, &.{ 0xF2, want.cdb()[1], 0x04, 0x08, 0, 0, 0, 1 }, t.bus.cbws[0][15..23]);
    try testing.expectEqual(@as(u8, 0), protocol.byteSum(t.bus.cbws[0][15..31]));
    try testing.expectEqual(@as(u8, 0x01), t.bus.cbws[1][17]);
    try testing.expectEqual(@as(u8, 0x08), t.bus.cbws[1][18]);
    try testing.expectEqualSlices(u8, &r, t.bus.cbws[1][23..31]);
    try testing.expectEqualSlices(u8, &r, t.bus.cbws[2][23..31]);
    try testing.expectEqualSlices(u8, &pk, t.bus.outPayload(0));
    // The type 2, SendCmd, Flush: no report in the CDB.
    for (t.bus.cbws[3..6]) |c| for (c[23..31]) |b| try testing.expectEqual(@as(u8, 0), b);
    // The last GetState took nothing: the plain CDB.
    try testing.expectEqualSlices(u8, (try protocol.encode(.get_state)).cdb(), t.bus.cbws[7][15..31]);
    try testing.expectEqual(@as(usize, 3), pg.n_done);
    try testing.expect(pg.dones[0].cbw_sent and pg.dones[0].ok);
    try testing.expect(pg.dones[1].cbw_sent and !pg.dones[1].ok); // the CSW failed
    try testing.expect(pg.dones[2].cbw_sent and pg.dones[2].ok);
    for (pg.dones[0..pg.n_done]) |d| try testing.expectEqualSlices(u8, &r, &d.r);
}

test "piggyback hook: nothing taken while a reset is owed; a report the gate refuses never reaches the bus (cbw_sent false) and the command goes without it; a lost CBW counts as sent" {
    var clk = TestClock{};
    var pg = TestPiggy{ .give = 10 };
    var t = fake(&.{
        .{ .out = .{} }, .{ .fail = error.Timeout }, // reset
        .{ .out = .{} }, .{ .fail = error.Timeout }, // skipped: owed
        .{ .out = .{} }, .{ .in = .{ .data = &.{0} } }, .{ .csw = .{} }, // GetState without the refused report
        .{ .fail = error.Timeout }, // a CBW that fails
    });
    t.clock = clk.clock();
    try testing.expectError(error.Timeout, t.flushCmdReq());
    clk.ms += 1_000;
    try testing.expectError(error.Timeout, t.flushCmdReq());
    t.piggy = pg.hook();
    try testing.expectError(error.RecoveryPending, t.getState());
    try testing.expectEqual(@as(usize, 0), pg.n_take);
    // A report outside the type-2 rule: the gate refuses the CDB with it; the GetState goes plain.
    clk.ms += reset_min_gap_ms;
    t.owed_reset = false;
    pg.report = .{ 0x01, 3, 0, 0, 0, 0, 0, 0 };
    _ = try t.getState();
    try testing.expectEqual(@as(usize, 3), t.bus.n_cbw); // the two Flushes, then this GetState
    try testing.expectEqualSlices(u8, (try protocol.encode(.get_state)).cdb(), t.bus.cbws[2][15..31]);
    try testing.expectEqual(@as(usize, 1), pg.n_done);
    try testing.expect(!pg.dones[0].cbw_sent and !pg.dones[0].ok);
    // The CBW write fails: it may have reached the device.
    pg.report = protocol.mouseReport(1, 0, 0, 0);
    try testing.expectError(error.Timeout, t.getState());
    try testing.expectEqual(@as(usize, 2), pg.n_done);
    try testing.expect(pg.dones[1].cbw_sent and !pg.dones[1].ok);
}

test "trace sees the CBW, the payload, the data-in and the CSW of every command, and failures" {
    const Rec = struct {
        kinds: [16]std.meta.Tag(Trace.Event) = undefined,
        n: usize = 0,
        fn f(ctx: *anyopaque, ev: Trace.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.kinds[self.n] = ev;
            self.n += 1;
        }
    };
    var rec = Rec{};
    var t = fake(&.{
        .{ .out = .{} }, .{ .out = .{} },               .{ .csw = .{} }, // SendCmd
        .{ .out = .{} }, .{ .in = .{ .data = &.{0} } }, .{ .csw = .{} }, // GetState
        .{ .fail = error.DeviceLost },
    });
    t.trace = .{ .ctx = &rec, .func = Rec.f };
    try t.sendCmd();
    _ = try t.getState();
    try testing.expectError(error.DeviceLost, t.flushCmdReq());
    try testing.expectEqualSlices(std.meta.Tag(Trace.Event), &.{ .cbw, .data_out, .csw, .cbw, .data_in, .csw, .cbw, .failed }, rec.kinds[0..rec.n]);
}

test "Device: --no-reattach releases interface 0 and closes, without CONNECT" {
    var f = usbfs.FakeSys{};
    var s: usbfs.Sys = undefined;
    var dev = try attachTestDevice(&f, &s);
    dev.closeKeepDetached();
    try expectKinds(&f, &.{ .getdriver, .disconnect, .claim, .release, .close });
    try testing.expect(f.driver == null);
    try testing.expect(usbfs.crash_port == null);
}

test "reset recovery is counted with its cause, also when the device is gone by the time of the reset" {
    var t = fake(&.{ .{ .out = .{} }, .{ .fail = error.Timeout } });
    try testing.expectError(error.Timeout, t.flushCmdReq());
    try testing.expectEqual(@as(u64, 1), t.recoveries);
    try testing.expectEqual(@as(?anyerror, error.Timeout), t.recovery_cause);
    var t2 = fake(&.{.{ .out = .{ .stall = true } }});
    try testing.expectError(error.CbwFailed, t2.flushCmdReq());
    try testing.expectEqual(@as(u64, 1), t2.recoveries);
    var t3 = fake(&.{.{ .fail = error.DeviceLost }});
    try testing.expectError(error.DeviceLost, t3.getState());
    try testing.expectEqual(@as(u64, 0), t3.recoveries);
}

const TestClock = struct {
    ms: u64 = 1_000,
    fn f(ctx: ?*anyopaque) u64 {
        const self: *TestClock = @ptrCast(@alignCast(ctx.?));
        return self.ms;
    }
    fn clock(self: *TestClock) Clock {
        return .{ .ctx = self, .func = f };
    }
};

test "T1, G6-T1: Reset Recovery at most once per 10 s; a skipped one is owed: no CBW goes out until it has run" {
    var clk = TestClock{};
    var t = fake(&.{
        .{ .out = .{} }, .{ .fail = error.Timeout }, // reset
        .{ .out = .{} }, .{ .fail = error.Timeout }, // 1 s later: skipped, owed
        // (nothing consumed while the reset is owed)
        .{ .out = .{} }, .{ .in = .{ .data = &.{0} } }, .{ .csw = .{} }, // after the owed reset
    });
    t.clock = clk.clock();
    try testing.expectError(error.Timeout, t.flushCmdReq());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
    clk.ms += 1_000;
    try testing.expectError(error.Timeout, t.flushCmdReq());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
    try testing.expectEqual(@as(u64, 1), t.resets_skipped);
    try testing.expect(t.owed_reset);
    // Within the 10 s: nothing at all goes out (no CBW that could finish a half-sent data stage).
    const pos = t.bus.pos;
    try testing.expectError(error.RecoveryPending, t.getState());
    clk.ms += reset_min_gap_ms - 1_001;
    try testing.expectError(error.RecoveryPending, t.flushCmdReq());
    try testing.expectEqual(pos, t.bus.pos);
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
    // 10 s after the last reset: the owed one runs first, then the command.
    clk.ms += 1;
    _ = try t.getState();
    try testing.expectEqual(@as(usize, 2), t.bus.resets);
    try testing.expect(!t.owed_reset);
}

test "T1, G6-T1: a failed Reset Recovery stays owed and is tried again every 10 s; nothing goes out meanwhile" {
    var clk = TestClock{};
    var t = fake(&.{
        .{ .out = .{} }, .{ .fail = error.Timeout }, // reset; its clear-halt fails
        .{ .out = .{} }, .{ .in = .{ .data = &.{0} } }, .{ .csw = .{} }, // after the reset works
    });
    t.clock = clk.clock();
    t.bus.clear_halt_err = error.Timeout;
    try testing.expectError(error.Timeout, t.flushCmdReq());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
    try testing.expect(t.owed_reset);
    const pos = t.bus.pos;
    try testing.expectError(error.RecoveryPending, t.getState());
    // 10 s later the owed reset is tried again; it fails again: still nothing sent.
    t.bus.clear_halt_err = error.Timeout; // one-shot in the fake
    clk.ms += reset_min_gap_ms;
    try testing.expectError(error.RecoveryPending, t.getState());
    try testing.expectEqual(@as(usize, 2), t.bus.resets);
    try testing.expectEqual(pos, t.bus.pos);
    // Next time it works: then the command goes out.
    t.bus.clear_halt_err = null;
    clk.ms += reset_min_gap_ms;
    _ = try t.getState();
    try testing.expectEqual(@as(usize, 3), t.bus.resets);
    try testing.expect(!t.owed_reset);
    // A reset that finds the device gone is reported as DeviceLost and owes nothing.
    var clk2 = TestClock{};
    var u = fake(&.{ .{ .out = .{} }, .{ .fail = error.Timeout } });
    u.clock = clk2.clock();
    u.bus.clear_halt_err = error.DeviceLost;
    try testing.expectError(error.DeviceLost, u.flushCmdReq());
    try testing.expect(!u.owed_reset);
}

test "G7-T2: the early reset for a waiting key release runs once per owed episode; a failed one waits the full 10 s" {
    var clk = TestClock{};
    var t = fake(&.{
        .{ .out = .{} }, .{ .fail = error.Timeout }, // reset
        .{ .out = .{} }, .{ .fail = error.Timeout }, // 1 s later: skipped, owed
        .{ .out = .{} }, .{ .in = .{ .data = &.{0} } }, .{ .csw = .{} }, // after the owed reset
    });
    t.clock = clk.clock();
    try testing.expectError(error.Timeout, t.flushCmdReq());
    clk.ms += 1_000;
    try testing.expectError(error.Timeout, t.flushCmdReq());
    try testing.expect(t.owed_reset);
    // A release waits: the owed reset may run early (500 ms after the last), and it fails.
    t.release_waiting = true;
    t.bus.clear_halt_err = error.Timeout;
    // A poll cannot use the early path (G8-T1): only the release itself.
    try testing.expectError(error.RecoveryPending, t.getState());
    try testing.expectEqual(@as(usize, 1), t.bus.resets);
    try testing.expectError(error.RecoveryPending, t.sendHidRelease(protocol.keyReport(0, 0)));
    try testing.expectEqual(@as(usize, 2), t.bus.resets);
    try testing.expectEqual(@as(u64, 1), t.early_resets);
    // Not early again within 10 s, even for a new release: 1 s later nothing, not even a reset.
    clk.ms += 1_000;
    t.release_waiting = true;
    try testing.expectError(error.RecoveryPending, t.sendHidRelease(protocol.keyReport(0, 0)));
    try testing.expectEqual(@as(usize, 2), t.bus.resets);
    // 10 s after the failed one: the owed reset runs, then the command.
    clk.ms += reset_min_gap_ms;
    _ = try t.getState();
    try testing.expectEqual(@as(usize, 3), t.bus.resets);
    try testing.expect(!t.owed_reset and !t.release_waiting);
}
