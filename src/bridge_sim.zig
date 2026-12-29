// SPDX-License-Identifier: GPL-3.0-or-later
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
//!   - Streams (filetest-1 wedge, INFERRED): a type 1 mid-way through the peer's open stream waits
//!     for its next packet (a rig's `pump` runs the other host meanwhile); a type 1 of another
//!     length than the waiting packet fails (CSW 1) and leaves it there; a SendCmd from a side
//!     mid-way through the peer's stream fails the peer's next type 0; a type 5 also drops the
//!     stream's packets still waiting. Optionally (`hide_chain_bit4`) GetState bit 4 does not show
//!     a stream's next packet.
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
const throttle = @import("throttle.zig");
const logging = @import("logging.zig");
const throttle_mb = throttle.mb;

/// The longest packet the model carries (clipboard tests cap their packets at this).
pub const long_max: usize = 0x2000;
/// Packets one side holds for its reader. Deep enough that a sender running ahead of a reader that
/// polls every 20 ms before a stream starts does not fill it (the real bridge holds a type 0 until
/// it is read; with no resends of our own a full inbox would end a job).
pub const inbox_depth: usize = 32;

pub const inquiry_template = [_]u8{ 0x05, 0x80, 0x00, 0x21, 0x32, 0, 0, 0 } ++ "Virtual CD-ROM DEVICE   0000".* ++
    [_]u8{ 0x05, 0xe3, 0x06, 0x27 } ++ "GENE".* ++ [_]u8{ 0x00, 0x2a, 'H', 0x02, 0x4a, 0x02, 0x78, 0, 0, 0, 0 };

