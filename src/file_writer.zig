// SPDX-License-Identifier: GPL-3.0-or-later
//! The receiving side's writer (docs/files.md "Throttling"): the packets of a received file job
//! are written on a thread of their own, so a disk that is slow (or an I/O priority that the disk
//! serves last) never holds up the daemon thread, which forwards the mouse and keyboard.
//!
//! The daemon thread hands each job packet over, copied: a 0x88 into one of `slot_count` slots of
//! `packet.max_len` bytes, the small packets (0x87, 0x86, 0x07) into one of `small_count` slots of
//! `small_len` bytes; one queue of descriptors keeps the packets in order. The writer thread runs
//! the `files.Receiver` it owns for the job and lowers its own I/O priority (`FileIoPriority`)
//! while the job runs. When the slots run low the session pauses the sender before its next 0x88
//! (`backlogFull`, `backlogDraining`), as the app's receiver does when its writer ring is full
//! (`GlReceiveAndWriteFile` @0x53e8). `push` never waits for the writer: a full queue is
//! `error.Overflow` (the daemon cancels the job).
//!
//! The `inline` mode does the same work in the caller, without a thread (the simulator tests run
//! on a virtual clock that a real thread would race).

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const files = @import("files.zig");
const packet = @import("packet.zig");
const throttle = @import("throttle.zig");

/// Slots for 0x88 data, each one packet (4 MiB in all).
pub const slot_count: usize = 8;
/// Fewer free data slots than this pause the sender before its next 0x88.
pub const pause_below_free: usize = 3;
/// Slots for the packets that cannot be paused (0x87, 0x86, 0x07), each one 0x800 packet (8 MiB in
/// all).
pub const small_count: usize = 4096;
pub const small_len: usize = packet.min_len;
/// Fewer free small slots than this pause the sender before its next 0x88 too.
pub const small_pause_below_free: usize = 256;

pub const Mode = enum { thread, @"inline" };

/// The daemon thread's view of the job.
pub const State = enum { idle, running, closing };

/// The first packet the receiver refused, and whether it was the 0x07 (the job is over then: no
/// cancel goes out).
pub const Cancel = struct { why: files.Reason, at_end: bool };

/// What is left of the job after the receiver is gone.
pub const Result = struct { files_done: u32, bytes_done: u64, sender_status: u8 };

/// An I/O priority call that failed (the first failure only; it is logged by the daemon).
pub const PrioNote = struct { what: []const u8, err: linux.E };

/// A queue of packets of one size class (`slot_len` bytes each).
const Pool = struct {
    slot_len: usize,
    cap: usize,
    buf: []u8 = &.{},
    head: usize = 0,
    count: usize = 0,

    fn free(p: *const Pool) usize {
        return p.cap - p.count;
    }

    fn tail(p: *const Pool) usize {
        return (p.head + p.count) % p.cap;
    }

    fn slot(p: *const Pool, i: usize) []u8 {
        return p.buf[i * p.slot_len ..][0..p.slot_len];
    }

    /// Not half free.
    fn draining(p: *const Pool) bool {
        return p.free() * 2 < p.cap;
    }
};

/// One queued packet: which pool holds it, and its length.
const Desc = struct { big: bool, len: u32 };

