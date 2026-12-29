// SPDX-License-Identifier: GPL-3.0-or-later
//! File-transfer throttling (docs/files.md "Throttling"): the I/O priority of the receiving side's
//! writer thread while a job is received (`IoPrio`, `FileIoPriority`; file_writer.zig), and the
//! token bucket behind `FileRateLimit` (`TokenBucket`). Ours, not the app's: the app copies as fast
//! as the link and the disks go.
//!
//! Never the daemon thread's: it forwards the mouse and keyboard (HID reports every few ms) and
//! answers the bridge's grants; a disk request it made at a low priority could wait for seconds.
//! Its CPU priority is left alone for the same reason. Only disk I/O is deprioritized (usbfs
//! traffic is not block I/O, so the link itself does not slow down).

const std = @import("std");
const linux = std.os.linux;
const packet = @import("packet.zig");

/// `FileIoPriority`.
pub const IoLevel = enum {
    /// IOPRIO_CLASS_IDLE: disk I/O only when no one else needs the disk.
    idle,
    /// IOPRIO_CLASS_BE, level 7 (the lowest best-effort level).
    low,
    /// Left as it is.
    normal,
};

const ioprio_who_process: usize = 1; // IOPRIO_WHO_PROCESS (who 0 = the calling thread)
const class_shift: u5 = 13; // IOPRIO_CLASS_SHIFT
pub const class_none: u16 = 0;
pub const class_be: u16 = 2;
pub const class_idle: u16 = 3;
/// The level bits of a value (IOPRIO_PRIO_MASK) and the lowest best-effort level.
const level_mask: u16 = (1 << class_shift) - 1;
const be_level_lowest: u16 = 7;

/// IOPRIO_PRIO_VALUE(class, level).
pub fn prioValue(class: u16, level: u16) u16 {
    return (class << class_shift) | (level & level_mask);
}

pub fn prioClass(v: u16) u16 {
    return v >> class_shift;
}

/// The value `level` sets, or null for `normal` (nothing is set).
pub fn levelValue(level: IoLevel) ?u16 {
    return switch (level) {
        .idle => prioValue(class_idle, 0),
        .low => prioValue(class_be, be_level_lowest),
        .normal => null,
    };
}

pub const Sys = enum { get, set };

/// The raw syscall (injectable: tests count the calls and fail them). Returns the kernel's raw
/// result (a negative errno as usize on failure).
pub const SyscallFn = *const fn (op: Sys, which: usize, who: usize, prio: usize) usize;

fn rawSyscall(op: Sys, which: usize, who: usize, prio: usize) usize {
    return switch (op) {
        .get => linux.syscall2(.ioprio_get, which, who),
        .set => linux.syscall3(.ioprio_set, which, who, prio),
    };
}

/// Lowers the calling thread's I/O priority for the duration of a file job and puts the previous
/// value back afterwards.
pub const IoPrio = struct {
    sys: SyscallFn = rawSyscall,
    /// The value before `lower` while lowered (restored by `restore`).
    saved: ?u16 = null,
    /// A failure was logged already (EPERM in a sandbox, for example: logged once, then quiet).
    warned: bool = false,
    /// A restore failed and so did class NONE level 0: the thread may still be lowered, and a later
    /// `lower` would save that as the value to go back to. Never lowered again then.
    stuck: bool = false,

    pub const Outcome = union(enum) {
        /// Lowered (or restored).
        done,
        /// Nothing to do (`normal`, already lowered, or not lowered).
        none,
        /// The syscall failed with this errno; the job goes on at the current priority. `log` is
        /// true for the first failure only.
        failed: struct { what: []const u8, err: linux.E, log: bool },
    };

    fn errnoOf(rc: usize) ?linux.E {
        const e = linux.E.init(rc);
        return if (e == .SUCCESS) null else e;
    }

    fn fail(self: *IoPrio, what: []const u8, e: linux.E) Outcome {
        const first = !self.warned;
        self.warned = true;
        return .{ .failed = .{ .what = what, .err = e, .log = first } };
    }

    /// Set `level` on the calling thread (ioprio_get first, for `restore`).
    pub fn lower(self: *IoPrio, level: IoLevel) Outcome {
        if (self.saved != null or self.stuck) return .none;
        const want = levelValue(level) orelse return .none;
        const cur = self.sys(.get, ioprio_who_process, 0, 0);
        if (errnoOf(cur)) |e| return self.fail("ioprio_get", e);
        const rc = self.sys(.set, ioprio_who_process, 0, want);
        if (errnoOf(rc)) |e| return self.fail("ioprio_set", e);
        self.saved = @truncate(cur);
        return .done;
    }

    /// Put the value from before `lower` back. If that is refused, class NONE level 0 (the priority
    /// follows the nice value): never left lowered, so the next job does not save the lowered value
    /// as the one to go back to. Older kernels report a thread that never set one as class NONE
    /// with a level, which ioprio_set refuses (EINVAL): NONE level 0 is the same thing, no failure.
    /// If NONE level 0 is refused too, the thread is never lowered again (`stuck`).
    pub fn restore(self: *IoPrio) Outcome {
        const old = self.saved orelse return .none;
        self.saved = null;
        const e = errnoOf(self.sys(.set, ioprio_who_process, 0, old)) orelse return .done;
        if (errnoOf(self.sys(.set, ioprio_who_process, 0, 0))) |e2| {
            self.stuck = true;
            return self.fail("ioprio_set (restore, also class NONE)", e2);
        }
        if (e == .INVAL and prioClass(old) == class_none) return .done;
        return self.fail("ioprio_set (restore; class NONE set instead)", e);
    }
};