pub const Cmd = struct {
    t: u64,
    /// When its CBW arrived (`t` of a type 1 that waited for the peer is the end of the wait).
    cbw_t: u64 = 0,
    /// 0x12 for INQUIRY, else the F2 command type.
    op: u8,
    arg: u8 = 0,
    /// The CDB carried a piggybacked HID report (byte 3 = 8; types 0, 1, 4), and which.
    piggyback: bool = false,
    hid: [8]u8 = .{0} ** 8,
    /// Type 0: packet type; type 8: first payload byte.
    detail: u8 = 0,
    /// Type 1: the read length.
    len: u32 = 0,
    /// Type 0: the packet's TxSeq ([0x0F]) and, for a 0x85, its code ([0x0D]).
    seq: u8 = 0,
    code: u8 = 0,
    /// Type 0: the packet's stream ([0x08]).
    stream: u32 = 0,
    /// The command answered a failed CSW.
    failed: bool = false,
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
    inbox: [inbox_depth]packet.Packet = undefined,
    /// Per inbox entry: 0xFF = an 0x800 packet in `inbox`, else the `long` slot holding it.
    inbox_kind: [inbox_depth]u8 = [_]u8{0xFF} ** inbox_depth,
    /// Packets longer than 0x800 (clipboard and file data), up to `long_max`, one per inbox slot.
    long: [inbox_depth][long_max]u8 = undefined,
    long_len: [inbox_depth]u32 = undefined,
    /// The peer sent a type 5 abort: this side's next type-0 fails (`GlAbortTransfer` @0x19689;
    /// how the bridge does it is not known, files-re UNKNOWN a).
    abort_next: bool = false,
    /// Type-5 commands this side sent, and those it sent mid-way through a peer stream (the one
    /// thing a receiver sends then: it ends the stream).
    aborts: usize = 0,
    mid_chain_aborts: usize = 0,
    /// The next `fail_abort` type 5 commands of this side answer a failed CSW and do nothing.
    fail_abort: usize = 0,
    /// The next `fail_type0` type-0 transmits fail after their grant (a peer that does not take them).
    fail_type0: usize = 0,
    /// With `fail_type0`: only type-0s of this packet type count (0: any), and the first
    /// `fail_type0_after` of them still go through.
    fail_type0_type: u8 = 0,
    fail_type0_after: usize = 0,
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
    /// TxSeq ([0x0F]) of each packet in `sent_types`.
    sent_seqs: [256]u8 = undefined,
    n_sent: usize = 0,
    last_connect: packet.Packet = undefined,
    /// The last packet sent with a grant (any type).
    last_sent: packet.Packet = undefined,
    resets: usize = 0,
    /// Type-2 reports this side sent, in order.
    hid_reports: [64][8]u8 = undefined,
    n_hid: usize = 0,
    /// Mouse and keyboard reports that rode in a type 0, 1 or 4 CDB (also in `hid_reports`; the
    /// DpConnect report on GetState is not counted).
    n_piggy: usize = 0,
    /// Watches the time between the reports this side sends (type 2 and piggybacked).
    hid_watch: ?*HidWatch = null,
    /// When the CBW of the command now running arrived (a piggybacked report is presented then).
    cbw_t: u64 = 0,
    /// Storage for packets longer than `long_max` (null: they are refused, the default).
    big: ?*BigStore = null,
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

    // Peer streams (the filetest-1 wedge, jobpace-findings 0 and 6).
    /// The last packet this side read had [0x04] != 0 and no last flag: it is mid-way through the
    /// peer's stream `chain_stream`. Cleared by a failed read and by this side's type 5.
    mid_chain: bool = false,
    chain_stream: u32 = 0,
    /// This side waits in a type-1 read for the peer's next packet (it counts as active).
    blocked: bool = false,
    /// SendCmds / type-0s this side issued while mid-way through a peer stream. A SendCmd with
    /// the peer's next packet unread or still coming fails the peer's next type 0 (`cut_next`):
    /// the incident model (filetest-1: the receiver's 0xC3 SendCmd, the sender's packet 65 failed).
    mid_chain_send_cmds: usize = 0,
    mid_chain_type0: usize = 0,
    /// GetStates this side issued while mid-way through a peer stream (the app reads a stream
    /// back to back, without polling: `ReceiveData` runs inside `ReceiveCmdProc`).
    mid_chain_polls: usize = 0,
    /// The next type 0 of this side fails (its peer sent a SendCmd mid-way through our stream).
    cut_next: bool = false,
    /// Type-1 reads that failed because their length was not the waiting packet's (the wedge's
    /// 0x80000 read against an 0x800 0x84). The packet stays.
    wrong_len_reads: usize = 0,
    /// Type-1 reads that failed (nothing there, or the wrong length).
    failed_reads: usize = 0,

    /// A packet from a peer that is not one of our sessions (an app build, for example the
    /// Windows one): it waits in the inbox as if the other side had sent it.
    pub fn deliver(self: *Side, p: packet.Packet) void {
        std.debug.assert(self.inbox_len < self.inbox.len);
        const slot = (self.inbox_head + self.inbox_len) % self.inbox.len;
        self.inbox[slot] = p;
        self.inbox_kind[slot] = 0xFF;
        self.inbox_len += 1;
    }

    /// A type 0 of this packet type is to fail (`fail_type0`).
    fn failThis(self: *const Side, ty: u8) bool {
        return self.fail_type0 > 0 and (self.fail_type0_type == 0 or self.fail_type0_type == ty);
    }

    fn passOne(self: *Side) bool {
        if (self.fail_type0_after == 0) return false;
        self.fail_type0_after -= 1;
        return true;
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

    /// The bytes of long-packet slot `l`.
    fn longSlot(self: *Side, l: usize) []u8 {
        if (self.big) |b| return &b.slots[l];
        return &self.long[l];
    }

    /// The data-in staging buffer.
    fn inBuf(self: *Side) []u8 {
        if (self.big) |b| return &b.in;
        return &self.in_data;
    }

    /// A report this side sent at time `t` (type 2, or piggybacked).
    fn noteHid(self: *Side, t: u64, r: []const u8) void {
        if (self.n_hid < self.hid_reports.len) {
            @memcpy(&self.hid_reports[self.n_hid], r[0..8]);
            self.n_hid += 1;
        }
        if (self.hid_watch) |w| w.note(t);
    }
};

/// The longest packet a side carries with a `BigStore` (`Side.big`): a scaled 0x80000 packet (see
/// `wire_scale`), a multiple of 0x800.
pub const big_max: usize = 0xD000;

/// Heap storage for long packets (too large to keep in every `Side`, which some tests put on the stack).
pub const BigStore = struct {
    slots: [inbox_depth][big_max]u8 = undefined,
    in: [big_max]u8 = undefined,
};

/// The gaps between consecutive HID reports one side sends (type 2 and piggybacked), from `start`.
pub const HidWatch = struct {
    start: u64 = 0,
    last: ?u64 = null,
    gaps: [32768]u32 = undefined,
    n: usize = 0,

    fn note(self: *HidWatch, t: u64) void {
        if (t < self.start) return;
        if (self.last) |l| if (self.n < self.gaps.len) {
            self.gaps[self.n] = @intCast(t - l);
            self.n += 1;
        };
        self.last = t;
    }

    pub fn worst(self: *const HidWatch) u64 {
        var w: u64 = 0;
        for (self.gaps[0..self.n]) |g| w = @max(w, g);
        return w;
    }

    /// The median gap (sorts the gaps in place).
    pub fn median(self: *HidWatch) u64 {
        if (self.n == 0) return 0;
        std.mem.sort(u32, self.gaps[0..self.n], {}, std.sort.asc(u32));
        return self.gaps[self.n / 2];
    }
};

pub const Pump = struct {
    ctx: *anyopaque,
    /// Run the side other than `waiter` until `Bridge.waitOver(waiter)` or `read_wait_ms` passed
    /// (advancing the clock).
    func: *const fn (ctx: *anyopaque, waiter: u1) void,
};

pub const Bridge = struct {
    sides: [2]Side = .{ .{}, .{} },
    /// Side that owns the keyboard and mouse ('H').
    owner: u1 = 0,
    now: u64 = 0,
    grant_needs_peer: bool = true,
    /// A type-0 to a peer whose inbox is full fails (else the packet is dropped silently).
    full_fails: bool = true,
    /// Packets a side holds for its reader before it counts as full (at most `inbox_depth`). The
    /// real bridge holds a type 0 until it is read; tests that need the sender stopped early
    /// lower this.
    inbox_limit: usize = inbox_depth,
    peer_active_ms: u64 = 200,
    switch_needs_link: bool = true,
    /// INQUIRY byte 0x2f (the app requires 2).
    inquiry_version: u8 = 2,
    reenum_ms: u64 = 1500,
    back_at: ?u64 = null,
    /// KM moves done (SwitchUFP 0x80 that took effect).
    switches: usize = 0,
    /// GetState bit 4 stays clear for a packet that continues a stream the side is mid-way
    /// through (INFERRED from filetest-1: nothing was read for 5.5 s after the receiver left the
    /// stream; jobpace-findings 6 #1). Off by default.
    hide_chain_bit4: bool = false,
    /// A type-1 read mid-way through a peer stream with nothing there yet waits for the peer
    /// (the real bridge holds the read; the app reads a stream back to back, @0x18fd0..0x1921a).
    /// The test rig runs the other host meanwhile, for at most `read_wait_ms`. Without a pump
    /// such a read fails at once.
    pump: ?Pump = null,
    pumping: bool = false,
    read_wait_ms: u64 = 6000,
    /// Wire time (0: commands take no time, the model's default). Otherwise the data stage of a type
    /// 0 takes its length x `wire_scale` / `link_bytes_per_ms` ms: the sender's packet crossing the
    /// link. A read of a packet already in the bridge is free: both hosts run on this one clock, one
    /// after the other, so charging the bytes on both ends would count the same transfer twice. A
    /// read whose packet is not there yet waits for the sender (`pump`), and so for its wire time.
    link_bytes_per_ms: u64 = 0,
    /// Real bytes each simulated byte stands for (the model's packets are smaller than the real
    /// 0x80000; `hidGap` explains the scale).
    wire_scale: u64 = 1,
    /// Wire time below 1 ms carried over (microseconds).
    wire_us: u64 = 0,

    pub fn open(self: *Bridge, side: u1) error{DeviceNotFound}!SimBus {
        // Through a pointer: `self.sides[side].x` with a runtime index copies the whole Side in a
        // Debug build (hundreds of KiB of stack per use).
        const s = &self.sides[side];
        if (!s.present) return error.DeviceNotFound;
        s.stage = .cbw;
        return .{ .bridge = self, .side = side, .generation = s.generation };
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
            s.mid_chain = false;
            s.cut_next = false;
            s.blocked = false;
            s.delivered = false;
            s.last_poll = null;
            s.stage = .cbw;
        }
        self.back_at = self.now + self.reenum_ms;
    }

    /// The wire time of `len` data bytes (`link_bytes_per_ms`).
    fn chargeWire(self: *Bridge, len: usize) void {
        if (self.link_bytes_per_ms == 0) return;
        self.wire_us += @as(u64, len) * self.wire_scale * std.time.us_per_ms / self.link_bytes_per_ms;
        const ms = self.wire_us / std.time.us_per_ms;
        self.wire_us %= std.time.us_per_ms;
        if (ms > 0) self.setTime(self.now + ms);
    }

    fn peerActive(self: *const Bridge, side: u1) bool {
        const p = &self.sides[side ^ 1];
        if (!p.present) return false;
        if (p.blocked) return true;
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
            const ib = s.inBuf();
            @memcpy(ib[0..inquiry_template.len], &inquiry_template);
            ib[0x2e] = self.role(side);
            ib[0x2f] = self.inquiry_version;
            s.in_len = inquiry_template.len;
            s.in_stall = true; // 55 of 72 bytes, then the bulk-in endpoint stalls
            return;
        }
        if (cb[0] != 0xF2 or protocol.byteSum(cb) != 0) @panic("bridge sim: not a vendor CDB (the gate should have refused it)");
        const ty = cb[2];
        var c = Cmd{ .t = self.now, .cbw_t = s.cbw_t, .op = ty, .arg = cb[3] };
        if ((ty == 0 or ty == 1 or ty == 4) and cb[3] == 8) {
            // A piggybacked report: presented on the other PC like a type-2 one (INFERRED, protocol.md
            // 9.2), at the CBW, whatever the command's result.
            c.piggyback = true;
            c.arg = 0;
            @memcpy(&c.hid, cb[8..16]);
            if (!std.mem.eql(u8, cb[8..16], &protocol.hid_report_dp_connect)) {
                s.n_piggy += 1;
                s.noteHid(s.cbw_t, cb[8..16]);
            }
        }
        switch (ty) {
            4 => {
                if (s.mid_chain) s.mid_chain_polls += 1;
                if (s.request and !s.granted and (!self.grant_needs_peer or self.peerActive(side))) s.granted = true;
                s.last_poll = self.now;
                const data = s.inbox_len > 0 and !(self.hide_chain_bit4 and s.mid_chain);
                s.inBuf()[0] = (if (s.granted) @as(u8, 0x80) else 0) | (if (data) @as(u8, 0x10) else 0) | s.leds;
                s.in_len = 1;
            },
            3 => {
                if (out.len != 1 or out[0] != 0x10) @panic("bridge sim: SendCmd payload");
                if (s.mid_chain) {
                    s.mid_chain_send_cmds += 1;
                    const p = &self.sides[side ^ 1];
                    if (s.inbox_len > 0 or p.stream_open) p.cut_next = true;
                }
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
                c.seq = out[0x0F];
                c.code = out[0x0D];
                c.stream = std.mem.readInt(u32, out[0x08..0x0C], .little);
                if (s.mid_chain) s.mid_chain_type0 += 1;
                const fail_it = (s.granted or s.stream_open) and s.failThis(out[0x0C]) and !s.passOne();
                const peer = &self.sides[side ^ 1];
                const peer_full = self.full_fails and peer.present and peer.inbox_len >= self.inbox_limit;
                if (!s.granted and !s.stream_open) {
                    s.status = .failed;
                } else if (s.abort_next or s.cut_next or peer_full or fail_it) {
                    if (fail_it) s.fail_type0 -= 1;
                    // Not taken: the peer aborted it, its SendCmd cut our stream, or its buffer
                    // is full. The stream is no longer active; the grant is used up.
                    s.abort_next = false;
                    s.cut_next = false;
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
                        std.mem.copyForwards(u8, s.sent_seqs[0 .. s.sent_seqs.len - 128], s.sent_seqs[128..]);
                        s.n_sent -= 128;
                    }
                    s.sent_types[s.n_sent] = out[0x0C];
                    s.sent_seqs[s.n_sent] = out[0x0F];
                    s.n_sent += 1;
                    if (out[0x0C] == 0xC1) @memcpy(&s.last_connect, out[0..packet.min_len]);
                    @memcpy(&s.last_sent, out[0..packet.min_len]);
                    const p = &self.sides[side ^ 1];
                    if (p.present and p.inbox_len < @min(self.inbox_limit, p.inbox.len)) {
                        const slot = (p.inbox_head + p.inbox_len) % p.inbox.len;
                        @memcpy(&p.inbox[slot], out[0..packet.min_len]);
                        p.inbox_kind[slot] = 0xFF;
                        if (out.len > packet.min_len) {
                            if (out.len > p.longSlot(0).len) @panic("bridge sim: packet longer than the model supports");
                            const l = slot;
                            @memcpy(p.longSlot(l)[0..out.len], out);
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
                c.len = len;
                if (len > s.inBuf().len) @panic("bridge sim: read larger than the model supports");
                s.last_poll = self.now;
                if (s.inbox_len == 0 and (&self.sides[side ^ 1]).stream_open) {
                    self.waitForPacket(side);
                    c.t = self.now;
                }
                const real: u32 = if (s.inbox_len == 0) 0 else if (s.inbox_kind[s.inbox_head] == 0xFF) packet.min_len else s.long_len[s.inbox_kind[s.inbox_head]];
                if (s.inbox_len == 0 or len != real) {
                    // Nothing there, or a read of another length than the packet's: CSW 1, the
                    // packet stays (filetest-1 48.657: the long read against the 0x84).
                    if (s.inbox_len != 0) s.wrong_len_reads += 1;
                    s.failed_reads += 1;
                    s.status = .failed;
                    s.in_stall = true;
                    s.mid_chain = false;
                } else {
                    const kind = s.inbox_kind[s.inbox_head];
                    const pk: []const u8 = if (kind == 0xFF) &s.inbox[s.inbox_head] else s.longSlot(kind)[0..s.long_len[kind]];
                    s.mid_chain = std.mem.readInt(u32, pk[4..8], .little) != 0 and pk[0x0E] & packet.flag_last == 0;
                    s.chain_stream = std.mem.readInt(u32, pk[8..12], .little);
                    s.inbox_kind[s.inbox_head] = 0xFF;
                    s.inbox_head = (s.inbox_head + 1) % s.inbox.len;
                    s.inbox_len -= 1;
                    const n = @min(len, pk.len);
                    @memcpy(s.inBuf()[0..n], pk[0..n]);
                    @memset(s.inBuf()[n..len], 0);
                    s.in_len = len;
                }
            },
            6 => {
                s.request = false;
                s.granted = false;
            },
            7 => if (cb[3] == 0x80) {
                const linked = (&self.sides[0]).delivered and (&self.sides[1]).delivered;
                if (!self.switch_needs_link or linked) s.reenum_after_csw = true;
            },
            8 => c.detail = out[0],
            2 => {
                // The bridge presents the report on the other PC's HID interface (INFERRED,
                // protocol.md 9.2); the model just records it on the sending side.
                c.detail = out[0];
                s.noteHid(s.cbw_t, out[0..8]);
            },
            5 => if (s.fail_abort > 0) {
                s.fail_abort -= 1;
                s.status = .failed;
            } else {
                s.aborts += 1;
                if (s.mid_chain) s.mid_chain_aborts += 1;
                self.sides[side ^ 1].abort_next = true;
                // This side leaves the stream: the packets of it on their way fail (the abort
                // also drops a buffered one, `GlAbortTransfer` @0x1977c..0x1979b).
                s.mid_chain = false;
                while (s.inbox_len > 0 and s.chain_stream != 0) {
                    const kind = s.inbox_kind[s.inbox_head];
                    const pk: []const u8 = if (kind == 0xFF) &s.inbox[s.inbox_head] else s.longSlot(kind)[0..s.long_len[kind]];
                    if (std.mem.readInt(u32, pk[8..12], .little) != s.chain_stream) break;
                    s.inbox_kind[s.inbox_head] = 0xFF;
                    s.inbox_head = (s.inbox_head + 1) % s.inbox.len;
                    s.inbox_len -= 1;
                }
            },
            else => @panic("bridge sim: command type the gate should have refused"),
        }
        c.failed = s.status != .passed;
        s.record(c);
    }

    /// A read of `side` waits for the other side's next packet (a pump runs it meanwhile).
    fn waitForPacket(self: *Bridge, side: u1) void {
        if (self.pumping) return;
        const p = self.pump orelse return;
        const s = &self.sides[side];
        s.blocked = true;
        self.pumping = true;
        p.func(p.ctx, side);
        self.pumping = false;
        s.blocked = false;
    }

    /// What `waiter` waits for is there: a packet, or the peer's stream ended.
    pub fn waitOver(self: *const Bridge, waiter: u1) bool {
        const s = &self.sides[waiter];
        const o = &self.sides[waiter ^ 1];
        return s.inbox_len > 0 or !o.stream_open or !s.present;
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
                s.cbw_t = self.bridge.now;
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
                if (s.cb[2] == 0) self.bridge.chargeWire(buf.len);
                self.bridge.execute(self.side, buf);
                s.residue = 0;
                s.stage = .csw;
                return .{ .actual = buf.len, .stalled = false };
            },
            .data_in => {
                if (!in) @panic("bridge sim: OUT during the data-in phase");
                const n = @min(buf.len, s.in_len);
                @memcpy(buf[0..n], s.inBuf()[0..n]);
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

/// Steps of one host in a row with `Harness.restep_mid_chain` (a bound against a loop).
const restep_max: usize = 10_000;

pub const InputHook = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, now: u64) void,
};

pub const Harness = struct {
    /// On the heap: `h.bridge.x` on an embedded Bridge copies all of it (both sides' buffers) to
    /// the stack in a Debug build, once per use.
    bridge: *Bridge,
    hosts: [2]Host,
    rx: [2][]u8,
    alloc: std.mem.Allocator,
    /// Retry interval for opening a missing device (the daemon's rescan).
    reopen_ms: u64 = 200,
    /// Print session logs (debugging).
    verbose: bool = false,
    /// Called before every step of a host, in the loop and in a pump: what the daemon's event loop
    /// does between two steps (reads new input, for example).
    input: [2]?InputHook = .{ null, null },
    /// A host that left its read loop mid-way through a peer stream (its step returned with the
    /// next read due now) is stepped again at once, before the other host, as a daemon's loop does:
    /// the other PC runs at the same time in reality, and its packet is what the read waits for
    /// (a pump runs it meanwhile). Off: every host steps once per round (tests act between reads).
    restep_mid_chain: bool = false,

    pub fn create(alloc: std.mem.Allocator, settings: [2]session.Settings) !*Harness {
        const h = try alloc.create(Harness);
        errdefer alloc.destroy(h);
        const rx0 = try alloc.alloc(u8, packet.max_len);
        errdefer alloc.free(rx0);
        const rx1 = try alloc.alloc(u8, packet.max_len);
        errdefer alloc.free(rx1);
        const br = try alloc.create(Bridge);
        br.* = .{};
        h.* = .{
            .bridge = br,
            .hosts = .{ .{ .sess = S.init(settings[0], rx0) }, .{ .sess = S.init(settings[1], rx1) } },
            .rx = .{ rx0, rx1 },
            .alloc = alloc,
        };
        for (&h.hosts) |*host| {
            host.sess.logger = .{ .ctx = h, .func = logFn };
            host.sess.clock = .{ .ctx = h.bridge, .func = bridgeNow };
        }
        h.bridge.pump = .{ .ctx = h, .func = pumpFn };
        return h;
    }

    fn bridgeNow(ctx: ?*anyopaque) u64 {
        const b: *Bridge = @ptrCast(@alignCast(ctx.?));
        return b.now;
    }

    /// A read waits for the other host's next packet: run that host meanwhile.
    fn pumpFn(ctx: *anyopaque, waiter: u1) void {
        const self: *Harness = @ptrCast(@alignCast(ctx));
        const host = &self.hosts[waiter ^ 1];
        const end = self.bridge.now + self.bridge.read_wait_ms;
        while (!self.bridge.waitOver(waiter)) {
            if (!host.running or !host.sess.hasDevice() or host.sess.lost or host.sess.release) return;
            if (self.input[waiter ^ 1]) |f| f.func(f.ctx, self.bridge.now);
            _ = host.sess.step(self.bridge.now);
            if (self.bridge.waitOver(waiter) or self.bridge.now >= end) return;
            self.bridge.setTime(self.bridge.now + 1);
        }
    }

    pub fn destroy(self: *Harness) void {
        self.alloc.free(self.rx[0]);
        self.alloc.free(self.rx[1]);
        self.alloc.destroy(self.bridge);
        self.alloc.destroy(self);
    }

    fn logFn(ctx: ?*anyopaque, _: logging.Level, msg: []const u8) void {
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
            const start = self.bridge.now;
            var wake: u64 = until;
            for (&self.hosts, 0..) |*h, i| {
                if (!h.running) continue;
                // A read that waited for the other host may have moved the clock on.
                const now = self.bridge.now;
                const sd: u1 = @intCast(i);
                const same_rejected = if (h.rejected_gen) |g| g == (&self.bridge.sides[sd]).generation else false;
                if (!h.sess.hasDevice() and now >= h.next_open and !same_rejected) {
                    if (self.bridge.open(sd)) |b| {
                        h.t = .{ .bus = b, .ep_in = 0x81, .ep_out = 0x02, .clock = .{ .ctx = self.bridge, .func = bridgeNow } };
                        h.sess.attach(&h.t, now);
                    } else |_| h.next_open = now + self.reopen_ms;
                }
                if (self.input[i]) |f| f.func(f.ctx, now);
                var w = h.sess.step(now);
                var again: usize = 0;
                while (self.restep_mid_chain and h.sess.rx_chain != null and !h.sess.lost and w <= self.bridge.now and again < restep_max) : (again += 1) {
                    if (self.input[i]) |f| f.func(f.ctx, self.bridge.now);
                    w = h.sess.step(self.bridge.now);
                }
                if (h.sess.lost) {
                    h.sess.detach();
                    h.next_open = now + self.reopen_ms;
                    w = now;
                } else if (h.sess.release) {
                    h.rejected_gen = (&self.bridge.sides[sd]).generation;
                    h.releases += 1;
                    h.sess.detach();
                    h.next_open = now + self.reopen_ms;
                    w = now;
                }
                if (!h.sess.hasDevice()) w = @min(w, h.next_open);
                wake = @min(wake, w);
            }
            if (self.bridge.back_at) |b| wake = @min(wake, b);
            self.bridge.setTime(@max(@max(wake, start + 1), self.bridge.now));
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

test "restart-wedge-2: a bridge that never answers INQUIRY after the open is reported as unresponsive after 30 s (logged once, a replug hint); an answer clears it" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    const Lines = struct {
        n: usize = 0,
        fn f(ctx: ?*anyopaque, _: logging.Level, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.indexOf(u8, msg, "has not answered INQUIRY for") != null and std.mem.indexOf(u8, msg, "it needs a replug") != null) self.n += 1;
        }
    };
    var lines = Lines{};
    h.sess(0).logger = .{ .ctx = &lines, .func = Lines.f };
    const s = h.side(0);
    // Every transfer times out from the start (the wedged bridge of restart-wedge-2).
    while (h.bridge.now < 29_000) {
        s.fail_next = error.Timeout;
        h.runUntil(h.bridge.now + 1);
    }
    try testing.expect(h.sess(0).hasDevice());
    try testing.expect(!h.sess(0).unresponsive);
    while (h.bridge.now < 45_000) {
        s.fail_next = error.Timeout;
        h.runUntil(h.bridge.now + 1);
    }
    try testing.expect(h.sess(0).unresponsive);
    try testing.expectEqual(@as(usize, 1), lines.n);
    // It answers again (the owed reset runs within 10 s): cleared, the normal startup follows.
    s.fail_next = null;
    h.runUntil(h.bridge.now + 15_000);
    try testing.expect(s.count(0x12, null) >= 1);
    try testing.expect(!h.sess(0).unresponsive);
    try testing.expect(h.sess(0).inquiry_failing_since == null);
    try testing.expectEqual(@as(usize, 1), lines.n);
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
    h.runUntil(h.bridge.now + 35_000); // owed resets (G6-T1) hold the retry up to 10 s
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
    h.runUntil(h.bridge.now + 35_000); // owed resets (G6-T1): attempts wait for them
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
    h.runUntil(h.bridge.now + 35_000); // owed resets (G6-T1)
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

/// When each mouse or keyboard report went out: type 2, or piggybacked on a type 0, 1 or 4.
fn hidTimes(s: *const Side, out: []u64) []u64 {
    var n: usize = 0;
    for (s.commands()) |c| if (c.op == 2 or (c.piggyback and !std.mem.eql(u8, &c.hid, &protocol.hid_report_dp_connect))) {
        out[n] = c.cbw_t;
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
    // Type 2, or (HidPiggyback) in the CDB of a GetState due at the same slot: 10 ms apart either way.
    var tb: [64]u64 = undefined;
    const t = hidTimes(s, &tb);
    try testing.expectEqual(@as(usize, 5), t.len);
    for (t[1..], t[0 .. t.len - 1]) |b, a| try testing.expect(b - a >= session.hid_gap_ms);
    try testing.expectEqual(@as(u64, 5), h.sess(0).counters.hid_stream + h.sess(0).counters.hid_piggyback);
    try testing.expect(h.sess(0).counters.hid_piggyback > 0);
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
    // The type-2 path (HidPiggyback off, so the press cannot ride on a GetState instead).
    const h = try Harness.create(testing.allocator, .{ .{ .hid_piggyback = false }, .{} });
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

test "HidPiggyback (session hook): the stream's report at its slot only; passed: held and counted; CBW not sent: offered again; failed: maybe held and the key/button state sent again first; never during a release sequence, a batch or Ctrl+Alt+Delete" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    const S0 = h.sess(0);
    const p = h.hosts[0].t.piggy.?;
    // No stream: nothing.
    try testing.expectEqual(@as(?protocol.HidReport, null), p.take(p.ctx, .get_state));
    var ts = TestStream{};
    try S0.attachStream(ts.src());
    S0.hid_next_at = 0;
    try testing.expectEqual(@as(?protocol.HidReport, null), p.take(p.ctx, .receive_data)); // nothing waits
    // A press rides; passed: held, counted, the next slot is stream_gap_ms after the take.
    ts.out.buttonEvent(0x110, true);
    const press = p.take(p.ctx, .receive_data).?;
    try testing.expectEqualSlices(u8, &protocol.mouseReport(1, 0, 0, 0), &press);
    p.done(p.ctx, press, true, true);
    try testing.expect(S0.hid_held.button);
    try testing.expectEqual(@as(u64, 1), S0.counters.hid_piggyback);
    try testing.expectEqual(h.bridge.now + S0.settings.stream_gap_ms, S0.hid_next_at);
    // Not before the slot.
    ts.out.motion(5, 0);
    try testing.expectEqual(@as(?protocol.HidReport, null), p.take(p.ctx, .transmit_packet));
    h.bridge.setTime(S0.hid_next_at);
    const drag = p.take(p.ctx, .transmit_packet).?;
    try testing.expectEqualSlices(u8, &protocol.mouseReport(1, 0, 5, 0), &drag);
    // The CBW never went out: the same report is offered again first, the slot unchanged.
    p.done(p.ctx, drag, false, false);
    try testing.expectEqual(h.bridge.now, S0.hid_next_at);
    try testing.expectEqualSlices(u8, &drag, &p.take(p.ctx, .get_state).?);
    // It went out but the command failed: maybe held; the button state again (no motion), first.
    ts.out.motion(7, 0);
    p.done(p.ctx, drag, true, false);
    try testing.expectEqual(@as(u64, 1), S0.counters.hid_piggyback_failed);
    try testing.expect(S0.hid_held.button);
    h.bridge.setTime(S0.hid_next_at);
    try testing.expectEqualSlices(u8, &protocol.mouseReport(1, 0, 0, 0), &p.take(p.ctx, .get_state).?);
    p.done(p.ctx, protocol.mouseReport(1, 0, 0, 0), true, true);
    h.bridge.setTime(S0.hid_next_at);
    // The release fails: still maybe held, and the release (button 0) goes again.
    ts.out.buttonEvent(0x110, false);
    const m7 = p.take(p.ctx, .get_state).?;
    try testing.expectEqualSlices(u8, &protocol.mouseReport(1, 0, 7, 0), &m7);
    p.done(p.ctx, m7, true, true);
    h.bridge.setTime(S0.hid_next_at);
    const up = p.take(p.ctx, .get_state).?;
    try testing.expectEqualSlices(u8, &protocol.HidHeld.button_release, &up);
    p.done(p.ctx, up, true, false);
    try testing.expect(S0.hid_held.button);
    h.bridge.setTime(S0.hid_next_at);
    try testing.expectEqualSlices(u8, &protocol.HidHeld.button_release, &p.take(p.ctx, .get_state).?);
    p.done(p.ctx, protocol.HidHeld.button_release, true, true);
    try testing.expect(!S0.hid_held.any());
    // A motion lost with nothing held is not sent again.
    h.bridge.setTime(S0.hid_next_at);
    ts.out.motion(3, 0);
    const m3 = p.take(p.ctx, .get_state).?;
    p.done(p.ctx, m3, true, false);
    try testing.expect(!S0.hid_held.any());
    try testing.expectEqual(@as(?protocol.HidReport, null), S0.stream_carry);
    // A key press lost: the same report again (a keyboard report is a state).
    h.bridge.setTime(S0.hid_next_at);
    ts.out.keyEvent(30, true);
    const ka = p.take(p.ctx, .get_state).?;
    try testing.expectEqualSlices(u8, &protocol.keyReport(0, 4), &ka);
    p.done(p.ctx, ka, true, false);
    try testing.expect(S0.hid_held.key);
    try testing.expectEqualSlices(u8, &ka, &S0.stream_carry.?);
    // Never while a release sequence, a batch or Ctrl+Alt+Delete is pending; never with the flag off.
    h.bridge.setTime(S0.hid_next_at);
    S0.hid_req = .pending;
    S0.hid_aborting = true;
    try testing.expectEqual(@as(?protocol.HidReport, null), p.take(p.ctx, .get_state));
    S0.hid_aborting = false;
    try testing.expectEqual(@as(?protocol.HidReport, null), p.take(p.ctx, .get_state));
    S0.hid_req = .idle;
    S0.cad_pos = 0;
    try testing.expectEqual(@as(?protocol.HidReport, null), p.take(p.ctx, .get_state));
    S0.cad_pos = null;
    S0.settings.hid_piggyback = false;
    try testing.expectEqual(@as(?protocol.HidReport, null), p.take(p.ctx, .get_state));
    S0.settings.hid_piggyback = true;
    try testing.expectEqualSlices(u8, &ka, &p.take(p.ctx, .get_state).?);
    p.done(p.ctx, ka, true, true);
    // G12-T1: the key-up rides on a command that fails: still maybe held, and the key-up (all
    // keys up) goes again first, so the other PC cannot autorepeat the key.
    h.bridge.setTime(S0.hid_next_at);
    ts.out.keyEvent(30, false);
    const ku = p.take(p.ctx, .get_state).?;
    try testing.expectEqualSlices(u8, &protocol.HidHeld.key_release, &ku);
    p.done(p.ctx, ku, true, false);
    try testing.expect(S0.hid_held.key);
    try testing.expectEqualSlices(u8, &protocol.HidHeld.key_release, &S0.stream_carry.?);
    h.bridge.setTime(S0.hid_next_at);
    try testing.expectEqualSlices(u8, &protocol.HidHeld.key_release, &p.take(p.ctx, .get_state).?);
    p.done(p.ctx, protocol.HidHeld.key_release, true, true);
    try testing.expect(!S0.hid_held.key);
    ts.out.keyEvent(30, true);
    h.bridge.setTime(S0.hid_next_at);
    try testing.expectEqualSlices(u8, &ka, &p.take(p.ctx, .get_state).?);
    p.done(p.ctx, ka, true, true);
    // On the wire: the stream's reports ride on the GetStates due at their slot, the release
    // sequence of a detach goes as type 2 only.
    const sd = h.side(0);
    const piggy0 = sd.n_piggy;
    ts.out.buttonEvent(0x110, true);
    ts.out.motion(300, 0);
    h.runUntil(h.bridge.now + 100);
    try testing.expect(sd.n_piggy > piggy0);
    try testing.expect(S0.hid_held.key and S0.hid_held.button);
    const n_before = sd.n_log;
    const piggy1 = sd.n_piggy;
    S0.detachStream(error.Canceled);
    h.runUntil(h.bridge.now + 100);
    try testing.expect(!S0.hid_held.any());
    try testing.expectEqual(piggy1, sd.n_piggy);
    var releases: usize = 0;
    for (sd.commands()[n_before..]) |c| {
        if (c.op == 2) releases += 1;
        try testing.expect(!c.piggyback);
    }
    try testing.expectEqual(@as(usize, 2), releases);
}

test "HidPiggyback: a report the gate would refuse is not piggybacked; the type-2 path refuses it and ends the stream with the releases" {
    const h = try Harness.create(testing.allocator, .{ .{ .key_rollover = 1 }, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    const S0 = h.sess(0);
    var ts = TestStream{};
    ts.out.rollover = 6; // builds 2-key reports the session's gate (KeyRollover=1) refuses
    try S0.attachStream(ts.src());
    ts.out.keyEvent(30, true);
    ts.out.keyEvent(48, true);
    // Through the hook: A alone rides; A+B (2 keys, KeyRollover=1) is not taken and stays first.
    const p = h.hosts[0].t.piggy.?;
    S0.hid_next_at = 0;
    const a = p.take(p.ctx, .get_state).?;
    try testing.expectEqualSlices(u8, &protocol.keyReport(0, 4), &a);
    p.done(p.ctx, a, true, true);
    h.bridge.setTime(S0.hid_next_at);
    try testing.expectEqual(@as(?protocol.HidReport, null), p.take(p.ctx, .get_state));
    try testing.expectEqualSlices(u8, &protocol.keyReportMulti(0, &.{ 0x04, 0x05 }), &S0.stream_carry.?);
    try testing.expectEqual(@as(?protocol.HidReport, null), p.take(p.ctx, .receive_data));
    h.runUntil(h.bridge.now + 200);
    try testing.expectEqual(@as(usize, 1), ts.n_ended);
    try testing.expect(session.isRefusal(ts.ended_with.?));
    const sd = h.side(0);
    // Only single-key and release reports reached the wire, piggybacked or not.
    for (sd.hid_reports[0..sd.n_hid]) |r| try testing.expect(protocol.isAllowedHidReport(&r));
    try testing.expect(!S0.hid_held.any());
    // Exactly one refusal (the type 2): no GetState or read was refused for carrying it.
    try testing.expectEqual(@as(u64, 1), S0.counters.refused);
    try testing.expectEqual(@as(u64, 0), S0.counters.errors);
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
    /// Spoil the packet of this step so the gate refuses it.
    corrupt_step: ?u32 = null,
    /// A reader behind the disk: steps from this one on are not read yet (`not_ready`); null = all.
    avail: ?u32 = null,
    /// `next` calls answered `not_ready`.
    not_ready: usize = 0,
    /// Answer the resume gate's `ready` (else the source has none: the gate is always open), with a
    /// reader ring of this many chunks.
    gate: bool = false,
    ring: u32 = 16,
    /// `ready` calls.
    ready_asks: usize = 0,
    /// The session gave up waiting for the disk (`give_up`): the next packet is the 0x07 status 2.
    gave_up: bool = false,
    /// Short disk stalls: the step `step` is not read before the bridge's clock reaches `until`.
    stalls: []const Stall = &.{},
    clock: ?*Bridge = null,

    const Stall = struct { step: u32, until: u64 };

    fn source(self: *FakeJob) session.JobSource {
        return .{ .ctx = self, .next = nextFn, .again = againFn, .skip = skipFn, .cancel = cancelFn, .ready = if (self.gate) readyFn else null, .give_up = giveUpFn };
    }
    fn giveUpFn(p: *anyopaque) void {
        cast(p).gave_up = true;
    }
    /// The steps read ahead carry `bytes` of data, reach the 0x07, or fill the ring.
    fn readyFn(p: *anyopaque, bytes: u64) bool {
        const self = cast(p);
        self.ready_asks += 1;
        if (self.ended or self.cancelled) return true;
        const a = self.avail orelse return true;
        const data_end = 3 + self.chunks;
        if (a > data_end) return true;
        var have: u64 = 0;
        var n: u32 = 0;
        var st = self.step;
        while (st < a) : (st += 1) if (st >= 3 and st < data_end) {
            have += self.chunk;
            n += 1;
        };
        return have >= bytes or n >= self.ring;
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
            var chunk: [big_max]u8 = undefined;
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
    fn nextFn(p: *anyopaque, buf: []u8, stream: u32, seq: u8) session.JobNext {
        const self = cast(p);
        if (self.ended) return .over;
        if (self.gave_up) {
            const e = packet.fileEnd(stream, seq, .read_error);
            @memcpy(buf[0..e.len], &e);
            self.ended = true;
            self.built += 1;
            return .{ .pkt = buf[0..e.len] };
        }
        if (self.avail) |a| if (self.step >= a) {
            self.not_ready += 1;
            return .not_ready;
        };
        if (self.clock) |c| for (self.stalls) |st| if (self.step == st.step and c.now < st.until) {
            self.not_ready += 1;
            return .not_ready;
        };
        const out = self.build(buf, self.step, stream, seq) orelse return .over;
        if (self.corrupt_step == self.step) out[0x7F0] = 1;
        self.last_step = self.step;
        self.last_stream = stream;
        self.last_seq = seq;
        self.built += 1;
        if (self.cancelled or self.step == 3 + self.chunks) self.ended = true;
        self.step += 1;
        return .{ .pkt = out };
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
    /// 0x88 packets seen, and those whose bytes are not `FakeJob`'s (byte-exact check).
    data_seen: usize = 0,
    bad: usize = 0,
    /// Every delivered job packet, whole (header and all), hashed in order: two runs that deliver
    /// the same bytes give the same hash.
    hash: std.hash.Wyhash = std.hash.Wyhash.init(0),
    /// A slow disk: each packet takes this long to write (the clock moves on inside the read
    /// loop, as the daemon's synchronous writes do), the 0x07 (sync and rename) `end_delay_ms`.
    bridge: ?*Bridge = null,
    delay_ms: u64 = 0,
    end_delay_ms: u64 = 0,
    /// A writer ring as the daemon's (file_writer.zig): full once this many 0x88 were taken (null:
    /// never), and not yet half free again while `ring_draining`. Asked `ring_asks` times.
    ring: bool = false,
    ring_full_after: ?usize = null,
    ring_draining: bool = false,
    ring_asks: usize = 0,
    /// The type of the last packet, and [0x10] (a 0x07's status) of it.
    last_ty: u8 = 0,
    last_status: u8 = 0,

    fn sink(self: *JobRecorder) session.JobSink {
        return .{ .ctx = self, .begin = beginFn, .packet = packetFn, .backlog = if (self.ring) backlogFn else null };
    }
    fn backlogFn(p: *anyopaque, b: session.Backlog) bool {
        const self = cast(p);
        self.ring_asks += 1;
        return switch (b) {
            .full => if (self.ring_full_after) |n| self.data_seen >= n else false,
            .draining => self.ring_draining,
        };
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
        self.hash.update(pkt);
        self.last_ty = pkt[0x0C];
        self.last_status = if (pkt.len > 0x10) pkt[0x10] else 0;
        if (self.n < self.types.len) {
            self.types[self.n] = pkt[0x0C];
            self.seqs[self.n] = pkt[0x0F];
            self.n += 1;
        }
        if (pkt[0x0C] == 0x88) {
            const d = packet.dataPayload(pkt).?;
            self.bytes += d.len;
            const step: u32 = @intCast(3 + self.data_seen);
            for (d, 0..) |b, i| if (b != @as(u8, @truncate(step * 31 + i))) {
                self.bad += 1;
                break;
            };
            self.data_seen += 1;
        }
        if (self.bridge) |b| b.setTime(b.now + (if (pkt[0x0C] == 0x07) self.end_delay_ms else self.delay_ms));
    }
};

fn jobRig(h: *Harness, job_buf: []u8) void {
    for (0..2) |i| {
        const s = h.sess(@intCast(i));
        s.job_buf = job_buf[i * long_max ..][0..long_max];
        s.job_backup = job_buf[(2 + i) * long_max ..][0..long_max];
        s.timing.max_packet = long_max;
        s.timing.job_retry = 20;
        // The receiver reads a stream back to back (its reads wait for the next packet): a few per
        // step, so a test can act between packets.
        s.timing.rx_rounds = 4;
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
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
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
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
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
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 200 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 6) h.runUntil(h.bridge.now + 1);
    // Mid-way through the stream (R3): the cancel's type 5 goes before any further read.
    try testing.expect(h.sess(0).rx_chain != null);
    const pin = h.sess(0).counters.packets_in;
    h.sess(0).cancelIncoming();
    try testing.expectEqual(@as(usize, 1), countEvents(h.sess(0), .job_end));
    h.runUntil(h.bridge.now + 50);
    try testing.expectEqual(pin, h.sess(0).counters.packets_in);
    try testing.expectEqual(@as(usize, 1), h.side(0).aborts);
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

/// Watches one side's transport: a SendCmd while that side's own job stream is mid-chain (its
/// last type 0 announced a next packet and was taken) is counted.
const MidChainWatch = struct {
    last_ty: u8 = 0,
    mid: bool = false,
    pending_mid: bool = false,
    send_cmds_mid: usize = 0,
    send_cmds: usize = 0,
    fn f(ctx: *anyopaque, ev: transport.Trace.Event) void {
        const self: *MidChainWatch = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .cbw => |c| {
                self.last_ty = if (c[14] > 2) c[15 + 2] else 0;
                if (self.last_ty == @intFromEnum(protocol.CommandType.send_cmd)) {
                    self.send_cmds += 1;
                    if (self.mid) self.send_cmds_mid += 1;
                }
            },
            .data_out => |d| if (self.last_ty == @intFromEnum(protocol.CommandType.transmit_packet)) {
                if (packet.parseHeader(d)) |h| {
                    const job = switch (h.ty) {
                        .send_files, .file_info, .folder_info, .data, .file_end, .stream_announce => true,
                        else => false,
                    };
                    self.pending_mid = job and h.next_size != 0 and !h.last();
                }
            },
            .csw => |c| if (self.last_ty == @intFromEnum(protocol.CommandType.transmit_packet)) {
                // Taken: the stream goes on (or ends); failed: the stream is not active.
                self.mid = c.status == 0 and self.pending_mid;
            },
            .failed => if (self.last_ty == @intFromEnum(protocol.CommandType.transmit_packet)) {
                self.mid = false;
            },
            else => {},
        }
    }
};

test "2gb-run2: no SendCmd of ours while our job stream is mid-chain; a 0x50 asked for mid-stream goes out at the receiver's next pause" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var watch = MidChainWatch{};
    h.sess(1).t.?.trace = .{ .ctx = &watch, .func = MidChainWatch.f };
    h.sess(1).timing.job_gap = 5;
    var job = FakeJob{ .chunks = 400 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 20) h.runUntil(h.bridge.now + 1);
    const t_req = h.bridge.now;
    try h.sess(1).requestMouseCross(5, 5);
    while (h.sess(1).cross_req == .pending and h.bridge.now < t_req + 3_000) h.runUntil(h.bridge.now + 1);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).cross_req);
    // It waited for the stream to stop (the receiver pauses about every 0.4 s), not longer.
    try testing.expect(h.bridge.now - t_req <= 600);
    try testing.expect(h.sess(1).counters.deferred_mid_chain > 0);
    h.runUntil(h.bridge.now + 20_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expect(watch.send_cmds > 0);
    try testing.expectEqual(@as(usize, 0), watch.send_cmds_mid);
}

test "G11-S1: a stop while our job stream is mid-chain cancels the job first (the canceled packet ends the chain), then the 0xC2: no SendCmd mid-chain" {
    // Receiver pacing on (a pause comes within 0.4 s anyway) and off (only the cancel ends the
    // stream before the job's end).
    for ([_]u64{ 400, 0 }) |pace| try stopMidChain(pace);
}

fn stopMidChain(pace_ms: u64) !void {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var watch = MidChainWatch{};
    h.sess(1).t.?.trace = .{ .ctx = &watch, .func = MidChainWatch.f };
    h.sess(1).timing.job_gap = 5;
    h.sess(0).timing.pace_ms = pace_ms;
    var job = FakeJob{ .chunks = 4000 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 20) h.runUntil(h.bridge.now + 1);
    h.sess(1).beginStop();
    const t0 = h.bridge.now;
    while (!h.sess(1).stop_done and h.bridge.now < t0 + 6_000) h.runUntil(h.bridge.now + 1);
    try testing.expect(h.sess(1).stop_done);
    try testing.expect(h.bridge.now - t0 < 2_000); // not the 4 s grant timeout
    try testing.expect(watch.send_cmds > 0); // the 0xC2's
    try testing.expectEqual(@as(usize, 0), watch.send_cmds_mid);
    try testing.expect(h.sess(1).job_out == null);
}

test "G11-S2: a packet the disk does not deliver mid-chain for 3 s ends the job with the 0x07 status 2 before the receiver's read fails; no SendCmd mid-chain meanwhile" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(0).timing.pace_ms = 0; // no receiver pauses: the stall falls mid-chain
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var watch = MidChainWatch{};
    h.sess(1).t.?.trace = .{ .ctx = &watch, .func = MidChainWatch.f };
    var job = FakeJob{ .chunks = 400, .avail = 30 };
    // A crossing asked for at the start waits while the stream is mid-chain.
    const t0 = h.bridge.now;
    try h.sess(1).requestJob(job.source());
    h.runUntil(t0 + 5);
    try h.sess(1).requestMouseCross(5, 5);
    // (The simulated receiver's read pumps the sender until its packet comes, as the hardware
    // read blocks: the whole stall can pass inside one step.)
    while (h.sess(1).job_out != null and h.bridge.now < t0 + 10_000) h.runUntil(h.bridge.now + 1);
    try testing.expect(job.gave_up);
    try testing.expect(job.not_ready > 0);
    const took = h.bridge.now - t0;
    try testing.expect(took >= 3_000 and took < 4_000);
    try testing.expectEqual(@as(u64, 1), h.sess(1).counters.job_stalls);
    try testing.expectEqual(@as(?anyerror, null), h.sess(1).job_err);
    try testing.expect(h.sess(0).connected and h.sess(1).connected);
    try testing.expectEqual(@as(usize, 0), watch.send_cmds_mid);
    // The receiver got the 0x07 with status 2 and ended its job; the crossing went out after.
    try testing.expectEqual(@as(?u32, null), h.sess(0).job_in);
    try testing.expectEqual(@as(u8, 0x07), rec.last_ty);
    try testing.expectEqual(@as(u8, 2), rec.last_status);
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).cross_req);
}

test "G11-S2: short mid-chain stalls that add up to more than 3 s do not end the job (each one counts on its own)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(0).timing.pace_ms = 0;
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    const t0 = h.bridge.now;
    const stalls = [_]FakeJob.Stall{ .{ .step = 20, .until = t0 + 2_000 }, .{ .step = 40, .until = t0 + 4_000 } };
    var job = FakeJob{ .chunks = 60, .stalls = &stalls, .clock = h.bridge };
    try h.sess(1).requestJob(job.source());
    while (h.sess(1).job_out != null and h.bridge.now < t0 + 15_000) h.runUntil(h.bridge.now + 1);
    try testing.expect(!job.gave_up);
    try testing.expect(job.not_ready > 0);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.job_stalls);
    try testing.expectEqual(@as(u8, 0), rec.last_status);
}