pub const FileWriter = struct {
    alloc: std.mem.Allocator,
    mode: Mode = .thread,
    /// Set and read by the daemon thread only.
    state: State = .idle,

    // Shared with the writer thread, under `mu`.
    mu: std.Thread.Mutex = .{},
    /// The writer waits for work (the daemon thread never waits).
    work_cv: std.Thread.Condition = .{},
    big: Pool = .{ .slot_len = packet.max_len, .cap = slot_count },
    small: Pool = .{ .slot_len = small_len, .cap = small_count },
    /// The packets in order: `order_count` descriptors from `order_head`.
    order: []Desc = &.{},
    order_head: usize = 0,
    order_count: usize = 0,
    /// A job was handed over: lower the priority, then take its packets.
    start_pending: bool = false,
    job: bool = false,
    close_pending: bool = false,
    close_abort: bool = false,
    quit: bool = false,
    level: throttle.IoLevel = .normal,
    cancel: ?Cancel = null,
    cancel_seen: bool = false,
    result: ?Result = null,
    prio_note: ?PrioNote = null,
    /// Progress, read by the daemon thread at any time.
    files_done: std.atomic.Value(u32) = .init(0),
    bytes_done: std.atomic.Value(u64) = .init(0),
    /// Packets the writer has handled (all jobs): it makes progress while this grows.
    taken: std.atomic.Value(u64) = .init(0),
    /// Calls of `push`, taken or not (all jobs; the daemon thread's).
    pushes: u64 = 0,

    /// Readable when the queue is half free again, the writer refused a packet or finished the job.
    efd: ?posix.fd_t = null,
    thread: ?std.Thread = null,

    // The writer's own (the thread's; the caller's in the inline mode), from `start` to the result.
    receiver: ?files.Receiver = null,
    /// Tests inject the syscall.
    ioprio: throttle.IoPrio = .{},
    /// Tests: runs on the writer before each packet (a slow disk).
    before_packet: ?*const fn (pkt: []const u8) void = null,

    pub fn init(alloc: std.mem.Allocator) FileWriter {
        return .{ .alloc = alloc };
    }

    /// Stops the thread. A job still running is aborted (its temporary file removed) and the
    /// writer's I/O priority put back, on the writer thread.
    pub fn deinit(self: *FileWriter) void {
        if (self.thread) |t| {
            self.mu.lock();
            self.quit = true;
            self.work_cv.signal();
            self.mu.unlock();
            t.join();
            self.thread = null;
        } else if (self.receiver != null) {
            _ = self.finish(true);
        }
        if (self.efd) |f| posix.close(f);
        self.efd = null;
        for ([_]*Pool{ &self.big, &self.small }) |p| {
            if (p.buf.len > 0) self.alloc.free(p.buf);
            p.buf = &.{};
        }
        if (self.order.len > 0) self.alloc.free(self.order);
        self.order = &.{};
        self.state = .idle;
    }

    /// The queues, the eventfd and the thread, made at the first job.
    fn ensureThread(self: *FileWriter) !void {
        if (self.thread != null) return;
        for ([_]*Pool{ &self.big, &self.small }) |p| {
            if (p.buf.len == 0) p.buf = try self.alloc.alloc(u8, p.cap * p.slot_len);
        }
        if (self.order.len == 0) self.order = try self.alloc.alloc(Desc, slot_count + small_count);
        if (self.efd == null) {
            const rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
            if (linux.E.init(rc) != .SUCCESS) return error.EventFd;
            self.efd = @intCast(rc);
        }
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    /// Hand a begun receiver over; it is the writer's until the result is taken.
    pub fn start(self: *FileWriter, r: files.Receiver, level: throttle.IoLevel) !void {
        std.debug.assert(self.state == .idle);
        if (self.mode == .thread) try self.ensureThread();
        self.files_done.store(0, .monotonic);
        self.bytes_done.store(0, .monotonic);
        self.mu.lock();
        self.receiver = r;
        self.level = level;
        self.job = true;
        self.start_pending = self.mode == .thread;
        self.dropQueued();
        self.close_pending = false;
        self.close_abort = false;
        self.cancel = null;
        self.cancel_seen = false;
        self.result = null;
        self.work_cv.signal();
        self.mu.unlock();
        self.state = .running;
        if (self.mode == .@"inline") self.lower();
    }

    /// A packet of the job (0x87, 0x86, 0x88, 0x07; copied). Never waits: when its queue is full
    /// (the session's pause keeps the data slots from filling while pacing is on) the packet is
    /// not taken (`error.Overflow`) and the job is to be canceled.
    pub fn push(self: *FileWriter, pkt: []const u8) error{Overflow}!void {
        std.debug.assert(self.state == .running);
        self.pushes += 1;
        if (self.mode == .@"inline") return self.handle(pkt);
        std.debug.assert(pkt.len <= packet.max_len);
        const big = pkt.len > small_len or isData(pkt);
        const pool = if (big) &self.big else &self.small;
        self.mu.lock();
        if (pool.count == pool.cap) {
            self.mu.unlock();
            return error.Overflow;
        }
        const i = pool.tail();
        self.mu.unlock();
        // A free slot is the daemon thread's until `count` covers it.
        @memcpy(pool.slot(i)[0..pkt.len], pkt);
        self.mu.lock();
        self.order[(self.order_head + self.order_count) % self.order.len] = .{ .big = big, .len = @intCast(pkt.len) };
        self.order_count += 1;
        pool.count += 1;
        self.work_cv.signal();
        self.mu.unlock();
    }

    fn isData(pkt: []const u8) bool {
        return pkt.len > packet.header_len and pkt[packet.type_offset] == @intFromEnum(packet.Type.data);
    }

    /// Under `mu`.
    fn dropQueued(self: *FileWriter) void {
        self.order_head = 0;
        self.order_count = 0;
        for ([_]*Pool{ &self.big, &self.small }) |p| {
            p.head = 0;
            p.count = 0;
        }
    }

    /// Under `mu`: a queue is not half free.
    fn drainingLocked(self: *const FileWriter) bool {
        return self.big.draining() or self.small.draining();
    }

    /// The job ended on the wire. The result follows once the writer has written what is queued
    /// (`takeResult`); with `abort` (canceled or failed) what is still queued is dropped instead.
    pub fn close(self: *FileWriter, abort: bool) void {
        std.debug.assert(self.state == .running);
        self.state = .closing;
        if (self.mode == .@"inline") {
            const res = self.finish(abort);
            self.mu.lock();
            self.result = res;
            self.mu.unlock();
            return;
        }
        self.mu.lock();
        self.close_pending = true;
        self.close_abort = abort;
        self.work_cv.signal();
        self.mu.unlock();
    }

    /// Packets waiting for the writer (the one it writes included).
    pub fn queued(self: *FileWriter) usize {
        self.mu.lock();
        defer self.mu.unlock();
        return self.order_count;
    }

    /// Pause the sender before its next 0x88: fewer than `pause_below_free` data slots or
    /// `small_pause_below_free` small slots are free.
    pub fn backlogFull(self: *FileWriter) bool {
        if (self.mode != .thread or self.state != .running) return false;
        self.mu.lock();
        defer self.mu.unlock();
        return self.big.free() < pause_below_free or self.small.free() < small_pause_below_free;
    }

    /// The paused sender waits: a queue is not half free yet.
    pub fn backlogDraining(self: *FileWriter) bool {
        if (self.mode != .thread or self.state != .running) return false;
        self.mu.lock();
        defer self.mu.unlock();
        return self.drainingLocked();
    }

    /// Packets handled so far (see `taken`).
    pub fn takenCount(self: *const FileWriter) u64 {
        return self.taken.load(.monotonic);
    }

    pub fn progress(self: *const FileWriter) struct { files: u32, bytes: u64 } {
        return .{ .files = self.files_done.load(.monotonic), .bytes = self.bytes_done.load(.monotonic) };
    }

    /// The first refused packet of the job, once.
    pub fn takeCancel(self: *FileWriter) ?Cancel {
        self.mu.lock();
        defer self.mu.unlock();
        const c = self.cancel;
        self.cancel = null;
        return c;
    }

    pub fn takePrioNote(self: *FileWriter) ?PrioNote {
        self.mu.lock();
        defer self.mu.unlock();
        const n = self.prio_note;
        self.prio_note = null;
        return n;
    }

    /// The job's result once the writer is done with it (the state is idle again then).
    pub fn takeResult(self: *FileWriter) ?Result {
        if (self.state != .closing) return null;
        self.mu.lock();
        const r = self.result;
        self.result = null;
        self.mu.unlock();
        if (r != null) self.state = .idle;
        return r;
    }

    /// Clear the eventfd (the daemon's poll saw it readable).
    pub fn clearWake(self: *FileWriter) void {
        const f = self.efd orelse return;
        var v: u64 = 0;
        _ = posix.read(f, std.mem.asBytes(&v)) catch {};
    }

    // ---- the writer's side ---------------------------------------------------------------

    fn wake(self: *FileWriter) void {
        const f = self.efd orelse return;
        const one: u64 = 1;
        _ = posix.write(f, std.mem.asBytes(&one)) catch {};
    }

    fn note(self: *FileWriter, o: throttle.IoPrio.Outcome) void {
        switch (o) {
            .failed => |f| if (f.log) {
                self.mu.lock();
                self.prio_note = .{ .what = f.what, .err = f.err };
                self.mu.unlock();
            },
            else => {},
        }
    }

    fn lower(self: *FileWriter) void {
        self.note(self.ioprio.lower(self.level));
    }

    /// One packet, as the daemon took them before (parse; 0x87/0x86 entry, 0x88 data, 0x07 end;
    /// a last flag on anything but the 0x07: the sender canceled, this was its last packet).
    fn handle(self: *FileWriter, pkt: []const u8) void {
        const r = &self.receiver.?;
        const h = packet.parseHeader(pkt) orelse return;
        const a: files.Action = switch (h.ty) {
            .folder_info, .file_info => if (packet.parseEntry(pkt)) |e| r.entry(h.ty == .folder_info, e) else .{ .cancel = .bad_name },
            .data => if (packet.dataPayload(pkt)) |d| r.data(d) else .{ .cancel = .unexpected },
            .file_end => r.end(if (pkt.len > packet.file_end_status_offset) pkt[packet.file_end_status_offset] else 0),
            else => .ok,
        };
        if (h.last() and h.ty != .file_end) r.abort();
        self.files_done.store(r.files_done, .monotonic);
        self.bytes_done.store(r.bytes_done, .monotonic);
        switch (a) {
            .cancel => |why| {
                self.mu.lock();
                const first = !self.cancel_seen;
                if (first) {
                    self.cancel_seen = true;
                    self.cancel = .{ .why = why, .at_end = h.ty == .file_end };
                }
                self.mu.unlock();
                if (first) self.wake();
            },
            else => {},
        }
    }

    /// The counts first (deinit leaves the receiver undefined), then abort if asked, the sender's
    /// status, deinit and the priority from before.
    fn finish(self: *FileWriter, abort: bool) Result {
        var r = self.receiver.?;
        self.receiver = null;
        var res = Result{ .files_done = r.files_done, .bytes_done = r.bytes_done, .sender_status = 0 };
        if (abort) r.abort();
        res.sender_status = r.sender_status;
        r.deinit();
        self.note(self.ioprio.restore());
        return res;
    }

    fn loop(self: *FileWriter) void {
        self.mu.lock();
        while (true) {
            if (self.start_pending) {
                self.start_pending = false;
                self.mu.unlock();
                self.lower();
                self.mu.lock();
                continue;
            }
            // Stopped mid-job (or before its end was written): what is queued is dropped, the job
            // aborted. An aborted job drops its queue too: a canceled job publishes no file that
            // was still queued (gate P3 r9 G9-W3).
            if (self.quit and self.job) {
                self.dropQueued();
                self.close_pending = true;
                self.close_abort = true;
            } else if (self.close_pending and self.close_abort) self.dropQueued();
            if (self.order_count > 0) {
                const d = self.order[self.order_head];
                const pool = if (d.big) &self.big else &self.small;
                const pkt = pool.slot(pool.head)[0..d.len];
                self.mu.unlock();
                if (self.before_packet) |f| f(pkt);
                self.handle(pkt);
                _ = self.taken.fetchAdd(1, .monotonic);
                self.mu.lock();
                const was_draining = self.drainingLocked();
                self.order_head = (self.order_head + 1) % self.order.len;
                self.order_count -= 1;
                pool.head = (pool.head + 1) % pool.cap;
                pool.count -= 1;
                // Half free again: the paused sender may come back.
                if (was_draining and !self.drainingLocked()) self.wake();
                continue;
            }
            if (self.job and self.close_pending) {
                const abort = self.close_abort;
                self.mu.unlock();
                const res = self.finish(abort);
                self.mu.lock();
                self.result = res;
                self.job = false;
                self.close_pending = false;
                self.wake();
                continue;
            }
            if (self.quit) break;
            self.work_cv.wait(&self.mu);
        }
        self.mu.unlock();
    }
};

// ---- tests ---------------------------------------------------------------------------------------

const testing = std.testing;

/// A fake ioprio syscall that records the calling thread (`gettid`).
const TidSys = struct {
    var mu: std.Thread.Mutex = .{};
    var calls: [16]struct { op: throttle.Sys, tid: linux.pid_t, prio: usize } = undefined;
    var n: usize = 0;
    var current: usize = throttle.prioValue(throttle.class_be, 4);

    fn reset() void {
        n = 0;
        current = throttle.prioValue(throttle.class_be, 4);
    }

    fn sys(op: throttle.Sys, which: usize, who: usize, prio: usize) usize {
        std.debug.assert(which == 1 and who == 0);
        mu.lock();
        defer mu.unlock();
        if (n < calls.len) calls[n] = .{ .op = op, .tid = linux.gettid(), .prio = prio };
        n += 1;
        if (op == .get) return current;
        current = prio;
        return 0;
    }

    fn count() usize {
        mu.lock();
        defer mu.unlock();
        return n;
    }
};

/// Holds the writer before each 0x88 until `open` (a disk that does not answer).
const Gate = struct {
    var open: std.atomic.Value(bool) = .init(true);
    fn hook(pkt: []const u8) void {
        if (pkt.len > 0x0C and pkt[0x0C] == @intFromEnum(packet.Type.data)) {
            while (!open.load(.acquire)) std.Thread.sleep(std.time.ns_per_ms);
        }
    }
};

const wait_limit_ms: i64 = 5_000;

/// Waits (at most 5 s) for the eventfd and takes the result.
fn waitResult(w: *FileWriter) !Result {
    const until = std.time.milliTimestamp() + wait_limit_ms;
    while (std.time.milliTimestamp() < until) {
        var p = [_]posix.pollfd{.{ .fd = w.efd.?, .events = posix.POLL.IN, .revents = 0 }};
        _ = try posix.poll(&p, 50);
        w.clearWake();
        _ = w.takeCancel();
        if (w.takeResult()) |r| return r;
    }
    return error.TestTimeout;
}

/// A sender the writer keeps up with (the session's pause, in the daemon): waits while the queue is
/// full (5 s at most).
fn pushWait(w: *FileWriter, p: []const u8) !void {
    const until = std.time.milliTimestamp() + wait_limit_ms;
    while (true) {
        w.push(p) catch {
            if (std.time.milliTimestamp() >= until) return error.TestTimeout;
            std.Thread.sleep(std.time.ns_per_ms);
            continue;
        };
        return;
    }
}

fn efdReadable(w: *FileWriter, ms: i32) !bool {
    var p = [_]posix.pollfd{.{ .fd = w.efd.?, .events = posix.POLL.IN, .revents = 0 }};
    return (try posix.poll(&p, ms)) > 0;
}

fn waitFor(w: *FileWriter, comptime pred: fn (*FileWriter) bool) !void {
    const until = std.time.milliTimestamp() + wait_limit_ms;
    while (!pred(w)) {
        if (std.time.milliTimestamp() >= until) return error.TestTimeout;
        std.Thread.sleep(std.time.ns_per_ms);
    }
}

fn tmpRoot(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    return tmp.dir.realpath(".", buf);
}

const fname = [_]u16{ '\\', 'f' };
const times = packet.FileTimes{ .birth = packet.filetime(1), .access = packet.filetime(2), .change = packet.filetime(3) };
const chunk_len: usize = 0x1000;

/// A one-file job of `chunks` data packets of `chunk_len` bytes: begun receiver, the packets.
fn oneFile(into: []const u8, chunks: usize, pkts: *std.ArrayList([]u8)) !files.Receiver {
    var r = try files.Receiver.init(testing.allocator, into, .overwrite);
    errdefer r.deinit();
    try testing.expectEqual(files.Action.ok, r.begin(.{ .total = chunks * chunk_len, .files = 1, .skip = packet.name_skip }));
    const info = packet.fileInfo(9, 2, chunks * chunk_len, times, &fname, 0x800, false);
    try pkts.append(testing.allocator, try testing.allocator.dupe(u8, &info));
    var data: [chunk_len]u8 = undefined;
    var buf: [chunk_len + 0x800]u8 = undefined;
    for (0..chunks) |k| {
        @memset(&data, @truncate(k + 1));
        const p = packet.fileData(&buf, 9, @intCast(3 + k), &data, 0x800, false);
        try pkts.append(testing.allocator, try testing.allocator.dupe(u8, p));
    }
    const end = packet.fileEnd(9, @intCast(3 + chunks), .ok);
    try pkts.append(testing.allocator, try testing.allocator.dupe(u8, &end));
    return r;
}

fn freePackets(pkts: *std.ArrayList([]u8)) void {
    for (pkts.items) |p| testing.allocator.free(p);
    pkts.deinit(testing.allocator);
}

fn dirEmpty(dir: std.fs.Dir) !bool {
    var it = dir.iterate();
    return (try it.next()) == null;
}

test "FileWriter (thread): a job written on the thread gives the same files as inline; the eventfd turns readable at the end" {
    var src = testing.tmpDir(.{ .iterate = true });
    defer src.cleanup();
    const big = try testing.allocator.alloc(u8, 300_000);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i * 7 + i / 251);
    try src.dir.makePath("Top/Sub");
    try src.dir.writeFile(.{ .sub_path = "Top/Sub/big", .data = big });
    try src.dir.writeFile(.{ .sub_path = "Top/x.txt", .data = "seven!!" });
    try src.dir.writeFile(.{ .sub_path = "Top/e", .data = "" });
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const top = try src.dir.realpath("Top", &sb);
    var offer = try files.Offer.init(testing.allocator, &.{top});
    defer offer.deinit();
    for ([_]Mode{ .@"inline", .thread }) |mode| {
        var dst = testing.tmpDir(.{ .iterate = true });
        defer dst.cleanup();
        var db: [std.fs.max_path_bytes]u8 = undefined;
        const into = try tmpRoot(&dst, &db);
        var s = try files.Sender.init(&offer, 0x7000);
        defer s.deinit();
        var buf: [0x8000]u8 = undefined;
        var r = try files.Receiver.init(testing.allocator, into, .rename);
        const first = s.next(&buf, 5, 1).?;
        try testing.expectEqual(files.Action.ok, r.begin(packet.parseSendFiles(first).?));
        var w = FileWriter.init(testing.allocator);
        defer w.deinit();
        w.mode = mode;
        try w.start(r, .normal);
        var seq: u8 = 2;
        while (s.next(&buf, 5, seq)) |p| : (seq +%= 1) try pushWait(&w, p);
        w.close(false);
        const res = if (mode == .thread) try waitResult(&w) else w.takeResult().?;
        try testing.expectEqual(@as(u32, 3), res.files_done);
        try testing.expectEqual(@as(u64, big.len + 7), res.bytes_done);
        try testing.expectEqual(@as(u8, 0), res.sender_status);
        try testing.expectEqual(State.idle, w.state);
        try testing.expect(w.takeCancel() == null);
        for ([_][]const u8{ "Top/Sub/big", "Top/x.txt", "Top/e" }) |f| {
            const a = try src.dir.readFileAlloc(testing.allocator, f, 1 << 20);
            defer testing.allocator.free(a);
            const b = try dst.dir.readFileAlloc(testing.allocator, f, 1 << 20);
            defer testing.allocator.free(b);
            try testing.expectEqualSlices(u8, a, b);
        }
        if (mode == .thread) {
            // Nothing more to say: the eventfd was cleared and stays quiet.
            try testing.expect(!try efdReadable(&w, 0));
        } else try testing.expect(w.efd == null and w.thread == null);
    }
}

