//! Bridge simulator for tests: an in-process model of the CM691 host bridge with two host
//! sides, so two `Session`s can link up, time out, switch and re-enumerate without hardware.
//!
//! Each side is a Bulk-Only device (`SimBus`, the bus type `transport.Transport` drives): it
//! decodes the CBW the transport wrote after the gate, runs the vendor command against the
//! shared firmware model and answers with data and a CSW, including the short INQUIRY with a
//! bulk-in stall the real device does.
//!
//! Firmware model. The real firmware is a black box; this is what the model assumes:
//!   - INQUIRY returns the captured 55 bytes with role 'H' on the side that owns the KM and
//!     'S' on the other (OBSERVED on hardware, journey step 12).
//!   - SendCmd(0x10) records a transmit request. GetState bit 7 (grant) is set once the
//!     request is pending and the other side is active (it polled GetState within
//!     `peer_active_ms`). INFERRED from the one-sided capture, where no grant ever came;
//!     `grant_needs_peer = false` grants without a peer.
//!   - Type 0 with a grant moves the packet into the other side's inbox; GetState bit 4 is set
//!     while the inbox is not empty; type 1 pops it. Type 0 without a grant fails (CSW 1).
//!   - FlushCmdReq drops a pending request and grant.
//!   - SwitchUFP(0x80) moves the KM only once packets went both ways since the last
//!     enumeration (`switch_needs_link`; the open question this phase answers on hardware).
//!     Then both sides disappear (every command fails with DeviceLost) and come back after
//!     `reenum_ms` with a new generation and swapped roles.

const std = @import("std");
const bot = @import("bot.zig");
const usbfs = @import("usbfs.zig");
const protocol = @import("protocol.zig");
const packet = @import("packet.zig");
const transport = @import("transport.zig");
const session = @import("session.zig");
const hidout = @import("hidout.zig");

/// The longest packet the model carries (clipboard tests cap their packets at this).
pub const long_max: usize = 0x2000;

pub const inquiry_template = [_]u8{ 0x05, 0x80, 0x00, 0x21, 0x32, 0, 0, 0 } ++ "Virtual CD-ROM DEVICE   0000".* ++
    [_]u8{ 0x05, 0xe3, 0x06, 0x27 } ++ "GENE".* ++ [_]u8{ 0x00, 0x2a, 'H', 0x02, 0x4a, 0x02, 0x78, 0, 0, 0, 0 };

pub const Cmd = struct {
    t: u64,
    /// 0x12 for INQUIRY, else the F2 command type.
    op: u8,
    arg: u8 = 0,
    /// GetState carried the piggyback report.
    piggyback: bool = false,
    /// Type 0: packet type; type 8: first payload byte.
    detail: u8 = 0,
};

pub const Side = struct {
    present: bool = true,
    generation: u32 = 1,

    // Bulk-Only state.
    stage: enum { cbw, data_in, data_out, csw } = .cbw,
    tag: u32 = 0,
    cb: [16]u8 = undefined,
    cb_len: u8 = 0,
    data_len: u32 = 0,
    status: bot.Status = .passed,
    residue: u32 = 0,
    /// Data-in staging. Sized for the reads the tests make (the model keeps 0x800 packets),
    /// not for 0x80000, so a `Bridge` stays small enough to live on a test stack.
    in_data: [long_max]u8 = undefined,
    in_len: usize = 0,
    in_stall: bool = false,
    reenum_after_csw: bool = false,

    // Firmware.
    request: bool = false,
    granted: bool = false,
    inbox: [8]packet.Packet = undefined,
    /// Per inbox entry: 0xFF = an 0x800 packet in `inbox`, else the `long` slot holding it.
    inbox_kind: [8]u8 = [_]u8{0xFF} ** 8,
    /// Packets longer than 0x800 (clipboard and file data), up to `long_max`, one per inbox slot.
    long: [8][long_max]u8 = undefined,
    long_len: [8]u32 = undefined,
    /// The peer sent a type 5 abort: this side's next type-0 fails (`GlAbortTransfer` @0x19689;
    /// how the bridge does it is not known, files-re UNKNOWN a).
    abort_next: bool = false,
    /// Type-5 commands this side sent.
    aborts: usize = 0,
    /// The next `fail_type0` type-0 transmits fail after their grant (a peer that does not take them).
    fail_type0: usize = 0,
    /// A granted stream packet with [0x04] != 0 and no last flag keeps the stream open: its
    /// next packets go out without SendCmd and grant (`GlTransmitPacket` @0x189cb).
    stream_open: bool = false,
    inbox_head: usize = 0,
    inbox_len: usize = 0,
    last_poll: ?u64 = null,
    leds: u3 = 0,
    /// A packet from this side reached the other side since the last enumeration.
    delivered: bool = false,

    log: [4096]Cmd = undefined,
    n_log: usize = 0,
    /// Every packet this side transmitted, in order (type byte), and the full DpConnects.
    sent_types: [256]u8 = undefined,
    n_sent: usize = 0,
    last_connect: packet.Packet = undefined,
    /// The last packet sent with a grant (any type).
    last_sent: packet.Packet = undefined,
    resets: usize = 0,
    /// Type-2 reports this side sent, in order.
    hid_reports: [64][8]u8 = undefined,
    n_hid: usize = 0,
    /// The next bulk transfer on this side fails with this error (fault injection).
    fail_next: ?usbfs.Error = null,
    /// The next `fail_hid` type-2 (HID) commands on this side fail at their CBW with
    /// `fail_hid_err`.
    fail_hid: usize = 0,
    fail_hid_err: usbfs.Error = error.Timeout,
    /// The next `fail_send_cmd` SendCmd (type 3) commands on this side fail at their CBW.
    fail_send_cmd: usize = 0,
    /// The next `fail_send_cmd_csw` SendCmds pass their CBW but answer a failed CSW (filetest-1:
    /// CommandFailed while the peer transmits).
    fail_send_cmd_csw: usize = 0,

    /// A packet from a peer that is not one of our sessions (an app build, for example the
    /// Windows one): it waits in the inbox as if the other side had sent it.
    pub fn deliver(self: *Side, p: packet.Packet) void {
        std.debug.assert(self.inbox_len < self.inbox.len);
        const slot = (self.inbox_head + self.inbox_len) % self.inbox.len;
        self.inbox[slot] = p;
        self.inbox_kind[slot] = 0xFF;
        self.inbox_len += 1;
    }

    fn record(self: *Side, c: Cmd) void {
        if (self.n_log < self.log.len) {
            self.log[self.n_log] = c;
            self.n_log += 1;
        }
    }

    pub fn commands(self: *const Side) []const Cmd {
        return self.log[0..self.n_log];
    }

    pub fn count(self: *const Side, op: u8, arg: ?u8) usize {
        var n: usize = 0;
        for (self.commands()) |c| {
            if (c.op == op and (arg == null or c.arg == arg.?)) n += 1;
        }
        return n;
    }

    pub fn sent(self: *const Side) []const u8 {
        return self.sent_types[0..self.n_sent];
    }
};

pub const Bridge = struct {
    sides: [2]Side = .{ .{}, .{} },
    /// Side that owns the keyboard and mouse ('H').
    owner: u1 = 0,
    now: u64 = 0,
    grant_needs_peer: bool = true,
    /// A type-0 to a peer whose inbox is full fails (else the packet is dropped silently).
    full_fails: bool = true,
    peer_active_ms: u64 = 200,
    switch_needs_link: bool = true,
    /// INQUIRY byte 0x2f (the app requires 2).
    inquiry_version: u8 = 2,
    reenum_ms: u64 = 1500,
    back_at: ?u64 = null,
    /// KM moves done (SwitchUFP 0x80 that took effect).
    switches: usize = 0,

    pub fn open(self: *Bridge, side: u1) error{DeviceNotFound}!SimBus {
        if (!self.sides[side].present) return error.DeviceNotFound;
        self.sides[side].stage = .cbw;
        return .{ .bridge = self, .side = side, .generation = self.sides[side].generation };
    }

    /// Advance the clock: finishes a pending re-enumeration.
    pub fn setTime(self: *Bridge, now: u64) void {
        self.now = now;
        if (self.back_at) |b| if (now >= b) {
            self.back_at = null;
            for (&self.sides) |*s| s.present = true;
        };
    }

    /// Both sides drop off the bus and come back with new addresses (a hardware switch).
    pub fn reenumerate(self: *Bridge) void {
        for (&self.sides) |*s| {
            s.present = false;
            s.generation += 1;
            s.request = false;
            s.granted = false;
            s.inbox_len = 0;
            s.stream_open = false;
            s.delivered = false;
            s.last_poll = null;
            s.stage = .cbw;
        }
        self.back_at = self.now + self.reenum_ms;
    }

    fn peerActive(self: *const Bridge, side: u1) bool {
        const p = &self.sides[side ^ 1];
        if (!p.present) return false;
        const lp = p.last_poll orelse return false;
        return self.now -| lp <= self.peer_active_ms;
    }

    fn role(self: *const Bridge, side: u1) u8 {
        return if (side == self.owner) 'H' else 'S';
    }

    /// The command is fully known (CBW, plus data-out when there is one): run it.
    fn execute(self: *Bridge, side: u1, out: []const u8) void {
        const s = &self.sides[side];
        const cb = s.cb[0..s.cb_len];
        s.status = .passed;
        s.in_len = 0;
        s.in_stall = false;
        if (cb[0] == 0x12) {
            s.record(.{ .t = self.now, .op = 0x12 });
            @memcpy(s.in_data[0..inquiry_template.len], &inquiry_template);
            s.in_data[0x2e] = self.role(side);
            s.in_data[0x2f] = self.inquiry_version;
            s.in_len = inquiry_template.len;
            s.in_stall = true; // 55 of 72 bytes, then the bulk-in endpoint stalls
            return;
        }
        if (cb[0] != 0xF2 or protocol.byteSum(cb) != 0) @panic("bridge sim: not a vendor CDB (the gate should have refused it)");
        const ty = cb[2];
        var c = Cmd{ .t = self.now, .op = ty, .arg = cb[3] };
        switch (ty) {
            4 => {
                c.piggyback = cb[3] == 8;
                c.arg = 0;
                if (s.request and !s.granted and (!self.grant_needs_peer or self.peerActive(side))) s.granted = true;
                s.last_poll = self.now;
                s.in_data[0] = (if (s.granted) @as(u8, 0x80) else 0) | (if (s.inbox_len > 0) @as(u8, 0x10) else 0) | s.leds;
                s.in_len = 1;
            },
            3 => {
                if (out.len != 1 or out[0] != 0x10) @panic("bridge sim: SendCmd payload");
                if (s.fail_send_cmd_csw > 0) {
                    s.fail_send_cmd_csw -= 1;
                    s.status = .failed;
                } else {
                    s.request = true;
                    s.granted = false;
                }
            },
            0 => {
                c.detail = out[0x0C];
                const peer_full = self.full_fails and self.sides[side ^ 1].present and self.sides[side ^ 1].inbox_len == self.sides[side ^ 1].inbox.len;
                if (!s.granted and !s.stream_open) {
                    s.status = .failed;
                } else if (s.abort_next or peer_full or s.fail_type0 > 0) {
                    if (s.fail_type0 > 0) s.fail_type0 -= 1;
                    // Not taken: the peer aborted it, or its buffer is full. The stream is no
                    // longer active; the grant is used up.
                    s.abort_next = false;
                    s.status = .failed;
                    s.stream_open = false;
                    s.granted = false;
                    s.request = false;
                } else {
                    s.granted = false;
                    s.request = false;
                    const nx = std.mem.readInt(u32, out[4..8], .little);
                    s.stream_open = nx != 0 and out[0x0E] & packet.flag_last == 0;
                    // Long runs keep the latest 128 packet types.
                    if (s.n_sent == s.sent_types.len) {
                        std.mem.copyForwards(u8, s.sent_types[0 .. s.sent_types.len - 128], s.sent_types[128..]);
                        s.n_sent -= 128;
                    }
                    s.sent_types[s.n_sent] = out[0x0C];
                    s.n_sent += 1;
                    if (out[0x0C] == 0xC1) @memcpy(&s.last_connect, out[0..packet.min_len]);
                    @memcpy(&s.last_sent, out[0..packet.min_len]);
                    const p = &self.sides[side ^ 1];
                    if (p.present and p.inbox_len < p.inbox.len) {
                        const slot = (p.inbox_head + p.inbox_len) % p.inbox.len;
                        @memcpy(&p.inbox[slot], out[0..packet.min_len]);
                        p.inbox_kind[slot] = 0xFF;
                        if (out.len > packet.min_len) {
                            if (out.len > long_max) @panic("bridge sim: packet longer than the model supports");
                            const l = slot;
                            @memcpy(p.long[l][0..out.len], out);
                            p.long_len[l] = @intCast(out.len);
                            p.inbox_kind[slot] = @intCast(l);
                        }
                        p.inbox_len += 1;
                        s.delivered = true;
                    }
                }
            },
            1 => {
                const len = std.mem.readInt(u32, cb[4..8], .big);
                if (len > s.in_data.len) @panic("bridge sim: read larger than the model supports");
                if (s.inbox_len == 0) {
                    s.status = .failed;
                    s.in_stall = true;
                } else {
                    const kind = s.inbox_kind[s.inbox_head];
                    const pk: []const u8 = if (kind == 0xFF) &s.inbox[s.inbox_head] else s.long[kind][0..s.long_len[kind]];
                    s.inbox_kind[s.inbox_head] = 0xFF;
                    s.inbox_head = (s.inbox_head + 1) % s.inbox.len;
                    s.inbox_len -= 1;
                    const n = @min(len, pk.len);
                    @memcpy(s.in_data[0..n], pk[0..n]);
                    @memset(s.in_data[n..len], 0);
                    s.in_len = len;
                }
            },
            6 => {
                s.request = false;
                s.granted = false;
            },
            7 => if (cb[3] == 0x80) {
                const linked = self.sides[0].delivered and self.sides[1].delivered;
                if (!self.switch_needs_link or linked) s.reenum_after_csw = true;
            },
            8 => c.detail = out[0],
            2 => {
                // The bridge presents the report on the other PC's HID interface (INFERRED,
                // protocol.md 9.2); the model just records it on the sending side.
                c.detail = out[0];
                if (s.n_hid < s.hid_reports.len) {
                    @memcpy(&s.hid_reports[s.n_hid], out[0..8]);
                    s.n_hid += 1;
                }
            },
            5 => {
                s.aborts += 1;
                self.sides[side ^ 1].abort_next = true;
            },
            else => @panic("bridge sim: command type the gate should have refused"),
        }
        s.record(c);
    }

    fn doSwitch(self: *Bridge) void {
        self.switches += 1;
        self.owner ^= 1;
        self.reenumerate();
    }
};