/// Receiver forwarding HID while a job streams to it (sender `gap_ms` per packet): the longest
/// time between two HID reports the receiver sends.
fn hidGapWhileReceiving(gap_ms: u64) !u64 {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(0).timing.rx_rounds = 1024; // follow the stream to its end, as on the hardware
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    if (!h.runFor(5_000, bothConnected)) return error.TestNotLinked;
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    h.sess(1).timing.job_gap = gap_ms;
    var job = FakeJob{ .chunks = 600 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 10) h.runUntil(h.bridge.now + 1);
    const s = h.side(0);
    const from = s.n_log;
    const t0 = h.bridge.now;
    while (h.bridge.now < t0 + 3_000 and h.sess(1).job_out != null) {
        ts.out.motion(1, 0);
        h.runUntil(h.bridge.now + 1);
    }
    // Type 2 and piggybacked reports alike (HidPiggyback).
    var last: ?u64 = null;
    var worst: u64 = 0;
    for (s.commands()[from..]) |c| if (c.op == 2 or (c.piggyback and !std.mem.eql(u8, &c.hid, &protocol.hid_report_dp_connect))) {
        if (last) |l| worst = @max(worst, c.cbw_t - l);
        last = c.cbw_t;
    };
    return worst;
}

/// The shortest time between two pauses (type 5) of a receiver that forwards the mouse throughout a
/// long job, with `HidPiggyback` on or off.
fn pauseGapWhileForwarding(piggy: bool) !u64 {
    const h = try Harness.create(testing.allocator, .{ .{ .hid_piggyback = piggy }, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(0).timing.rx_rounds = 1024;
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    if (!h.runFor(5_000, bothConnected)) return error.TestNotLinked;
    var mouse = AlwaysMoving{};
    try h.sess(0).attachStream(mouse.src());
    h.sess(1).timing.job_gap = 2;
    var job = FakeJob{ .chunks = 2_000 };
    try h.sess(1).requestJob(job.source());
    const s = h.side(0);
    const from = s.n_log;
    h.runUntil(h.bridge.now + 3_000);
    var last: ?u64 = null;
    var shortest: u64 = std.math.maxInt(u64);
    var n: usize = 0;
    for (s.commands()[from..]) |c| if (c.op == 5) {
        if (last) |l| shortest = @min(shortest, c.t - l);
        last = c.t;
        n += 1;
    };
    if (n < 3) return error.TestTooFewPauses;
    return shortest;
}

test "R5 + HidPiggyback: a receiver that forwards the mouse pauses the sender after 400 ms of streaming with piggyback on (the app's), after 100 ms with it off" {
    try testing.expect(try pauseGapWhileForwarding(true) > 400);
    const off = try pauseGapWhileForwarding(false);
    try testing.expect(off > 100 and off < 400);
}

test "HidPiggyback: while our job stream goes out, a due report rides on the next job packet's type 0 instead of a type 2 before it" {
    for ([_]bool{ true, false }) |piggy| {
        const h = try Harness.create(testing.allocator, .{ .{}, .{ .hid_piggyback = piggy } });
        defer h.destroy();
        const jb = try testing.allocator.alloc(u8, 4 * long_max);
        defer testing.allocator.free(jb);
        jobRig(h, jb);
        h.sess(0).timing.pace_ms = 0; // no receiver pause: the stream stays mid-chain
        h.bridge.link_bytes_per_ms = long_max / 2; // a long packet takes 2 ms
        var rec = JobRecorder{};
        h.sess(0).job_sink = rec.sink();
        try testing.expect(h.runFor(5_000, bothConnected));
        var mouse = AlwaysMoving{};
        try h.sess(1).attachStream(mouse.src());
        var job = FakeJob{ .chunks = 200 };
        try h.sess(1).requestJob(job.source());
        const limit = h.bridge.now + 10_000;
        while (rec.data_seen < 3 and h.bridge.now < limit) h.runUntil(h.bridge.now + 1);
        const s = h.side(1);
        const from = s.n_log;
        while (rec.data_seen < 150 and h.bridge.now < limit) h.runUntil(h.bridge.now + 1);
        try testing.expect(rec.data_seen >= 150);
        var on_type0: usize = 0;
        var type2: usize = 0;
        for (s.commands()[from..]) |c| {
            if (c.op == 0 and c.piggyback) on_type0 += 1;
            if (c.op == 2) type2 += 1;
        }
        // About 300 ms of stream, a report every 10 ms.
        if (piggy) {
            try testing.expect(on_type0 >= 20);
            try testing.expect(type2 <= 2);
        } else {
            try testing.expectEqual(@as(usize, 0), on_type0);
            try testing.expect(type2 >= 20);
        }
        h.runUntil(h.bridge.now + 3_000);
        try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
        try testing.expectEqual(@as(usize, 0), rec.bad);
    }
}

// ---- HID during transfers (docs/files.md "HID during transfers") ------------------------------

/// Scaling of the HID-gap runs. The model's packets are a tenth of the real ones: a simulated byte
/// stands for `gap_scale` real bytes on the wire (`Bridge.wire_scale`). So the largest packet,
/// `big_max` = 0xD000, stands for 0x80000 (0xD000 x 10 = 532 480 bytes, 1.6 % more); the link moves
/// 115 MB/s of real bytes (the speed seen on the hardware, docs/files.md "Throttling"), one type 0
/// taking its real time (0x80000: 4.6 ms); and a FileRateLimit of L MB/s is L / 10 MB/s of simulated
/// bytes for the session's buckets. `throttle.packetForRate` on simulated bytes then gives 0xC000 at
/// 5 (real 50 MB/s: 9.8 ms per packet) and 0x2000 at 1 (real 10 MB/s: 8.2 ms; the 0x800 steps are ten
/// times coarser in real bytes than on the wire, so a bit under the real 0x18000's 9.8 ms). All other
/// timing (polls, grants, the 10 ms report slots, the receiver's pauses) is real time.
const gap_scale: u64 = 10;
const link_real_bytes_per_ms: u64 = 115_000;
/// How long a run measures, from the job's third data packet on.
const gap_window_ms: u64 = 2_000;

const GapCase = struct {
    /// The PC that forwards the mouse receives the job (else it sends it).
    forward_rx: bool,
    /// FileRateLimit on both PCs, in real MB/s (0 = unlimited).
    real_mbps: u32,
    piggy: bool,
    /// The job's data packets sized from the limit (`throttle.packetForRate`), else always the max.
    rate_packets: bool = true,
    /// The mouse: `AlwaysMoving` (a report waits at every slot) or `DispatchedMouse` (new motion only
    /// between the forwarding PC's steps, as the daemon reads its input).
    input: enum { always, dispatched } = .dispatched,
};

const GapRun = struct {
    worst: u64,
    median: u64,
    /// Gaps measured; reports piggybacked and sent as type 2 by the forwarding PC meanwhile.
    n: usize,
    piggy: usize,
    type2: usize,
    /// Job data delivered meanwhile, in real MB/s.
    real_mbps: u64,
};

/// A job streams from side 1 to side 0 while the forwarding PC's mouse moves throughout
/// (`AlwaysMoving`, a report waits at every slot): the gaps between the HID reports that PC sends
/// (type 2 and piggybacked) over `gap_window_ms`.
fn hidGap(c: GapCase) !GapRun {
    const sim_mbps: u32 = @intCast(c.real_mbps / gap_scale);
    const settings = session.Settings{ .file_rate_mbps = sim_mbps, .hid_piggyback = c.piggy };
    const h = try Harness.create(testing.allocator, .{ settings, settings });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * big_max);
    defer testing.allocator.free(jb);
    const stores = try testing.allocator.alloc(BigStore, 2);
    defer testing.allocator.free(stores);
    const watch = try testing.allocator.create(HidWatch);
    defer testing.allocator.destroy(watch);
    for (0..2) |i| {
        const sess = h.sess(@intCast(i));
        sess.job_buf = jb[i * big_max ..][0..big_max];
        sess.job_backup = jb[(2 + i) * big_max ..][0..big_max];
        sess.timing.max_packet = big_max;
        // Follow the stream to its end (no type 2 between batches of reads; the worst case).
        sess.timing.rx_rounds = 1024;
        h.side(@intCast(i)).big = &stores[i];
    }
    h.bridge.link_bytes_per_ms = link_real_bytes_per_ms;
    h.bridge.wire_scale = gap_scale;
    h.restep_mid_chain = true;
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    if (!h.runFor(5_000, bothConnected)) return error.TestNotLinked;
    const fwd: u1 = if (c.forward_rx) 0 else 1;
    var always = AlwaysMoving{};
    var dispatched = DispatchedMouse{};
    switch (c.input) {
        .always => try h.sess(fwd).attachStream(always.src()),
        .dispatched => {
            h.input[fwd] = dispatched.hook();
            try h.sess(fwd).attachStream(dispatched.src());
        },
    }
    const pkt: u32 = if (c.rate_packets) throttle.packetForRate(big_max, sim_mbps) else big_max;
    const chunk = pkt - packet.data_offset;
    // Enough data for the window and a second more at the link's or the limit's speed.
    const sim_bytes_per_ms: u64 = if (sim_mbps == 0) link_real_bytes_per_ms / gap_scale else @as(u64, sim_mbps) * throttle_mb / std.time.ms_per_s;
    const chunks: u32 = @intCast(sim_bytes_per_ms * (gap_window_ms + 1_000) / chunk + 10);
    var job = FakeJob{ .chunk = chunk, .chunks = chunks };
    try h.sess(1).requestJob(job.source());
    const start_limit = h.bridge.now + 10_000;
    while (rec.data_seen < 3 and h.bridge.now < start_limit) h.runUntil(h.bridge.now + 1);
    if (rec.data_seen < 3) return error.TestJobNotStarted;
    watch.* = .{ .start = h.bridge.now };
    const sd = h.side(fwd);
    sd.hid_watch = watch;
    const piggy0 = sd.n_piggy;
    const type2_0 = sd.count(2, null);
    const t0 = h.bridge.now;
    const b0 = rec.bytes;
    while (h.bridge.now < t0 + gap_window_ms and h.sess(1).job_out != null) h.runUntil(h.bridge.now + 1);
    sd.hid_watch = null;
    if (h.bridge.now < t0 + gap_window_ms) return error.TestJobEndedEarly;
    if (rec.bad != 0) return error.TestJobCorrupt;
    const ms = h.bridge.now - t0;
    return .{
        .worst = watch.worst(),
        .median = watch.median(),
        .n = watch.n,
        .piggy = sd.n_piggy - piggy0,
        .type2 = sd.count(2, null) - type2_0,
        .real_mbps = (rec.bytes - b0) * gap_scale * std.time.ms_per_s / ms / throttle_mb,
    };
}

/// The real rates of the runs: unlimited (the link's 115 MB/s), the default 50 and the minimum 10.
const gap_rates = [_]u32{ 0, 50, 10 };

fn printGap(c: GapCase, r: GapRun) void {
    std.debug.print("HID gaps ({s}): forwarding PC {s}, {d} MB/s, piggyback {}: worst {d} ms, median {d} ms ({d} gaps, {d} piggybacked, {d} type 2), {d} MB/s\n", .{ @tagName(c.input), if (c.forward_rx) "receives" else "sends", c.real_mbps, c.piggy, r.worst, r.median, r.n, r.piggy, r.type2, r.real_mbps });
}

test "HID during transfers (HidPiggyback=1): the PC that forwards the mouse, receiving or sending, unlimited, at 50 and at 10 MB/s: worst gap <= 20 ms, median <= 11 ms; throughput as limited" {
    for ([_]bool{ true, false }) |rx| for (gap_rates) |mbps| for ([_]@FieldType(GapCase, "input"){ .dispatched, .always }) |input| {
        const c = GapCase{ .forward_rx = rx, .real_mbps = mbps, .piggy = true, .input = input };
        const r = try hidGap(c);
        errdefer printGap(c, r);
        try testing.expect(r.worst <= 20);
        try testing.expect(r.median <= 11);
        // A report about every 10 ms throughout. Receiving, nearly all ride on the job's reads;
        // sending, on its transmits, and as type 2 while a limited sender waits for the bucket.
        try testing.expect(r.n >= gap_window_ms / 10 * 9 / 10);
        if (rx) try testing.expect(r.piggy > 10 * r.type2) else try testing.expect(r.piggy > 0);
        // The job keeps its speed: the link's (about 107 MB/s with the pauses) or the limit.
        if (mbps == 0) try testing.expect(r.real_mbps >= 100) else try testing.expect(r.real_mbps + 1 >= mbps);
    };
}

test "HID during transfers (HidPiggyback=0, the behavior before): the receiving PC's reports wait for the end of its chained reads (about 110 ms gaps) and its job runs slower unlimited; sending was fine" {
    for (gap_rates) |mbps| {
        const off = GapCase{ .forward_rx = true, .real_mbps = mbps, .piggy = false };
        const r = try hidGap(off);
        errdefer printGap(off, r);
        try testing.expect(r.worst >= 100 and r.worst <= 150);
        try testing.expectEqual(@as(usize, 0), r.piggy);
        const on = try hidGap(.{ .forward_rx = true, .real_mbps = mbps, .piggy = true });
        // The 100 ms pauses (instead of 400) cost throughput without the limit, not with it.
        if (mbps == 0) try testing.expect(on.real_mbps > r.real_mbps) else try testing.expect(on.real_mbps + 1 >= r.real_mbps);
        const tx = GapCase{ .forward_rx = false, .real_mbps = mbps, .piggy = false };
        const t = try hidGap(tx);
        errdefer printGap(tx, t);
        try testing.expect(t.worst <= 20);
        try testing.expectEqual(@as(usize, 0), t.piggy);
    }
}

test "HID during transfers: at 10 MB/s, data packets of the max size would keep the receiving PC in each read for about 50 ms (its reports with it); sized from the limit, about 8 ms" {
    const c = GapCase{ .forward_rx = true, .real_mbps = 10, .piggy = true, .rate_packets = false };
    const r = try hidGap(c);
    errdefer printGap(c, r);
    try testing.expect(r.worst >= 45);
    try testing.expect(r.median >= 45);
    const sized = try hidGap(.{ .forward_rx = true, .real_mbps = 10, .piggy = true });
    try testing.expect(sized.worst <= 20);
}

test "2gb-run2: a PC that forwards the mouse while it receives a job sends a HID report at least every 150 ms" {
    const worst = try hidGapWhileReceiving(10);
    try testing.expect(worst <= 150);
}

test "file job: other packets go between job packets; the job goes on with a grant and 0x84 for a long packet" {
    // (The simulator grants a SendCmd mid our own stream; the bridge does not (2gb-run2): the 0x50
    // now waits for the receiver's pause, see the 2gb-run2 test.)
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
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

/// Packets of `side` sent since index `from` of `sent()` (type, TxSeq), while the log has not wrapped.
fn sentSince(side: *const Side, from: usize, types: []u8, seqs: []u8) usize {
    var n: usize = 0;
    for (side.sent_types[from..side.n_sent], side.sent_seqs[from..side.n_sent]) |t, s| {
        if (n == types.len) break;
        types[n] = t;
        seqs[n] = s;
        n += 1;
    }
    return n;
}

// Replaces "packets the peer does not take are sent again with the same TxSeq" (our own resends,
// 3 at 1 s then every 5 s): user decision P1 (a) makes the sender app-exact, so a packet that is
// not taken is only sent again after the peer's 0x85 (S1), and then the backup goes first (S2).
test "file job (S1, S2): a packet not taken is not sent again on our own; 0x85 code 0 resends the backup (0x84 first, its TxSeq, dropped as a duplicate), then the failed one; code 1 on a 0x88 skips the file" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(1).timing.job_retry = 1000; // waits up to 40 s for the 0x85
    h.sess(0).timing.pace_ms = 0; // receiver pacing off: only this test's 0x85s
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 50 };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 6) h.runUntil(h.bridge.now + 1);
    // The receiver stops reading for a while: its buffer fills, the sender's packet fails.
    h.hosts[0].running = false;
    h.runUntil(h.bridge.now + 300);
    const j = &h.sess(1).job_out.?;
    try testing.expect(j.paused_since != null);
    const failed_seq = j.seq;
    const n0 = h.side(1).n_sent;
    const c0 = h.side(1).count(0, null);
    // No 0x85 comes: nothing is sent again (the receiver reads what it has meanwhile).
    h.hosts[0].running = true;
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.job_resends);
    try testing.expectEqual(c0, h.side(1).count(0, null));
    try testing.expectEqual(n0, h.side(1).n_sent);
    try testing.expectEqual(session.RequestState.pending, h.sess(1).job_req);
    // An app receiver's 0x85 code 0: the backup (the last packet taken) goes first with a new grant,
    // its 0x84 before it (0x2000 bytes) and its own TxSeq; then the failed packet on the open stream.
    const sc = h.side(1).count(3, null);
    h.side(1).deliver(packet.response(900, 0, j.stream));
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    var ty: [8]u8 = undefined;
    var sq: [8]u8 = undefined;
    const k = sentSince(h.side(1), n0, &ty, &sq);
    try testing.expect(k >= 3);
    try testing.expectEqualSlices(u8, &.{ 0x84, 0x88, 0x88 }, ty[0..3]);
    try testing.expectEqualSlices(u8, &.{ 0, failed_seq - 1, failed_seq }, sq[0..3]);
    // One SendCmd for the backup; the failed packet went on the stream it opened.
    try testing.expect(h.side(1).count(3, null) - sc <= 2);
    try testing.expectEqual(@as(u64, 2), h.sess(1).counters.job_resends);
    // The receiver dropped the backup as a duplicate; it got every packet once, in order.
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.job_dups);
    try testing.expectEqual(@as(usize, 54), rec.n);
    for (rec.seqs[0..rec.n], 1..) |s, i| try testing.expectEqual(@as(u8, @intCast(i)), s);
    try testing.expectEqual(@as(usize, 50 * job.chunk), rec.bytes);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    // Code 1 from an app receiver (Ignore policy) with a 0x88 as the backup: the rest of the file
    // is skipped (unchanged).
    var rec2 = JobRecorder{};
    h.sess(0).job_sink = rec2.sink();
    // S3: a sender polls only between packets more than the busy poll interval apart (back to
    // back it reads nothing until its stream stops, as the app); this injected 0x85 comes with no
    // type 5 before it, so the packets go 15 ms apart for the sender to see it.
    h.sess(1).timing.job_gap = 15;
    var job2 = FakeJob{ .chunks = 200 };
    try h.sess(1).requestJob(job2.source());
    while (rec2.n < 5) h.runUntil(h.bridge.now + 1);
    h.side(1).deliver(packet.response(900, 1, h.sess(1).job_out.?.stream));
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqual(@as(usize, 1), job2.skipped);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(u8, 0x07), rec2.types[rec2.n - 1]);
    // The receiver now drains the stream as it comes (R1), so more packets pass before the sender
    // reads the 0x85 than with the old poll-paced reads: far fewer than the 200 of the file.
    try testing.expect(job2.built < 60);
}