test "FileWriter (thread): the writer thread lowers and restores its own I/O priority; the calling thread's is never touched" {
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const into = try tmpRoot(&dst, &db);
    TidSys.reset();
    Gate.open.store(false, .release);
    var pkts: std.ArrayList([]u8) = .empty;
    defer freePackets(&pkts);
    var w = FileWriter.init(testing.allocator);
    defer w.deinit();
    // Before the deinit (a failed check must not leave the writer waiting at the gate).
    defer Gate.open.store(true, .release);
    w.ioprio.sys = TidSys.sys;
    w.before_packet = Gate.hook;
    try w.start(try oneFile(into, 3, &pkts), .idle);
    for (pkts.items) |p| try w.push(p);
    // While the job runs (the writer waits at the first 0x88): lowered, by the writer.
    const Lowered = struct {
        fn f(_: *FileWriter) bool {
            return TidSys.count() >= 2;
        }
    };
    try waitFor(&w, Lowered.f);
    try testing.expectEqual(@as(usize, 2), TidSys.count());
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_idle, 0)), TidSys.current);
    Gate.open.store(true, .release);
    w.close(false);
    const res = try waitResult(&w);
    try testing.expectEqual(@as(u32, 1), res.files_done);
    // get, set IDLE, set the value from before: all on the writer thread, none on this one.
    try testing.expectEqual(@as(usize, 3), TidSys.count());
    const me = linux.gettid();
    const writer_tid = TidSys.calls[0].tid;
    try testing.expect(writer_tid != me);
    for (TidSys.calls[0..3]) |c| try testing.expectEqual(writer_tid, c.tid);
    try testing.expectEqual(throttle.Sys.get, TidSys.calls[0].op);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_idle, 0)), TidSys.calls[1].prio);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), TidSys.calls[2].prio);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), TidSys.current);
    try testing.expect(w.takePrioNote() == null);
}