/// Bytes per MB of `FileRateLimit` (10^6, as the progress line's MB/sec).
pub const mb: u64 = 1_000_000;
/// The bucket holds at least this much time's worth of bytes.
pub const depth_ms: u64 = 100;

/// At `FileRateLimit` one data packet of our job takes at most about this long (`packetForRate`).
pub const packet_ms: u64 = 10;

/// The length of our job's data packets (header included) at `mbps` MB/s, fixed per job (ours; the
/// app always uses its max packet size): what goes out in `packet_ms` at the limit, rounded down to
/// the app's 0x800 steps, at least one step and at most `cap` (the peer's MaxPacketSize and ours).
/// At the limit a packet then takes about 10 ms, which bounds the time the receiver sits in its read
/// for the next one (and the gap between the reports that ride on its reads). 0 = unlimited: `cap`.
pub fn packetForRate(cap: u32, mbps: u32) u32 {
    if (mbps == 0) return cap;
    const bytes = @as(u64, mbps) * mb * packet_ms / std.time.ms_per_s;
    const steps = @max(bytes / packet.min_len, 1);
    return @intCast(@min(@as(u64, cap), steps * packet.min_len));
}

/// A token bucket on a millisecond clock: `rate` bytes per second, at most `depth` bytes saved up.
/// Tokens may go negative (a packet that went out without a check); it then waits longer.
pub const TokenBucket = struct {
    /// Bytes per second; 0 = unlimited.
    rate: u64 = 0,
    depth: i64 = 0,
    tokens: i64 = 0,
    /// The time of the last refill; null until the first use (the clock starts there).
    last: ?u64 = null,

    /// `mbps` MB/s (0 = unlimited); depth = max(100 ms worth, one packet of `packet_max` bytes).
    /// Starts full.
    pub fn init(mbps: u32, packet_max: u64) TokenBucket {
        return initMs(mbps, packet_max, depth_ms);
    }

    /// The same with `ms` worth of depth (at least one packet).
    pub fn initMs(mbps: u32, packet_max: u64, ms: u64) TokenBucket {
        if (mbps == 0) return .{};
        const rate = @as(u64, mbps) * mb;
        const depth: i64 = @intCast(@max(rate * ms / std.time.ms_per_s, packet_max));
        return .{ .rate = rate, .depth = depth, .tokens = depth };
    }

    pub fn limited(self: *const TokenBucket) bool {
        return self.rate != 0;
    }

    fn refill(self: *TokenBucket, now: u64) void {
        const last = self.last orelse {
            self.last = now;
            return;
        };
        if (now <= last) return;
        const add = (now - last) *| self.rate / std.time.ms_per_s;
        self.last = now;
        const t = @as(i128, self.tokens) + add;
        self.tokens = @intCast(@min(t, self.depth));
    }

    /// Tokens at `now`.
    pub fn level(self: *TokenBucket, now: u64) i64 {
        if (!self.limited()) return std.math.maxInt(i64);
        self.refill(now);
        return self.tokens;
    }

    /// Milliseconds until `need` bytes (at most the depth) are there; 0 = now.
    pub fn waitMs(self: *TokenBucket, now: u64, need: u64) u64 {
        if (!self.limited()) return 0;
        self.refill(now);
        const n: i64 = @intCast(@min(need, @as(u64, @intCast(self.depth))));
        if (self.tokens >= n) return 0;
        const missing: u64 = @intCast(n - self.tokens);
        return (missing * std.time.ms_per_s + self.rate - 1) / self.rate;
    }

    /// `n` bytes went (or came) through.
    pub fn take(self: *TokenBucket, now: u64, n: u64) void {
        if (!self.limited()) return;
        self.refill(now);
        self.tokens -= @intCast(@min(n, std.math.maxInt(i64) / 2));
    }
};