/// The bus one host sees (one side of the bridge).
pub const SimBus = struct {
    bridge: *Bridge,
    side: u1,
    generation: u32,

    fn state(self: *SimBus) usbfs.Error!*Side {
        const s = &self.bridge.sides[self.side];
        if (!s.present or s.generation != self.generation) return error.DeviceLost;
        return s;
    }

    pub fn bulk(self: *SimBus, ep: u8, buf: []u8, _: u32) usbfs.Error!usbfs.BulkResult {
        const s = try self.state();
        if (s.fail_next) |e| {
            s.fail_next = null;
            return e;
        }
        const in = ep & 0x80 != 0;
        switch (s.stage) {
            .cbw => {
                if (in) @panic("bridge sim: IN while waiting for a CBW");
                const d = bot.decodeCbw(buf) catch @panic("bridge sim: bad CBW");
                if (d.cb[0] == 0xF2 and d.cb[2] == 2 and s.fail_hid > 0) {
                    s.fail_hid -= 1;
                    return s.fail_hid_err;
                }
                if (d.cb[0] == 0xF2 and d.cb[2] == 3 and s.fail_send_cmd > 0) {
                    s.fail_send_cmd -= 1;
                    return error.Timeout;
                }
                s.tag = d.tag;
                s.cb = d.cb;
                s.cb_len = d.cb_len;
                s.data_len = d.data_len;
                s.residue = 0;
                if (d.data_len == 0) {
                    self.bridge.execute(self.side, &.{});
                    s.stage = .csw;
                } else if (d.flags & 0x80 != 0) {
                    self.bridge.execute(self.side, &.{});
                    s.stage = .data_in;
                } else s.stage = .data_out;
                return .{ .actual = buf.len, .stalled = false };
            },
            .data_out => {
                if (in) @panic("bridge sim: IN during the data-out phase");
                if (buf.len != s.data_len) @panic("bridge sim: data-out length differs from the CBW");
                self.bridge.execute(self.side, buf);
                s.residue = 0;
                s.stage = .csw;
                return .{ .actual = buf.len, .stalled = false };
            },
            .data_in => {
                if (!in) @panic("bridge sim: OUT during the data-in phase");
                const n = @min(buf.len, s.in_len);
                @memcpy(buf[0..n], s.in_data[0..n]);
                s.residue = s.data_len - @as(u32, @intCast(n));
                s.stage = .csw;
                return .{ .actual = n, .stalled = s.in_stall };
            },
            .csw => {
                if (!in) @panic("bridge sim: OUT while the CSW is due");
                const csw = bot.encodeCsw(.{ .tag = s.tag, .residue = if (s.status == .passed) s.residue else s.data_len, .status = s.status });
                @memcpy(buf[0..bot.csw_len], &csw);
                s.stage = .cbw;
                if (s.reenum_after_csw) {
                    s.reenum_after_csw = false;
                    self.bridge.doSwitch();
                }
                return .{ .actual = bot.csw_len, .stalled = false };
            },
        }
    }

    pub fn clearHalt(self: *SimBus, ep: u8) usbfs.Error!void {
        _ = ep;
        _ = try self.state();
    }

    pub fn massStorageReset(self: *SimBus) usbfs.Error!void {
        const s = try self.state();
        s.resets += 1;
        s.stage = .cbw;
    }
};

// ---------------------------------------------------------------------------------------------
// Harness: two hosts, each a Session on its side of the bridge, under a virtual clock
// ---------------------------------------------------------------------------------------------

pub const S = session.Session(SimBus);

pub const Host = struct {
    sess: S,
    t: S.T = undefined,
    /// Whether this host's daemon is running.
    running: bool = true,
    next_open: u64 = 0,
    log_lines: usize = 0,
    /// Generation of a device instance the session rejected (not reopened until it changes).
    rejected_gen: ?u32 = null,
    /// Interface releases after a rejection.
    releases: usize = 0,
};

pub const Harness = struct {
    bridge: Bridge = .{},
    hosts: [2]Host,
    rx: [2][]u8,
    alloc: std.mem.Allocator,
    /// Retry interval for opening a missing device (the daemon's rescan).
    reopen_ms: u64 = 200,
    /// Print session logs (debugging).
    verbose: bool = false,

    pub fn create(alloc: std.mem.Allocator, settings: [2]session.Settings) !*Harness {
        const h = try alloc.create(Harness);
        errdefer alloc.destroy(h);
        const rx0 = try alloc.alloc(u8, packet.max_len);
        errdefer alloc.free(rx0);
        const rx1 = try alloc.alloc(u8, packet.max_len);
        h.* = .{
            .hosts = .{ .{ .sess = S.init(settings[0], rx0) }, .{ .sess = S.init(settings[1], rx1) } },
            .rx = .{ rx0, rx1 },
            .alloc = alloc,
        };
        for (&h.hosts) |*host| host.sess.logger = .{ .ctx = h, .func = logFn };
        return h;
    }

    pub fn destroy(self: *Harness) void {
        self.alloc.free(self.rx[0]);
        self.alloc.free(self.rx[1]);
        self.alloc.destroy(self);
    }

    fn logFn(ctx: ?*anyopaque, msg: []const u8) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        if (self.verbose) std.debug.print("[{d:>7}] {s}\n", .{ self.bridge.now, msg });
    }

    pub fn sess(self: *Harness, which: u1) *S {
        return &self.hosts[which].sess;
    }

    pub fn side(self: *Harness, s: u1) *Side {
        return &self.bridge.sides[s];
    }

    /// Run both hosts until virtual time `until` (ms).
    pub fn runUntil(self: *Harness, until: u64) void {
        while (self.bridge.now < until) {
            const now = self.bridge.now;
            var wake: u64 = until;
            for (&self.hosts, 0..) |*h, i| {
                if (!h.running) continue;
                const sd: u1 = @intCast(i);
                const same_rejected = if (h.rejected_gen) |g| g == self.bridge.sides[sd].generation else false;
                if (!h.sess.hasDevice() and now >= h.next_open and !same_rejected) {
                    if (self.bridge.open(sd)) |b| {
                        h.t = .{ .bus = b, .ep_in = 0x81, .ep_out = 0x02 };
                        h.sess.attach(&h.t, now);
                    } else |_| h.next_open = now + self.reopen_ms;
                }
                var w = h.sess.step(now);
                if (h.sess.lost) {
                    h.sess.detach();
                    h.next_open = now + self.reopen_ms;
                    w = now;
                } else if (h.sess.release) {
                    h.rejected_gen = self.bridge.sides[sd].generation;
                    h.releases += 1;
                    h.sess.detach();
                    h.next_open = now + self.reopen_ms;
                    w = now;
                }
                if (!h.sess.hasDevice()) w = @min(w, h.next_open);
                wake = @min(wake, w);
            }
            if (self.bridge.back_at) |b| wake = @min(wake, b);
            self.bridge.setTime(@max(wake, now + 1));
        }
    }

    /// Run until `cond` holds or `limit` ms pass; returns whether it held.
    pub fn runFor(self: *Harness, limit: u64, cond: *const fn (*Harness) bool) bool {
        const end = self.bridge.now + limit;
        while (self.bridge.now < end) {
            if (cond(self)) return true;
            self.runUntil(@min(end, self.bridge.now + 10));
        }
        return cond(self);
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn bothConnected(h: *Harness) bool {
    return h.sess(0).status() == .connected and h.sess(1).status() == .connected;
}

fn opsAfter(side: *const Side, from: u64, buf: []u8) []u8 {
    var n: usize = 0;
    for (side.commands()) |c| {
        if (c.t < from) continue;
        if (n == buf.len) break;
        buf[n] = c.op;
        n += 1;
    }
    return buf[0..n];
}

test "startup on one PC: the capture's sequence and timing, then a DpConnect attempt every ~4.1 s" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false; // no software on the other PC, as in the capture
    h.runUntil(9_000);
    const s = h.side(0);
    const cmds = s.commands();
    // cap:351 INQUIRY, cap:363 KmKey L_SHIFT, cap:369 SwitchUFP 01 (+400 ms), cap:373 Flush
    // (+100 ms), cap:377 SendCmd, cap:383 GetState (+100 ms).
    try testing.expectEqual(@as(u8, 0x12), cmds[0].op);
    try testing.expectEqual(@as(u8, 8), cmds[1].op);
    try testing.expectEqual(@as(u8, 0x02), cmds[1].detail);
    try testing.expectEqual(@as(u8, 7), cmds[2].op);
    try testing.expectEqual(@as(u8, 0x01), cmds[2].arg);
    try testing.expectEqual(@as(u64, 400), cmds[2].t - cmds[0].t);
    try testing.expectEqual(@as(u8, 6), cmds[3].op);
    try testing.expectEqual(@as(u64, 100), cmds[3].t - cmds[2].t);
    try testing.expectEqual(@as(u8, 3), cmds[4].op);
    try testing.expectEqual(cmds[3].t, cmds[4].t);
    try testing.expectEqual(@as(u8, 4), cmds[5].op);
    try testing.expectEqual(@as(u64, 100), cmds[5].t - cmds[3].t);
    // No grant: after 4 s, Flush, then the next SendCmd 100 ms later (cap:1439, cap:1471).
    var flushes: [4]u64 = undefined;
    var sendcmds: [4]u64 = undefined;
    var nf: usize = 0;
    var ns: usize = 0;
    for (cmds) |c| {
        if (c.op == 6 and nf < 4) {
            flushes[nf] = c.t;
            nf += 1;
        }
        if (c.op == 3 and ns < 4) {
            sendcmds[ns] = c.t;
            ns += 1;
        }
    }
    try testing.expectEqual(@as(usize, 3), nf); // startup + two timeouts
    try testing.expectEqual(@as(usize, 3), ns);
    try testing.expectEqual(@as(u64, 4000), flushes[1] - sendcmds[0]);
    try testing.expectEqual(@as(u64, 100), sendcmds[1] - flushes[1]);
    try testing.expectEqual(@as(u64, 4000), flushes[2] - sendcmds[1]);
    // Never a transmit, never a grant; the status is ForceConnected (4) all along.
    try testing.expectEqual(@as(usize, 0), s.count(0, null));
    try testing.expectEqual(@as(u64, 2), h.sess(0).counters.timeouts);
    try testing.expectEqual(@as(u8, 4), h.sess(0).statusCode());
    // GetState gaps: 20 ms when idle, 10 ms right after a SendCmd.
    var max_gap: u64 = 0;
    var last: ?u64 = null;
    for (cmds) |c| if (c.op == 4) {
        if (last) |l| max_gap = @max(max_gap, c.t - l);
        last = c.t;
    };
    try testing.expectEqual(@as(u64, 20), max_gap);
    // Only one KmKey (status 0 -> 4); nothing else but INQUIRY, 3, 4, 6, 7, 8.
    try testing.expectEqual(@as(usize, 1), s.count(8, null));
    for (cmds) |c| try testing.expect(std.mem.indexOfScalar(u8, &.{ 0x12, 3, 4, 6, 7, 8 }, c.op) != null);
}

test "Master + Slave link up: DpConnect, the Slave's answer, Connected 3 / 1, HID piggyback after each DpConnect" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{ .arrangement = 2 } });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    try testing.expectEqual(@as(u8, 3), h.sess(0).statusCode());
    try testing.expectEqual(@as(u8, 1), h.sess(1).statusCode());
    // The Master sent the golden DpConnect (protocol.md 8.1: Left, clipboard on).
    const m = h.side(0);
    try testing.expectEqual(@as(u8, 0xC1), m.sent()[0]);
    const want = packet.dpConnect(std.mem.readInt(u32, m.last_connect[8..12], .little), .{ .clipboard = true, .arrangement = 0 });
    try testing.expectEqualSlices(u8, &want, &m.last_connect);
    // The Slave answered with 0xC1 and the mirrored arrangement: the Master's Left (0) -> Right (1).
    const sl = h.side(1);
    try testing.expectEqual(@as(u8, 0xC1), sl.sent()[0]);
    try testing.expectEqual(@as(u8, 2), sl.last_connect[0x19]);
    try testing.expectEqual(@as(u32, 1), h.sess(1).arrangement);
    // Each side piggybacked the report on a GetState after its DpConnect.
    try testing.expect(m.commands().len > 0);
    var pig = [2]usize{ 0, 0 };
    for (0..2) |i| for (h.side(@intCast(i)).commands()) |c| {
        if (c.piggyback) pig[i] += 1;
    };
    try testing.expectEqual(h.side(0).count(0, null), pig[0]);
    try testing.expectEqual(h.side(1).count(0, null), pig[1]);
    // The piggyback rides on the GetState right after the transmit.
    const cmds = m.commands();
    for (cmds, 0..) |c, i| if (c.op == 0) {
        try testing.expectEqual(@as(u8, 4), cmds[i + 1].op);
        try testing.expect(cmds[i + 1].piggyback);
    };
    // KmKey: Master 0 -> 4 -> 3 (enable changed), Slave 0 -> 1 (key changed).
    try testing.expectEqual(@as(usize, 2), m.count(8, null));
    try testing.expectEqual(@as(usize, 1), sl.count(8, null));
    // The Slave never initiates: its first transmit request follows the Master's packet.
    try testing.expect(sl.count(3, null) <= sl.count(0, null) + 1);
}