test "file job: the link drops mid-job: both sides end it" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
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
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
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
    // Type 2 or piggybacked on a GetState: the same pace.
    var tb: [64]u64 = undefined;
    const t = hidTimes(s, &tb);
    try testing.expectEqual(@as(usize, 8), t.len);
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

// Replaces "a packet the peer does not take is tried 3 times quickly, then every 5 rounds" (gate P3
// r2 W2-1): no own resends at all now (user decision P1 (a), S1).
test "file job (S1): without an 0x85 a packet not taken is never sent again; the job ends after job_tries x job_retry (40 s)" {
    // Long packets (an 0x84 before each grant) and 0x800 packets.
    for ([_]u32{ long_max - packet.data_offset, 16 }) |chunk| try s1Case(chunk);
}

fn s1Case(chunk: u32) !void {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(1).timing.job_retry = 1000; // the app's 40 x 1 s
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 30, .chunk = chunk };
    try h.sess(1).requestJob(job.source());
    while (rec.n < 4) h.runUntil(h.bridge.now + 1);
    // Every transmit fails from now on (grants still come).
    h.side(1).fail_type0 = 1000;
    var w: usize = 0;
    while (h.sess(1).job_out != null and h.sess(1).job_out.?.paused_since == null and w < 20_000) : (w += 1) h.runUntil(h.bridge.now + 1);
    try testing.expect(h.sess(1).job_out != null and h.sess(1).job_out.?.paused_since != null);
    const t0 = h.bridge.now;
    const tries = h.side(1).fail_type0;
    const c0 = h.side(1).count(0, null);
    const s0 = h.side(1).count(3, null);
    h.runUntil(t0 + 39_000);
    // Still waiting, and not one type 0 or SendCmd for the job since (0xC3s are the Master's).
    try testing.expectEqual(session.RequestState.pending, h.sess(1).job_req);
    try testing.expectEqual(tries, h.side(1).fail_type0);
    try testing.expectEqual(c0, h.side(1).count(0, null));
    try testing.expectEqual(s0, h.side(1).count(3, null));
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.job_resends);
    h.runUntil(t0 + 40_100);
    try testing.expectEqual(session.RequestState.failed, h.sess(1).job_req);
    try testing.expectEqual(@as(?anyerror, error.Timeout), h.sess(1).job_err);
    try testing.expect(bothConnected(h));
}

test "file job (gate P3 r2 W2-6, W2-8): a 0x44 with StreamId 0 is dropped (no abort, link stays); no 0x42 while we send" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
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
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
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
    h.sess(0).cancels[0] = .{ .stream = 9 };
    h.sess(0).n_cancels = 1;
    h.sess(0).job_refused = .{ 9, null };
    h.sess(0).detach();
    try testing.expect(h.sess(0).heldCancel() == null);
    try testing.expect(h.sess(0).job_refused[0] == null);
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
    // The reader takes a stream back to back (its reads wait for the next packet): a couple of
    // packets per step, so the test can act while the stream goes on.
    h.sess(0).timing.rx_rounds = 2;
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
    // One packet per step on the reading side (its reads wait for the next packet), so the test
    // sees the stream while it goes on.
    h.sess(1).timing.rx_rounds = 1;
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
    // One packet per step on the reading side (its reads wait for the next packet), so the test
    // sees the stream while it goes on.
    h.sess(1).timing.rx_rounds = 1;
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
    // One packet per step on the reading side (its reads wait for the next packet), so the test
    // sees the stream while it goes on.
    h.sess(1).timing.rx_rounds = 1;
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
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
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

// ---------------------------------------------------------------------------------------------
// filetest-1 wedge: receiver stream rules (R1..R4), sender resend rules (S1, S2), the bridge model
// ---------------------------------------------------------------------------------------------

test "bridge model (filetest-1): a SendCmd mid-way through a peer stream fails the peer's next type 0; a read of another length fails and leaves the packet; bit 4 can hide a stream's next packet" {
    const b = try testing.allocator.create(Bridge);
    defer testing.allocator.destroy(b);
    b.* = .{};
    b.grant_needs_peer = false;
    const s0 = &b.sides[0];
    const s1 = &b.sides[1];
    const T = transport.Transport(SimBus);
    var t0 = T{ .bus = try b.open(0), .ep_in = 0x81, .ep_out = 0x02 };
    var t1 = T{ .bus = try b.open(1), .ep_in = 0x81, .ep_out = 0x02 };
    var rx: [0x1000]u8 = undefined;
    var buf: [0x800]u8 = undefined;
    const chunk = [_]u8{0x41} ** 16;
    // Side 1 opens a stream: header, then a data packet without a new grant.
    try t1.sendCmd();
    try testing.expect((try t1.getState()).grantSend());
    try t1.transmitPacket(&packet.clipHeaderFormat(5, 48, 16, packet.clip_format_text));
    try testing.expectEqual(@as(usize, 0x800), try t0.receiveData(rx[0..0x800]));
    try testing.expect(s0.mid_chain);
    try t1.transmitPacket(packet.clipData(&buf, 5, 2, &chunk, 16)[0..0x800]);
    // Bit 4 hidden for the stream's next packet (an option), shown again once the stream ended.
    b.hide_chain_bit4 = true;
    try testing.expect(!(try t0.getState()).peerData());
    // A read of the wrong length: CSW 1, the packet stays.
    try testing.expectError(error.CommandFailed, t0.receiveData(rx[0..0x1000]));
    try testing.expectEqual(@as(usize, 1), s0.wrong_len_reads);
    try testing.expectEqual(@as(usize, 1), s0.inbox_len);
    try testing.expect(!s0.mid_chain);
    try testing.expect((try t0.getState()).peerData());
    try testing.expectEqual(@as(usize, 0x800), try t0.receiveData(rx[0..0x800]));
    try testing.expectEqual(@as(u8, 0x88), rx[0x0C]);
    try testing.expect(s0.mid_chain);
    try testing.expectEqual(@as(usize, 0), t0.recoveries);
    // Side 0 asks to transmit while side 1's stream goes on: side 1's next type 0 fails.
    try t0.sendCmd();
    try testing.expectEqual(@as(usize, 1), s0.mid_chain_send_cmds);
    try testing.expectError(error.CommandFailed, t1.transmitPacket(packet.clipData(&buf, 5, 3, &chunk, 0)[0..0x800]));
    try testing.expect(!s1.stream_open);
}

test "R1/R3 (filetest-1 wedge), receiver pacing off: a 300-packet job with the read loop limit hit again and again arrives byte-exact; the receiver sends nothing mid-stream, no packet is sent again without an 0x85, no 0xC3 right after a long last write" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    // The incident's conditions: the receiver (the Master: it sends 0xC3) leaves the stream every
    // 8 packets, bit 4 is not raised for the stream's next packet, the disk is slow (20 ms per
    // packet, 3.5 s for the last one: longer than the 3 s 0xC3 rule).
    h.sess(0).timing.rx_rounds = 8;
    // Receiver pacing off (pace_ms = 0): the behavior before R5 (it is tested on below).
    h.sess(0).timing.pace_ms = 0;
    h.bridge.hide_chain_bit4 = true;
    var rec = JobRecorder{ .bridge = h.bridge, .delay_ms = 20, .end_delay_ms = 3_500 };
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 300 };
    try h.sess(1).requestJob(job.source());
    var w: usize = 0;
    while (rec.data_seen < 50 and w < 60_000) : (w += 1) h.runUntil(h.bridge.now + 1);
    try testing.expect(rec.data_seen >= 50);
    // A crossing on the receiving PC mid-job waits for the stream to end.
    try h.sess(0).requestMouseCross(7, 7);
    var c3_at_end: usize = 0;
    var end_at: u64 = 0;
    var i: usize = 0;
    while (i < 200_000) : (i += 1) {
        h.runUntil(h.bridge.now + 1);
        if (h.sess(0).job_in != null) try testing.expectEqual(session.RequestState.pending, h.sess(0).cross_req);
        if (h.sess(0).job_in == null and h.sess(1).job_req != .pending) {
            end_at = h.bridge.now;
            c3_at_end = countType0(h.side(0), 0xC3);
            break;
        }
    }
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 300), rec.data_seen);
    try testing.expectEqual(@as(usize, 300 * job.chunk), rec.bytes);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    // The stream was left and taken up again many times, never with a GetState in between.
    try testing.expect(h.sess(0).counters.chain_resumes >= 30);
    // Nothing of the receiver went out mid-stream (no SendCmd, no type 0).
    try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_send_cmds);
    try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_type0);
    try testing.expectEqual(@as(usize, 0), h.side(0).wrong_len_reads);
    // ... and no GetState either: the next packet is read at once.
    try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_polls);
    // No pause (pacing off): no type 5, no 0x85 code 0.
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.pauses);
    try testing.expectEqual(@as(usize, 0), h.side(0).aborts);
    // The sender never had a packet refused, so nothing was sent again.
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.job_resends);
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.errors);
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.job_dups);
    // The end of the stream counts as traffic now, not when the last read loop began.
    h.runUntil(end_at + 2_500);
    try testing.expectEqual(c3_at_end, countType0(h.side(0), 0xC3));
    try testing.expect(h.side(0).n_log < h.side(0).log.len); // the command log did not overflow
    try testing.expectEqual(session.RequestState.sent, h.sess(0).cross_req);
    try testing.expect(bothConnected(h));
}

fn countType0(side: *const Side, ty: u8) usize {
    var n: usize = 0;
    for (side.commands()) |c| {
        if (c.op == 0 and c.detail == ty) n += 1;
    }
    return n;
}

fn dataPacket(stream: u32, seq: u8, next: u32) packet.Packet {
    var p = packet.dpAlive(stream);
    p[0x0C] = 0x88;
    p[0x0E] = packet.flag_sequenced | (if (next == 0) packet.flag_last else 0);
    p[0x0F] = seq;
    std.mem.writeInt(u32, p[4..8], next, .little);
    return p;
}

test "R1/R3: a stream left after rx_rounds is read on in the very next step without a GetState; a transmit asked for meanwhile waits for its end" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    h.runUntil(h.bridge.now + 500);
    const s = h.side(0);
    h.sess(0).timing.rx_rounds = 1;
    h.bridge.hide_chain_bit4 = true;
    // A four-packet stream waits; the next poll is due now and a 0x50 is asked for.
    s.deliver(streamHeader(0x800));
    s.deliver(dataPacket(7, 2, 0x800));
    s.deliver(dataPacket(7, 3, 0x800));
    s.deliver(dataPacket(7, 4, 0));
    h.sess(0).next_poll = h.bridge.now;
    try h.sess(0).requestMouseCross(1, 1);
    const n = s.n_log;
    h.runUntil(h.bridge.now + 200);
    const cmds = s.commands()[n..];
    var reads: [4]u64 = undefined;
    var nr: usize = 0;
    var first_c3: ?u64 = null;
    var last_read_i: usize = 0;
    for (cmds, 0..) |c, i| {
        if (c.op == 1 and nr < reads.len) {
            reads[nr] = c.t;
            nr += 1;
            last_read_i = i;
        }
        if (c.op == 3 and first_c3 == null) first_c3 = c.t;
    }
    try testing.expectEqual(@as(usize, 4), nr);
    // One packet per step, each the step right after the last (1 ms), no GetState in between.
    for (1..4) |k| try testing.expect(reads[k] - reads[k - 1] <= 1);
    var first_read_i: usize = 0;
    for (cmds, 0..) |c, i| if (c.op == 1) {
        first_read_i = i;
        break;
    };
    for (cmds[first_read_i..last_read_i]) |c| try testing.expect(c.op == 1);
    try testing.expectEqual(@as(usize, 0), s.mid_chain_send_cmds);
    try testing.expectEqual(@as(usize, 0), s.mid_chain_type0);
    // The 0x50 asked for went out after the stream (its SendCmd), and the link stayed.
    try testing.expect(first_c3 != null and first_c3.? >= reads[3]);
    try testing.expectEqual(@as(usize, 0), s.mid_chain_polls);
    _ = nextCross(h, 1);
    try testing.expectEqual(@as(u64, 3), h.sess(0).counters.chain_resumes);
    try testing.expect(bothConnected(h));
    // A transmit waiting for its grant when a stream begins: its SendCmd goes again only once the
    // stream ended (woken by the data, @0x187c7), not in the middle of it.
    h.hosts[1].running = false; // no grant comes: the peer is not polling
    h.runUntil(h.bridge.now + 300);
    try h.sess(0).requestMouseCross(3, 3);
    h.runUntil(h.bridge.now + 30);
    try testing.expect(h.sess(0).tx != null);
    s.deliver(streamHeader(0x800));
    s.deliver(dataPacket(7, 2, 0x800));
    s.deliver(dataPacket(7, 3, 0));
    h.sess(0).next_poll = h.bridge.now;
    const n2 = s.n_log;
    h.runUntil(h.bridge.now + 20);
    try testing.expectEqual(@as(usize, 0), s.mid_chain_send_cmds);
    var last_read: u64 = 0;
    var reads2: usize = 0;
    for (s.commands()[n2..]) |c| if (c.op == 1) {
        last_read = c.t;
        reads2 += 1;
    };
    try testing.expectEqual(@as(usize, 3), reads2);
    var send_after: ?u64 = null;
    for (s.commands()[n2..]) |c| if (c.op == 3 and c.t >= last_read) {
        send_after = c.t;
        break;
    };
    try testing.expect(send_after != null and send_after.? <= last_read + 1);
}

test "R2: a failed read ends the stream: the next read is 0x800, not the length the stream announced" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    const s = h.side(0);
    // The stream announces 0x1000, but an 0x800 packet (a 0x50) waits: that read fails.
    s.deliver(streamHeader(0x1000));
    s.deliver(packet.mouseCross(9, 100, 200));
    _ = nextCross(h, 0);
    const n = s.n_log;
    h.runUntil(h.bridge.now + 300);
    var lens: [8]u32 = undefined;
    var nl: usize = 0;
    for (s.commands()[n..]) |c| if (c.op == 1 and nl < lens.len) {
        lens[nl] = c.len;
        nl += 1;
    };
    try testing.expect(nl >= 3);
    try testing.expectEqualSlices(u32, &.{ 0x800, 0x1000, 0x800 }, lens[0..3]);
    try testing.expectEqual(@as(usize, 1), s.wrong_len_reads);
    const c = nextCross(h, 0) orelse return error.TestNoCross;
    try testing.expectEqual(@as(u16, 100), c.x);
    try testing.expect(h.sess(0).rx_chain == null);
    try testing.expect(bothConnected(h));
}

test "R4: a job packet behind the expected TxSeq is dropped and its stream followed; the 0x44 sent again is dropped; a gap cancels the job (type 5, 0x85 code 2)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.bridge.hide_chain_bit4 = true; // a dropped packet must not end the stream
    h.sess(0).timing.rx_rounds = 16; // the whole stream in one read loop
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(3_000, bothConnected));
    const s = h.side(0);
    const dname = FakeJob.dname;
    // 0x44 (TxSeq 1), the 0x44 again, 0x87 2, 0x87 2 again, 0x87 3, 0x07 4.
    s.deliver(packet.sendFiles(400, 0, 0));
    s.deliver(packet.sendFiles(400, 0, 0));
    s.deliver(packet.folderInfo(400, 2, &dname, false));
    s.deliver(packet.folderInfo(400, 2, &dname, false));
    s.deliver(packet.folderInfo(400, 3, &dname, false));
    s.deliver(packet.fileEnd(400, 4, .ok));
    _ = countEvents(h.sess(0), .job_end);
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(u64, 2), h.sess(0).counters.job_dups);
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.jobs_refused);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x87, 0x87, 0x07 }, rec.types[0..rec.n]);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, rec.seqs[0..rec.n]);
    try testing.expect(h.sess(0).job_in == null);
    try testing.expectEqual(@as(usize, 0), s.aborts);
    // TxSeq wraps 255 -> 1: 255 then 1 is no gap; a packet with TxSeq 255 after that is behind.
    var rec2 = JobRecorder{};
    h.sess(0).job_sink = rec2.sink();
    h.sess(0).paste_req = .idle;
    s.deliver(packet.sendFiles(401, 0, 0));
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(?u32, 401), h.sess(0).job_in);
    h.sess(0).job_rx_seq = 255;
    const pin = h.sess(0).counters.packets_in;
    s.deliver(packet.folderInfo(401, 255, &dname, false));
    s.deliver(packet.folderInfo(401, 1, &dname, false));
    s.deliver(packet.folderInfo(401, 255, &dname, false));
    // A gap: TxSeq 3 where 2 is expected; the rest of the stream is not delivered.
    s.deliver(packet.folderInfo(401, 3, &dname, false));
    s.deliver(packet.folderInfo(401, 4, &dname, false));
    _ = countEvents(h.sess(0), .job_end);
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqualSlices(u8, &.{ 1, 255, 1 }, rec2.seqs[0..rec2.n]);
    // The packet after the gap was not read: type 5 ended the stream there (it was dropped).
    try testing.expectEqual(pin + 4, h.sess(0).counters.packets_in);
    try testing.expectEqual(@as(usize, 0), s.inbox_len);
    try testing.expectEqual(@as(u64, 3), h.sess(0).counters.job_dups);
    var why: ?anyerror = null;
    while (h.sess(0).nextEvent()) |e| switch (e) {
        .job_end => |j| why = j.err,
        else => {},
    };
    try testing.expectEqual(@as(?anyerror, error.PacketsMissing), why);
    try testing.expect(h.sess(0).job_in == null);
    try testing.expectEqual(@as(usize, 1), s.aborts);
    try testing.expect(std.mem.indexOfScalar(u8, s.sent(), 0x85) != null);
    try testing.expect(bothConnected(h));
}