// ---- tests ---------------------------------------------------------------------------------------

const testing = std.testing;

const FakeSys = struct {
    var calls: [16]struct { op: Sys, which: usize, who: usize, prio: usize } = undefined;
    var n: usize = 0;
    /// What ioprio_get returns, and the errno of the next set / get calls (0 = success).
    var current: usize = prioValue(class_be, 4);
    var get_err: u16 = 0;
    var set_errs: [4]u16 = .{ 0, 0, 0, 0 };
    var set_i: usize = 0;

    fn reset() void {
        n = 0;
        current = prioValue(class_be, 4);
        get_err = 0;
        set_errs = .{ 0, 0, 0, 0 };
        set_i = 0;
    }

    fn errRc(e: u16) usize {
        return @bitCast(-@as(isize, e));
    }

    fn sys(op: Sys, which: usize, who: usize, prio: usize) usize {
        if (n < calls.len) calls[n] = .{ .op = op, .which = which, .who = who, .prio = prio };
        n += 1;
        switch (op) {
            .get => return if (get_err != 0) errRc(get_err) else current,
            .set => {
                const e = if (set_i < set_errs.len) set_errs[set_i] else 0;
                set_i += 1;
                if (e != 0) return errRc(e);
                current = prio;
                return 0;
            },
        }
    }
};

test "IoPrio: idle and low set the class on this thread (IOPRIO_WHO_PROCESS, who 0) and restore the value from before; normal sets nothing" {
    for ([_]IoLevel{ .idle, .low }) |lvl| {
        FakeSys.reset();
        var p = IoPrio{ .sys = FakeSys.sys };
        try testing.expectEqual(IoPrio.Outcome.done, p.lower(lvl));
        try testing.expectEqual(@as(usize, 2), FakeSys.n);
        try testing.expectEqual(Sys.get, FakeSys.calls[0].op);
        try testing.expectEqual(Sys.set, FakeSys.calls[1].op);
        for (FakeSys.calls[0..2]) |c| {
            try testing.expectEqual(@as(usize, 1), c.which);
            try testing.expectEqual(@as(usize, 0), c.who);
        }
        const want: usize = if (lvl == .idle) 3 << 13 else (2 << 13) | 7;
        try testing.expectEqual(want, FakeSys.calls[1].prio);
        // A second lower while lowered does nothing.
        try testing.expectEqual(IoPrio.Outcome.none, p.lower(lvl));
        try testing.expectEqual(@as(usize, 2), FakeSys.n);
        try testing.expectEqual(IoPrio.Outcome.done, p.restore());
        try testing.expectEqual(@as(usize, 3), FakeSys.n);
        try testing.expectEqual(@as(usize, prioValue(class_be, 4)), FakeSys.calls[2].prio);
        try testing.expectEqual(@as(usize, prioValue(class_be, 4)), FakeSys.current);
        try testing.expectEqual(IoPrio.Outcome.none, p.restore());
        try testing.expectEqual(@as(usize, 3), FakeSys.n);
    }
    FakeSys.reset();
    var p = IoPrio{ .sys = FakeSys.sys };
    try testing.expectEqual(IoPrio.Outcome.none, p.lower(.normal));
    try testing.expectEqual(IoPrio.Outcome.none, p.restore());
    try testing.expectEqual(@as(usize, 0), FakeSys.n);
}

test "IoPrio: EPERM on set: nothing to restore, logged once only; a failed get sets nothing; a failed restore is reported" {
    FakeSys.reset();
    FakeSys.set_errs = .{ @intFromEnum(linux.E.PERM), @intFromEnum(linux.E.PERM), 0, 0 };
    var p = IoPrio{ .sys = FakeSys.sys };
    const a = p.lower(.idle);
    try testing.expect(a == .failed);
    try testing.expectEqual(linux.E.PERM, a.failed.err);
    try testing.expect(a.failed.log);
    try testing.expect(p.saved == null);
    try testing.expectEqual(IoPrio.Outcome.none, p.restore());
    const b = p.lower(.idle);
    try testing.expect(b == .failed and !b.failed.log);
    try testing.expectEqual(@as(usize, 4), FakeSys.n); // get + set, twice; no restore
    // A failed ioprio_get: no set (nothing to restore it to).
    FakeSys.reset();
    FakeSys.get_err = @intFromEnum(linux.E.PERM);
    p = .{ .sys = FakeSys.sys };
    try testing.expect(p.lower(.low) == .failed);
    try testing.expectEqual(@as(usize, 1), FakeSys.n);
    try testing.expect(p.saved == null);
    // The restore fails (EPERM): reported, class NONE level 0 set instead, not restored again later.
    FakeSys.reset();
    FakeSys.set_errs = .{ 0, @intFromEnum(linux.E.PERM), 0, 0 };
    p = .{ .sys = FakeSys.sys };
    try testing.expectEqual(IoPrio.Outcome.done, p.lower(.idle));
    const c = p.restore();
    try testing.expect(c == .failed and c.failed.log);
    try testing.expectEqual(@as(usize, 4), FakeSys.n);
    try testing.expectEqual(@as(usize, 0), FakeSys.calls[3].prio);
    try testing.expectEqual(IoPrio.Outcome.none, p.restore());
}