test "FileWriter (thread): a full ring reports a backlog until it is half free again; the eventfd wakes the loop then" {
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const into = try tmpRoot(&dst, &db);
    Gate.open.store(false, .release);
    var pkts: std.ArrayList([]u8) = .empty;
    defer freePackets(&pkts);
    var w = FileWriter.init(testing.allocator);
    defer w.deinit();
    defer Gate.open.store(true, .release);
    w.before_packet = Gate.hook;
    // 0x86, 6 x 0x88, 0x07.
    try w.start(try oneFile(into, 6, &pkts), .normal);
    try testing.expect(!w.backlogFull() and !w.backlogDraining());
    // The writer takes the 0x86 and waits at the first 0x88: 5 slots used, 3 free.
    for (pkts.items[0..6]) |p| try w.push(p);
    const AtData = struct {
        fn f(x: *FileWriter) bool {
            return x.queued() == 5;
        }
    };
    try waitFor(&w, AtData.f);
    try testing.expect(!w.backlogFull());
    try testing.expect(w.backlogDraining());
    _ = try efdReadable(&w, 0);
    w.clearWake();
    // One more: 2 free, below the pause mark.
    try w.push(pkts.items[6]);
    try testing.expect(w.backlogFull());
    try testing.expect(w.backlogDraining());
    try testing.expect(!try efdReadable(&w, 0));
    // The disk answers: half free again wakes the loop; then no backlog.
    Gate.open.store(true, .release);
    try testing.expect(try efdReadable(&w, @intCast(wait_limit_ms)));
    const Drained = struct {
        fn f(x: *FileWriter) bool {
            return x.queued() == 0;
        }
    };
    try waitFor(&w, Drained.f);
    try testing.expect(!w.backlogFull() and !w.backlogDraining());
    try w.push(pkts.items[7]);
    w.close(false);
    const res = try waitResult(&w);
    try testing.expectEqual(@as(u32, 1), res.files_done);
    try testing.expectEqual(@as(u64, 6 * chunk_len), res.bytes_done);
    // Inline never reports a backlog (it writes in the call).
    var wi = FileWriter.init(testing.allocator);
    wi.mode = .@"inline";
    try testing.expect(!wi.backlogFull() and !wi.backlogDraining());
}