test "linked sessions stay up with DpAlive every ~3 s; the Slave drops after 13 s without the Master" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    const t0 = h.bridge.now;
    h.runUntil(t0 + 30_000);
    try testing.expect(bothConnected(h));
    var alives: usize = 0;
    for (h.side(0).sent()) |ty| alives += @intFromBool(ty == 0xC3);
    try testing.expect(alives >= 9 and alives <= 10);
    for (h.side(1).sent()) |ty| try testing.expect(ty == 0xC1); // the Slave sends no alive
    // The Master's daemon stops (no DpDisconnect): the Slave times out 13 s after the last
    // packet it received.
    h.hosts[0].running = false;
    var last_alive: u64 = 0;
    for (h.side(0).commands()) |c| if (c.op == 0) {
        last_alive = c.t;
    };
    h.runUntil(last_alive + 12_900);
    try testing.expectEqual(session.LinkStatus.connected, h.sess(1).status());
    h.runUntil(last_alive + 13_100);
    try testing.expectEqual(session.LinkStatus.disconnected, h.sess(1).status());
}

test "a restarted Slave answers the Master's DpAlive with DpDisconnect, then both link again" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    // Restart the Slave's session (fresh state, same bridge side).
    h.hosts[1].sess.detach();
    h.hosts[1].sess = S.init(.{}, h.rx[1]);
    h.hosts[1].sess.logger = h.hosts[0].sess.logger;
    h.hosts[1].next_open = h.bridge.now;
    const before = h.side(1).n_sent;
    try testing.expect(h.runFor(5_000, struct {
        fn f(x: *Harness) bool {
            return x.side(1).n_sent > 0 and std.mem.indexOfScalar(u8, x.side(1).sent(), 0xC2) != null;
        }
    }.f));
    try testing.expect(h.side(1).n_sent > before);
    try testing.expect(h.runFor(3_000, bothConnected));
}

test "switch on a linked pair: SwitchUFP 0x80, both sides re-enumerate, roles swap, link again, SwitchUFP 01 after 10 s" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    const km_before = [2]usize{ h.side(0).count(8, null), h.side(1).count(8, null) };
    try h.sess(0).requestSwitch();
    const t0 = h.bridge.now;
    h.runUntil(t0 + 100);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).switch_req);
    try testing.expectEqual(@as(usize, 1), h.bridge.switches);
    try testing.expectEqual(@as(usize, 1), h.side(0).count(7, 0x80));
    // Both lost the device.
    try testing.expect(!h.sess(0).hasDevice() and !h.sess(1).hasDevice());
    try testing.expectEqual(@as(u8, 0), h.sess(0).statusCode());
    // After re-enumeration: side 1 is now 'H' and initiates; both Connected again.
    try testing.expect(h.runFor(5_000, bothConnected));
    try testing.expectEqual(protocol.Role.slave, h.sess(0).role.?);
    try testing.expectEqual(protocol.Role.master, h.sess(1).role.?);
    try testing.expectEqual(@as(u8, 1), h.sess(0).statusCode());
    try testing.expectEqual(@as(u8, 3), h.sess(1).statusCode());
    // A fresh handshake on the new devices (the link state does not survive re-enumeration):
    // the new Master (side 1) sent a DpConnect after the switch, and so did the new Slave.
    var c1_after = [2]usize{ 0, 0 };
    for (0..2) |i| for (h.side(@intCast(i)).commands()) |c| {
        if (c.t > t0 and c.op == 0 and c.detail == 0xC1) c1_after[i] += 1;
    };
    try testing.expect(c1_after[0] >= 1 and c1_after[1] >= 1);
    // KmKey re-send follows SetKmkey: side 0 went 3 -> 0 (no device: nothing sent) -> 1 (key
    // and flag unchanged: skipped); side 1 went 1 -> 0 -> 4 (unchanged) -> 3 (flag on: sent).
    try testing.expectEqual(km_before[0], h.side(0).count(8, null));
    try testing.expectEqual(km_before[1] + 1, h.side(1).count(8, null));
    // Re-init path: one INQUIRY each, no second Flush/SwitchUFP 01 at once, SwitchUFP 01 10 s later.
    const back = h.bridge.now;
    try testing.expectEqual(@as(usize, 1), h.side(0).count(7, 0x01)); // from the first start only
    h.runUntil(back + 10_500);
    try testing.expectEqual(@as(usize, 2), h.side(0).count(7, 0x01));
    try testing.expectEqual(@as(usize, 2), h.side(1).count(7, 0x01));
    try testing.expectEqual(@as(usize, 2), h.side(0).count(0x12, null));
    try testing.expect(bothConnected(h));
    // And back: switch from the new Master.
    try h.sess(1).requestSwitch();
    try testing.expect(h.runFor(6_000, struct {
        fn f(x: *Harness) bool {
            return x.bridge.switches == 2 and bothConnected(x);
        }
    }.f));
    try testing.expectEqual(protocol.Role.master, h.sess(0).role.?);
}

test "switch without a link: sent, but the (modelled) firmware ignores it" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(700);
    try h.sess(0).requestSwitch();
    // The DpConnect attempt holds the device: the switch waits for the 4 s timeout (cap:1443
    // went out 1.3 ms after the Flush).
    h.runUntil(4_600);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).switch_req);
    var flush_t: u64 = 0;
    var switch_t: u64 = 0;
    for (h.side(0).commands()) |c| {
        if (c.op == 6) flush_t = c.t;
        if (c.op == 7 and c.arg == 0x80) switch_t = c.t;
    }
    try testing.expect(switch_t >= 4_000);
    try testing.expect(switch_t - flush_t <= 1);
    try testing.expectEqual(@as(usize, 0), h.bridge.switches);
    try testing.expect(h.sess(0).hasDevice());
}

test "peer DpConnect with another version: MisMatch (0x20); the Slave still answers" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[0].running = false;
    h.runUntil(700);
    // Hand the Slave a DpConnect with version B 0x0103 (as a different app build would send).
    var p = packet.dpConnect(1, .{ .clipboard = true, .arrangement = 0 });
    p[0x16] = 0x03;
    const s1 = h.side(1);
    @memcpy(&s1.inbox[0], &p);
    s1.inbox_len = 1;
    h.side(0).last_poll = h.bridge.now; // the Master side looks active, so the answer gets a grant
    h.runUntil(h.bridge.now + 30);
    h.side(0).last_poll = h.bridge.now;
    h.runUntil(h.bridge.now + 30);
    try testing.expectEqual(@as(u8, 0x20), h.sess(1).statusCode());
    try testing.expectEqual(session.LinkStatus.mismatch, h.sess(1).status());
    try testing.expectEqualSlices(u8, &.{0xC1}, s1.sent());
}

test "a wrong INQUIRY (byte 0x2f != 2): only the INQUIRY goes out, MisMatch 0x10, released until a re-enumeration" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.bridge.inquiry_version = 3;
    h.runUntil(6_000);
    try testing.expectEqual(@as(u8, 0x10), h.sess(0).statusCode());
    try testing.expectEqual(session.LinkStatus.mismatch, h.sess(0).status());
    // `createInterface` @0xa123: the app closes a device that fails `checkFwContent` and never
    // uses it. Nothing after the INQUIRY: no KmKey, SwitchUFP, Flush, GetState, SendCmd.
    const s = h.side(0);
    try testing.expectEqual(@as(usize, 1), s.n_log);
    try testing.expectEqual(@as(u8, 0x12), s.commands()[0].op);
    for ([_]u8{ 3, 4, 6, 7, 8 }) |op| try testing.expectEqual(@as(usize, 0), s.count(op, null));
    // Interface 0 released once (usb-storage back), and the same instance is not reopened.
    try testing.expectEqual(@as(usize, 1), h.hosts[0].releases);
    try testing.expect(!h.sess(0).hasDevice());
    // A re-enumeration with a good INQUIRY: checked again, accepted, normal startup.
    h.bridge.inquiry_version = 2;
    h.bridge.reenumerate();
    h.runUntil(9_000);
    try testing.expectEqual(@as(usize, 2), s.count(0x12, null));
    try testing.expectEqual(@as(u8, 4), h.sess(0).statusCode());
    try testing.expect(s.count(4, null) > 10);
    try testing.expectEqual(@as(usize, 1), s.count(8, null)); // KmKey on 0x10 -> 4, not before
}

test "the Slave sends nothing until it receives a DpConnect" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[0].running = false;
    h.runUntil(10_000);
    var buf: [4096]u8 = undefined;
    const ops = opsAfter(h.side(1), 0, &buf);
    try testing.expect(std.mem.indexOfScalar(u8, ops, 3) == null);
    try testing.expect(std.mem.indexOfScalar(u8, ops, 0) == null);
    try testing.expectEqual(@as(u8, 0), h.sess(1).statusCode());
    // Its KmKey goes out only when its status changes (it stays 0 here).
    try testing.expectEqual(@as(usize, 0), h.side(1).count(8, null));
}

test "stop while linked: DpDisconnect goes out and the peer drops the link at once" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    h.sess(1).beginStop();
    try testing.expect(h.runFor(1_000, struct {
        fn f(x: *Harness) bool {
            return x.sess(1).stop_done;
        }
    }.f));
    try testing.expectEqual(@as(u8, 0xC2), h.side(1).sent()[h.side(1).n_sent - 1]);
    h.hosts[1].running = false;
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(u8, 4), h.sess(0).statusCode());
}

test "hotkey set sends SwitchKmKey once the device is free and keeps the key" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    const before = h.side(0).count(8, null);
    try h.sess(0).requestKmKey(.R_ALT, false);
    h.runUntil(h.bridge.now + 50);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).km_req);
    try testing.expectEqual(before + 1, h.side(0).count(8, null));
    var last_key: u8 = 0;
    for (h.side(0).commands()) |c| if (c.op == 8) {
        last_key = c.detail;
    };
    try testing.expectEqual(@as(u8, 0x40), last_key);
    // Extended keys: refused by the gate unless opted in.
    try h.sess(0).requestKmKey(.F1, false);
    h.runUntil(h.bridge.now + 50);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).km_req);
    try testing.expectEqual(@as(?anyerror, error.KmKeyNotEnabled), h.sess(0).km_err);
    try h.sess(0).requestKmKey(.F1, true);
    h.runUntil(h.bridge.now + 50);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).km_req);
}

test "re-enumeration while waiting for a grant: the session drops the device, reopens and starts over" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    try testing.expect(h.sess(0).tx != null);
    h.bridge.reenumerate();
    h.runUntil(1_100);
    try testing.expect(!h.sess(0).hasDevice());
    try testing.expectEqual(@as(u8, 0), h.sess(0).statusCode());
    h.runUntil(3_000);
    try testing.expect(h.sess(0).hasDevice());
    try testing.expectEqual(@as(u8, 4), h.sess(0).statusCode());
    try testing.expectEqual(@as(usize, 2), h.side(0).count(0x12, null));
    // Polling resumed and DpConnect attempts continue on the new device.
    const t = h.bridge.now;
    h.runUntil(t + 500);
    var buf: [256]u8 = undefined;
    const ops = opsAfter(h.side(0), t, &buf);
    try testing.expect(std.mem.indexOfScalar(u8, ops, 4) != null);
    try testing.expectEqual(@as(u64, 2), h.sess(0).counters.device_opens);
}

test "peer data while waiting for a grant: a dropped packet re-issues SendCmd; a received one while unlinked fails it" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    try testing.expect(h.sess(0).tx != null);
    // A stray non-link packet while unlinked is dropped without SetDataReceived (@0x1960a), so
    // the woken SendCmd just asks again (@0x187d9..0x187e9).
    var p = packet.dpAlive(9);
    p[0x0C] = 0x41;
    @memcpy(&h.side(0).inbox[0], &p);
    h.side(0).inbox_len = 1;
    const flushes = h.side(0).count(6, null);
    const sends = h.side(0).count(3, null);
    h.runUntil(1_050);
    try testing.expect(h.sess(0).tx != null);
    try testing.expectEqual(flushes, h.side(0).count(6, null));
    try testing.expectEqual(sends + 1, h.side(0).count(3, null));
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.dropped);
    // A DpDisconnect from the peer while unlinked is also dropped: same path.
    // A DpConnect with a bad version is processed (DataReceived) but leaves us unlinked:
    // (!Connected && DataReceived) fails the transmit and flushes (@0x18851, @0x18bc1).
    var q = packet.dpConnect(9, .{ .clipboard = true, .arrangement = 0 });
    q[0x14] = 0x01;
    @memcpy(&h.side(0).inbox[0], &q);
    h.side(0).inbox_head = 0;
    h.side(0).inbox_len = 1;
    h.runUntil(1_100);
    try testing.expect(h.sess(0).tx == null);
    try testing.expectEqual(flushes + 1, h.side(0).count(6, null));
}