test "S2: an 0x85 code 0 with nothing failed resends only the backup (a new grant), which the receiver drops; the job goes on byte-exact" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    // More than the busy poll interval apart: the sender polls between its packets (S3: back to
    // back it would read the injected 0x85 only after its stream ended). The job then streams for
    // more than 400 ms: receiver pacing off, only this test's 0x85.
    h.sess(1).timing.job_gap = 25;
    h.sess(0).timing.pace_ms = 0;
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 40 };
    try h.sess(1).requestJob(job.source());
    var w: usize = 0;
    while (rec.data_seen < 10 and w < 20_000) : (w += 1) h.runUntil(h.bridge.now + 1);
    const j = &h.sess(1).job_out.?;
    try testing.expect(j.paused_since == null);
    const n0 = h.side(1).n_sent;
    const backup_seq = h.sess(1).job_backup.?[0x0F];
    h.side(1).deliver(packet.response(900, 0, j.stream));
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(u64, 1), h.sess(1).counters.job_resends);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.job_dups);
    try testing.expectEqual(@as(usize, 40), rec.data_seen);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    // On the wire: an 0x84, then a packet with a TxSeq already used (the backup).
    var ty: [128]u8 = undefined;
    var sq: [128]u8 = undefined;
    const k = sentSince(h.side(1), n0, &ty, &sq);
    const a = std.mem.indexOfScalar(u8, ty[0..k], 0x84) orelse return error.TestNo84;
    try testing.expect(sq[a + 1] <= backup_seq + 1);
}

test "S2: code 1 with a backup that is no 0x88 resends like code 0 (no skip); a packet not taken in 3 rounds ends the job; the backup keeps its TxSeq" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(1).timing.job_retry = 1000;
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    // The first 0x88 is not taken: the backup is the 0x86 (TxSeq 3).
    h.side(1).fail_type0_type = 0x88;
    h.side(1).fail_type0 = 1;
    var job = FakeJob{ .chunks = 5 };
    try h.sess(1).requestJob(job.source());
    var w: usize = 0;
    while ((h.sess(1).job_out == null or h.sess(1).job_out.?.paused_since == null) and w < 20_000) : (w += 1) h.runUntil(h.bridge.now + 1);
    try testing.expect(h.sess(1).job_out != null);
    h.side(1).fail_type0_type = 0;
    const n0 = h.side(1).n_sent;
    h.side(1).deliver(packet.response(900, 1, h.sess(1).job_out.?.stream));
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 0), job.skipped);
    try testing.expectEqual(@as(usize, 5), rec.data_seen);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    var ty: [16]u8 = undefined;
    var sq: [16]u8 = undefined;
    const k = sentSince(h.side(1), n0, &ty, &sq);
    try testing.expect(k >= 2);
    // The 0x86 again (TxSeq 3, an 0x800 packet: no 0x84), then the 0x88 with TxSeq 4 on the
    // stream the 0x86 opened (no 0x84 either).
    try testing.expectEqualSlices(u8, &.{ 0x86, 0x88 }, ty[0..2]);
    try testing.expectEqualSlices(u8, &.{ 3, 4 }, sq[0..2]);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.job_dups);
    // Every 0x88 fails: code 0 twice resends the backup and the packet; the third failure ends it.
    var rec2 = JobRecorder{};
    h.sess(0).job_sink = rec2.sink();
    h.side(1).fail_type0_type = 0x88;
    h.side(1).fail_type0 = 100;
    var job2 = FakeJob{ .chunks = 5 };
    try h.sess(1).requestJob(job2.source());
    var round: usize = 0;
    w = 0;
    while (h.sess(1).job_out != null and h.sess(1).job_out.?.paused_since == null and w < 20_000) : (w += 1) h.runUntil(h.bridge.now + 1);
    while (round < 2 and h.sess(1).job_out != null) : (round += 1) {
        const p = h.sess(1).job_out.?.paused_since.?;
        h.side(1).deliver(packet.response(900, 0, h.sess(1).job_out.?.stream));
        // Until the packet failed again (a new pause) or the job ended.
        w = 0;
        while (h.sess(1).job_out) |jo| : (w += 1) {
            if (jo.paused_since) |q| if (q != p) break;
            if (w > 20_000) return error.TestNoFailure;
            h.runUntil(h.bridge.now + 1);
        }
    }
    try testing.expectEqual(session.RequestState.failed, h.sess(1).job_req);
    try testing.expectEqual(@as(?anyerror, error.Timeout), h.sess(1).job_err);
    try testing.expectEqual(@as(usize, 100 - 3), h.side(1).fail_type0);
    try testing.expect(bothConnected(h));
}

test "S1: a job packet the gate refuses ends the job at once (no wait, nothing sent again)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 5, .corrupt_step = 1 };
    try h.sess(1).requestJob(job.source());
    h.runUntil(h.bridge.now + 200);
    try testing.expectEqual(session.RequestState.failed, h.sess(1).job_req);
    try testing.expectEqual(@as(?anyerror, error.PacketNotAllowed), h.sess(1).job_err);
    try testing.expectEqual(@as(u64, 1), h.sess(1).counters.refused);
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.job_resends);
    try testing.expectEqual(@as(usize, 2), job.built);
}

test "T1 (session): a second Bulk-Only reset within 10 s is skipped, counted and logged; one after 10 s goes out" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    h.side(0).fail_next = error.Timeout;
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(usize, 1), h.side(0).resets);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.bot_resets);
    h.runUntil(h.bridge.now + 5_000);
    h.side(0).fail_next = error.Timeout;
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(usize, 1), h.side(0).resets);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.resets_skipped);
    h.runUntil(h.bridge.now + 5_000);
    h.side(0).fail_next = error.Timeout;
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(usize, 2), h.side(0).resets);
    try testing.expectEqual(@as(u64, 2), h.sess(0).counters.bot_resets);
}

// ---------------------------------------------------------------------------------------------
// Gate P3 r6 G6-M1: test gaps (each pins a mutation that survived the gate) and I2
// ---------------------------------------------------------------------------------------------

/// A job on a linked pair whose `fail_after`+1-th 0x88 is not taken: waits until the sender paused.
fn pausedJob(h: *Harness, rec: *JobRecorder, job: *FakeJob, fail_after: usize) !void {
    h.sess(1).timing.job_retry = 1000; // waits up to 40 s for the 0x85
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    h.side(1).fail_type0_type = 0x88;
    h.side(1).fail_type0 = 1;
    h.side(1).fail_type0_after = fail_after;
    try h.sess(1).requestJob(job.source());
    var w: usize = 0;
    while ((h.sess(1).job_out == null or h.sess(1).job_out.?.paused_since == null) and w < 20_000) : (w += 1) h.runUntil(h.bridge.now + 1);
    const j = h.sess(1).job_out orelse return error.TestJobEnded;
    try testing.expect(j.paused_since != null);
    try testing.expectEqual(@as(usize, 0), h.side(1).fail_type0);
}

test "S1 (G6-M1 S-code1b): a data packet not taken, then 0x85 code 1 with a 0x88 as the backup: the file is skipped, nothing is sent again (app @0x18db3..0x18dbb)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    var job = FakeJob{ .chunks = 5 };
    // The third 0x88 fails: the backup is the second one.
    try pausedJob(h, &rec, &job, 2);
    try testing.expectEqual(@as(u8, 0x88), h.sess(1).job_backup.?[0x0C]);
    const n0 = h.side(1).n_sent;
    h.side(1).deliver(packet.response(900, 1, h.sess(1).job_out.?.stream));
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 1), job.skipped);
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.job_resends);
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.job_dups);
    // After the 0x85: no 0x88 (neither the backup nor the failed packet), only the 0x07.
    var ty: [8]u8 = undefined;
    var sq: [8]u8 = undefined;
    const k = sentSince(h.side(1), n0, &ty, &sq);
    try testing.expect(std.mem.indexOfScalar(u8, ty[0..k], 0x88) == null);
    try testing.expect(std.mem.indexOfScalar(u8, ty[0..k], 0x07) != null);
    try testing.expectEqual(@as(usize, 2), rec.data_seen);
    try testing.expectEqual(@as(u8, 0x07), rec.types[rec.n - 1]);
    try testing.expect(bothConnected(h));
}

test "S2 (G6-M1 S-tries): the backup is tried 3 times (app @0x18dc3..0x18dde): two failed transmits of it, the third goes, then the failed packet" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    var job = FakeJob{ .chunks = 5 };
    try pausedJob(h, &rec, &job, 1);
    const failed_seq = h.sess(1).job_out.?.seq;
    const n0 = h.side(1).n_sent;
    // The backup (a long 0x88) fails twice more.
    h.side(1).fail_type0 = 2;
    h.side(1).deliver(packet.response(900, 0, h.sess(1).job_out.?.stream));
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(@as(usize, 0), h.side(1).fail_type0);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    // Taken: three 0x84 (one per try), the backup with its TxSeq, then the failed packet.
    var ty: [16]u8 = undefined;
    var sq: [16]u8 = undefined;
    const k = sentSince(h.side(1), n0, &ty, &sq);
    try testing.expect(k >= 5);
    try testing.expectEqualSlices(u8, &.{ 0x84, 0x84, 0x84, 0x88, 0x88 }, ty[0..5]);
    try testing.expectEqualSlices(u8, &.{ failed_seq - 1, failed_seq }, sq[3..5]);
    try testing.expectEqual(@as(u64, 2), h.sess(1).counters.job_resends);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.job_dups);
    try testing.expectEqual(@as(usize, 5), rec.data_seen);
    try testing.expectEqual(@as(usize, 0), rec.bad);
}

test "S2 (G6-M1 S-cancelresend): a cancel between the 0x85 code 0 and its grant: neither the backup nor the failed packet goes out, only the cancelled one" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    var job = FakeJob{ .chunks = 20 };
    try pausedJob(h, &rec, &job, 1);
    const failed_seq = h.sess(1).job_out.?.seq;
    const n0 = h.side(1).n_sent;
    h.side(1).deliver(packet.response(900, 0, h.sess(1).job_out.?.stream));
    // Until the 0x85 is read: the backup's SendCmd waits for its grant.
    var w: usize = 0;
    while (w < 5_000) : (w += 1) {
        h.runUntil(h.bridge.now + 1);
        if (h.sess(1).job_out) |jo| if (jo.resend_backup > 0) break;
    }
    try testing.expect(h.sess(1).job_out.?.resend_backup > 0);
    try testing.expect(h.sess(1).tx != null and h.sess(1).tx.?.kind == .job);
    try testing.expectEqual(n0, h.side(1).n_sent);
    h.sess(1).cancelJob();
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(@as(?anyerror, error.Canceled), h.sess(1).job_err);
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.job_resends);
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.job_dups);
    // One 0x88 after the cancel: the cancelled packet, with the TxSeq the failed one had.
    var ty: [16]u8 = undefined;
    var sq: [16]u8 = undefined;
    const k = sentSince(h.side(1), n0, &ty, &sq);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, ty[0..k], &.{0x88}));
    const i = std.mem.indexOfScalar(u8, ty[0..k], 0x88).?;
    try testing.expectEqual(failed_seq, sq[i]);
    // The receiver got it as the last packet of the job, in sequence.
    try testing.expectEqual(@as(u8, 0x88), rec.types[rec.n - 1]);
    try testing.expectEqual(failed_seq, rec.seqs[rec.n - 1]);
    try testing.expect(h.sess(0).job_in == null);
}

test "C (G6-M1 C-loopabort): a job cancelled inside the read loop gets its type 5 at once: no GetState and no SendCmd of ours between the cancel and the type 5" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.bridge.hide_chain_bit4 = true;
    h.sess(0).timing.rx_rounds = 1; // one packet per step
    // A slow disk: a GetState would be due by the third packet.
    var rec = JobRecorder{ .bridge = h.bridge, .delay_ms = 20 };
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(3_000, bothConnected));
    h.runUntil(h.bridge.now + 500);
    const s = h.side(0);
    const dname = FakeJob.dname;
    // 0x44 (1), 0x87 (2), then a gap (4): the job is cancelled while its stream goes on.
    s.deliver(packet.sendFiles(400, 0, 0));
    s.deliver(packet.folderInfo(400, 2, &dname, false));
    s.deliver(packet.folderInfo(400, 4, &dname, false));
    s.deliver(packet.folderInfo(400, 5, &dname, false));
    s.deliver(packet.fileEnd(400, 6, .ok));
    // A transmit of ours waits for the end of the stream.
    try h.sess(0).requestMouseCross(1, 1);
    h.sess(0).next_poll = h.bridge.now;
    const n = s.n_log;
    h.runUntil(h.bridge.now + 500);
    const cmds = s.commands()[n..];
    var reads: usize = 0;
    var gap_read: ?usize = null;
    for (cmds, 0..) |c, i| if (c.op == 1) {
        reads += 1;
        if (reads == 3) {
            gap_read = i;
            break;
        }
    };
    const g = gap_read orelse return error.TestNoGapRead;
    // The very next command is the type 5.
    try testing.expect(g + 1 < cmds.len);
    try testing.expectEqual(@as(u8, 5), cmds[g + 1].op);
    try testing.expectEqual(@as(usize, 0), s.mid_chain_polls);
    try testing.expectEqual(@as(usize, 0), s.mid_chain_send_cmds);
    try testing.expectEqual(@as(usize, 1), s.aborts);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x87 }, rec.types[0..rec.n]);
    // Then the 0x85 code 2 and the 0x50 that waited.
    try testing.expect(std.mem.indexOfScalar(u8, s.sent(), 0x85) != null);
    try testing.expectEqual(session.RequestState.sent, h.sess(0).cross_req);
    try testing.expect(bothConnected(h));
}

test "R4 (G6-M1 R4-second44): a 0x44 with the expected TxSeq on the running job cancels it (type 5, 0x85 code 2)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.bridge.hide_chain_bit4 = true;
    h.sess(0).timing.rx_rounds = 16;
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(3_000, bothConnected));
    const s = h.side(0);
    const dname = FakeJob.dname;
    var again = packet.sendFiles(400, 0, 0);
    again[0x0F] = 3; // not a resend (that would be TxSeq 1): a second job on the same stream
    s.deliver(packet.sendFiles(400, 0, 0));
    s.deliver(packet.folderInfo(400, 2, &dname, false));
    s.deliver(again);
    s.deliver(packet.folderInfo(400, 4, &dname, false));
    s.deliver(packet.fileEnd(400, 5, .ok));
    _ = countEvents(h.sess(0), .job_end);
    h.runUntil(h.bridge.now + 500);
    var why: ?anyerror = null;
    while (h.sess(0).nextEvent()) |e| switch (e) {
        .job_end => |j| why = j.err,
        else => {},
    };
    try testing.expectEqual(@as(?anyerror, error.PeerError), why);
    try testing.expect(h.sess(0).job_in == null);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x87 }, rec.types[0..rec.n]);
    try testing.expectEqual(@as(usize, 1), s.aborts);
    try testing.expect(std.mem.indexOfScalar(u8, s.sent(), 0x85) != null);
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.job_dups);
    try testing.expect(bothConnected(h));
}

test "paste (G6-M1 P-relink2): a queued 0x42 waits at most 6 s for the link; after 13 s without a link and a relink no 0x42 goes out" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    const n42 = std.mem.count(u8, h.side(0).sent(), &.{0x42});
    // The other PC stops: no grant (and so no link) for 13 s. The 0x42's SendCmd times out after
    // 4 s (the link drops); the 6 s relink limit starts then and is checked between DpConnect
    // attempts (each waits up to 4 s for its grant): the paste fails by about 12.2 s. (The
    // daemon's own 10 s paste timeout ends it earlier; tested in daemon.zig.)
    h.hosts[1].running = false;
    h.runUntil(h.bridge.now + 300);
    try h.sess(0).requestPaste();
    h.runUntil(h.bridge.now + 13_000);
    try testing.expect(!h.sess(0).connected);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).paste_req);
    try testing.expectEqual(@as(?anyerror, error.NotLinked), h.sess(0).paste_err);
    h.hosts[1].running = true;
    try testing.expect(h.runFor(10_000, bothConnected));
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqual(n42, std.mem.count(u8, h.side(0).sent(), &.{0x42}));
}

test "paste (gate P3 r6 I2): a 0x42 cancelled while its SendCmd waits for the grant is not sent; the request is closed with FlushCmdReq" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(5_000, bothConnected));
    const n42 = std.mem.count(u8, h.side(0).sent(), &.{0x42});
    h.hosts[1].running = false; // no grant for now
    h.runUntil(h.bridge.now + 300);
    try h.sess(0).requestPaste();
    h.runUntil(h.bridge.now + 50);
    try testing.expect(h.sess(0).tx != null and h.sess(0).tx.?.kind == .paste_files);
    const fl = h.sess(0).counters.flushes;
    h.sess(0).cancelPaste();
    h.hosts[1].running = true;
    h.runUntil(h.bridge.now + 500);
    try testing.expectEqual(n42, std.mem.count(u8, h.side(0).sent(), &.{0x42}));
    try testing.expect(h.sess(0).tx == null);
    try testing.expect(h.sess(0).counters.flushes > fl);
    try testing.expectEqual(session.RequestState.failed, h.sess(0).paste_req);
    try testing.expect(bothConnected(h));
}

// ---------------------------------------------------------------------------------------------
// Receiver pacing (R5, user decision (a)): type 5 + 0x85 code 0 about every 0.4 s of a job
// ---------------------------------------------------------------------------------------------

/// What one pause looked like on the wire.
const PauseSeen = struct {
    /// Times of the receiver's type 5 and its 0x85 code 0.
    t5: u64,
    t85: u64,
    /// The sender's type 0 that failed after the type 5, and the two job packets after it: the
    /// backup (its TxSeq) and the one that failed (TxSeq + 1).
    failed_seq: u8,
    failed_type: u8,
    backup_seq: u8,
    next_seq: u8,
    /// Last 0x88 TxSeq the sender got through before the type 5.
    before_seq: u8,
};

/// Walk both command logs: every type 5 of side `rx` (from index `from[rx]`) with what followed.
fn pausesSeen(h: *Harness, rx: u1, from: [2]usize, out: []PauseSeen) !usize {
    const r = h.side(rx).commands()[from[rx]..];
    const s = h.side(rx ^ 1).commands()[from[rx ^ 1]..];
    var n: usize = 0;
    for (r, 0..) |c, ri| {
        if (c.op != 5) continue;
        var p = PauseSeen{ .t5 = c.t, .t85 = 0, .failed_seq = 0, .failed_type = 0, .backup_seq = 0, .next_seq = 0, .before_seq = 0 };
        // The receiver's next type 0 that passed is the 0x85 code 0.
        for (r[ri + 1 ..]) |d| if (d.op == 0 and !d.failed) {
            if (d.detail != 0x85 or d.code != 0) return error.TestNoCode0AfterType5;
            p.t85 = d.t;
            break;
        };
        if (p.t85 == 0) return error.TestNoCode0;
        // The sender: its last 0x88 that passed before the type 5, the first type 0 that failed at
        // or after it, then the job packets that passed after that failure.
        var si: usize = 0;
        while (si < s.len and s[si].t <= c.t) : (si += 1) {
            if (s[si].op == 0 and !s[si].failed and s[si].detail == 0x88) p.before_seq = s[si].seq;
        }
        // Back up over commands of the same millisecond (the failure is caused by the type 5).
        while (si > 0 and s[si - 1].t == c.t) si -= 1;
        while (si < s.len and !(s[si].op == 0 and s[si].failed)) : (si += 1) {}
        if (si == s.len) return error.TestNoFailedType0;
        if (s[si].t < p.t5) return error.TestFailureBeforeType5;
        p.failed_seq = s[si].seq;
        p.failed_type = s[si].detail;
        var k: usize = 0;
        for (s[si + 1 ..]) |d| {
            if (d.op != 0 or d.failed or d.detail == 0x84) continue;
            if (d.t < p.t85) return error.TestResentBeforeCode0;
            if (k == 0) p.backup_seq = d.seq else p.next_seq = d.seq;
            k += 1;
            if (k == 2) break;
        }
        if (k < 2) return error.TestNoResend;
        if (n == out.len) return error.TestTooManyPauses;
        out[n] = p;
        n += 1;
    }
    return n;
}

fn runJob(h: *Harness, limit: usize) void {
    var i: usize = 0;
    while ((h.sess(1).job_req == .pending or h.sess(0).job_in != null) and i < limit) : (i += 1) h.runUntil(h.bridge.now + 1);
}