test "IoPrio (gate P3 r8 G8-P5): after a failed restore the next job saves class NONE, never the lowered value; if NONE is refused too, the thread is never lowered again" {
    // The restore is refused, NONE level 0 is not: the next lower saves NONE 0 and restores it.
    FakeSys.reset();
    FakeSys.set_errs = .{ 0, @intFromEnum(linux.E.PERM), 0, 0 };
    var p = IoPrio{ .sys = FakeSys.sys };
    try testing.expectEqual(IoPrio.Outcome.done, p.lower(.idle));
    try testing.expect(p.restore() == .failed);
    try testing.expectEqual(@as(usize, prioValue(class_none, 0)), FakeSys.current);
    try testing.expectEqual(IoPrio.Outcome.done, p.lower(.idle));
    try testing.expectEqual(@as(?u16, prioValue(class_none, 0)), p.saved);
    try testing.expectEqual(IoPrio.Outcome.done, p.restore());
    try testing.expectEqual(@as(usize, prioValue(class_none, 0)), FakeSys.current);
    // Both refused: still IDLE, so no later job lowers (and saves IDLE as the original).
    FakeSys.reset();
    FakeSys.set_errs = .{ 0, @intFromEnum(linux.E.PERM), @intFromEnum(linux.E.PERM), 0 };
    p = .{ .sys = FakeSys.sys };
    try testing.expectEqual(IoPrio.Outcome.done, p.lower(.idle));
    const r = p.restore();
    try testing.expect(r == .failed and r.failed.log);
    try testing.expectEqual(@as(usize, 4), FakeSys.n);
    try testing.expectEqual(@as(usize, prioValue(class_idle, 0)), FakeSys.current);
    try testing.expectEqual(IoPrio.Outcome.none, p.lower(.idle));
    try testing.expectEqual(IoPrio.Outcome.none, p.lower(.low));
    try testing.expectEqual(@as(usize, 4), FakeSys.n);
    try testing.expect(p.saved == null);
}

test "IoPrio: a saved class NONE with a level that ioprio_set refuses (EINVAL, older kernels) is restored as NONE level 0" {
    FakeSys.reset();
    FakeSys.current = prioValue(class_none, 4);
    FakeSys.set_errs = .{ 0, @intFromEnum(linux.E.INVAL), 0, 0 };
    var p = IoPrio{ .sys = FakeSys.sys };
    try testing.expectEqual(IoPrio.Outcome.done, p.lower(.idle));
    try testing.expectEqual(IoPrio.Outcome.done, p.restore());
    try testing.expectEqual(@as(usize, 4), FakeSys.n);
    try testing.expectEqual(@as(usize, prioValue(class_none, 4)), FakeSys.calls[2].prio);
    try testing.expectEqual(@as(usize, 0), FakeSys.calls[3].prio);
    // EINVAL on a value of another class is a failure (reported), with class NONE level 0 set.
    FakeSys.reset();
    FakeSys.set_errs = .{ 0, @intFromEnum(linux.E.INVAL), 0, 0 };
    p = .{ .sys = FakeSys.sys };
    _ = p.lower(.idle);
    try testing.expect(p.restore() == .failed);
    try testing.expectEqual(@as(usize, 4), FakeSys.n);
    try testing.expectEqual(@as(usize, 0), FakeSys.calls[3].prio);
}