test "a poisoned port counts as a lost device: released, reopened, startup again" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    h.side(0).fail_next = error.Poisoned;
    h.runUntil(2_000);
    try testing.expectEqual(@as(u64, 2), h.sess(0).counters.device_opens);
    try testing.expectEqual(@as(usize, 2), h.side(0).count(0x12, null));
    try testing.expectEqual(@as(u8, 4), h.sess(0).statusCode());
}

test "stop while not linked sends nothing (the app sends 0xC2 on quit only when linked)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    const sends = h.side(0).count(3, null);
    const n = h.side(0).n_log;
    h.sess(0).beginStop();
    try testing.expect(h.sess(0).stop_done);
    h.runUntil(1_200);
    try testing.expectEqual(sends, h.side(0).count(3, null));
    try testing.expectEqual(@as(usize, 0), h.side(0).count(0, null));
    // Only GetState polls after the stop request (the owner closes the device next).
    for (h.side(0).commands()[n..]) |c| try testing.expectEqual(@as(u8, 4), c.op);
}

fn streamHeader(next: u32) packet.Packet {
    var p = packet.dpAlive(7);
    p[0x0C] = 0x41; // Clipboard header, sequenced stream
    p[0x0E] = packet.flag_sequenced;
    p[0x0F] = 1;
    std.mem.writeInt(u32, p[4..8], next, .little);
    return p;
}

test "linked: a peer stream is read packet after packet without a GetState in between ([0x04])" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    const s = h.side(1);
    var data = packet.dpAlive(7);
    data[0x0C] = 0x88;
    data[0x0E] = packet.flag_sequenced | packet.flag_last;
    const hdr = streamHeader(0x800);
    @memcpy(&s.inbox[(s.inbox_head + s.inbox_len) % s.inbox.len], &hdr);
    @memcpy(&s.inbox[(s.inbox_head + s.inbox_len + 1) % s.inbox.len], &data);
    s.inbox_len += 2;
    const n = s.n_log;
    h.runUntil(h.bridge.now + 100);
    const cmds = s.commands()[n..];
    var first: ?usize = null;
    for (cmds, 0..) |c, i| if (c.op == 1) {
        first = i;
        break;
    };
    try testing.expect(first != null);
    try testing.expectEqual(@as(u8, 1), cmds[first.? + 1].op);
    try testing.expectEqual(@as(usize, 0), s.inbox_len);
    try testing.expect(bothConnected(h));
}

test "unlinked: a dropped stream packet is not followed (ReceiveData leaves at @0x190af)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[0].running = false;
    h.runUntil(1_000);
    const s = h.side(1);
    var data = packet.dpAlive(7);
    data[0x0C] = 0x88;
    data[0x0E] = packet.flag_sequenced | packet.flag_last;
    const hdr = streamHeader(0x800);
    @memcpy(&s.inbox[s.inbox_head], &hdr);
    @memcpy(&s.inbox[(s.inbox_head + 1) % s.inbox.len], &data);
    s.inbox_len = 2;
    const n = s.n_log;
    h.runUntil(h.bridge.now + 200);
    const cmds = s.commands()[n..];
    // Each packet is read after its own GetState (bit 4), never two reads in a row.
    var reads: usize = 0;
    for (cmds, 0..) |c, i| if (c.op == 1) {
        reads += 1;
        try testing.expectEqual(@as(u8, 4), cmds[i - 1].op);
    };
    try testing.expectEqual(@as(usize, 2), reads);
    try testing.expectEqual(@as(u64, 2), h.sess(1).counters.dropped);
    try testing.expectEqual(@as(u8, 0), h.sess(1).statusCode());
}

test "debug hid: reports go out as type 2, in order, 10 ms apart, linked or not, even during a grant wait" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false; // ForceConnected: no peer software
    h.runUntil(1_000);
    try testing.expect(h.sess(0).tx != null); // a DpConnect attempt holds the transmit lock
    var buf: [8]protocol.HidReport = undefined;
    const moves = try protocol.mouseMove(300, 0, 0, 0, &buf);
    try h.sess(0).requestHid(moves);
    try testing.expectError(error.Busy, h.sess(0).requestHid(moves));
    h.runUntil(1_100);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).hid_req);
    const s = h.side(0);
    try testing.expectEqual(@as(usize, 3), s.n_hid);
    for (moves, 0..) |r, i| try testing.expectEqualSlices(u8, &r, &s.hid_reports[i]);
    var last: ?u64 = null;
    for (s.commands()) |c| if (c.op == 2) {
        if (last) |l| try testing.expect(c.t - l >= session.hid_gap_ms);
        last = c.t;
    };
    try testing.expect(h.sess(0).tx != null); // the DpConnect attempt was not disturbed
    // Linked: the same path.
    h.hosts[1].running = true;
    try testing.expect(h.runFor(5_000, bothConnected));
    try h.sess(0).requestHid(&.{ protocol.keyReport(0, 0x04), protocol.keyReport(0, 0) });
    h.runUntil(h.bridge.now + 50);
    try testing.expectEqual(@as(usize, 5), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 4, 0, 0, 0, 0, 0 }, &s.hid_reports[3]);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[4]);
    // A report outside the app's shapes is refused by the gate, not sent.
    try h.sess(0).requestHid(&.{.{ 0x02, 0, 0x66, 0, 0, 0, 0, 0 }});
    h.runUntil(h.bridge.now + 50);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).hid_req);
    try testing.expectEqual(@as(?anyerror, error.PayloadNotAllowed), h.sess(0).hid_err);
    try testing.expectEqual(@as(usize, 5), s.n_hid);
}

fn lastHid(s: *const Side) [8]u8 {
    return s.hid_reports[s.n_hid - 1];
}

test "hid G1: a stop right after the press still sends the release before the stop completes" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false; // ForceConnected
    h.runUntil(1_000);
    try h.sess(0).requestHid(&.{ protocol.keyReport(0, 0x04), protocol.keyReport(0, 0) });
    const s = h.side(0);
    while (s.n_hid == 0) h.runUntil(h.bridge.now + 1);
    h.sess(0).beginStop();
    // Not done before the release is out, step by step.
    while (s.n_hid < 2) {
        try testing.expect(!h.sess(0).stop_done);
        _ = h.sess(0).step(h.bridge.now);
        if (s.n_hid < 2) try testing.expect(!h.sess(0).stop_done);
        h.bridge.setTime(h.bridge.now + 1);
    }
    h.runUntil(h.bridge.now + 50);
    try testing.expect(h.sess(0).stop_done);
    try testing.expectEqual(@as(usize, 2), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
    try testing.expectEqual(@as(?anyerror, error.Canceled), h.sess(0).hid_err);
    // A stop before anything went out sends nothing at all.
    const h2 = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h2.destroy();
    h2.hosts[1].running = false;
    h2.runUntil(1_000);
    try h2.sess(0).requestHid(&.{ protocol.keyReport(0, 0x04), protocol.keyReport(0, 0) });
    h2.sess(0).beginStop();
    try testing.expect(h2.sess(0).stop_done);
    h2.runUntil(1_100);
    try testing.expectEqual(@as(usize, 0), h2.side(0).n_hid);
}

test "hid G1: a send error after a press with a button held sends the button release; a failed release is retried once" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    var buf: [8]protocol.HidReport = undefined;
    try h.sess(0).requestHid(try protocol.mouseMove(300, 0, 1, 0, &buf)); // 3 moves with button 1, then 01 00..
    const s = h.side(0);
    while (s.n_hid == 0) h.runUntil(h.bridge.now + 1);
    s.fail_hid = 1; // the second move report fails
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).hid_req);
    try testing.expectEqual(@as(?anyerror, error.Timeout), h.sess(0).hid_err);
    try testing.expectEqual(@as(usize, 2), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
    try testing.expect(!h.sess(0).hid_held.any());
    // Key press, then the release fails twice (in the sequence, then as the abort's release):
    // the one retry sends it.
    try h.sess(0).requestHid(&.{ protocol.keyReport(0x02, 0x04), protocol.keyReport(0, 0) });
    while (s.n_hid == 2) h.runUntil(h.bridge.now + 1);
    s.fail_hid = 2;
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(usize, 4), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
    try testing.expect(!h.sess(0).hid_held.any());
}

test "hid G1: device lost after the press: the release goes out first after the reopen" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    try h.sess(0).requestHid(&.{ protocol.keyReport(0, 0x04), protocol.keyReport(0, 0) });
    const s = h.side(0);
    while (s.n_hid == 0) h.runUntil(h.bridge.now + 1);
    h.bridge.reenumerate();
    h.runUntil(h.bridge.now + 100);
    try testing.expect(!h.sess(0).hasDevice());
    try testing.expectEqual(@as(?anyerror, error.DeviceLost), h.sess(0).hid_err);
    try testing.expect(h.sess(0).hid_held.key);
    h.runUntil(h.bridge.now + 3_000);
    try testing.expect(h.sess(0).hasDevice());
    try testing.expectEqual(@as(usize, 2), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
    try testing.expect(!h.sess(0).hid_held.any());
    // It was the first type-2 command on the new device.
    var first_hid: ?Cmd = null;
    for (s.commands()) |c| if (c.op == 2 and c.t > 1_100) {
        first_hid = c;
        break;
    };
    try testing.expectEqual(@as(u8, 2), first_hid.?.detail);
}

test "hid G1: the press itself fails: it may have reached the other PC, so the release still goes out" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    const s = h.side(0);
    s.fail_hid = 1;
    try h.sess(0).requestHid(&.{ protocol.keyReport(0, 0x04), protocol.keyReport(0, 0) });
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(usize, 1), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
    try testing.expectEqual(session.RequestState.failed, h.sess(0).hid_req);
}

test "hid G1: a release that keeps failing is given up after one retry and stays marked as held" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    const s = h.side(0);
    try h.sess(0).requestHid(&.{ protocol.keyReport(0, 0x04), protocol.keyReport(0, 0) });
    while (s.n_hid == 0) h.runUntil(h.bridge.now + 1);
    s.fail_hid = 3;
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(usize, 1), s.n_hid);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).hid_req);
    try testing.expect(h.sess(0).hid_held.key); // shown as held; a later reopen or request clears it
}

/// Linked pair; side 0 presses a key, stops `delay` ms later; `stop_done` must stay false until
/// the release is on the wire.
fn linkedStopSession(phase: u64, delay: u64, fail_send_cmd: bool) !void {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.bridge.grant_needs_peer = false; // grant on the next poll: the 0xC2 can beat the release
    try testing.expect(h.runFor(3_000, bothConnected));
    // Move the press off the poll grid by `phase` ms, so a poll (and the 0xC2 grant) can fall
    // between the press and its release.
    var j: u64 = 0;
    while (j < phase) : (j += 1) {
        _ = h.sess(0).step(h.bridge.now);
        _ = h.sess(1).step(h.bridge.now);
        h.bridge.setTime(h.bridge.now + 1);
    }
    const s = h.side(0);
    try h.sess(0).requestHid(&.{ protocol.keyReport(0, 0x04), protocol.keyReport(0, 0) });
    while (s.n_hid == 0) h.runUntil(h.bridge.now + 1);
    h.runUntil(h.bridge.now + delay);
    if (fail_send_cmd) s.fail_send_cmd = 1;
    h.sess(0).beginStop();
    var steps: usize = 0;
    while (!h.sess(0).stop_done and steps < 2_000) : (steps += 1) {
        if (s.n_hid < 2) try testing.expect(!h.sess(0).stop_done);
        _ = h.sess(0).step(h.bridge.now);
        if (s.n_hid < 2) try testing.expect(!h.sess(0).stop_done);
        h.bridge.setTime(h.bridge.now + 1);
    }
    try testing.expect(h.sess(0).stop_done);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[s.n_hid - 1]);
    try testing.expect(!h.sess(0).hid_held.any());
}

test "hid G5 (session): a linked stop is not done before the release, DpDisconnect sent or failed" {
    for (0..20) |p| for ([_]u64{ 0, 2, 5 }) |k| for ([_]bool{ false, true }) |fail| {
        linkedStopSession(p, k, fail) catch |e| {
            std.debug.print("phase {d} ms, delay {d} ms, DpDisconnect SendCmd failed: {}\n", .{ p, k, fail });
            return e;
        };
    };
}

test "hid G6: when the key release is given up, the button release is still attempted" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    h.sess(0).hid_held = .{ .key = true, .button = true };
    const s = h.side(0);
    s.fail_hid = 3; // the move, the key release, its retry
    var buf: [8]protocol.HidReport = undefined;
    try h.sess(0).requestHid(try protocol.mouseMove(10, 0, 0, 0, &buf));
    h.runUntil(h.bridge.now + 200);
    try testing.expectEqual(@as(usize, 1), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[0]);
    try testing.expect(h.sess(0).hid_held.key); // given up: still marked held
    try testing.expect(!h.sess(0).hid_held.button);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).hid_req);
    try testing.expectEqual(@as(?anyerror, error.Timeout), h.sess(0).hid_err);
}

/// A mouse-crossing stream for the session tests: an `HidOut` plus a record of `ended`.
const TestStream = struct {
    out: hidout.HidOut = .{},
    ended_with: ?anyerror = null,
    n_ended: usize = 0,

    fn src(self: *TestStream) session.HidSource {
        return .{ .ctx = self, .next = next, .pending = pending, .ended = ended };
    }
    fn cast(ctx: *anyopaque) *TestStream {
        return @ptrCast(@alignCast(ctx));
    }
    fn next(ctx: *anyopaque) ?protocol.HidReport {
        return cast(ctx).out.next();
    }
    fn pending(ctx: *anyopaque) bool {
        return cast(ctx).out.pending();
    }
    fn ended(ctx: *anyopaque, why: anyerror) void {
        const self = cast(ctx);
        self.ended_with = why;
        self.n_ended += 1;
    }
};