test "R5 receiver pacing: a 300-packet job arrives byte-exact; the receiver pauses about every 400 ms of streaming (type 5, then 0x85 code 0); each pause brings the backup (dropped as a duplicate) and the failed packet; nothing else of ours mid-stream" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(1).timing.job_retry = 1000; // the app sender waits up to 40 x 1 s for the 0x85
    // A disk taking 10 ms per packet: the job streams for about 3.5 s.
    var rec = JobRecorder{ .bridge = h.bridge, .delay_ms = 10 };
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    // On by default, 400 ms (the app's limit).
    try testing.expect(h.sess(0).settings.receiver_pacing);
    try testing.expectEqual(@as(u64, 400), h.sess(0).timing.pace_ms);
    const from = [2]usize{ h.side(0).n_log, h.side(1).n_log };
    var job = FakeJob{ .chunks = 300 };
    try h.sess(1).requestJob(job.source());
    const t0 = h.bridge.now;
    runJob(h, 100_000);
    const t1 = h.bridge.now;
    // Complete and byte-exact: every packet once, in order (the recorder checks each 0x88's bytes
    // against its place in the file, so a lost or doubled packet shows as `bad`).
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 300), rec.data_seen);
    try testing.expectEqual(@as(usize, 300 * job.chunk), rec.bytes);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    try testing.expectEqual(@as(u64, 303), h.sess(0).counters.job_packets_in); // + the 0x44
    try testing.expect(h.sess(0).job_in == null);
    // Pauses about every 400 ms of job time.
    const c = h.sess(0).counters;
    var seen: [64]PauseSeen = undefined;
    const n = try pausesSeen(h, 0, from, &seen);
    // 3.3 s of streaming: 7 pauses, one per 400 ms of streaming plus the pause itself (~40 ms).
    try testing.expect(n >= 6);
    try testing.expectEqual(c.pauses, n);
    try testing.expectEqual(c.pauses, c.code0_sent);
    try testing.expectEqual(c.pauses, h.side(0).aborts);
    try testing.expect(n >= (t1 - t0) / 500 and n <= (t1 - t0) / 400);
    // The first pause more than 400 ms after the 0x44 (CommandStartTime), then every 400 ms after
    // the stream came back (the first 0x88 taken after a pause sets it again).
    try testing.expect(seen[0].t5 - t0 > 400);
    for (seen[0..n], 0..) |p, k| {
        if (k > 0) {
            const gap = p.t5 - seen[k - 1].t5;
            try testing.expect(gap > 400 and gap <= 500);
        }
        // The 0x85 code 0 right after the type 5 (one grant).
        try testing.expect(p.t85 > p.t5 and p.t85 - p.t5 <= 50);
        // The sender's next packet failed; after the code 0 the backup (the last packet taken,
        // its own TxSeq) and then the failed packet went out.
        try testing.expectEqual(session.nextSeq(p.before_seq), p.failed_seq);
        try testing.expectEqual(@as(u8, 0x88), p.failed_type); // paused only before a 0x88
        try testing.expectEqual(p.before_seq, p.backup_seq);
        try testing.expectEqual(p.failed_seq, p.next_seq);
    }
    // Every backup was a duplicate here (the type 5 always came before the sender's next packet),
    // dropped by TxSeq; the sender sent two packets again per pause and nothing else again.
    try testing.expectEqual(c.pauses, c.job_dups);
    try testing.expectEqual(2 * c.pauses, h.sess(1).counters.job_resends);
    // Nothing of the receiver mid-stream except the type 5s, each of which ended the stream.
    try testing.expectEqual(c.pauses, h.side(0).mid_chain_aborts);
    try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_send_cmds);
    try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_type0);
    try testing.expectEqual(@as(usize, 0), h.side(0).wrong_len_reads);
    try testing.expectEqual(@as(u64, 0), c.refused);
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.refused);
    try testing.expect(h.side(0).n_log < h.side(0).log.len and h.side(1).n_log < h.side(1).log.len);
    try testing.expect(bothConnected(h));
}

test "R5 + writer ring (G8-P4): a full writer ring pauses before the next 0x88 (type 5, then only the 0x85 code 0); the code 0 waits until the ring is half free again; ReceiverPacing=0 never pauses for it" {
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    for (0..2) |mode| {
        const h = try rateHarness(.{ .receiver_pacing = mode == 0 }, .{}, jb);
        defer h.destroy();
        h.sess(0).timing.rx_rounds = 16;
        try testing.expect(h.runFor(3_000, bothConnected));
        const s = h.side(0);
        const S0 = h.sess(0);
        var rec = JobRecorder{};
        try scriptedJob(h, &rec, 700);
        // The ring is full once the first 0x88 is in it.
        rec.ring = true;
        rec.ring_full_after = 1;
        rec.ring_draining = true;
        S0.job_sink = rec.sink();
        S0.pace_start = h.bridge.now + 10_000; // no timer pause
        const from = s.n_log;
        s.deliver(packet.fileInfo(700, 2, 48, FakeJob.times, &FakeJob.fname, 0x800, false));
        s.deliver(jobData16(700, 3, 0, 0x800));
        s.deliver(jobData16(700, 4, 1, 0x800));
        s.deliver(jobData16(700, 5, 2, 0x800));
        s.deliver(packet.fileEnd(700, 6, .ok));
        S0.next_poll = h.bridge.now;
        h.runUntil(h.bridge.now + 500);
        if (mode == 1) {
            // Pacing off: nothing pauses; all three 0x88 are taken (the daemon's push waits for
            // the writer then).
            try testing.expectEqual(@as(usize, 3), rec.data_seen);
            try testing.expectEqual(@as(u64, 0), S0.counters.pauses);
            try testing.expectEqual(@as(usize, 0), s.aborts);
            continue;
        }
        // Paused before the second 0x88; the code 0 waits while the ring drains (500 ms here).
        try testing.expectEqual(@as(usize, 1), rec.data_seen);
        try testing.expectEqual(@as(u64, 1), S0.counters.backlog_pauses);
        try testing.expectEqual(@as(u64, 1), S0.counters.pauses);
        try testing.expectEqual(@as(u64, 0), S0.counters.rate_pauses);
        try testing.expectEqual(@as(usize, 1), s.aborts);
        try testing.expectEqual(@as(u64, 0), S0.counters.code0_sent);
        try testing.expect(S0.pace_resume != null);
        // Half free: the code 0 goes out (and nothing else of ours since the pause).
        rec.ring_full_after = null;
        rec.ring_draining = false;
        h.runUntil(h.bridge.now + 300);
        try testing.expectEqual(@as(u64, 1), S0.counters.code0_sent);
        var type0: usize = 0;
        for (s.commands()[from..]) |cm| if (cm.op == 0 and !cm.failed) {
            type0 += 1;
            try testing.expect(cm.detail == 0x85 and cm.code == 0);
        };
        try testing.expectEqual(@as(usize, 1), type0);
        try testing.expectEqual(@as(u64, 0), S0.counters.refused);
    }
}

test "R5 receiver pacing off (ReceiverPacing=0 or pace_ms 0): the same job, no type 5, no 0x85 code 0, nothing sent again" {
    for (0..2) |mode| {
        const h = try Harness.create(testing.allocator, .{ .{ .receiver_pacing = mode != 0 }, .{} });
        defer h.destroy();
        const jb = try testing.allocator.alloc(u8, 4 * long_max);
        defer testing.allocator.free(jb);
        jobRig(h, jb);
        if (mode != 0) h.sess(0).timing.pace_ms = 0;
        var rec = JobRecorder{ .bridge = h.bridge, .delay_ms = 10 };
        h.sess(0).job_sink = rec.sink();
        try testing.expect(h.runFor(5_000, bothConnected));
        var job = FakeJob{ .chunks = 300 };
        try h.sess(1).requestJob(job.source());
        const t0 = h.bridge.now;
        runJob(h, 100_000);
        try testing.expect(h.bridge.now - t0 > 3_000);
        try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
        try testing.expectEqual(@as(usize, 300), rec.data_seen);
        try testing.expectEqual(@as(usize, 0), rec.bad);
        try testing.expectEqual(@as(u64, 0), h.sess(0).counters.pauses);
        try testing.expectEqual(@as(u64, 0), h.sess(0).counters.code0_sent);
        try testing.expectEqual(@as(usize, 0), h.side(0).aborts);
        for (h.side(0).commands()) |cm| try testing.expect(!(cm.op == 0 and cm.detail == 0x85 and cm.code == 0));
        try testing.expectEqual(@as(u64, 0), h.sess(0).counters.job_dups);
        try testing.expectEqual(@as(u64, 0), h.sess(1).counters.job_resends);
        try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_send_cmds);
    }
}

test "R5: the pause comes only before a 0x88 (not before 0x87, 0x86, 0x07); a packet our type 5 dropped comes back as the backup and is taken (no gap)" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(0).timing.rx_rounds = 16;
    // Each packet takes 250 ms to write: past 400 ms at the second 0x87 already.
    var rec = JobRecorder{ .bridge = h.bridge, .delay_ms = 250 };
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(3_000, bothConnected));
    const s = h.side(0);
    const dname = FakeJob.dname;
    const fname = FakeJob.fname;
    var chunk: [16]u8 = undefined;
    for (&chunk, 0..) |*b, i| b.* = @truncate(3 * 31 + i); // what the recorder expects of data 0
    var dbuf: [0x800]u8 = undefined;
    // An app sender's job: 0x44, 0x87, 0x87, 0x86 (16 bytes), 0x88, (0x07 later).
    s.deliver(packet.sendFiles(500, 16, 1));
    s.deliver(packet.folderInfo(500, 2, &dname, false));
    s.deliver(packet.folderInfo(500, 3, &dname, false));
    s.deliver(packet.fileInfo(500, 4, 16, FakeJob.times, &fname, 0x800, false));
    const d = packet.fileData(&dbuf, 500, 5, &chunk, 0x800, false);
    var data: packet.Packet = undefined;
    @memcpy(&data, d[0..0x800]);
    s.deliver(data);
    const n0 = s.n_log;
    h.runUntil(h.bridge.now + 1_500);
    // One pause, after the 0x86 (not after the second 0x87, though 500 ms had passed there): the
    // type 5 dropped the 0x88 waiting in the bridge; then the 0x85 code 0 to stream 500.
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.pauses);
    try testing.expectEqual(@as(usize, 1), s.aborts);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x87, 0x87, 0x86 }, rec.types[0..rec.n]);
    try testing.expectEqual(@as(usize, 0), s.inbox_len);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.code0_sent);
    var code0: ?packet.Packet = null;
    for (s.commands()[n0..]) |c| if (c.op == 0 and c.detail == 0x85) {
        code0 = s.last_sent;
    };
    const r = packet.parseResponse(&(code0 orelse return error.TestNoCode0)).?;
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqual(@as(u32, 500), r.target);
    // The sender resends its backup (the 0x88 the type 5 dropped, TxSeq 5), then the 0x07: the
    // backup is taken, not a duplicate; the job completes.
    _ = countEvents(h.sess(0), .job_end);
    s.deliver(data);
    s.deliver(packet.fileEnd(500, 6, .ok));
    h.runUntil(h.bridge.now + 1_000);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x87, 0x87, 0x86, 0x88, 0x07 }, rec.types[0..rec.n]);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.job_dups);
    var why: ?anyerror = error.TestNoEnd;
    while (h.sess(0).nextEvent()) |e| switch (e) {
        .job_end => |j| why = j.err,
        else => {},
    };
    try testing.expectEqual(@as(?anyerror, null), why);
    // No further pause: after the pause CommandStartTime was cleared, and no 0x88 was left.
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.pauses);
    try testing.expect(bothConnected(h));
}

test "R5: a 0x50 and a clipboard text asked for on the receiving PC mid-job go out in a pause (before the 0x85 code 0), not at the end of the job; nothing mid-stream" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(1).timing.job_retry = 1000;
    const cb = try testing.allocator.alloc(u8, long_max);
    defer testing.allocator.free(cb);
    h.sess(0).clip_buf = cb;
    var clip = ClipRecorder{};
    h.sess(1).clip_sink = clip.sink();
    var rec = JobRecorder{ .bridge = h.bridge, .delay_ms = 10 };
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 200 };
    try h.sess(1).requestJob(job.source());
    var w: usize = 0;
    while (rec.data_seen < 10 and w < 20_000) : (w += 1) h.runUntil(h.bridge.now + 1);
    try testing.expect(h.sess(0).rx_chain != null); // mid-stream
    const pauses0 = h.sess(0).counters.pauses;
    try h.sess(0).requestMouseCross(11, 22);
    var text: [0x3000]u8 = undefined;
    for (&text, 0..) |*b, i| b.* = @truncate(i * 5 + 3);
    text[text.len - 2] = 0;
    text[text.len - 1] = 0;
    try h.sess(0).requestClipboard(&text);
    var cross_done_in_job = false;
    var clip_done_in_job = false;
    w = 0;
    while ((h.sess(1).job_req == .pending or h.sess(0).job_in != null) and w < 100_000) : (w += 1) {
        h.runUntil(h.bridge.now + 1);
        if (h.sess(0).cross_req == .sent and h.sess(0).job_in != null) cross_done_in_job = true;
        if (h.sess(0).clip_req == .sent and h.sess(0).job_in != null) clip_done_in_job = true;
    }
    try testing.expect(cross_done_in_job and clip_done_in_job);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 200), rec.data_seen);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    // The peer got both.
    const c = nextCross(h, 1) orelse return error.TestNoCross;
    try testing.expectEqual(@as(u16, 11), c.x);
    try testing.expectEqualSlices(u8, &text, clip.data[0..clip.len]);
    // On the wire: after a type 5 of the receiver and before its 0x85 code 0.
    var last5: ?u64 = null;
    var last85: ?u64 = null;
    var in_pause = [2]bool{ false, false };
    for (h.side(0).commands()) |cm| {
        if (cm.op == 5) last5 = cm.t;
        if (cm.op == 0 and !cm.failed and cm.detail == 0x85 and cm.code == 0) last85 = cm.t;
        if (cm.op == 0 and !cm.failed and (cm.detail == 0x50 or cm.detail == 0x41)) {
            const p = last5 != null and (last85 == null or last85.? < last5.?);
            in_pause[@intFromBool(cm.detail == 0x41)] = p;
        }
    }
    try testing.expect(in_pause[0] and in_pause[1]);
    try testing.expect(h.sess(0).counters.pauses > pauses0);
    try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_send_cmds);
    try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_type0);
    try testing.expect(bothConnected(h));
}

test "R5: a cancel during a pause sends no second type 5 and no 0x85 code 0, only the code 2; a failed type 5 ends the job with no 0x85 at all" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{ .bridge = h.bridge, .delay_ms = 10 };
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 200 };
    try h.sess(1).requestJob(job.source());
    var w: usize = 0;
    while (h.sess(0).pace_resume == null and w < 20_000) : (w += 1) h.runUntil(h.bridge.now + 1);
    try testing.expect(h.sess(0).pace_resume != null); // paused, code 0 not out yet
    try testing.expectEqual(@as(usize, 1), h.side(0).aborts);
    h.sess(0).cancelIncoming();
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(@as(usize, 1), h.side(0).aborts);
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.code0_sent);
    var codes = [_]usize{0} ** 5;
    for (h.side(0).commands()) |cm| if (cm.op == 0 and !cm.failed and cm.detail == 0x85 and cm.code < 5) {
        codes[cm.code] += 1;
    };
    try testing.expectEqual(@as(usize, 0), codes[0]);
    try testing.expectEqual(@as(usize, 1), codes[2]);
    try testing.expectEqual(@as(?anyerror, error.PeerCanceled), h.sess(1).job_err);
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.refused);
    try testing.expect(bothConnected(h));
    // A type 5 the bridge fails: the job ends here with that error, no 0x85 goes out; the stream is
    // followed to its end and dropped.
    var rec2 = JobRecorder{ .bridge = h.bridge, .delay_ms = 10 };
    h.sess(0).job_sink = rec2.sink();
    h.side(0).fail_abort = 1;
    const n0 = h.side(0).n_log;
    const dropped0 = h.sess(0).counters.dropped;
    var job2 = FakeJob{ .chunks = 100 };
    _ = countEvents(h.sess(0), .job_end);
    try h.sess(1).requestJob(job2.source());
    runJob(h, 100_000);
    try testing.expectEqual(@as(usize, 0), h.side(0).fail_abort);
    var why: ?anyerror = error.TestNoEnd;
    while (h.sess(0).nextEvent()) |e| switch (e) {
        .job_end => |j| why = j.err,
        else => {},
    };
    try testing.expectEqual(@as(?anyerror, error.CommandFailed), why);
    for (h.side(0).commands()[n0..]) |cm| try testing.expect(!(cm.op == 0 and cm.detail == 0x85 and cm.code != 4));
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.code0_sent);
    try testing.expect(rec2.data_seen < 100);
    try testing.expectEqual(@as(usize, 0), h.side(0).wrong_len_reads);
    // G7-M1 S-norefuse: the rest of the stream is consumed as a refused job's, not dropped as strays.
    try testing.expectEqual(dropped0, h.sess(0).counters.dropped);
    try testing.expect(bothConnected(h));
}

/// An 0x800 job data packet with 16 bytes in `JobRecorder`'s pattern for data packet `index`.
fn jobData16(stream: u32, seq: u8, index: u32, next: u32) packet.Packet {
    var chunk: [16]u8 = undefined;
    for (&chunk, 0..) |*b, i| b.* = @truncate((3 + index) * 31 + i);
    var buf: [0x800]u8 = undefined;
    const d = packet.fileData(&buf, stream, seq, &chunk, next, false);
    var p: packet.Packet = undefined;
    @memcpy(&p, d[0..0x800]);
    return p;
}

/// Accept a job `stream` from a scripted peer (its 0x44 read and taken).
fn scriptedJob(h: *Harness, rec: *JobRecorder, stream: u32) !void {
    rec.* = .{ .bridge = h.bridge };
    h.sess(0).job_sink = rec.sink();
    h.side(0).deliver(packet.sendFiles(stream, 32, 1));
    h.runUntil(h.bridge.now + 300);
    if (h.sess(0).job_in != stream) return error.TestJobNotAccepted;
}

test "R5: CommandStartTime: more than 400 ms pauses, exactly 400 does not; a duplicate 0x44 does not restart it; the check also runs when a stream left after rx_rounds is taken up (nothing read after the type 5); a stale pause sends nothing" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(0).timing.rx_rounds = 16;
    try testing.expect(h.runFor(3_000, bothConnected));
    const s = h.side(0);
    const S0 = h.sess(0);
    const fname = FakeJob.fname;
    var rec = JobRecorder{};
    // Exactly 400 ms at both checks (before each 0x88): no pause.
    try scriptedJob(h, &rec, 500);
    s.deliver(packet.fileInfo(500, 2, 32, FakeJob.times, &fname, 0x800, false));
    s.deliver(jobData16(500, 3, 0, 0x800));
    s.deliver(jobData16(500, 4, 1, 0x800));
    s.deliver(packet.fileEnd(500, 5, .ok));
    S0.pace_start = h.bridge.now - 400;
    S0.next_poll = h.bridge.now;
    h.runUntil(h.bridge.now + 1);
    try testing.expectEqual(@as(u64, 0), S0.counters.pauses);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x86, 0x88, 0x88, 0x07 }, rec.types[0..rec.n]);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    // 401 ms: a pause before the 0x88; the type 5 dropped it, the backup brings it back.
    try scriptedJob(h, &rec, 501);
    s.deliver(packet.fileInfo(501, 2, 16, FakeJob.times, &fname, 0x800, false));
    s.deliver(jobData16(501, 3, 0, 0x800));
    S0.pace_start = h.bridge.now - 401;
    S0.next_poll = h.bridge.now;
    h.runUntil(h.bridge.now + 1);
    try testing.expectEqual(@as(u64, 1), S0.counters.pauses);
    try testing.expect(S0.pace_start == null);
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(u64, 1), S0.counters.code0_sent);
    s.deliver(jobData16(501, 3, 0, 0x800));
    s.deliver(packet.fileEnd(501, 4, .ok));
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x86, 0x88, 0x07 }, rec.types[0..rec.n]);
    try testing.expect(S0.job_in == null);
    // A duplicate 0x44 (an app sender's backup) does not restart CommandStartTime: 300 ms + the
    // 0x86's 150 ms of writing is past 400.
    try scriptedJob(h, &rec, 502);
    rec.delay_ms = 150;
    s.deliver(packet.sendFiles(502, 32, 1));
    s.deliver(packet.fileInfo(502, 2, 16, FakeJob.times, &fname, 0x800, false));
    s.deliver(jobData16(502, 3, 0, 0x800));
    S0.pace_start = h.bridge.now - 300;
    S0.next_poll = h.bridge.now;
    h.runUntil(h.bridge.now + 1);
    try testing.expectEqual(@as(u64, 1), S0.counters.job_dups);
    try testing.expectEqual(@as(u64, 2), S0.counters.pauses);
    h.runUntil(h.bridge.now + 300);
    s.deliver(jobData16(502, 3, 0, 0x800));
    s.deliver(packet.fileEnd(502, 4, .ok));
    h.runUntil(h.bridge.now + 300);
    try testing.expect(S0.job_in == null);
    try testing.expectEqual(@as(u64, 2), S0.counters.code0_sent);
    // One packet per step: the stream is left after the 0x86 and taken up 200 ms later; the check
    // runs before that read, the type 5 goes out, and nothing more is read until the 0x85 code 0.
    S0.timing.rx_rounds = 1;
    try scriptedJob(h, &rec, 503);
    s.deliver(packet.fileInfo(503, 2, 16, FakeJob.times, &fname, 0x800, false));
    s.deliver(jobData16(503, 3, 0, 0x800));
    S0.pace_start = h.bridge.now - 300;
    S0.next_poll = h.bridge.now;
    h.runUntil(h.bridge.now + 1);
    try testing.expectEqual(@as(?u32, 0x800), S0.rx_chain);
    try testing.expectEqual(@as(u64, 2), S0.counters.pauses);
    const n0 = s.n_log;
    const fr = s.failed_reads;
    h.bridge.setTime(h.bridge.now + 200);
    h.runUntil(h.bridge.now + 300);
    try testing.expectEqual(@as(u64, 3), S0.counters.pauses);
    try testing.expectEqual(@as(u64, 3), S0.counters.code0_sent);
    try testing.expectEqual(fr, s.failed_reads);
    var after5 = false;
    for (s.commands()[n0..]) |c| {
        if (c.op == 5) after5 = true;
        if (c.op == 0 and c.detail == 0x85 and c.code == 0) break;
        if (after5) try testing.expect(c.op != 1);
    }
    try testing.expect(after5);
    s.deliver(jobData16(503, 3, 0, 0x800));
    s.deliver(packet.fileEnd(503, 4, .ok));
    h.runUntil(h.bridge.now + 300);
    try testing.expect(S0.job_in == null);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    // A pause left over for a job that is gone: no SendCmd, no 0x85.
    const sc = s.count(3, null);
    S0.pace_resume = 777;
    h.runUntil(h.bridge.now + 300);
    try testing.expect(S0.pace_resume == null);
    try testing.expectEqual(sc, s.count(3, null));
    try testing.expectEqual(@as(u64, 3), S0.counters.code0_sent);
    try testing.expectEqual(@as(u64, 0), S0.counters.refused);
    try testing.expect(bothConnected(h));
}