test "FileWriter (thread): close with abort removes the temporary file; a refused packet is reported once, with whether it was the 0x07" {
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const into = try tmpRoot(&dst, &db);
    var pkts: std.ArrayList([]u8) = .empty;
    defer freePackets(&pkts);
    var w = FileWriter.init(testing.allocator);
    defer w.deinit();
    try w.start(try oneFile(into, 4, &pkts), .normal);
    // The 0x86 and two 0x88: a partial file on disk.
    for (pkts.items[0..3]) |p| try w.push(p);
    const Wrote = struct {
        fn f(x: *FileWriter) bool {
            return x.progress().bytes == 2 * chunk_len;
        }
    };
    try waitFor(&w, Wrote.f);
    try testing.expect(!try dirEmpty(dst.dir));
    w.close(true);
    const res = try waitResult(&w);
    try testing.expectEqual(@as(u32, 0), res.files_done);
    try testing.expect(try dirEmpty(dst.dir));
    // A 0x07 before the file is complete: refused (the sender's error), at the end.
    var pk2: std.ArrayList([]u8) = .empty;
    defer freePackets(&pk2);
    try w.start(try oneFile(into, 4, &pk2), .normal);
    try w.push(pk2.items[0]);
    try w.push(pk2.items[1]);
    try w.push(pk2.items[5]);
    w.close(false);
    const Over = struct {
        fn f(x: *FileWriter) bool {
            x.mu.lock();
            defer x.mu.unlock();
            return x.result != null;
        }
    };
    try waitFor(&w, Over.f);
    const c = w.takeCancel().?;
    try testing.expectEqual(files.Reason.sender_error, c.why);
    try testing.expect(c.at_end);
    try testing.expect(w.takeCancel() == null);
    _ = w.takeResult().?;
    try testing.expect(try dirEmpty(dst.dir));
}