fn typeTwoTimes(s: *const Side, out: []u64) []u64 {
    var n: usize = 0;
    for (s.commands()) |c| if (c.op == 2) {
        out[n] = c.t;
        n += 1;
    };
    return out[0..n];
}

test "hid stream: reports are pulled one per slot, 10 ms apart, after a batch; a batch is busy meanwhile" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false; // ForceConnected
    h.runUntil(1_000);
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    try testing.expectError(error.Busy, h.sess(0).attachStream(ts.src()));
    try testing.expectError(error.Busy, h.sess(0).requestHid(&.{protocol.keyReport(0, 0)}));
    ts.out.motion(300, 0);
    ts.out.keyEvent(30, true);
    ts.out.keyEvent(30, false);
    // The session wakes for the next slot by itself.
    try testing.expect(h.sess(0).step(h.bridge.now) <= h.bridge.now + session.hid_gap_ms);
    h.runUntil(h.bridge.now + 100);
    const s = h.side(0);
    try testing.expectEqual(@as(usize, 5), s.n_hid);
    // The key goes out after the motion that came before it.
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 127, 0, 0, 0, 0 }, &s.hid_reports[0]);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 46, 0, 0, 0, 0 }, &s.hid_reports[2]);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 4, 0, 0, 0, 0, 0 }, &s.hid_reports[3]);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[4]);
    var tb: [64]u64 = undefined;
    const t = typeTwoTimes(s, &tb);
    for (t[1..], t[0 .. t.len - 1]) |b, a| try testing.expect(b - a >= session.hid_gap_ms);
    try testing.expectEqual(@as(u64, 5), h.sess(0).counters.hid_stream);
    try testing.expect(!h.sess(0).hid_held.any());
    try testing.expectEqual(@as(usize, 0), ts.n_ended);
}

test "hid stream: detaching with a key and a button held sends both releases" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    ts.out.keyEvent(30, true);
    ts.out.buttonEvent(0x110, true);
    h.runUntil(h.bridge.now + 50);
    const s = h.side(0);
    try testing.expectEqual(@as(usize, 2), s.n_hid);
    h.sess(0).detachStream(error.Canceled);
    try testing.expectEqual(@as(usize, 0), ts.n_ended); // the owner asked: no callback
    h.runUntil(h.bridge.now + 50);
    try testing.expectEqual(@as(usize, 4), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[2]);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[3]);
    try testing.expect(!h.sess(0).hid_held.any());
    // Nothing held: a detach sends nothing.
    try h.sess(0).attachStream(ts.src());
    h.sess(0).detachStream(error.Canceled);
    h.runUntil(h.bridge.now + 50);
    try testing.expectEqual(@as(usize, 4), s.n_hid);
}

test "hid stream: a send error ends the stream and releases what the wire may hold" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    ts.out.buttonEvent(0x110, true);
    ts.out.motion(10, 0);
    const s = h.side(0);
    while (s.n_hid == 0) h.runUntil(h.bridge.now + 1);
    s.fail_hid = 1; // the drag motion fails
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(usize, 1), ts.n_ended);
    try testing.expectEqual(@as(?anyerror, error.Timeout), ts.ended_with);
    try testing.expect(h.sess(0).stream == null);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
    try testing.expect(!h.sess(0).hid_held.any());
}

test "hid stream: device lost ends the stream; the release goes out first after the reopen" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    ts.out.keyEvent(30, true);
    const s = h.side(0);
    while (s.n_hid == 0) h.runUntil(h.bridge.now + 1);
    h.bridge.reenumerate();
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(?anyerror, error.DeviceLost), ts.ended_with);
    try testing.expect(h.sess(0).stream == null);
    try testing.expect(h.sess(0).hid_held.key);
    h.runUntil(h.bridge.now + 3_000);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
    try testing.expect(!h.sess(0).hid_held.any());
}

test "hid stream: a stop ends the stream and is not done before the release" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    ts.out.keyEvent(30, true);
    const s = h.side(0);
    while (s.n_hid == 0) h.runUntil(h.bridge.now + 1);
    h.sess(0).beginStop();
    try testing.expectEqual(@as(?anyerror, error.Canceled), ts.ended_with);
    try testing.expect(!h.sess(0).stop_done);
    h.runUntil(h.bridge.now + 50);
    try testing.expect(h.sess(0).stop_done);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
}

test "hid stream: with crossing enabled, every device open starts with all keys and buttons up" {
    const h = try Harness.create(testing.allocator, .{ .{ .hid_all_up_on_open = true }, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    const s = h.side(0);
    try testing.expectEqual(@as(usize, 2), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[0]);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[1]);
    try testing.expect(!h.sess(0).hid_held.any());
    // Again after a re-enumeration.
    h.bridge.reenumerate();
    h.runUntil(h.bridge.now + 3_000);
    try testing.expect(h.sess(0).hasDevice());
    try testing.expectEqual(@as(usize, 4), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
    // Crossing off: nothing is sent on open.
    const h2 = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h2.destroy();
    h2.hosts[1].running = false;
    h2.runUntil(1_000);
    try testing.expect(h2.sess(0).hasDevice());
    try testing.expectEqual(@as(usize, 0), h2.side(0).n_hid);
}

test "hid stream: the press itself fails: it may have reached the other PC, so the release still goes out" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    const s = h.side(0);
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    s.fail_hid = 1;
    ts.out.keyEvent(30, true);
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(usize, 1), ts.n_ended);
    try testing.expectEqual(@as(usize, 1), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &lastHid(s));
}

fn nextCross(h: *Harness, i: u1) ?packet.CrossInfo {
    while (h.sess(i).nextEvent()) |e| switch (e) {
        .mouse_cross => |c| return c,
        else => {},
    };
    return null;
}

test "MouseCross 0x50: linked, either side sends it after a grant; the peer gets the entry point" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    // Device open, peer silent (ForceConnected): not linked, refused.
    h.hosts[1].running = false;
    h.runUntil(1_000);
    try testing.expect(h.sess(0).hasDevice());
    try testing.expectError(error.NotLinked, h.sess(0).requestMouseCross(3, 100));
    h.hosts[1].running = true;
    try testing.expect(h.runFor(5_000, bothConnected));
    while (h.sess(1).nextEvent()) |_| {}
    try h.sess(0).requestMouseCross(3, 2048);
    try testing.expectError(error.Busy, h.sess(0).requestMouseCross(3, 2048));
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).cross_req);
    try testing.expectEqual(@as(u8, 0x50), h.side(0).sent()[h.side(0).n_sent - 1]);
    const c = nextCross(h, 1).?;
    try testing.expectEqual(@as(u16, 3), c.x);
    try testing.expectEqual(@as(u16, 2048), c.y);
    try testing.expectEqual(@as(u64, 1), h.sess(1).counters.cross_in);
    // The Slave sends one back.
    try h.sess(1).requestMouseCross(0xFFC, 10);
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).cross_req);
    try testing.expectEqual(@as(u16, 0xFFC), nextCross(h, 0).?.x);
    // Still linked afterwards.
    try testing.expect(bothConnected(h));
}

test "MouseCross 0x50: no grant fails the request (and the link, as in GlTransmitPacket); device loss fails it" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    try h.sess(0).requestMouseCross(3, 1);
    h.side(0).fail_send_cmd = 1;
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).cross_req);
    try testing.expectEqual(@as(?anyerror, error.NoGrant), h.sess(0).cross_err);
    try testing.expect(nextCross(h, 1) == null);
    try testing.expect(h.runFor(10_000, bothConnected));
    try h.sess(0).requestMouseCross(3, 1);
    h.bridge.reenumerate();
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).cross_req);
    try testing.expectEqual(@as(?anyerror, error.DeviceLost), h.sess(0).cross_err);
}

fn nextOrien(h: *Harness, i: u1) ?u32 {
    while (h.sess(i).nextEvent()) |e| switch (e) {
        .chg_orien => |o| return o.arrangement,
        else => {},
    };
    return null;
}

test "ChgOrien 0x53: a local change while linked goes to the peer, which mirrors it; unlinked nothing is sent" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    while (h.sess(1).nextEvent()) |_| {}
    try testing.expectEqual(@as(u32, 1), h.sess(1).arrangement); // Left mirrored at link-up
    h.sess(0).applySettings(.{ .arrangement = 2, .clipboard = false });
    try testing.expectEqual(@as(u32, 2), h.sess(0).arrangement); // applies here at once
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(u8, 0x53), h.side(0).sent()[h.side(0).n_sent - 1]);
    try testing.expectEqual(@as(?u32, 3), nextOrien(h, 1)); // Top -> Down
    try testing.expectEqual(@as(u32, 3), h.sess(1).arrangement);
    try testing.expect(!h.sess(1).clipboard);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.orien_out);
    // The same settings again: nothing sent.
    const before = h.side(0).n_sent;
    h.sess(0).applySettings(.{ .arrangement = 2, .clipboard = false });
    h.runUntil(h.bridge.now + 300);
    for (h.side(0).sent()[before..]) |t| try testing.expect(t != 0x53);
    // The Slave changes it too.
    h.sess(1).applySettings(.{ .arrangement = 1, .clipboard = true });
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(?u32, 0), nextOrien(h, 0)); // Right -> Left
    try testing.expect(h.sess(0).clipboard);
    // Unlinked: stored, nothing sent.
    const h2 = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h2.destroy();
    h2.hosts[1].running = false;
    h2.runUntil(1_000);
    h2.sess(0).applySettings(.{ .arrangement = 3 });
    h2.runUntil(2_000);
    try testing.expectEqual(@as(u32, 3), h2.sess(0).arrangement);
    for (h2.side(0).sent()) |t| try testing.expect(t != 0x53);
}

test "0x85 end-of-stream ack: a received packet with flags 3 is acknowledged with code 4 and its StreamId" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    // The peer's (the app's) last packet of a sequenced clipboard stream, put on the wire.
    var p = packet.dpAlive(77);
    p[0x0C] = 0x88; // data
    p[0x0E] = packet.flag_last | packet.flag_sequenced;
    p[0x0F] = 1;
    const s1 = h.side(1);
    s1.inbox[(s1.inbox_head + s1.inbox_len) % s1.inbox.len] = p;
    s1.inbox_len += 1;
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(u64, 1), h.sess(1).counters.acks_out);
    const a = h.side(1).last_sent;
    try testing.expectEqual(@as(u8, 0x85), a[0x0C]);
    try testing.expectEqual(@as(u8, 4), a[0x0D]);
    try testing.expectEqual(@as(u32, 77), std.mem.readInt(u32, a[0x10..0x14], .little));
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.acks_in);
    // A packet with only the last-bit (not sequenced) gets no ack.
    var q = packet.dpAlive(78);
    q[0x0C] = 0x41;
    s1.inbox[(s1.inbox_head + s1.inbox_len) % s1.inbox.len] = q;
    s1.inbox_len += 1;
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(u64, 1), h.sess(1).counters.acks_out);
}

const ClipRecorder = struct {
    begins: usize = 0,
    format: u8 = 0,
    total: u64 = 0,
    stream: u32 = 0,
    data: [0x40000]u8 = undefined,
    len: usize = 0,
    lasts: usize = 0,

    fn sink(self: *ClipRecorder) session.ClipSink {
        return .{ .ctx = self, .begin = begin, .data = dataFn };
    }
    fn cast(p: *anyopaque) *ClipRecorder {
        return @ptrCast(@alignCast(p));
    }
    fn begin(p: *anyopaque, stream: u32, format: u8, total: u64) void {
        const s = cast(p);
        s.begins += 1;
        s.format = format;
        s.total = total;
        s.stream = stream;
        s.len = 0;
    }
    fn dataFn(p: *anyopaque, stream: u32, bytes: []const u8, last: bool) void {
        const s = cast(p);
        if (stream != s.stream) return;
        @memcpy(s.data[s.len..][0..bytes.len], bytes);
        s.len += bytes.len;
        if (last) s.lasts += 1;
    }
};

test "clipboard text: header with a grant, data packets in the open stream, the peer gets every byte and acks" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    h.sess(0).clip_buf = buf;
    h.sess(0).timing.max_packet = long_max; // several data packets
    var rec = ClipRecorder{};
    h.sess(1).clip_sink = rec.sink();
    // Device open, peer silent: not linked.
    h.hosts[1].running = false;
    h.runUntil(1_000);
    try testing.expect(h.sess(0).hasDevice());
    try testing.expectError(error.NotLinked, h.sess(0).requestClipboard("a\x00\x00\x00"));
    h.hosts[1].running = true;
    try testing.expect(h.runFor(5_000, bothConnected));
    // 0x4800 bytes of UTF-16: three packets of up to 0x2000 - 0x18.
    var text: [0x4800]u8 = undefined;
    for (&text, 0..) |*b, i| b.* = @truncate(i * 7 + 1);
    text[text.len - 2] = 0;
    text[text.len - 1] = 0;
    try h.sess(0).requestClipboard(&text);
    try testing.expectError(error.Busy, h.sess(0).requestClipboard(&text));
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).clip_req);
    try testing.expectEqual(@as(usize, 1), rec.begins);
    try testing.expectEqual(@as(u8, 7), rec.format);
    try testing.expectEqual(@as(u64, text.len), rec.total);
    try testing.expectEqual(@as(usize, 1), rec.lasts);
    try testing.expectEqualSlices(u8, &text, rec.data[0..rec.len]);
    // Header + 3 data packets, one grant (the SendCmd count did not grow per packet).
    const sent = h.side(0).sent();
    try testing.expectEqualSlices(u8, &.{ 0x41, 0x88, 0x88, 0x88 }, sent[sent.len - 4 ..]);
    // The receiver acknowledged the end of the stream.
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(u64, 1), h.sess(1).counters.acks_out);
    try testing.expect(bothConnected(h));
}