test "G7-T2: a key held on the other PC whose release meets an owed reset goes up within about 0.5 s, not 10 s; nothing held: no early reset" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false; // ForceConnected
    h.runUntil(1_000);
    const Lines = struct {
        early: usize = 0,
        fn f(ctx: ?*anyopaque, _: logging.Level, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.indexOf(u8, msg, "Bulk-Only reset recovery sent to the bridge (owed early, for a key release") != null) self.early += 1;
        }
    };
    var lines = Lines{};
    h.sess(0).logger = .{ .ctx = &lines, .func = Lines.f };
    const s = h.side(0);
    // T0: one HID error -> a reset (nothing held).
    var buf: [8]protocol.HidReport = undefined;
    try h.sess(0).requestHid(try protocol.mouseMove(10, 0, 0, 0, &buf));
    s.fail_hid = 1;
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(usize, 1), s.resets);
    // T0 + 1 s: crossed, a key held; the next report fails: the reset is owed (skipped).
    h.runUntil(h.bridge.now + 1_000);
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    ts.out.keyEvent(30, true);
    h.runUntil(h.bridge.now + 30);
    try testing.expect(h.sess(0).hid_held.key);
    ts.out.keyEvent(48, true);
    s.fail_hid = 1;
    const t_fail = h.bridge.now;
    while (h.sess(0).hid_held.key and h.bridge.now < t_fail + 12_000) h.runUntil(h.bridge.now + 1);
    try testing.expect(!h.sess(0).hid_held.key);
    try testing.expect(h.bridge.now - t_fail <= 700); // not the 10 s rate limit
    try testing.expectEqualSlices(u8, &protocol.keyReport(0, 0), &lastHid(s));
    try testing.expectEqual(@as(usize, 2), s.resets);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.early_resets);
    try testing.expectEqual(@as(usize, 1), lines.early); // logged (I4)
    // Nothing held: a new owed reset waits the full 10 s (no early reset).
    h.runUntil(h.bridge.now + 200);
    try h.sess(0).requestHid(try protocol.mouseMove(10, 0, 0, 0, &buf));
    s.fail_hid = 1;
    const t2 = h.bridge.now;
    while (s.resets == 2 and h.bridge.now < t2 + 15_000) h.runUntil(h.bridge.now + 1);
    try testing.expect(h.bridge.now - t2 >= 9_000);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.early_resets);
}

/// Records the command type of each CBW and whether a bus reset came just before it.
const CbwAfterReset = struct {
    side: *const Side,
    seen_resets: usize = 0,
    /// Command types of the first CBW after each reset.
    after: [64]u8 = undefined,
    n: usize = 0,
    fn f(ctx: *anyopaque, ev: transport.Trace.Event) void {
        const self: *CbwAfterReset = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .cbw => |c| if (self.side.resets != self.seen_resets) {
                self.seen_resets = self.side.resets;
                if (self.n < self.after.len) self.after[self.n] = c[15 + 2];
                self.n += 1;
            },
            else => {},
        }
    }
};

test "G8-T1: a wedged bridge with a key held gets at most one reset per 10 s (no early-reset storm); the early reset goes with the release" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    const s = h.side(0);
    var buf: [8]protocol.HidReport = undefined;
    try h.sess(0).requestHid(try protocol.mouseMove(10, 0, 0, 0, &buf));
    s.fail_hid = 1;
    h.runUntil(h.bridge.now + 100);
    h.runUntil(h.bridge.now + 1_000);
    var ts = TestStream{};
    try h.sess(0).attachStream(ts.src());
    ts.out.keyEvent(30, true);
    h.runUntil(h.bridge.now + 30);
    try testing.expect(h.sess(0).hid_held.key);
    var rec = CbwAfterReset{ .side = s, .seen_resets = s.resets };
    h.sess(0).t.?.trace = .{ .ctx = &rec, .func = CbwAfterReset.f };
    ts.out.keyEvent(48, true);
    // Wedged: every HID command and every other transfer fails from now on.
    s.fail_hid = 1_000_000;
    const t0 = h.bridge.now;
    const r0 = s.resets;
    var early_at: ?usize = null;
    while (h.bridge.now < t0 + 60_000) {
        s.fail_next = error.Timeout;
        h.runUntil(h.bridge.now + 1);
        if (early_at == null and h.sess(0).counters.early_resets > 0) early_at = rec.n;
    }
    try testing.expect(s.resets - r0 <= 7);
    try testing.expect(h.sess(0).counters.early_resets >= 1);
    // The first CBW after the early reset was the type-2 release.
    try testing.expect(early_at != null and early_at.? >= 1);
    try testing.expectEqual(@as(u8, 2), rec.after[early_at.? - 1]);
}

test "owed reset wait (gate P3 r7 G7-M1 S-pendlog): one log line, no error counted, during the whole wait" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    h.hosts[1].running = false;
    h.runUntil(1_000);
    const Count = struct {
        n_wait: usize = 0,
        fn f(ctx: ?*anyopaque, _: logging.Level, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.indexOf(u8, msg, "waiting for the owed") != null) self.n_wait += 1;
        }
    };
    var c = Count{};
    h.sess(0).logger = .{ .ctx = &c, .func = Count.f };
    const s = h.side(0);
    var buf: [8]protocol.HidReport = undefined;
    try h.sess(0).requestHid(try protocol.mouseMove(10, 0, 0, 0, &buf));
    s.fail_hid = 1;
    h.runUntil(h.bridge.now + 500); // reset
    try h.sess(0).requestHid(try protocol.mouseMove(10, 0, 0, 0, &buf));
    s.fail_hid = 1;
    h.runUntil(h.bridge.now + 50); // owed
    const errs = h.sess(0).counters.errors;
    h.runUntil(h.bridge.now + 5_000); // polls keep meeting the owed reset
    try testing.expect(h.sess(0).counters.recovery_waits > 10);
    try testing.expectEqual(@as(usize, 1), c.n_wait);
    try testing.expectEqual(errs, h.sess(0).counters.errors);
}

test "R5 (gate P3 r7 G7-M1 S-grantjob): the job ends while the 0x85 code 0 waits for its grant: no code 0 goes out" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(0).timing.rx_rounds = 16;
    var rec = JobRecorder{ .bridge = h.bridge, .delay_ms = 250 };
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(3_000, bothConnected));
    // From here the peer is scripted and does not poll: no grant for side 0 until we allow it.
    h.hosts[1].running = false;
    h.bridge.grant_needs_peer = true;
    h.bridge.peer_active_ms = 0;
    const s = h.side(0);
    const dname = FakeJob.dname;
    const fname = FakeJob.fname;
    var chunk: [16]u8 = undefined;
    for (&chunk, 0..) |*b, i| b.* = @truncate(3 * 31 + i);
    var dbuf: [0x800]u8 = undefined;
    s.deliver(packet.sendFiles(600, 16, 1));
    s.deliver(packet.folderInfo(600, 2, &dname, false));
    s.deliver(packet.folderInfo(600, 3, &dname, false));
    s.deliver(packet.fileInfo(600, 4, 16, FakeJob.times, &fname, 0x800, false));
    const d = packet.fileData(&dbuf, 600, 5, &chunk, 0x800, false);
    var data: packet.Packet = undefined;
    @memcpy(&data, d[0..0x800]);
    s.deliver(data);
    h.runUntil(h.bridge.now + 1_500);
    try testing.expectEqual(@as(u64, 1), h.sess(0).counters.pauses);
    try testing.expect(h.sess(0).tx != null); // the code 0's SendCmd waits for its grant
    // The sender gives up (its cancelled last packet) before the grant.
    var cancel = packet.fileEnd(600, 6, .ok);
    cancel[0x0E] = 0x03;
    s.deliver(cancel);
    h.runUntil(h.bridge.now + 300);
    try testing.expect(h.sess(0).job_in == null);
    const n0 = s.n_log;
    h.bridge.grant_needs_peer = false;
    h.runUntil(h.bridge.now + 1_000);
    for (s.commands()[n0..]) |cm| try testing.expect(!(cm.op == 0 and cm.detail == 0x85 and cm.code == 0));
    try testing.expectEqual(@as(u64, 0), h.sess(0).counters.code0_sent);
}

test "R5 (gate P3 r7 I3): a code 0 allowed by a type 5 does not survive a link drop" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    try testing.expect(h.runFor(3_000, bothConnected));
    h.sess(0).t.?.resume_armed = true; // a type 5 passed; its 0x85 not sent yet
    h.sess(1).beginStop();
    h.runUntil(h.bridge.now + 500);
    try testing.expect(!h.sess(0).connected);
    try testing.expect(!h.sess(0).t.?.resume_armed);
}

// ---- FileRateLimit and S3 (docs/files.md "Throttling") ----------------------------------------

const RateRun = struct {
    ms: u64,
    hash: u64,
    n: usize,
    bytes: usize,
    bad: usize,
    data_seen: usize,
    rx: session.Counters,
    tx: session.Counters,
    from: [2]usize,
    /// The sender's GetStates during the job, and its other commands (op, packet type, TxSeq,
    /// code) hashed in order.
    tx_polls: usize,
    tx_wire: u64,
};

/// Link up, then side 1 sends a FakeJob of `chunks` 0x88s (8168 bytes each) to side 0; until it
/// has arrived. `delay_ms`: the receiver's disk per packet.
fn rateRun(h: *Harness, chunks: u32, delay_ms: u64) !RateRun {
    var rec = JobRecorder{ .bridge = h.bridge, .delay_ms = delay_ms };
    h.sess(0).job_sink = rec.sink();
    defer h.sess(0).job_sink = null;
    if (!h.runFor(5_000, bothConnected)) return error.TestNotLinked;
    const from = [2]usize{ h.side(0).n_log, h.side(1).n_log };
    var job = FakeJob{ .chunks = chunks };
    try h.sess(1).requestJob(job.source());
    const t0 = h.bridge.now;
    runJob(h, 400_000);
    if (h.sess(1).job_req != .sent or h.sess(0).job_in != null) return error.TestJobNotDone;
    const t1 = h.bridge.now;
    var polls: usize = 0;
    var wire = std.hash.Wyhash.init(0);
    for (h.side(1).commands()[from[1]..]) |c| {
        if (c.op == 4) {
            polls += 1;
            continue;
        }
        wire.update(&.{ c.op, c.detail, c.seq, c.code, @intFromBool(c.failed) });
    }
    return .{ .ms = t1 - t0, .hash = rec.hash.final(), .n = rec.n, .bytes = rec.bytes, .bad = rec.bad, .data_seen = rec.data_seen, .rx = h.sess(0).counters, .tx = h.sess(1).counters, .from = from, .tx_polls = polls, .tx_wire = wire.final() };
}

fn rateHarness(rx: session.Settings, tx: session.Settings, jb: []u8) !*Harness {
    const h = try Harness.create(testing.allocator, .{ rx, tx });
    jobRig(h, jb);
    h.sess(1).timing.job_retry = 1000;
    return h;
}

fn expectAbout(want_ms: u64, got_ms: u64) !void {
    if (got_ms * 100 < want_ms * 85 or got_ms * 100 > want_ms * 115) {
        std.debug.print("took {d} ms, expected {d} ms +-15%\n", .{ got_ms, want_ms });
        return error.TestNotWithin15Percent;
    }
}

const rate_chunks: u32 = 500;
const rate_bytes: u64 = @as(u64, rate_chunks) * (long_max - packet.data_offset);

test "FileRateLimit (send side): a job limited to L MB/s takes size / L (within 15%); data packets wait whole, never split; the receiver gets the same bytes as unlimited" {
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    // Unlimited: the simulated link runs at about 8 MB/s.
    const hu = try rateHarness(.{}, .{}, jb);
    defer hu.destroy();
    const u = try rateRun(hu, rate_chunks, 0);
    try testing.expectEqual(@as(u64, 0), u.tx.rate_waits);
    // Limited to 2 MB/s on the sending side (the receiver as is: pacing on, no limit).
    const hl = try rateHarness(.{}, .{ .file_rate_mbps = 2 }, jb);
    defer hl.destroy();
    const l = try rateRun(hl, rate_chunks, 0);
    const want = rate_bytes * 1000 / (2 * throttle_mb);
    try expectAbout(want, l.ms);
    try testing.expect(u.ms * 2 < want); // the limit is what slowed it down
    try testing.expect(l.tx.rate_waits > 0);
    // Every packet arrived once, byte for byte the same as the unlimited run.
    try testing.expectEqual(@as(usize, rate_chunks), l.data_seen);
    try testing.expectEqual(@as(usize, 0), l.bad);
    try testing.expectEqual(u.n, l.n);
    try testing.expectEqual(u.hash, l.hash);
    try testing.expectEqual(rate_bytes, l.bytes);
    // Nothing on the wire but job packets (and the receiver's pauses): no extra packet shapes.
    try testing.expectEqual(@as(u64, 0), l.tx.refused);
    try testing.expectEqual(@as(u64, 0), l.rx.rate_pauses);
    try testing.expectEqual(l.rx.pauses, l.rx.code0_sent);
    // Both PCs at the same limit (ours on both sides, at the default): the sender keeps to it, so
    // the receiver never pauses it for the rate (only its 400 ms timer), and the time is the same.
    const hb = try rateHarness(.{ .file_rate_mbps = 2 }, .{ .file_rate_mbps = 2 }, jb);
    defer hb.destroy();
    const b = try rateRun(hb, rate_chunks, 0);
    try expectAbout(want, b.ms);
    try testing.expectEqual(@as(u64, 0), b.rx.rate_pauses);
    try testing.expect(b.rx.pauses <= b.ms / 400);
    try testing.expectEqual(u.hash, b.hash);
}

test "FileRateLimit (receive side): data running ahead of L MB/s pauses the sender with type 5 + 0x85 code 0 only; the job takes size / L (within 15%); ReceiverPacing=0 leaves the receive side unlimited" {
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    const hu = try rateHarness(.{}, .{}, jb);
    defer hu.destroy();
    const u = try rateRun(hu, rate_chunks, 0);
    const h = try rateHarness(.{ .file_rate_mbps = 2 }, .{}, jb);
    defer h.destroy();
    const r = try rateRun(h, rate_chunks, 0);
    const want = rate_bytes * 1000 / (2 * throttle_mb);
    try expectAbout(want, r.ms);
    try testing.expectEqual(@as(usize, rate_chunks), r.data_seen);
    try testing.expectEqual(@as(usize, 0), r.bad);
    try testing.expectEqual(u.hash, r.hash);
    // The bucket paused it: one pause per 200..400 kB of data (the receive bucket holds 200 ms
    // worth, 400 kB; it resumes half full and fills on while the sender comes back), no timer
    // pauses in between.
    try testing.expect(r.rx.rate_pauses >= rate_bytes / 400_000);
    try testing.expect(r.rx.rate_pauses <= rate_bytes / 200_000);
    try testing.expectEqual(r.rx.pauses, r.rx.rate_pauses);
    // Every pause is a type 5 followed by an 0x85 code 0 (nothing else of ours mid-stream), and the
    // sender's packet not taken comes back after the code 0 (backup first).
    var seen: [128]PauseSeen = undefined;
    const n = try pausesSeen(h, 0, r.from, &seen);
    try testing.expectEqual(r.rx.pauses, n);
    try testing.expectEqual(r.rx.pauses, r.rx.code0_sent);
    try testing.expectEqual(r.rx.pauses, h.side(0).aborts);
    try testing.expectEqual(r.rx.pauses, h.side(0).mid_chain_aborts);
    try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_send_cmds);
    try testing.expectEqual(@as(usize, 0), h.side(0).mid_chain_type0);
    // The code 0 waits until the bucket is half full again: about 100 ms after it ran dry, plus
    // the grant (a pause without the limit sends it within a grant, about 10 ms).
    for (seen[0..n]) |p| {
        try testing.expect(p.t85 - p.t5 >= 95);
        try testing.expect(p.t85 - p.t5 <= 150);
        try testing.expectEqual(p.failed_seq, p.next_seq);
    }
    // Every type 0 of the receiver during the job: its 0x85s (code 0 per pause, code 4 for the end).
    for (h.side(0).commands()[r.from[0]..]) |c| if (c.op == 0 and !c.failed) {
        try testing.expectEqual(@as(u8, 0x85), c.detail);
        try testing.expect(c.code == 0 or c.code == 4);
    };
    // ReceiverPacing=0: no app-shaped way to slow the sender, so no limit on this side.
    const hp = try rateHarness(.{ .file_rate_mbps = 2, .receiver_pacing = false }, .{}, jb);
    defer hp.destroy();
    const p = try rateRun(hp, rate_chunks, 0);
    try testing.expect(p.ms * 2 < want);
    try testing.expectEqual(@as(u64, 0), p.rx.pauses);
    try testing.expectEqual(@as(usize, 0), hp.side(0).aborts);
    try testing.expectEqual(u.hash, p.hash);
}

test "FileRateLimit: a limit above what the link does changes nothing on the wire (same commands, same time, no waits, no pauses)" {
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    const hu = try rateHarness(.{}, .{}, jb);
    defer hu.destroy();
    const u = try rateRun(hu, 200, 0);
    const hl = try rateHarness(.{ .file_rate_mbps = 10000 }, .{ .file_rate_mbps = 10000 }, jb);
    defer hl.destroy();
    const l = try rateRun(hl, 200, 0);
    try testing.expectEqual(u.ms, l.ms);
    try testing.expectEqual(u.tx_wire, l.tx_wire);
    try testing.expectEqual(u.tx_polls, l.tx_polls);
    try testing.expectEqual(u.hash, l.hash);
    try testing.expectEqual(@as(u64, 0), l.tx.rate_waits);
    try testing.expectEqual(@as(u64, 0), l.rx.rate_pauses);
    try testing.expectEqual(u.rx.pauses, l.rx.pauses);
}

test "S3: no GetState between the packets of our active job stream (a 300-packet send polls far less); everything else on the wire stays the same; polling resumes after the stream" {
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    for ([_]u64{ 0, 400 }) |pace| {
        var runs: [2]RateRun = undefined;
        for (0..2) |k| {
            const h = try rateHarness(.{}, .{}, jb);
            defer h.destroy();
            h.sess(0).timing.pace_ms = pace;
            h.sess(1).timing.poll_during_own_stream = k == 0;
            runs[k] = try rateRun(h, 300, if (pace == 0) 1 else 3);
            // Polling goes on after the job.
            const g0 = h.side(1).count(4, null);
            h.runUntil(h.bridge.now + 200);
            try testing.expect(h.side(1).count(4, null) >= g0 + 9);
        }
        const before = runs[0];
        const s3 = runs[1];
        try testing.expectEqual(@as(u64, 0), before.tx.polls_skipped);
        try testing.expect(s3.tx.polls_skipped > 0);
        try testing.expectEqual(before.hash, s3.hash);
        try testing.expectEqual(@as(usize, 0), s3.bad);
        if (pace == 0) {
            // Without pauses the stream never stops: no GetState during it at all, and the same
            // commands otherwise, at the same times.
            try testing.expect(before.tx_polls >= 15);
            try testing.expect(s3.tx_polls <= 2);
            try testing.expectEqual(before.tx_wire, s3.tx_wire);
            try testing.expectEqual(before.ms, s3.ms);
        } else {
            // With the receiver's pauses, it polls while paused only (the 0x85 comes that way).
            try testing.expect(s3.tx_polls * 3 < before.tx_polls);
            try testing.expect(s3.rx.pauses > 0);
            try testing.expectEqual(s3.rx.pauses, s3.rx.code0_sent);
        }
    }
}

test "FileRateLimit + S3: a short wait for the bucket inside the active stream sleeps until the next packet (no busy loop, no poll); a new limit applies to the running job at once" {
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    // 8168 bytes at 2 MB/s: about 4 ms per packet, less than the busy poll interval.
    const h = try rateHarness(.{}, .{ .file_rate_mbps = 2 }, jb);
    defer h.destroy();
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var job = FakeJob{ .chunks = 2000 };
    try h.sess(1).requestJob(job.source());
    // Past the bucket's first 200 kB: the packets now wait for it.
    var i: usize = 0;
    while (rec.data_seen < 60 and i < 100_000) : (i += 1) h.runUntil(h.bridge.now + 1);
    var checked: usize = 0;
    i = 0;
    while (checked < 20 and i < 10_000) : (i += 1) {
        h.runUntil(h.bridge.now + 1);
        const s = h.sess(1);
        const j = s.job_out orelse break;
        const now = h.bridge.now;
        if (!j.active or j.paused_since != null or s.tx != null or s.job_next_at <= now + 1) continue;
        const g0 = h.side(1).count(4, null);
        const w = s.step(now);
        // Woken for the packet, not at once, and no GetState meanwhile.
        try testing.expectEqual(s.job_next_at, w);
        try testing.expectEqual(g0, h.side(1).count(4, null));
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 20), checked);
    // Unlimited from now on: the rest goes at the link's speed (about 1 packet per ms, not 4 ms).
    const left = 2000 - rec.data_seen;
    var st = h.sess(1).settings;
    st.file_rate_mbps = 0;
    h.sess(1).applySettings(st);
    const t0 = h.bridge.now;
    runJob(h, 400_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    try testing.expect(h.bridge.now - t0 < left * 2);
}