test "IoPrio: the real syscall on this thread: idle while lowered, the old value back after" {
    var p = IoPrio{};
    const before = linux.syscall2(.ioprio_get, 1, 0);
    if (linux.E.init(before) != .SUCCESS) return error.SkipZigTest;
    switch (p.lower(.idle)) {
        .done => {},
        .failed => return error.SkipZigTest, // a sandbox that forbids it
        .none => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(usize, class_idle), linux.syscall2(.ioprio_get, 1, 0) >> 13);
    try testing.expectEqual(IoPrio.Outcome.done, p.restore());
    const after = linux.syscall2(.ioprio_get, 1, 0);
    // Class NONE level n may come back as NONE 0 (same meaning).
    if (prioClass(@truncate(before)) == class_none) {
        try testing.expectEqual(class_none, prioClass(@truncate(after)));
    } else try testing.expectEqual(before, after);
}

test "TokenBucket: rate in MB (10^6) per second, depth max(100 ms, one packet), starts full, waits whole packets" {
    var b = TokenBucket.init(50, 0x80000);
    try testing.expectEqual(@as(u64, 50_000_000), b.rate);
    try testing.expectEqual(@as(i64, 5_000_000), b.depth);
    try testing.expectEqual(@as(i64, 5_000_000), b.level(1000));
    // A small rate: the depth is one packet.
    const s = TokenBucket.init(1, 0x80000);
    try testing.expectEqual(@as(i64, 0x80000), s.depth);
    // The receive side's bucket: 200 ms worth.
    try testing.expectEqual(@as(i64, 10_000_000), TokenBucket.initMs(50, 0x80000, 200).depth);
    try testing.expectEqual(@as(i64, 0x80000), TokenBucket.initMs(2, 0x80000, 200).depth);
    // Drain it, then a packet waits until it fits, never longer.
    b.take(1000, 5_000_000);
    try testing.expectEqual(@as(u64, 11), b.waitMs(1000, 524_288)); // 524288 / 50000 per ms = 10.49 -> 11
    try testing.expectEqual(@as(u64, 1), b.waitMs(1010, 524_288));
    try testing.expectEqual(@as(u64, 0), b.waitMs(1011, 524_288));
    // Never more than the depth saved up.
    try testing.expectEqual(@as(i64, 5_000_000), b.level(1_000_000));
    // A need larger than the depth waits for the depth only.
    try testing.expectEqual(@as(u64, 0), b.waitMs(1_000_000, 50_000_000));
    // Negative after an unchecked take: waits longer.
    b.take(1_000_000, 6_000_000);
    try testing.expectEqual(@as(i64, -1_000_000), b.level(1_000_000));
    try testing.expectEqual(@as(u64, 21), b.waitMs(1_000_000, 50_000));
    // Unlimited: never waits.
    var u = TokenBucket.init(0, 0x80000);
    try testing.expect(!u.limited());
    u.take(0, 1 << 40);
    try testing.expectEqual(@as(u64, 0), u.waitMs(0, 1 << 30));
}

test "packetForRate: 10 ms worth at the limit in 0x800 steps, at least 0x800, at most the cap; unlimited = the cap" {
    try testing.expectEqual(@as(u32, 0x80000), packetForRate(0x80000, 0));
    try testing.expectEqual(@as(u32, 0x7A000), packetForRate(0x80000, 50)); // 500 000 B -> 499 712
    try testing.expectEqual(@as(u32, 0x18000), packetForRate(0x80000, 10)); // 100 000 B -> 98 304
    try testing.expectEqual(@as(u32, 0x2000), packetForRate(0x80000, 1)); // 10 000 B -> 8192
    try testing.expectEqual(@as(u32, 0x80000), packetForRate(0x80000, 10_000));
    try testing.expectEqual(@as(u32, 0x80000), packetForRate(0x80000, 53)); // 530 000 > 0x80000
    try testing.expectEqual(@as(u32, 0x2000), packetForRate(0x2000, 50)); // a smaller cap wins
    try testing.expectEqual(@as(u32, 0x800), packetForRate(0x800, 10));
    for ([_]u32{ 1, 3, 7, 10, 25, 50, 99, 115, 1000 }) |r| {
        const n = packetForRate(0x80000, r);
        try testing.expect(packet.validReadLength(n));
        // At the limit it takes at most 10 ms.
        try testing.expect(@as(u64, n) * std.time.ms_per_s <= @as(u64, r) * mb * packet_ms);
    }
}

test "TokenBucket: over a long run the bytes let through match the rate" {
    var b = TokenBucket.init(3, 8192);
    var now: u64 = 0;
    var sent: u64 = 0;
    while (now < 10_000) {
        const w = b.waitMs(now, 8168);
        if (w == 0) {
            b.take(now, 8168);
            sent += 8168;
        } else now += w;
    }
    // 10 s at 3 MB/s, plus the depth it started with (300 kB).
    try testing.expect(sent >= 30_000_000 and sent <= 30_000_000 + 300_000 + 8168);
}