test "clipboard text: refused without a buffer, too large, or empty; a short text is one data packet" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    try testing.expectError(error.NoBuffer, h.sess(0).requestClipboard("a\x00\x00\x00"));
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    h.sess(0).clip_buf = buf;
    try testing.expectError(error.TooLarge, h.sess(0).requestClipboard(""));
    var rec = ClipRecorder{};
    h.sess(1).clip_sink = rec.sink();
    try h.sess(0).requestClipboard("h\x00i\x00\x00\x00");
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqualSlices(u8, "h\x00i\x00\x00\x00", rec.data[0..rec.len]);
    const sent = h.side(0).sent();
    try testing.expectEqualSlices(u8, &.{ 0x41, 0x88 }, sent[sent.len - 2 ..]);
}

test "clipboard text: packets never exceed the build buffer, whatever the peer allows" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max); // smaller than the peer's 0x80000
    defer testing.allocator.free(buf);
    h.sess(0).clip_buf = buf;
    var rec = ClipRecorder{};
    h.sess(1).clip_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var text = [_]u8{0x42} ** 0x3000;
    try h.sess(0).requestClipboard(&text);
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).clip_req);
    try testing.expectEqualSlices(u8, &text, rec.data[0..rec.len]);
}

test "MouseCross 0x50 (gate X6): a cancelled request is not sent, before or after its SendCmd" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    const before = h.side(0).n_sent;
    try h.sess(0).requestMouseCross(3, 1);
    h.sess(0).cancelMouseCross();
    try testing.expectEqual(session.RequestState.failed, h.sess(0).cross_req);
    h.runUntil(h.bridge.now + 300);
    for (h.side(0).sent()[before..]) |t| try testing.expect(t != 0x50);
    // Cancelled while its transmit waits for the grant.
    h.sess(0).cross_req = .idle;
    try h.sess(0).requestMouseCross(3, 1);
    while (h.sess(0).tx == null or h.sess(0).tx.?.kind != .mouse_cross) h.runUntil(h.bridge.now + 1);
    h.sess(0).cancelMouseCross();
    try testing.expectEqual(session.RequestState.pending, h.sess(0).cross_req);
    const flushes = h.sess(0).counters.flushes;
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).cross_req);
    try testing.expectEqual(@as(?anyerror, error.Canceled), h.sess(0).cross_err);
    try testing.expect(h.sess(0).counters.flushes > flushes);
    for (h.side(0).sent()[before..]) |t| try testing.expect(t != 0x50);
    try testing.expect(nextCross(h, 1) == null);
}

test "0x85 acks and 0x53 (gate G1): nothing queued for a link survives its loss" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    const s = h.sess(1);
    s.acks[0] = 77;
    s.n_acks = 1;
    s.orien_pending = true;
    // The transmit for the ack fails (no grant): the link goes down with it.
    h.side(1).fail_send_cmd = 100;
    h.runUntil(h.bridge.now + 300);
    try testing.expect(!s.connected);
    try testing.expectEqual(@as(usize, 0), s.n_acks);
    try testing.expect(!s.orien_pending);
}

test "0x52 CtrlAltDel (ReceiveCtrlAltDel @0x17bde): Ctrl+Alt+Delete goes to the peer as HID reports, 10 ms apart; one at a time" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{ .allow_peer_cad = true } });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    const before = h.side(1).n_hid;
    var p = packet.header(.ctrl_alt_del, 77);
    h.side(1).deliver(p);
    h.runUntil(h.bridge.now + 15);
    try testing.expect(h.sess(1).hid_held.key); // Ctrl is down on the peer: the ledger knows
    p = packet.header(.ctrl_alt_del, 78);
    h.side(1).deliver(p); // while the first sequence runs: dropped
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(u64, 2), h.sess(1).counters.cad_in);
    const got = h.side(1).hid_reports[before..h.side(1).n_hid];
    try testing.expectEqual(session.cad_reports.len, got.len);
    const want = [_][8]u8{
        .{ 2, 0x01, 0, 0, 0, 0, 0, 0 }, .{ 2, 0x05, 0, 0, 0, 0, 0, 0 }, .{ 2, 0x05, 0x4C, 0, 0, 0, 0, 0 },
        .{ 2, 0x05, 0, 0, 0, 0, 0, 0 }, .{ 2, 0, 0, 0, 0, 0, 0, 0 },
    };
    for (want, got) |w, g| try testing.expectEqualSlices(u8, &w, &g);
    try testing.expect(!h.sess(1).hid_held.any());
    // Gaps of at least 10 ms between the reports.
    var last: ?u64 = null;
    for (h.side(1).commands()) |c| if (c.op == 2) {
        if (last) |l| try testing.expect(c.t - l >= 10);
        last = c.t;
    };
}

test "0x52 CtrlAltDel: a failed report is followed by the all-up release" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{ .allow_peer_cad = true } });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    const before = h.side(1).n_hid;
    h.side(1).deliver(packet.header(.ctrl_alt_del, 77));
    // Let Ctrl and Ctrl+Alt out, then fail the next report.
    var i: usize = 0;
    while (h.side(1).n_hid < before + 2 and i < 500) : (i += 1) h.runUntil(h.bridge.now + 1);
    try testing.expectEqual(before + 2, h.side(1).n_hid);
    h.side(1).fail_hid = 1;
    h.runUntil(h.bridge.now + 300);
    const got = h.side(1).hid_reports[before..h.side(1).n_hid];
    try testing.expectEqualSlices(u8, &protocol.keyReport(0, 0), &got[got.len - 1]);
    try testing.expect(h.sess(1).cad_pos == null);
}

// ---- file jobs (phase 3c) ----------------------------------------------------------------

/// A scripted job: 0x44, 0x87 `\D\`, 0x86 `\D\f` with `chunks` data packets of `chunk` bytes, 0x07.
const FakeJob = struct {
    chunk: u32 = long_max - packet.data_offset,
    chunks: u32 = 3,
    /// Next step: 0 = 0x44, 1 = 0x87, 2 = 0x86, 3.. = data, then 0x07, then done.
    step: u32 = 0,
    last_step: u32 = 0,
    last_stream: u32 = 0,
    last_seq: u8 = 0,
    skipped: usize = 0,
    cancelled: bool = false,
    built: usize = 0,
    ended: bool = false,

    fn source(self: *FakeJob) session.JobSource {
        return .{ .ctx = self, .next = nextFn, .again = againFn, .skip = skipFn, .cancel = cancelFn };
    }
    fn cast(p: *anyopaque) *FakeJob {
        return @ptrCast(@alignCast(p));
    }
    const dname = [_]u16{ '\\', 'D', '\\' };
    const fname = [_]u16{ '\\', 'D', '\\', 'f' };
    const times = packet.FileTimes{ .birth = packet.filetime(1), .access = packet.filetime(2), .change = packet.filetime(3) };

    fn build(self: *FakeJob, buf: []u8, step: u32, stream: u32, seq: u8) ?[]u8 {
        const data_end = 3 + self.chunks;
        const dlen = packet.roundUp(self.chunk + packet.data_offset);
        const cancel = self.cancelled;
        if (step == 0) {
            const p = packet.sendFiles(stream, @as(u64, self.chunk) * self.chunks, 1);
            @memcpy(buf[0..p.len], &p);
            return buf[0..p.len];
        }
        if (step == 1) {
            const p = packet.folderInfo(stream, seq, &dname, cancel);
            @memcpy(buf[0..p.len], &p);
            return buf[0..p.len];
        }
        if (step == 2) {
            const p = packet.fileInfo(stream, seq, @as(u64, self.chunk) * self.chunks, times, &fname, dlen, cancel);
            @memcpy(buf[0..p.len], &p);
            return buf[0..p.len];
        }
        if (step < data_end) {
            var chunk: [long_max]u8 = undefined;
            for (chunk[0..self.chunk], 0..) |*b, i| b.* = @truncate(step * 31 + i);
            const next: u32 = if (step + 1 < data_end) dlen else packet.min_len;
            return packet.fileData(buf, stream, seq, chunk[0..self.chunk], next, cancel);
        }
        if (step == data_end) {
            const p = packet.fileEnd(stream, seq, .ok);
            @memcpy(buf[0..p.len], &p);
            return buf[0..p.len];
        }
        return null;
    }
    fn nextFn(p: *anyopaque, buf: []u8, stream: u32, seq: u8) ?[]u8 {
        const self = cast(p);
        if (self.ended) return null;
        const out = self.build(buf, self.step, stream, seq) orelse return null;
        self.last_step = self.step;
        self.last_stream = stream;
        self.last_seq = seq;
        self.built += 1;
        if (self.cancelled or self.step == 3 + self.chunks) self.ended = true;
        self.step += 1;
        return out;
    }
    fn againFn(p: *anyopaque, buf: []u8) ?[]u8 {
        const self = cast(p);
        return self.build(buf, self.last_step, self.last_stream, self.last_seq);
    }
    fn skipFn(p: *anyopaque) void {
        const self = cast(p);
        self.skipped += 1;
        if (self.step >= 3 and self.step < 3 + self.chunks) self.step = 3 + self.chunks;
    }
    fn cancelFn(p: *anyopaque) void {
        cast(p).cancelled = true;
    }
};

const JobRecorder = struct {
    accept: bool = true,
    begins: usize = 0,
    types: [64]u8 = undefined,
    seqs: [64]u8 = undefined,
    n: usize = 0,
    bytes: usize = 0,

    fn sink(self: *JobRecorder) session.JobSink {
        return .{ .ctx = self, .begin = beginFn, .packet = packetFn };
    }
    fn cast(p: *anyopaque) *JobRecorder {
        return @ptrCast(@alignCast(p));
    }
    fn beginFn(p: *anyopaque, _: u32, pkt: []const u8) bool {
        const self = cast(p);
        self.begins += 1;
        if (self.accept) {
            self.types[0] = pkt[0x0C];
            self.seqs[0] = pkt[0x0F];
            self.n = 1;
        }
        return self.accept;
    }
    fn packetFn(p: *anyopaque, _: u32, pkt: []const u8) void {
        const self = cast(p);
        if (self.n < self.types.len) {
            self.types[self.n] = pkt[0x0C];
            self.seqs[self.n] = pkt[0x0F];
            self.n += 1;
        }
        if (pkt[0x0C] == 0x88) self.bytes += packet.dataPayload(pkt).?.len;
    }
};

fn jobRig(h: *Harness, job_buf: []u8) void {
    for (0..2) |i| {
        const s = h.sess(@intCast(i));
        s.job_buf = job_buf[i * long_max ..][0..long_max];
        s.timing.max_packet = long_max;
        s.timing.job_retry = 20;
    }
}

fn countEvents(s: *S, tag: std.meta.Tag(session.Event)) usize {
    var n: usize = 0;
    while (s.nextEvent()) |e| {
        if (e == tag) n += 1;
    }
    return n;
}

test "file job: PasteFiles, the job on one stream with TxSeq 1.., data in the open stream, FileEnd acked" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    // Two packets per receive call: the stream goes on at its announced length across polls.
    h.sess(0).timing.rx_rounds = 2;
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    // Side 1 announces its files; side 0 pastes.
    try h.sess(1).requestAnnounce();
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(usize, 1), countEvents(h.sess(0), .files_offered));
    try testing.expectEqual(session.RequestState.sent, h.sess(1).announce_req);
    try testing.expect(std.mem.indexOfScalar(u8, h.side(1).sent(), 0x41) != null);
    try h.sess(0).requestPaste();
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(u64, 1), h.sess(1).counters.paste_in);
    try testing.expectEqual(@as(usize, 1), countEvents(h.sess(1), .paste_requested));
    var job = FakeJob{ .chunks = 5 };
    try h.sess(1).requestJob(job.source());
    try testing.expectError(error.Busy, h.sess(1).requestJob(job.source()));
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 1), rec.begins);
    // 0x44, 0x87, 0x86, 5 x 0x88, 0x07; TxSeq 1..9 without gaps.
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x87, 0x86, 0x88, 0x88, 0x88, 0x88, 0x88, 0x07 }, rec.types[0..rec.n]);
    for (rec.seqs[0..rec.n], 1..) |s, i| try testing.expectEqual(@as(u8, @intCast(i)), s);
    try testing.expectEqual(@as(usize, 5 * job.chunk), rec.bytes);
    try testing.expect(h.sess(0).job_in == null);
    // One grant for the whole job (each packet announced the next).
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, h.side(1).sent(), &.{0x84}));
    // The receiver acked the FileEnd.
    h.runUntil(h.bridge.now + 300);
    try testing.expect(h.sess(0).counters.acks_out >= 1);
    try testing.expect(bothConnected(h));
}

test "file job: a 0x44 nobody asked for is refused with abort + 0x85 code 2; its packets are dropped" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{ .accept = false };
    h.sess(0).job_sink = rec.sink();
    var clip = ClipRecorder{};
    h.sess(0).clip_sink = clip.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    const dropped = h.sess(0).counters.dropped;
    var job = FakeJob{ .chunks = 20 };
    try h.sess(1).requestJob(job.source());
    h.runUntil(h.bridge.now + 3_000);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.jobs_refused);
    // The refused stream's packets are taken as the job's (not "unknown"), so not counted as dropped.
    try testing.expectEqual(dropped, h.sess(0).counters.dropped);
    try testing.expectEqual(@as(usize, 1), h.side(0).aborts);
    try testing.expectEqual(session.RequestState.failed, h.sess(1).job_req);
    try testing.expectEqual(@as(?anyerror, error.PeerCanceled), h.sess(1).job_err);
    // Nothing reached the sink; the sender stopped early (no FileEnd).
    try testing.expectEqual(@as(usize, 1), rec.begins);
    try testing.expectEqual(@as(usize, 0), rec.n);
    // The refused job's data never reaches the clipboard either.
    try testing.expectEqual(@as(usize, 0), clip.len);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, h.side(1).sent(), &.{0x07}));
    try testing.expect(bothConnected(h));
}

