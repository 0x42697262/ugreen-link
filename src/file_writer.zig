//! The receiving side's writer (docs/files.md "Throttling"): the packets of a received file job
//! are written on a thread of their own, so a disk that is slow (or an I/O priority that the disk
//! serves last) never holds up the daemon thread, which forwards the mouse and keyboard.
//!
//! The daemon thread hands each job packet over (copied into a ring of `slot_count` slots of
//! `packet.max_len` bytes); the writer thread runs the `files.Receiver` it owns for the job and
//! lowers its own I/O priority (`FileIoPriority`) while the job runs. When the ring runs low the
//! session pauses the sender (`backlogFull`, `backlogDraining`), as the app's receiver does when its
//! writer ring is full (`GlReceiveAndWriteFile` @0x53e8).
//!
//! The `inline` mode does the same work in the caller, without a thread (the simulator tests run
//! on a virtual clock that a real thread would race).

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const files = @import("files.zig");
const packet = @import("packet.zig");
const throttle = @import("throttle.zig");

/// Slots in the ring, each one packet (4 MiB in all).
pub const slot_count: usize = 8;
/// Fewer free slots than this pause the sender before its next 0x88: that 0x88, the file's 0x07
/// and the next file's 0x86 may still come before the next check.
pub const pause_below_free: usize = 3;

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

pub const FileWriter = struct {
    alloc: std.mem.Allocator,
    mode: Mode = .thread,
    /// Set and read by the daemon thread only.
    state: State = .idle,

    // Shared with the writer thread, under `mu`.
    mu: std.Thread.Mutex = .{},
    /// The writer waits for work; the daemon thread for a free slot.
    work_cv: std.Thread.Condition = .{},
    space_cv: std.Thread.Condition = .{},
    ring: []u8 = &.{},
    lens: [slot_count]u32 = undefined,
    head: usize = 0,
    count: usize = 0,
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

    /// Readable when the writer freed half the ring, refused a packet or finished the job.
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
        if (self.ring.len > 0) self.alloc.free(self.ring);
        self.ring = &.{};
        self.state = .idle;
    }

    /// The ring, the eventfd and the thread, made at the first job.
    fn ensureThread(self: *FileWriter) !void {
        if (self.thread != null) return;
        if (self.ring.len == 0) self.ring = try self.alloc.alloc(u8, slot_count * packet.max_len);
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
        self.head = 0;
        self.count = 0;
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

    /// A packet of the job (0x87, 0x86, 0x88, 0x07; copied). Waits for a free slot when the ring
    /// is full (the session's pause keeps it from filling while pacing is on).
    pub fn push(self: *FileWriter, pkt: []const u8) void {
        std.debug.assert(self.state == .running);
        if (self.mode == .@"inline") return self.handle(pkt);
        std.debug.assert(pkt.len <= packet.max_len);
        self.mu.lock();
        while (self.count == slot_count) self.space_cv.wait(&self.mu);
        const i = (self.head + self.count) % slot_count;
        self.mu.unlock();
        // A free slot is the daemon thread's until `count` covers it.
        @memcpy(self.ring[i * packet.max_len ..][0..pkt.len], pkt);
        self.mu.lock();
        self.lens[i] = @intCast(pkt.len);
        self.count += 1;
        self.work_cv.signal();
        self.mu.unlock();
    }

    /// The job ended on the wire (`abort`: cancelled or failed). The result follows once the
    /// writer has written what is queued (`takeResult`).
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

    /// Packets waiting for the writer.
    pub fn queued(self: *FileWriter) usize {
        self.mu.lock();
        defer self.mu.unlock();
        return self.count;
    }

    fn freeSlots(self: *FileWriter) usize {
        self.mu.lock();
        defer self.mu.unlock();
        return slot_count - self.count;
    }

    /// Pause the sender before its next 0x88.
    pub fn backlogFull(self: *FileWriter) bool {
        return self.mode == .thread and self.state == .running and self.freeSlots() < pause_below_free;
    }

    /// The paused sender waits: the ring is not half free yet.
    pub fn backlogDraining(self: *FileWriter) bool {
        return self.mode == .thread and self.state == .running and self.freeSlots() * 2 < slot_count;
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
    /// a last flag on anything but the 0x07: the sender cancelled, this was its last packet).
    fn handle(self: *FileWriter, pkt: []const u8) void {
        const r = &self.receiver.?;
        const h = packet.parseHeader(pkt) orelse return;
        const a: files.Action = switch (h.ty) {
            .folder_info, .file_info => if (packet.parseEntry(pkt)) |e| r.entry(h.ty == .folder_info, e) else .{ .cancel = .bad_name },
            .data => if (packet.dataPayload(pkt)) |d| r.data(d) else .{ .cancel = .unexpected },
            .file_end => r.end(if (pkt.len > 0x10) pkt[0x10] else 0),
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
            // aborted.
            if (self.quit and self.job) {
                self.count = 0;
                self.close_pending = true;
                self.close_abort = true;
            }
            if (self.count > 0) {
                const i = self.head;
                const pkt = self.ring[i * packet.max_len ..][0..self.lens[i]];
                self.mu.unlock();
                if (self.before_packet) |f| f(pkt);
                self.handle(pkt);
                self.mu.lock();
                self.head = (self.head + 1) % slot_count;
                self.count -= 1;
                self.space_cv.signal();
                // Half free again: the paused sender may come back.
                const free = slot_count - self.count;
                if (free * 2 >= slot_count and (free - 1) * 2 < slot_count) self.wake();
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
        while (s.next(&buf, 5, seq)) |p| : (seq +%= 1) w.push(p);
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
    for (pkts.items) |p| w.push(p);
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
    for (pkts.items[0..6]) |p| w.push(p);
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
    w.push(pkts.items[6]);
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
    w.push(pkts.items[7]);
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
    for (pkts.items[0..3]) |p| w.push(p);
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
    w.push(pk2.items[0]);
    w.push(pk2.items[1]);
    w.push(pk2.items[5]);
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
    for (pkts.items[0..3]) |p| w.push(p);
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