test "FileRateLimit (G8-P1, G8-P2, G9-P2, I-P1c): the code 0 goes out when the bucket is ready, not at the next cap; a cancel during that wait does not leave the loop spinning; another stream's cancel waits for the code 0 (which keeps its time); both held cancels go out, the older first" {
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    for ([_]u8{ 0, 1, 2, 3 }) |variant| {
        const cancel = variant == 1;
        const h = try rateHarness(.{ .file_rate_mbps = 1 }, .{}, jb);
        defer h.destroy();
        h.sess(0).timing.rx_rounds = 16;
        try testing.expect(h.runFor(3_000, bothConnected));
        const s = h.side(0);
        const S0 = h.sess(0);
        var rec = JobRecorder{};
        try scriptedJob(h, &rec, 700);
        s.deliver(packet.fileInfo(700, 2, 48, FakeJob.times, &FakeJob.fname, 0x800, false));
        s.deliver(jobData16(700, 3, 0, 0x800));
        s.deliver(jobData16(700, 4, 1, 0x800));
        s.deliver(packet.fileEnd(700, 5, .ok));
        // A bucket well below zero: a rate pause now, then the code 0 waits for the refill.
        S0.rx_bucket.tokens = -237_000; // a wait that is not a multiple of the 100 ms cap
        S0.rx_bucket.last = h.bridge.now;
        S0.pace_start = h.bridge.now + 10_000; // no timer pause
        S0.next_poll = h.bridge.now;
        const n0 = s.commands().len;
        while (S0.pace_resume_at == null and h.bridge.now < 3_000 + 5_000) h.runUntil(h.bridge.now + 1);
        try testing.expectEqual(@as(u64, 1), S0.counters.rate_pauses);
        const at = S0.pace_resume_at orelse return error.TestNoRateWait;
        try testing.expect(at > h.bridge.now + 50);
        if (variant == 3) {
            // G9-P2: another stream's 0x44 is refused during the wait (its code 2 held), then the
            // paused job itself is canceled: both code 2 go out, the older (800) first; the paused
            // job's without a type 5 and no code 0.
            s.deliver(packet.sendFiles(800, 32, 1));
            while (S0.heldCancel() == null and h.bridge.now < at) h.runUntil(h.bridge.now + 1);
            try testing.expectEqual(@as(?u32, 800), S0.heldCancel());
            const aborts = s.aborts;
            S0.cancelIncoming();
            var targets: [4]u32 = undefined;
            var n2: usize = 0;
            var seen: usize = 0;
            const until = h.bridge.now + 1_000;
            while (h.bridge.now < until) {
                h.runUntil(h.bridge.now + 1);
                var c2: usize = 0;
                for (s.commands()[n0..]) |c| if (c.op == 0 and !c.failed and c.detail == 0x85 and c.code == 2) {
                    c2 += 1;
                };
                if (c2 > seen and n2 < targets.len) {
                    targets[n2] = std.mem.readInt(u32, s.last_sent[0x10..0x14], .little);
                    n2 += 1;
                }
                seen = c2;
            }
            try testing.expectEqual(@as(usize, 2), n2);
            try testing.expectEqual(@as(u32, 800), targets[0]);
            try testing.expectEqual(@as(u32, 700), targets[1]);
            try testing.expectEqual(aborts, s.aborts);
            try testing.expectEqual(@as(u64, 0), S0.counters.code0_sent);
            try testing.expectEqual(@as(?u32, null), S0.heldCancel());
            try testing.expect(S0.connected);
        } else if (variant == 2) {
            // G8-P2: another stream's 0x44 arrives during the wait (refused): its cancel waits
            // for the paused job's code 0 instead of using it up; the link and the job stay.
            s.deliver(packet.sendFiles(800, 32, 1));
            while (S0.heldCancel() == null and h.bridge.now < at) h.runUntil(h.bridge.now + 1);
            try testing.expectEqual(@as(?u32, 800), S0.heldCancel());
            // I-P1c: the paused job's code 0 keeps its time (no wait for the next 100 ms cap).
            try testing.expectEqual(@as(?u64, at), S0.pace_resume_at);
            h.runUntil(at + 5);
            try testing.expectEqual(@as(u64, 1), S0.counters.code0_sent);
            h.runUntil(at + 300);
            try testing.expect(S0.connected);
            try testing.expectEqual(@as(?u32, 700), S0.job_in);
            try testing.expect(S0.pace_resume == null);
            try testing.expectEqual(@as(?u32, null), S0.heldCancel());
        } else if (cancel) {
            S0.cancelIncoming();
            // Nothing owed at `at` any more: the loop sleeps (no wake at `now` over and over).
            var spins: usize = 0;
            for (0..200) |_| {
                const w = S0.step(h.bridge.now);
                if (w <= h.bridge.now) spins += 1;
                h.runUntil(h.bridge.now + 1);
            }
            try testing.expect(spins < 5);
            try testing.expect(S0.pace_resume_at == null);
        } else {
            // The code 0's transmit request (SendCmd, then the type 0 on the grant) starts within
            // 5 ms of `at`, not at the next 100 ms cap.
            h.runUntil(at + 5);
            var send_at: ?u64 = null;
            var after_abort = false;
            for (s.commands()[n0..]) |c| {
                if (c.op == 5) after_abort = true;
                if (after_abort and c.op == 3 and send_at == null) send_at = c.t;
            }
            try testing.expect(send_at != null);
            try testing.expect(send_at.? >= at and send_at.? <= at + 5);
        }
    }
}

test "FileRateLimit (receive side): the pause comes when the data written has run ahead of the bucket (below zero), not before: a bucket at exactly zero still takes the next 0x88" {
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    for ([_]i64{ 0, -1 }) |start_tokens| {
        const h = try rateHarness(.{ .file_rate_mbps = 1 }, .{}, jb);
        defer h.destroy();
        h.sess(0).timing.rx_rounds = 16;
        try testing.expect(h.runFor(3_000, bothConnected));
        const s = h.side(0);
        const S0 = h.sess(0);
        var rec = JobRecorder{};
        try scriptedJob(h, &rec, 700);
        s.deliver(packet.fileInfo(700, 2, 48, FakeJob.times, &FakeJob.fname, 0x800, false));
        s.deliver(jobData16(700, 3, 0, 0x800));
        s.deliver(jobData16(700, 4, 1, 0x800));
        s.deliver(jobData16(700, 5, 2, 0x800));
        s.deliver(packet.fileEnd(700, 6, .ok));
        // The bucket as it is now, frozen (no refill during the test: its clock is ahead).
        S0.rx_bucket.tokens = start_tokens;
        S0.rx_bucket.last = h.bridge.now + 10_000;
        S0.pace_start = h.bridge.now + 10_000; // no timer pause
        S0.next_poll = h.bridge.now;
        h.runUntil(h.bridge.now + 1);
        try testing.expectEqual(@as(u64, 1), S0.counters.rate_pauses);
        try testing.expectEqual(@as(usize, 1), s.aborts);
        // At zero the first 0x88 is taken (then the bucket is 16 below zero: pause before the
        // second); below zero the pause comes before the first.
        try testing.expectEqual(@as(usize, if (start_tokens == 0) 1 else 0), rec.data_seen);
        try testing.expectEqual(start_tokens - 16 * @as(i64, @intCast(rec.data_seen)), S0.rx_bucket.tokens);
    }
}

// ---- the reader thread behind the disk (sender) ----------------------------------------------

/// A mouse that never stops moving: a report waits at every slot.
pub const AlwaysMoving = struct {
    out: hidout.HidOut = .{},

    pub fn src(self: *AlwaysMoving) session.HidSource {
        return .{ .ctx = self, .next = next, .pending = pending, .ended = ended };
    }
    fn cast(ctx: *anyopaque) *AlwaysMoving {
        return @ptrCast(@alignCast(ctx));
    }
    fn next(ctx: *anyopaque) ?protocol.HidReport {
        const self = cast(ctx);
        self.out.motion(1, 0);
        return self.out.next();
    }
    fn pending(_: *anyopaque) bool {
        return true;
    }
    fn ended(_: *anyopaque, _: anyerror) void {}
};

/// A mouse that moves 1 unit per ms throughout, as the daemon sees it: the motion reaches the stream
/// only when the daemon's loop reads its input, between two steps (`Harness.input`), so a step that
/// runs long carries no newer motion.
pub const DispatchedMouse = struct {
    out: hidout.HidOut = .{},
    last: ?u64 = null,

    pub fn src(self: *DispatchedMouse) session.HidSource {
        return .{ .ctx = self, .next = next, .pending = pending, .ended = ended };
    }
    pub fn hook(self: *DispatchedMouse) InputHook {
        return .{ .ctx = self, .func = dispatch };
    }
    fn cast(ctx: *anyopaque) *DispatchedMouse {
        return @ptrCast(@alignCast(ctx));
    }
    fn dispatch(ctx: *anyopaque, now: u64) void {
        const self = cast(ctx);
        if (self.last) |l| if (now > l) self.out.motion(@floatFromInt(now - l), 0);
        self.last = now;
    }
    fn next(ctx: *anyopaque) ?protocol.HidReport {
        return cast(ctx).out.next();
    }
    fn pending(ctx: *anyopaque) bool {
        return cast(ctx).out.pending();
    }
    fn ended(_: *anyopaque, _: anyerror) void {}
};

/// A `FakeJob` whose reader is behind the disk from step `from` on, for `tries` answers of
/// `not_ready`; the bridge's time of the first and the last of them.
const SlowDisk = struct {
    job: FakeJob,
    from: u32,
    tries: usize,
    bridge: *Bridge,
    first: ?u64 = null,
    last: u64 = 0,

    fn source(self: *SlowDisk) session.JobSource {
        var s = self.job.source();
        s.ctx = self;
        s.ready = null;
        s.next = nextFn;
        s.skip = skipFn;
        s.cancel = cancelFn;
        return s;
    }
    fn cast(p: *anyopaque) *SlowDisk {
        return @ptrCast(@alignCast(p));
    }
    fn nextFn(p: *anyopaque, buf: []u8, stream: u32, seq: u8) session.JobNext {
        const self = cast(p);
        if (self.job.step >= self.from and self.job.not_ready < self.tries) {
            if (self.first == null) self.first = self.bridge.now;
            self.last = self.bridge.now;
            self.job.not_ready += 1;
            return .not_ready;
        }
        return FakeJob.nextFn(&self.job, buf, stream, seq);
    }
    fn skipFn(p: *anyopaque) void {
        FakeJob.skipFn(&cast(p).job);
    }
    fn cancelFn(p: *anyopaque) void {
        FakeJob.cancelFn(&cast(p).job);
    }
};

test "file job (reader behind the disk): a packet not read yet is asked for again every job_wait_ms, never waited for; the sender's HID goes on, no SendCmd mid-chain; the job arrives byte-exact" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    h.sess(0).timing.pace_ms = 0; // no receiver pause: the stream stays mid-chain
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var mouse = AlwaysMoving{};
    try h.sess(1).attachStream(mouse.src());
    var watch = MidChainWatch{};
    h.sess(1).t.?.trace = .{ .ctx = &watch, .func = MidChainWatch.f };
    // The 4th data packet (step 6) is not read for 15 tries.
    var slow = SlowDisk{ .job = .{ .chunks = 12 }, .from = 6, .tries = 15, .bridge = h.bridge };
    try h.sess(1).requestJob(slow.source());
    h.runUntil(h.bridge.now + 3_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 15), slow.job.not_ready);
    try testing.expectEqual(@as(u64, 1), h.sess(1).counters.job_data_waits);
    // Asked again every 20 ms, not in a busy loop and not later.
    const first = slow.first.?;
    const span = slow.last - first;
    try testing.expect(span >= 14 * h.sess(1).timing.job_wait_ms and span <= 14 * h.sess(1).timing.job_wait_ms + 20);
    // HID reports kept going out from the sender while it waited, about every 10 ms.
    var last_hid: ?u64 = null;
    var worst: u64 = 0;
    var during: usize = 0;
    for (h.side(1).commands()) |c| if (c.op == 2 and c.t >= first and c.t <= slow.last) {
        if (last_hid) |l| worst = @max(worst, c.t - l);
        last_hid = c.t;
        during += 1;
    };
    try testing.expect(during >= span / 20);
    try testing.expect(worst <= 30);
    // Nothing else of ours went out mid-chain; the receiver got every packet once, in order.
    try testing.expectEqual(@as(usize, 0), watch.send_cmds_mid);
    try testing.expectEqual(@as(usize, 16), rec.n);
    for (rec.seqs[0..rec.n], 1..) |s, i| try testing.expectEqual(@as(u8, @intCast(i)), s);
    try testing.expectEqual(@as(usize, 12 * slow.job.chunk), rec.bytes);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    try testing.expect(bothConnected(h));
}

test "file job (reader behind the disk): the 0x44 not ready at the grant gives the grant back (FlushCmdReq) and asks again; jobDataReady brings the next try forward" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    jobRig(h, jb);
    var rec = JobRecorder{};
    h.sess(0).job_sink = rec.sink();
    try testing.expect(h.runFor(5_000, bothConnected));
    var slow = SlowDisk{ .job = .{ .chunks = 3 }, .from = 0, .tries = 1, .bridge = h.bridge };
    const flushes = h.sess(1).counters.flushes;
    try h.sess(1).requestJob(slow.source());
    while (slow.job.not_ready == 0 and h.bridge.now < 10_000) h.runUntil(h.bridge.now + 1);
    try testing.expectEqual(@as(usize, 1), slow.job.not_ready);
    try testing.expect(h.sess(1).counters.flushes > flushes);
    const j = h.sess(1).job_out.?;
    try testing.expect(j.waiting and j.pending == null and j.stream != 0);
    try testing.expectEqual(slow.last + h.sess(1).timing.job_wait_ms, h.sess(1).job_next_at);
    try testing.expect(h.bridge.now < h.sess(1).job_next_at);
    h.sess(1).jobDataReady(h.bridge.now);
    try testing.expectEqual(h.bridge.now, h.sess(1).job_next_at);
    h.runUntil(h.bridge.now + 2_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x87, 0x86, 0x88, 0x88, 0x88, 0x07 }, rec.types[0..rec.n]);
    for (rec.seqs[0..rec.n], 1..) |s, i| try testing.expectEqual(@as(u8, @intCast(i)), s);
    try testing.expectEqual(@as(usize, 0), rec.bad);
}

/// The resume gate's rig: a long job at 10 MB/s whose gate wants 20 000 bytes read ahead (one pause
/// period of 2 ms at the cap: 3 chunks of 0x1fe8), the receiver pausing every 400 ms.
fn gateRig(h: *Harness, jb: []u8, rec: *JobRecorder) !void {
    jobRig(h, jb);
    h.sess(0).job_sink = rec.sink();
    h.sess(1).settings.file_rate_mbps = 10;
    h.sess(1).timing.pace_forwarding_ms = 2;
    if (!h.runFor(5_000, bothConnected)) return error.TestNotLinked;
}

/// Step 1 ms at a time until `pred` (at most `limit` ms).
fn stepUntil(h: *Harness, limit: u64, ctx: anytype, comptime pred: fn (*Harness, @TypeOf(ctx)) bool) !void {
    const end = h.bridge.now + limit;
    while (!pred(h, ctx)) {
        if (h.bridge.now >= end) return error.TestTimeout;
        h.runUntil(h.bridge.now + 1);
    }
}

fn jobTypesSince(side: *const Side, from: usize) usize {
    var n: usize = 0;
    for (side.sent_types[from..side.n_sent]) |t| switch (t) {
        0x44, 0x84, 0x86, 0x87, 0x88, 0x07 => n += 1,
        else => {},
    };
    return n;
}

test "resume gate: after a receiver pause the backup resend waits until one pause period of data at the cap is read ahead (3 chunks here), not 2; the receiver enters no read meanwhile; then the job goes on byte-exact" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    var rec = JobRecorder{};
    try gateRig(h, jb, &rec);
    var job = FakeJob{ .chunks = 2000, .gate = true };
    try h.sess(1).requestJob(job.source());
    const P = struct {
        fn paused(x: *Harness, _: void) bool {
            return x.sess(0).counters.pauses > 0;
        }
        fn gated(x: *Harness, _: void) bool {
            return x.sess(1).counters.gate_waits > 0;
        }
        fn resent(x: *Harness, n: u64) bool {
            return x.sess(1).counters.job_resends > n;
        }
    };
    try stepUntil(h, 10_000, {}, P.paused);
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.gate_waits);
    // The reader falls behind: nothing past what is built is read.
    job.avail = job.step;
    try stepUntil(h, 2_000, {}, P.gated);
    const resends = h.sess(1).counters.job_resends;
    const in0 = h.sess(0).counters.job_packets_in;
    const sent0 = h.side(1).n_sent;
    const asks0 = job.ready_asks;
    const t0 = h.bridge.now;
    while (h.bridge.now < t0 + 2_000) {
        h.runUntil(h.bridge.now + 1);
        try testing.expect(h.sess(0).rx_chain == null);
    }
    // Held: no backup, no 0x84, nothing of the job; the receiver read nothing. Asked every 20 ms.
    try testing.expectEqual(resends, h.sess(1).counters.job_resends);
    try testing.expectEqual(in0, h.sess(0).counters.job_packets_in);
    try testing.expectEqual(@as(usize, 0), jobTypesSince(h.side(1), sent0));
    try testing.expect(job.ready_asks - asks0 <= 2_000 / h.sess(1).timing.job_wait_ms + 5);
    // Two chunks read: not enough.
    job.avail = job.step + 2;
    h.runUntil(h.bridge.now + 200);
    try testing.expectEqual(resends, h.sess(1).counters.job_resends);
    try testing.expectEqual(@as(usize, 0), jobTypesSince(h.side(1), sent0));
    // Three: the backup goes (within one look and a grant).
    job.avail = job.step + 3;
    const t1 = h.bridge.now;
    try stepUntil(h, 1_000, resends, P.resent);
    try testing.expect(h.bridge.now - t1 <= h.sess(1).timing.job_wait_ms + 30);
    job.avail = null;
    h.runUntil(h.bridge.now + 20_000);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 2000 * job.chunk), rec.bytes);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    try testing.expectEqual(@as(u64, 0), h.sess(1).counters.gate_timeouts);
    try testing.expect(bothConnected(h));
}

test "resume gate: the 0x44 waits up to job_gate_start_ms (4 s) for the first data, a resume up to job_gate_resume_ms (8 s); then the stream starts anyway" {
    const h = try Harness.create(testing.allocator, .{ .{}, .{} });
    defer h.destroy();
    const jb = try testing.allocator.alloc(u8, 4 * long_max);
    defer testing.allocator.free(jb);
    var rec = JobRecorder{};
    try gateRig(h, jb, &rec);
    // The 0x44, 0x87 and 0x86 need no data; nothing of the file is read.
    var job = FakeJob{ .chunks = 2000, .gate = true, .avail = 3 };
    const sent0 = h.side(1).n_sent;
    const t0 = h.bridge.now;
    try h.sess(1).requestJob(job.source());
    const P = struct {
        fn timedOut(x: *Harness, n: u64) bool {
            return x.sess(1).counters.gate_timeouts >= n;
        }
        fn paused(x: *Harness, n: u64) bool {
            return x.sess(0).counters.pauses >= n;
        }
        fn gated(x: *Harness, n: u64) bool {
            return x.sess(1).counters.gate_waits >= n;
        }
    };
    try stepUntil(h, 6_000, @as(u64, 1), P.timedOut);
    const waited = h.bridge.now - t0;
    try testing.expect(waited >= h.sess(1).timing.job_gate_start_ms and waited <= h.sess(1).timing.job_gate_start_ms + 2);
    try testing.expectEqual(@as(usize, 0), jobTypesSince(h.side(1), sent0));
    job.avail = null;
    h.runUntil(h.bridge.now + 100);
    try testing.expectEqual(@as(u8, 0x44), rec.types[0]);
    // A resume held past its limit.
    const pauses = h.sess(0).counters.pauses;
    try stepUntil(h, 10_000, pauses + 1, P.paused);
    job.avail = job.step;
    const gates = h.sess(1).counters.gate_waits;
    try stepUntil(h, 2_000, gates + 1, P.gated);
    const g0 = h.bridge.now;
    const resends = h.sess(1).counters.job_resends;
    try stepUntil(h, 10_000, @as(u64, 2), P.timedOut);
    const held = h.bridge.now - g0;
    try testing.expect(held >= h.sess(1).timing.job_gate_resume_ms - 1 and held <= h.sess(1).timing.job_gate_resume_ms + 2);
    try testing.expectEqual(resends, h.sess(1).counters.job_resends);
    job.avail = null;
    h.runUntil(h.bridge.now + 20_000);
    try testing.expect(h.sess(1).counters.job_resends > resends);
    try testing.expectEqual(session.RequestState.sent, h.sess(1).job_req);
    try testing.expectEqual(@as(usize, 2000 * job.chunk), rec.bytes);
    try testing.expectEqual(@as(usize, 0), rec.bad);
    try testing.expect(bothConnected(h));
}