test "file job: the receiver cancels mid-job; the sender cancels mid-job (flags 0x03, no FileEnd)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 200 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 6) h.runUntil(h.bridge.now + 1);
    h.sess(0).cancelIncoming();
    try testing.expectEqual(@as(usize, 1), countEvents(h.sess(0), .job_end));
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(@as(?anyerror, error.PeerCanceled), h.sess(1).job_err);
    try testing.expect(job.built < 100);
    const got = rec.n;
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqual(got, rec.n);
    // Now the sender cancels.
    var rec2 = JobRecorder{};
    h.sess(0).job_sink = rec2.sink();
    var job2 = FakeJob{ .chunks = 200 };
    try h.sess(1).requestJob(job2.source());
    while (rec2.n < 6) h.runUntil(h.bridge.now + 1);
    h.sess(1).cancelJob();
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqual(@as(?anyerror, error.Canceled), h.sess(1).job_err);
    try testing.expect(rec2.types[rec2.n - 1] == 0x88);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, rec2.types[0..rec2.n], &.{0x07}));
    try testing.expect(h.sess(0).job_in == null);
    try testing.expect(bothConnected(h));
}

test "file job: other packets go between job packets; the job goes on with a grant and 0x84 for a long packet" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    // Slow enough that the receiver keeps up: the job stream is active when the 0x50 comes.
    h.sess(1).timing.job_gap = 25;
    var job = FakeJob{ .chunks = 30 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 5) h.runUntil(h.bridge.now + 1);
    try h.sess(1).requestMouseCross(5, 5);
    h.runUntil(h.bridge.now + 3_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).cross_req);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 34), rec.n);
    for (rec.seqs[0..rec.n], 1..) |s, i| try testing.expectEqual(@as(u8, @intCast(i)), s);
    // Every job packet went through at the first try (a grant after the 0x50, no failures).
    // The first type 0 after the 0x50 is the 0x84 (no packet tried in the closed stream).
    const cmds = h.side(1).commands();
    var after_cross = false;
    for (cmds) |c| if (c.op == 0) {
        if (after_cross) {
            try testing.expectEqual(@as(u8, 0x84), c.detail);
            break;
        }
        if (c.detail == 0x50) after_cross = true;
    };
    try testing.expect(after_cross);
    const sent = h.side(1).sent();
    const x = std.mem.indexOfScalar(u8, sent, 0x50).?;
    try testing.expectEqual(@as(u8, 0x84), sent[x + 1]);
    try testing.expectEqual(@as(u8, 0x88), sent[x + 2]);
}

test "file job: packets the peer does not take are sent again with the same TxSeq; 0x85 code 1 skips the file" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 30 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 4) h.runUntil(h.bridge.now + 1);
    // The receiver stops reading for a while: its buffer fills, the sender's packets fail.
    h.hosts[0].running = false;
    h.runUntil(h.bridge.now + 500);
    try testing.expect(h.sess(1).job_out.?.paused_since != null);
    // Without an 0x85 the packet is tried again 3 times quickly, then only every 5 rounds (gate P3 W-6).
    try testing.expect(h.sess(1).counters.job_resends <= 10);
    h.hosts[0].running = true;
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 34), rec.n);
    for (rec.seqs[0..rec.n], 1..) |s, i| try testing.expectEqual(@as(u8, @intCast(i)), s);
    // Code 1 from an app receiver (Ignore policy): the rest of the file is skipped.
    var rec2 = JobRecorder{};
    h.sess(0).job_sink = rec2.sink();
    var job2 = FakeJob{ .chunks = 200 };
    try h.sess(1).requestJob(job2.source());
    while (rec2.n < 5) h.runUntil(h.bridge.now + 1);
    h.side(1).deliver(packet.response(900, 1, h.sess(1).job_out.?.stream));
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqual(@as(usize, 1), job2.skipped);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(u8, 0x07), rec2.types[rec2.n - 1]);
    try testing.expect(rec2.n < 30);
}

test "file job: the link drops mid-job: both sides end it" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 200 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 4) h.runUntil(h.bridge.now + 1);
    h.sess(0).beginStop();
    h.runUntil(h.bridge.now + 3_000);
    try testing.expectEqual(session.RequestState.failed, h.sess(1).job_req);
    try testing.expect(h.sess(0).job_in == null);
}

test "file job: TxSeq wraps 255 -> 1 (never 0); a 0x85 for another stream does not touch the job; long streams survive the read loop limit" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(0).timing.rx_rounds = 2;
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunk = 16, .chunks = 300 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 6) h.runUntil(h.bridge.now + 1);
    h.side(1).deliver(packet.response(900, packet.resp_cancel, h.sess(1).job_out.?.stream + 1000));
    var zero = false;
    var wraps: usize = 0;
    var prev: u8 = rec.seqs[rec.n - 1];
    var seen = rec.n;
    var i: usize = 0;
    while ((h.sess(1).job_req == .pending or h.sess(0).job_in != null) and i < 20_000) : (i += 1) {
        h.runUntil(h.bridge.now + 1);
        // The recorder keeps 64 entries: follow the TxSeq as they come.
        while (seen < rec.n) : (seen += 1) {
            const s = rec.seqs[seen];
            if (s == 0) zero = true;
            if (s == 1 and prev == 255) wraps += 1;
            prev = s;
        }
        if (rec.n == rec.types.len) {
            rec.n = 0;
            seen = 0;
        }
    }
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expect(!zero);
    try testing.expectEqual(@as(usize, 1), wraps);
    try testing.expectEqual(@as(u64, 304), h.sess(0).counters.job_packets_in + 1); // + the 0x44
    try testing.expectEqual(@as(usize, 300 * 16), rec.bytes);
}

test "hid stream: MouseReportMs sets the pace of the stream (5 ms here), never faster" {
    const h = try Harness.create(testing.allocator, .{ .{ .stream_gap_ms = 5 }, .{} });
    defer h.destroy();
    h.hosts[1].running = false; // ForceConnected
    h.runUntil(1_000);
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    ts.out.motion(127 * 8, 0);
    const start = h.bridge.now;
    h.runUntil(start + 100);
    const s = h.side(0);
    try testing.expectEqual(@as(usize, 8), s.n_hid);
    var tb: [64]u64 = undefined;
    const t = typeTwoTimes(s, &tb);
    for (t[1..], t[0 .. t.len - 1]) |b, a| try testing.expect(b - a >= 5);
    // Eight reports in well under 8 x 10 ms.
    try testing.expect(t[t.len - 1] - t[0] <= 7 * 5 + 7);
}

test "0x52 CtrlAltDel (gate P3 W-1, W-3): off by default; at most one per 2 s; a stop mid-sequence releases Ctrl+Alt first" {
    {
        const h = try Harness.create(testing.allocator, .{ .{}, .{} });
        defer h.destroy();
        try testing.expect(h.runFor(5_000, bothConnected));
        const before = h.side(1).n_hid;
        h.side(1).deliver(packet.header(.ctrl_alt_del, 77));
        h.runUntil(h.bridge.now + 300);
        try testing.expectEqual(before, h.side(1).n_hid); // AllowPeerCtrlAltDel=0
        try testing.expectEqual(@as(u64, 1), h.sess(1).counters.cad_in);
    }
    const h = try Harness.create(testing.allocator, .{ .{}, .{ .allow_peer_cad = true } });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    var before = h.side(1).n_hid;
    h.side(1).deliver(packet.header(.ctrl_alt_del, 77));
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(before + session.cad_reports.len, h.side(1).n_hid);
    // Again within 2 s: ignored; after 2 s: typed.
    before = h.side(1).n_hid;
    h.side(1).deliver(packet.header(.ctrl_alt_del, 78));
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(before, h.side(1).n_hid);
    h.runUntil(h.bridge.now + 2_000);
    h.side(1).deliver(packet.header(.ctrl_alt_del, 79));
    // Stop after Ctrl, Ctrl+Alt, Ctrl+Alt+Del went out.
    var i: usize = 0;
    while (h.side(1).n_hid < before + 3 and i < 500) : (i += 1) h.runUntil(h.bridge.now + 1);
    try testing.expectEqual(before + 3, h.side(1).n_hid);
    h.sess(1).beginStop();
    i = 0;
    while (!h.sess(1).stop_done and i < 2000) : (i += 1) h.runUntil(h.bridge.now + 1);
    try testing.expect(h.sess(1).stop_done);
    const last = h.side(1).hid_reports[h.side(1).n_hid - 1];
    try testing.expectEqualSlices(u8, &protocol.keyReport(0, 0), &last);
    // Nothing of the sequence follows the release.
    const n_after = h.side(1).n_hid;
    h.runUntil(h.bridge.now + 200);
    try testing.expectEqual(n_after, h.side(1).n_hid);
    try testing.expect(!h.sess(1).hid_held.any());
}

test "clipboard image (format 2): sent like text, one data packet per step with mouse reports in between; not to a ConnectType 4 peer" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    h.sess(0).clip_buf = buf;
    h.sess(0).timing.max_packet = long_max;
    var rec = ClipRecorder{};
    h.sess(1).clip_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    h.sess(0).timing.job_gap = 2; // the receiver polls every 10 ms and holds 8 packets
    const dib = try testing.allocator.alloc(u8, 0x3C000);
    defer testing.allocator.free(dib);
    for (dib, 0..) |*b, i| b.* = @truncate(i * 5 + 3);
    // Mouse motion waits in a stream at the same time.
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    ts.out.motion(127 * 20, 0);
    try h.sess(0).requestClipboardFormat(dib, packet.clip_format_dib);
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).clip_req);
    try testing.expectEqual(@as(u8, 2), rec.format);
    try testing.expectEqualSlices(u8, dib, rec.data[0..rec.len]);
    // Between the first and the last data packet a mouse report went out.
    var first: ?u64 = null;
    var last: u64 = 0;
    for (h.side(0).commands()) |c| if (c.op == 0 and c.detail == 0x88) {
        if (first == null) first = c.t;
        last = c.t;
    };
    var between = false;
    for (h.side(0).commands()) |c| if (c.op == 2 and c.t > first.? and c.t < last) {
        between = true;
    };
    try testing.expect(between);
    // A ConnectType 4 peer gets no images (`GetClipboardData` @0x701a).
    h.sess(0).peer.?.connect_type = 4;
    try testing.expectError(error.NotLinked, h.sess(0).requestClipboardFormat(dib, packet.clip_format_dib));
    try h.sess(0).requestClipboardFormat("a\x00\x00\x00", packet.clip_format_text);
}

test "clipboard: text keeps its own cap (4 MiB of UTF-16), an image the larger one" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    h.sess(0).clip_buf = buf;
    try testing.expect(h.runFor(5_000, bothConnected));
    const big = try testing.allocator.alloc(u8, packet.max_clip_bytes + 2);
    defer testing.allocator.free(big);
    @memset(big, 0x41);
    try testing.expectError(error.TooLarge, h.sess(0).requestClipboard(big));
    try h.sess(0).requestClipboardFormat(big, packet.clip_format_dib);
    try testing.expectEqual(session.RequestState.pending, h.sess(0).clip_req);
}

test "file job (gate P3 r2 W2-1): a packet the peer does not take is tried 3 times quickly, then every 5 rounds" {
    // Long packets (the resend goes with a 0x84) and 0x800 packets (no 0x84).
    for ([_]u32{ long_max - packet.data_offset, 16 }) |chunk| try w21Case(chunk);
}

fn w21Case(chunk: u32) !void {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 30, .chunk = chunk };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 4) h.runUntil(h.bridge.now + 1);
    // Every transmit fails for a while (grants still come).
    h.side(1).fail_type0 = 1000;
    const r0 = h.sess(1).counters.job_resends;
    h.runUntil(h.bridge.now + 600);
    const resends = h.sess(1).counters.job_resends - r0;
    // job_retry 20 ms: 3 quick, then one per 100 ms: about 8 (not 30). The job gives up after
    // 40 x 20 ms without an answer.
    try testing.expect(resends >= 5 and resends <= 12);
    h.side(1).fail_type0 = 0;
    h.runUntil(h.bridge.now + 3_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
}

test "file job (gate P3 r2 W2-6, W2-8): a 0x44 with StreamId 0 is dropped (no abort, link stays); no 0x42 while we send" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    h.side(0).deliver(packet.sendFiles(0, 10, 1));
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqual(@as(usize, 0), h.side(0).aborts);
    try testing.expectEqual(@as(usize, 0), rec.begins);
    try testing.expect(bothConnected(h));
    var job = FakeJob{ .chunks = 30 };
    try h.sess(1).requestJob(job.source());
    try testing.expectError(error.Busy, h.sess(1).requestPaste());
}