test "FileWriter (thread): deinit in the middle of a job stops the thread, aborts the job and restores the priority on the writer thread" {
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const into = try tmpRoot(&dst, &db);
    TidSys.reset();
    var pkts: std.ArrayList([]u8) = .empty;
    defer freePackets(&pkts);
    var w = FileWriter.init(testing.allocator);
    w.ioprio.sys = TidSys.sys;
    try w.start(try oneFile(into, 4, &pkts), .low);
    for (pkts.items[0..3]) |p| try w.push(p);
    const Wrote = struct {
        fn f(x: *FileWriter) bool {
            return x.progress().bytes == 2 * chunk_len;
        }
    };
    try waitFor(&w, Wrote.f);
    w.deinit();
    try testing.expect(w.thread == null);
    try testing.expect(try dirEmpty(dst.dir));
    try testing.expectEqual(@as(usize, 3), TidSys.count());
    try testing.expect(TidSys.calls[2].tid != linux.gettid());
    try testing.expectEqual(TidSys.calls[0].tid, TidSys.calls[2].tid);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), TidSys.current);
}

test "FileWriter (thread, G9-W1): push never waits: a full data queue or a full small queue is error.Overflow while the writer is held" {
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const into = try tmpRoot(&dst, &db);
    Gate.open.store(false, .release);
    var pkts: std.ArrayList([]u8) = .empty;
    defer freePackets(&pkts);
    var w = FileWriter.init(testing.allocator);
    defer w.deinit();
    defer Gate.open.store(true, .release);
    w.before_packet = Gate.hook;
    // 0x86, 10 x 0x88, 0x07: the writer holds the first 0x88; 8 data slots, the 9th 0x88 does not fit.
    try w.start(try oneFile(into, 10, &pkts), .normal);
    for (pkts.items[0..9]) |p| try w.push(p);
    const Held = struct {
        fn f(x: *FileWriter) bool {
            return x.queued() == slot_count;
        }
    };
    try waitFor(&w, Held.f);
    const t0 = std.time.milliTimestamp();
    try testing.expectError(error.Overflow, w.push(pkts.items[9]));
    // The small packets still have their own slots, all of them.
    for (0..small_count) |_| try w.push(pkts.items[11]);
    try testing.expectError(error.Overflow, w.push(pkts.items[11]));
    try testing.expect(std.time.milliTimestamp() - t0 < 1_000);
    try testing.expectEqual(slot_count + small_count, w.queued());
    Gate.open.store(true, .release);
    w.close(true);
    _ = try waitResult(&w);
    try testing.expect(try dirEmpty(dst.dir));
}