test "0x52 CtrlAltDel (gate P3 r2 D2-1, D2-3): the 2 s gap, ignored while stopping, no hid batch inside a sequence, a device loss ends it" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{ .allow_peer_cad = true } });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    var before = h.side(1).n_hid;
    h.side(1).deliver(packet.header(.ctrl_alt_del, 77));
    h.runUntil(h.bridge.now + 15);
    try testing.expectError(error.Busy, h.sess(1).requestHid(&.{protocol.keyReport(0, 0x04)}));
    h.runUntil(h.bridge.now + 1_485);
    // 1.5 s after the first: still ignored.
    before = h.side(1).n_hid;
    h.side(1).deliver(packet.header(.ctrl_alt_del, 78));
    h.runUntil(h.bridge.now + 200);
    try testing.expectEqual(before, h.side(1).n_hid);
    // While stopping: ignored (the 0x52 waits in the inbox when the stop begins).
    h.runUntil(h.bridge.now + 1_000);
    before = h.side(1).n_hid;
    h.side(1).deliver(packet.header(.ctrl_alt_del, 79));
    h.sess(1).beginStop();
    h.runUntil(h.bridge.now + 300);
    try testing.expect(h.sess(1).cad_pos == null);
    for (h.side(1).hid_reports[before..h.side(1).n_hid]) |rep| try testing.expectEqual(@as(u8, 0), rep[2]); // no Delete typed
    // A device loss mid-sequence ends it.
    h.sess(1).cad_pos = 2;
    h.sess(1).detach();
    try testing.expect(h.sess(1).cad_pos == null);
}

test "clipboard (gate P3 r3 G3-W1): a stream longer than 13 s keeps the link (each data packet is traffic)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    // Side 0 is the Master (it checks the 13 s limit).
    h.sess(0).clip_buf = buf;
    h.sess(0).timing.max_packet = long_max;
    h.sess(0).timing.job_gap = 500; // one data packet every 500 ms
    var rec = ClipRecorder{};
    h.sess(1).clip_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    const dib = try testing.allocator.alloc(u8, 30 * (long_max - packet.data_offset));
    defer testing.allocator.free(dib);
    for (dib, 0..) |*b, i| b.* = @truncate(i * 3 + 1);
    try h.sess(0).requestClipboardFormat(dib, packet.clip_format_dib);
    h.runUntil(h.bridge.now + 17_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).clip_req);
    try testing.expectEqual(dib.len, rec.len);
    try testing.expect(bothConnected(h));
}

test "file job (gate P3 r3 G3-F1): the bridge re-enumerates mid-job: both sides end it at once, nothing of it on the next link" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 200 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 4) h.runUntil(h.bridge.now + 1);
    _ = countEvents(h.sess(0), .job_end);
    h.sess(0).detach(); // what the loop does on a device loss
    try testing.expectEqual(@as(usize, 1), countEvents(h.sess(0), .job_end));
    try testing.expect(h.sess(0).job_in == null);
    // A queued cancel (type 5 + 0x85) does not survive the device either.
    h.sess(0).cancel_in = 9;
    h.sess(0).job_refused = 9;
    h.sess(0).detach();
    try testing.expect(h.sess(0).cancel_in == null);
    try testing.expect(h.sess(0).job_refused == null);
    h.bridge.reenumerate();
    h.runUntil(h.bridge.now + 50);
    try testing.expect(h.sess(1).job_out == null);
    try testing.expect(h.runFor(8_000, bothConnected));
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqual(@as(usize, 0), h.side(0).aborts);
}

test "0x52 CtrlAltDel (gate P3 r3 G3-D1): ignored while a stop waits behind a clipboard stream" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{ .allow_peer_cad = true } });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    h.sess(1).clip_buf = buf;
    h.sess(1).timing.max_packet = long_max;
    h.sess(1).timing.job_gap = 50;
    var rec = ClipRecorder{};
    h.sess(0).clip_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    const data = try testing.allocator.alloc(u8, 20 * (long_max - packet.data_offset));
    defer testing.allocator.free(data);
    @memset(data, 7);
    try h.sess(1).requestClipboardFormat(data, packet.clip_format_dib);
    h.runUntil(h.bridge.now + 100);
    try testing.expect(h.sess(1).clip_send != null);
    h.sess(1).beginStop();
    const before = h.side(1).n_hid;
    h.side(1).deliver(packet.header(.ctrl_alt_del, 77));
    h.runUntil(h.bridge.now + 300);
    try testing.expect(h.sess(1).counters.cad_in >= 1);
    for (h.side(1).hid_reports[before..h.side(1).n_hid]) |rep| try testing.expectEqual(@as(u8, 0), rep[2]);
}

test "clipboard stream (gate P3 r3 G3-W2): data TxSeq from 2; a failed packet ends it with FlushCmdReq, link up; no data after the link drops" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    h.sess(0).clip_buf = buf;
    h.sess(0).timing.max_packet = long_max;
    h.sess(0).timing.job_gap = 5;
    var rec = ClipRecorder{};
    h.sess(1).clip_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    const data = try testing.allocator.alloc(u8, 6 * (long_max - packet.data_offset));
    defer testing.allocator.free(data);
    @memset(data, 3);
    try h.sess(0).requestClipboardFormat(data, packet.clip_format_dib);
    while (h.sess(0).clip_send == null) h.runUntil(h.bridge.now + 1);
    try testing.expectEqual(@as(u8, 3), h.sess(0).clip_send.?.seq); // the first 0x88 went out with 2
    // A failed data packet: the stream ends, FlushCmdReq, the link stays.
    const flushes = h.side(0).count(6, null);
    h.side(0).fail_type0 = 1;
    h.runUntil(h.bridge.now + 50);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).clip_req);
    try testing.expect(h.sess(0).clip_send == null);
    try testing.expect(h.side(0).count(6, null) > flushes);
    try testing.expect(bothConnected(h));
    // A new stream, then the link drops: no 0x88 after it.
    h.sess(0).clip_req = .idle;
    h.sess(0).timing.job_gap = 30;
    try h.sess(0).requestClipboardFormat(data, packet.clip_format_dib);
    while (h.sess(0).clip_send == null) h.runUntil(h.bridge.now + 1);
    h.sess(1).beginStop();
    h.runUntil(h.bridge.now + 300);
    try testing.expect(!h.sess(0).connected);
    const data_pkts = std.mem.count(u8, h.side(0).sent(), &.{0x88});
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(data_pkts, std.mem.count(u8, h.side(0).sent(), &.{0x88}));
    try testing.expect(h.sess(0).clip_send == null);
}

test "acks (gate P3 r3 G3-W5): a last packet of stream 0 is not acknowledged; the link stays" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    const acks = h.sess(0).counters.acks_out;
    // No drop and relink in between either (gate P3 r4 G4-T1, W6d): same flushes, same 0xC1s.
    const flushes = h.side(0).count(6, null);
    const c1s = std.mem.count(u8, h.side(0).sent(), &.{0xC1});
    h.side(0).deliver(packet.fileEnd(0, 3, .ok));
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqual(acks, h.sess(0).counters.acks_out);
    try testing.expectEqual(flushes, h.side(0).count(6, null));
    try testing.expectEqual(c1s, std.mem.count(u8, h.side(0).sent(), &.{0xC1}));
    try testing.expect(bothConnected(h));
}

test "clipboard (gate P3 r3 G3-W6): only formats 7 and 2 are sent" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    h.sess(0).clip_buf = buf;
    try testing.expect(h.runFor(5_000, bothConnected));
    for ([_]u8{ 0, 1, 3, 5, 0xff }) |f| try testing.expectError(error.TooLarge, h.sess(0).requestClipboardFormat("abcd", f));
}

test "clipboard stream (gate P3 r4 G4-T1, K04/K05): no 0x88 once unlinked; a device loss mid-stream ends it, the next link is clean" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    h.sess(0).clip_buf = buf;
    h.sess(0).timing.max_packet = long_max;
    h.sess(0).timing.job_gap = 200;
    var rec = ClipRecorder{};
    h.sess(1).clip_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    const data = try testing.allocator.alloc(u8, 25 * (long_max - packet.data_offset));
    defer testing.allocator.free(data);
    @memset(data, 5);
    // K05: the peer stops mid-stream; from the moment we are unlinked no 0x88 goes out.
    try h.sess(0).requestClipboardFormat(data, packet.clip_format_dib);
    while (h.sess(0).clip_send == null) h.runUntil(h.bridge.now + 1);
    h.runUntil(h.bridge.now + 600);
    h.sess(1).beginStop();
    while (h.sess(0).connected) h.runUntil(h.bridge.now + 1);
    const at_drop = std.mem.count(u8, h.side(0).sent(), &.{0x88});
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqual(at_drop, std.mem.count(u8, h.side(0).sent(), &.{0x88}));
    try testing.expect(h.sess(0).clip_send == null);
}

test "clipboard stream (gate P3 r4 G4-T1, K04): detach mid-stream clears it; reattach and relink send no stale 0x88" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const buf = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(buf);
    h.sess(0).clip_buf = buf;
    h.sess(0).timing.max_packet = long_max;
    h.sess(0).timing.job_gap = 200;
    var rec = ClipRecorder{};
    h.sess(1).clip_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    const data = try testing.allocator.alloc(u8, 25 * (long_max - packet.data_offset));
    defer testing.allocator.free(data);
    @memset(data, 5);
    try h.sess(0).requestClipboardFormat(data, packet.clip_format_dib);
    while (h.sess(0).clip_send == null) h.runUntil(h.bridge.now + 1);
    h.runUntil(h.bridge.now + 600);
    h.sess(0).detach();
    try testing.expect(h.sess(0).clip_send == null);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).clip_req);
    h.bridge.reenumerate();
    try testing.expect(h.runFor(10_000, bothConnected));
    const before = std.mem.count(u8, h.side(0).sent(), &.{0x88});
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(before, std.mem.count(u8, h.side(0).sent(), &.{0x88}));
}

test "hid stream 6KRO: with KeyRollover=6 overlapping keys go out held together; with 1 the gate refuses them and all keys come up" {
    for ([_]u8{ 6, 1 }) |kro| {
        const h = try Harness.create(testing.allocator, .{ .{ .key_rollover = kro }, .{} });
        defer h.destroy();
        h.hosts[1].running = false; // ForceConnected
        h.runUntil(1_000);
        var ts = TestStream{};
        ts.out.rollover = 6; // the report builder asks for 6 either way; the gate decides
        try h.sess(0).attachStream(ts.src());
        ts.out.keyEvent(30, true); // A
        ts.out.keyEvent(48, true); // B, A still held
        h.runUntil(h.bridge.now + 100);
        const s = h.side(0);
        if (kro == 6) {
            try testing.expectEqualSlices(u8, &protocol.keyReportMulti(0, &.{ 0x04, 0x05 }), &s.hid_reports[s.n_hid - 1]);
            try testing.expect(h.sess(0).hid_held.key);
            ts.out.keyEvent(30, false);
            ts.out.keyEvent(48, false);
            h.runUntil(h.bridge.now + 100);
            try testing.expectEqualSlices(u8, &protocol.keyReport(0, 0), &s.hid_reports[s.n_hid - 1]);
            try testing.expect(!h.sess(0).hid_held.key);
        } else {
            // Refused (never on the wire); the stream ends and A (sent) is released.
            for (s.hid_reports[0..s.n_hid]) |r| try testing.expect(r[3] == 0);
            try testing.expect(h.sess(0).stream == null);
            try testing.expectEqualSlices(u8, &protocol.keyReport(0, 0), &s.hid_reports[s.n_hid - 1]);
            try testing.expect(!h.sess(0).hid_held.key);
        }
    }
}

test "hid (gate P3 r5 G5-K2): after a --multi-key batch the gate is back to KeyRollover=1 (stream multi refused)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    try h.sess(0).requestHidMulti(&.{ protocol.keyReportMulti(0, &.{ 4, 5 }), protocol.keyReport(0, 0) });
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).hid_req);
    try testing.expectEqual(@as(u8, 1), h.sess(0).t.?.policy.key_rollover);
    try testing.expect(!h.sess(0).hid_req_multi);
    try h.sess(0).requestHid(&.{protocol.keyReportMulti(0, &.{ 4, 5 })});
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(?anyerror, error.PayloadNotAllowed), h.sess(0).hid_err);
}

test "SendCmd (filetest-1 bug 3): a failed CSW is tried again 100 ms later (3 tries), the link stays; a queued 0x42 survives a relink" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 2 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    try testing.expect(h.runFor(5_000, bothConnected));
    // Two failed CSWs, then the third SendCmd works: the 0x42 goes out, the link never drops.
    h.side(0).fail_send_cmd_csw = 2;
    const c1 = std.mem.count(u8, h.side(0).sent(), &.{0xC1});
    try h.sess(0).requestPaste();
    var sent = false;
    var t: usize = 0;
    while (t < 1000) : (t += 1) {
        h.runUntil(h.bridge.now + 1);
        try testing.expect(h.sess(0).connected);
        if (h.sess(0).paste_req == .sent) {
            sent = true;
            break;
        }
    }
    try testing.expect(sent);
    try testing.expectEqual(@as(u64, 2), h.sess(0).counters.send_cmd_retries);
    try testing.expect(t >= 2 * session.send_cmd_retry_ms - 5);
    try testing.expectEqual(c1, std.mem.count(u8, h.side(0).sent(), &.{0xC1}));
    // Three failed CSWs: the link drops (as the app), the 0x42 stays queued and goes out after
    // the relink.
    h.sess(0).paste_req = .idle;
    h.side(0).fail_send_cmd_csw = 3;
    try h.sess(0).requestPaste();
    h.runUntil(h.bridge.now + 1_000);
    try testing.expect(h.runFor(8_000, bothConnected));
    try testing.expect(std.mem.count(u8, h.side(0).sent(), &.{0xC1}) > c1); // it did relink
    var ok = false;
    t = 0;
    while (t < 2_000) : (t += 1) {
        h.runUntil(h.bridge.now + 1);
        if (h.sess(0).paste_req == .sent) {
            ok = true;
            break;
        }
    }
    try testing.expect(ok);
}