/// Lets the writer take a packet (any type) only when the test allows it.
const Counted = struct {
    var allowed: std.atomic.Value(usize) = .init(0);
    var passed: std.atomic.Value(usize) = .init(0);
    fn reset() void {
        allowed.store(0, .release);
        passed.store(0, .release);
    }
    fn allow(n: usize) void {
        _ = allowed.fetchAdd(n, .acq_rel);
    }
    fn hook(_: []const u8) void {
        while (passed.load(.acquire) >= allowed.load(.acquire)) std.Thread.sleep(std.time.ns_per_ms);
        _ = passed.fetchAdd(1, .acq_rel);
    }
};

fn waitQueued(w: *FileWriter, n: usize) !void {
    const until = std.time.milliTimestamp() + wait_limit_ms;
    while (w.queued() != n) {
        if (std.time.milliTimestamp() >= until) return error.TestTimeout;
        std.Thread.sleep(std.time.ns_per_ms);
    }
}

test "FileWriter (thread, G10-W2): a nearly full small queue reports a backlog; it drains until half free, and the eventfd wakes exactly then" {
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const into = try tmpRoot(&dst, &db);
    Counted.reset();
    var pkts: std.ArrayList([]u8) = .empty;
    defer freePackets(&pkts);
    var w = FileWriter.init(testing.allocator);
    defer w.deinit();
    defer Counted.allow(std.math.maxInt(u32));
    w.before_packet = Counted.hook;
    try w.start(try oneFile(into, 1, &pkts), .normal);
    // Small packets the receiver passes over: the small queue alone fills.
    const small = packet.dpAlive(9);
    const full_at = small_count - small_pause_below_free + 1;
    for (0..full_at - 1) |_| try w.push(&small);
    try testing.expect(!w.backlogFull());
    try w.push(&small);
    try testing.expect(w.backlogFull());
    try testing.expect(w.backlogDraining());
    w.clearWake();
    // One packet short of half free: still draining, no wake yet.
    const half = small_count / 2;
    Counted.allow(full_at - (half + 1));
    try waitQueued(&w, half + 1);
    try testing.expect(!w.backlogFull());
    try testing.expect(w.backlogDraining());
    try testing.expect(!try efdReadable(&w, 0));
    Counted.allow(1);
    try waitQueued(&w, half);
    try testing.expect(!w.backlogDraining());
    try testing.expect(try efdReadable(&w, 0));
    Counted.allow(std.math.maxInt(u32));
    w.close(true);
    _ = try waitResult(&w);
    try testing.expect(try dirEmpty(dst.dir));
}

test "FileWriter (inline, G9-W2 FW18): deinit in the middle of a job finishes the receiver: the partial file is removed, nothing leaks" {
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const into = try tmpRoot(&dst, &db);
    var pkts: std.ArrayList([]u8) = .empty;
    defer freePackets(&pkts);
    var w = FileWriter.init(testing.allocator);
    w.mode = .@"inline";
    w.ioprio.sys = TidSys.sys;
    TidSys.reset();
    try w.start(try oneFile(into, 4, &pkts), .low);
    for (pkts.items[0..3]) |p| try w.push(p);
    try testing.expect(!try dirEmpty(dst.dir));
    w.deinit();
    try testing.expect(w.receiver == null);
    try testing.expect(try dirEmpty(dst.dir));
    // Lowered at the start, put back by the deinit.
    try testing.expectEqual(@as(usize, 3), TidSys.count());
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), TidSys.current);
}
