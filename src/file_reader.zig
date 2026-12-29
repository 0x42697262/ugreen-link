// SPDX-License-Identifier: GPL-3.0-or-later
//! The sending side's reader (docs/files.md "Throttling"): the files of a job we send are read on a
//! thread of their own, ahead of the packets, so a disk that is slow (memory pressure, swap, an I/O
//! priority that the disk serves last) never holds up the daemon thread, which forwards the mouse
//! and keyboard and keeps our job stream going.
//!
//! The thread walks the offer's entries in the job's order: for each file it opens it (below its
//! pinned root, no symlinks), queues an `opened` item (or `failed`), then reads it from start to end
//! into a ring of `slot_count` chunk buffers, one `data` item per chunk (`short` when the file ended
//! early). One queue of items keeps them in order. `files.Sender` takes them on the daemon thread
//! without waiting (`front` is null while the next one is not read yet). The thread lowers its own
//! I/O priority (`FileIoPriority`) while it reads a job, drops the pages it has read from the page
//! cache (POSIX_FADV_DONTNEED behind the read position every `files.range_sync_step`, the rest at
//! close) and closes each file after its last chunk.
//!
//! The `inline` mode does the same work in the caller, without a thread, when the caller asks for
//! an item (the simulator tests run on a virtual clock that a real thread would race, and a lone
//! `files.Sender` reads that way).

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const files = @import("files.zig");
const throttle = @import("throttle.zig");

/// Chunk buffers read ahead (16 x 0x80000 bytes = 8 MiB in the daemon).
pub const slot_count: usize = 16;
/// Items queued at most: the data chunks plus one per file opened (a run of empty files).
pub const item_count: usize = 4 * slot_count;
/// A test hook that holds the reads: the thread asks it again after this long.
const hold_retry_ns: u64 = std.time.ns_per_ms;

pub const Mode = enum { thread, @"inline" };

pub const Kind = enum {
    /// The entry was opened and is a regular file; its data items follow (none for an empty file).
    opened,
    /// It cannot be opened or is no regular file any more: the job ends with 0x07 status 2.
    failed,
    /// The file's next `len` bytes, in the next slot of the ring.
    data,
    /// The file ended before its size at the walk (it shrank): status 2.
    short,
};

/// One queued item; `idx` is the entry's index in the offer.
pub const Item = struct { idx: usize, kind: Kind, len: u32 = 0 };

/// The item at the front, with its bytes (valid until `pop`).
pub const View = struct { item: Item, data: []const u8 };

/// An I/O priority call that failed (the first failure only; the daemon logs it).
pub const PrioNote = struct { what: []const u8, err: linux.E };

/// The queued items (`peek`). `stuck`: nothing more is queued before one is taken (the ring is
/// full) or ever (the job's reading is over).
pub const Peek = struct { n: usize, stuck: bool };

const Job = struct { offer: *const files.Offer, chunk: u32, level: throttle.IoLevel };

/// Where the reader is (the reader's own: the thread's, the caller's in the inline mode).
const Cursor = struct {
    /// The job (`FileReader.gen`) this cursor belongs to.
    gen: u64 = 0,
    /// Reading the job (false once its reading is over).
    active: bool = false,
    idx: usize = 0,
    fd: ?posix.fd_t = null,
    left: u64 = 0,
    size: u64 = 0,
    off: u64 = 0,
    dropped: u64 = 0,
};

const Step = enum { progress, held, wait };

pub const FileReader = struct {
    alloc: std.mem.Allocator,
    /// Bytes per slot (the largest chunk a job may use).
    slot_len: usize,
    mode: Mode = .thread,

    // Shared with the reader thread, under `mu`.
    mu: std.Thread.Mutex = .{},
    /// The thread waits for a change of the consumer's (the daemon thread never waits).
    cv: std.Thread.Condition = .{},
    slots: []u8 = &.{},
    items: [item_count]Item = undefined,
    head: usize = 0,
    count: usize = 0,
    /// Data items use the slots in order: `data_count` slots from `data_head`.
    data_head: usize = 0,
    data_count: usize = 0,
    /// Bumped by `start` and `stop`: items of an older job are never queued.
    gen: u64 = 0,
    job: ?Job = null,
    /// Entries below this index are skipped (0x85 code 1): not read on, nothing more queued.
    skip_to: usize = 0,
    /// The job's reading is over (every file read, or one failed): nothing more will be queued.
    over: bool = false,
    quit: bool = false,
    /// Bumped by every change of the consumer's (the thread sleeps until one).
    changes: u64 = 0,
    /// The consumer found nothing ready: the eventfd turns readable at the next item.
    want_wake: bool = false,
    /// The thread is using the offer (its entries, an open below its roots).
    offer_busy: bool = false,
    prio_note: ?PrioNote = null,
    /// Chunks read (all jobs).
    reads: std.atomic.Value(u64) = .init(0),

    /// Readable when an item was queued (or the reading ended) after the consumer found none.
    efd: ?posix.fd_t = null,
    thread: ?std.Thread = null,

    // The reader's own.
    cur: Cursor = .{},
    /// Tests inject the syscall.
    ioprio: throttle.IoPrio = .{},
    /// Tests: runs before each open and read; false holds the reader (a disk that does not answer).
    before_read: ?*const fn () bool = null,

    pub fn init(alloc: std.mem.Allocator, slot_len: usize) FileReader {
        return .{ .alloc = alloc, .slot_len = slot_len };
    }

    /// Stops the thread. A file still open is closed and the reader's I/O priority put back, on the
    /// reader thread.
    pub fn deinit(self: *FileReader) void {
        if (self.thread) |t| {
            self.mu.lock();
            self.quit = true;
            self.changes += 1;
            self.cv.signal();
            self.mu.unlock();
            t.join();
            self.thread = null;
        } else self.leave();
        if (self.efd) |f| posix.close(f);
        self.efd = null;
        if (self.slots.len > 0) self.alloc.free(self.slots);
        self.slots = &.{};
    }

    /// The ring, the eventfd and the thread, made at the first job.
    fn ensure(self: *FileReader) !void {
        if (self.slots.len == 0) self.slots = try self.alloc.alloc(u8, slot_count * self.slot_len);
        if (self.mode != .thread or self.thread != null) return;
        if (self.efd == null) {
            const rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
            if (linux.E.init(rc) != .SUCCESS) return error.EventFd;
            self.efd = @intCast(rc);
        }
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    /// Under `mu`.
    fn dropQueued(self: *FileReader) void {
        self.head = 0;
        self.count = 0;
        self.data_head = 0;
        self.data_count = 0;
    }

    /// Read `offer`'s files ahead in chunks of `chunk` bytes, at I/O priority `level`.
    pub fn start(self: *FileReader, offer: *const files.Offer, chunk: u32, level: throttle.IoLevel) !void {
        if (chunk == 0 or chunk > self.slot_len) return error.InvalidChunk;
        try self.ensure();
        self.mu.lock();
        self.gen += 1;
        self.job = .{ .offer = offer, .chunk = chunk, .level = level };
        self.dropQueued();
        self.skip_to = 0;
        self.over = false;
        self.want_wake = false;
        self.changes += 1;
        self.cv.signal();
        self.mu.unlock();
    }

    /// The job is over: what is queued is dropped; the thread closes its file and puts its I/O
    /// priority back. Never waits for the thread.
    pub fn stop(self: *FileReader) void {
        self.mu.lock();
        const had = self.job != null;
        self.gen += 1;
        self.job = null;
        self.dropQueued();
        self.over = false;
        self.want_wake = false;
        self.changes += 1;
        self.cv.signal();
        self.mu.unlock();
        if (had and self.mode == .@"inline") _ = self.readStep();
    }

    /// The next item, or null while it is not read yet. Never waits (the inline mode reads it now).
    pub fn front(self: *FileReader) ?View {
        if (self.mode == .@"inline") self.pump(1);
        self.mu.lock();
        defer self.mu.unlock();
        if (self.count == 0) {
            self.want_wake = true;
            return null;
        }
        const it = self.items[self.head];
        const data: []const u8 = if (it.kind == .data) self.slots[self.data_head * self.slot_len ..][0..it.len] else &.{};
        return .{ .item = it, .data = data };
    }

    /// Take the front item (its slot is free again).
    pub fn pop(self: *FileReader) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.count == 0) return;
        self.popLocked();
        self.changes += 1;
        self.cv.signal();
    }

    fn popLocked(self: *FileReader) void {
        const it = self.items[self.head];
        self.head = (self.head + 1) % item_count;
        self.count -= 1;
        if (it.kind == .data) {
            self.data_head = (self.data_head + 1) % slot_count;
            self.data_count -= 1;
        }
    }

    /// Entry `idx` is skipped (0x85 code 1): its queued items are dropped and the thread reads no
    /// more of it.
    pub fn skip(self: *FileReader, idx: usize) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.skip_to = @max(self.skip_to, idx + 1);
        while (self.count > 0 and self.items[self.head].idx < self.skip_to) self.popLocked();
        self.changes += 1;
        self.cv.signal();
    }

    /// Nothing is queued and nothing more will be.
    pub fn exhausted(self: *FileReader) bool {
        self.mu.lock();
        defer self.mu.unlock();
        return self.count == 0 and self.over;
    }

    /// Copy the queued items into `out`. The inline mode reads ahead first, until the ring is full.
    pub fn peek(self: *FileReader, out: *[item_count]Item) Peek {
        if (self.mode == .@"inline") self.pump(item_count);
        self.mu.lock();
        defer self.mu.unlock();
        for (0..self.count) |k| out[k] = self.items[(self.head + k) % item_count];
        const stuck = self.over or self.count == item_count or self.data_count == slot_count;
        if (!stuck) self.want_wake = true;
        return .{ .n = self.count, .stuck = stuck };
    }

    /// The thread does not use an offer now (one may be freed).
    pub fn offerFree(self: *FileReader) bool {
        self.mu.lock();
        defer self.mu.unlock();
        return !self.offer_busy;
    }

    pub fn takePrioNote(self: *FileReader) ?PrioNote {
        self.mu.lock();
        defer self.mu.unlock();
        const n = self.prio_note;
        self.prio_note = null;
        return n;
    }

    /// Clear the eventfd (the daemon's poll saw it readable).
    pub fn clearWake(self: *FileReader) void {
        const f = self.efd orelse return;
        var v: u64 = 0;
        _ = posix.read(f, std.mem.asBytes(&v)) catch {};
    }

    // ---- the reader's side ---------------------------------------------------------------

    /// Inline: read until `want` items are queued, the ring is full, the reading is over or a test
    /// hook holds it.
    fn pump(self: *FileReader, want: usize) void {
        while (true) {
            self.mu.lock();
            const have = self.count;
            self.mu.unlock();
            if (have >= want) return;
            if (self.readStep() != .progress) return;
        }
    }

    fn wake(self: *FileReader) void {
        const f = self.efd orelse return;
        const one: u64 = 1;
        _ = posix.write(f, std.mem.asBytes(&one)) catch {};
    }

    /// Under `mu`.
    fn wakeLocked(self: *FileReader) void {
        if (!self.want_wake) return;
        self.want_wake = false;
        self.wake();
    }

    fn note(self: *FileReader, o: throttle.IoPrio.Outcome) void {
        switch (o) {
            .failed => |f| if (f.log) {
                self.mu.lock();
                self.prio_note = .{ .what = f.what, .err = f.err };
                self.mu.unlock();
            },
            else => {},
        }
    }

    fn mayRead(self: *FileReader) bool {
        const h = self.before_read orelse return true;
        return h();
    }

    /// Queue `it` for job `g`; false when that job is over or the entry was skipped meanwhile.
    fn push(self: *FileReader, g: u64, it: Item) bool {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.gen != g or it.idx < self.skip_to) return false;
        self.items[(self.head + self.count) % item_count] = it;
        self.count += 1;
        if (it.kind == .data) self.data_count += 1;
        self.wakeLocked();
        return true;
    }

    /// The pages read leave the page cache too (len 0 = to the end), then the file is closed.
    fn closeFile(self: *FileReader) void {
        const c = &self.cur;
        const fd = c.fd orelse return;
        if (c.size >= files.range_sync_step and c.off > c.dropped) files.fadvise(fd, c.dropped, 0, linux.POSIX_FADV.DONTNEED);
        files.closeFd(fd);
        c.fd = null;
    }

    /// Done with a job: the file closed, the I/O priority from before.
    fn leave(self: *FileReader) void {
        self.closeFile();
        self.note(self.ioprio.restore());
        self.cur.active = false;
    }

    /// The job's reading is over (all read, or a file failed).
    fn finish(self: *FileReader, g: u64) void {
        self.leave();
        self.mu.lock();
        defer self.mu.unlock();
        if (self.gen != g) return;
        self.over = true;
        self.wakeLocked();
    }

    /// One open or one chunk read.
    fn readStep(self: *FileReader) Step {
        const c = &self.cur;
        self.mu.lock();
        const job = self.job;
        const g = self.gen;
        const skip_to = self.skip_to;
        const item_free = self.count < item_count;
        const slot_free = self.data_count < slot_count;
        const slot = (self.data_head + self.data_count) % slot_count;
        // The offer is used only between files (the entries, the open), and only for this job.
        const busy = job != null and c.gen == g and c.fd == null;
        self.offer_busy = busy;
        self.mu.unlock();
        defer if (busy) {
            self.mu.lock();
            self.offer_busy = false;
            self.mu.unlock();
        };
        if (c.gen != g) {
            if (c.active) self.leave();
            c.* = .{ .gen = g };
            const j = job orelse return .wait;
            c.active = true;
            self.note(self.ioprio.lower(j.level));
        }
        const j = job orelse return .wait;
        if (!c.active) return .wait;
        if (c.fd != null and c.idx < skip_to) self.closeFile();
        if (c.fd == null) {
            if (!busy) return .progress;
            const entries = j.offer.entries.items;
            c.idx = @max(c.idx, skip_to);
            while (c.idx < entries.len and entries[c.idx].kind == .dir) c.idx += 1;
            if (c.idx >= entries.len) {
                self.finish(g);
                return .progress;
            }
            if (!item_free) return .wait;
            if (!self.mayRead()) return .held;
            const e = &entries[c.idx];
            const fd = files.openEntry(j.offer, e) orelse {
                if (self.push(g, .{ .idx = c.idx, .kind = .failed })) self.finish(g);
                return .progress;
            };
            if (e.size == 0) {
                files.closeFd(fd);
                _ = self.push(g, .{ .idx = c.idx, .kind = .opened });
                c.idx += 1;
                return .progress;
            }
            c.fd = fd;
            c.left = e.size;
            c.size = e.size;
            c.off = 0;
            c.dropped = 0;
            _ = self.push(g, .{ .idx = c.idx, .kind = .opened });
            return .progress;
        }
        if (!item_free or !slot_free) return .wait;
        if (!self.mayRead()) return .held;
        const n: usize = @intCast(@min(@as(u64, j.chunk), c.left));
        const dst = self.slots[slot * self.slot_len ..][0..n];
        if (files.readFull(c.fd.?, dst) != n) {
            // The file shrank since the walk (`fread` != planned n, @0x15ee4).
            if (self.push(g, .{ .idx = c.idx, .kind = .short })) self.finish(g) else self.closeFile();
            return .progress;
        }
        _ = self.reads.fetchAdd(1, .monotonic);
        c.left -= n;
        c.off += n;
        if (c.off - c.dropped >= files.range_sync_step) {
            files.fadvise(c.fd.?, c.dropped, c.off - c.dropped, linux.POSIX_FADV.DONTNEED);
            c.dropped = c.off;
        }
        _ = self.push(g, .{ .idx = c.idx, .kind = .data, .len = @intCast(n) });
        if (c.left == 0) {
            self.closeFile();
            c.idx += 1;
        }
        return .progress;
    }

    fn loop(self: *FileReader) void {
        while (true) {
            self.mu.lock();
            const seen = self.changes;
            const q = self.quit;
            self.mu.unlock();
            if (q) break;
            switch (self.readStep()) {
                .progress => {},
                .held => std.Thread.sleep(hold_retry_ns),
                .wait => {
                    self.mu.lock();
                    while (!self.quit and self.changes == seen) self.cv.wait(&self.mu);
                    self.mu.unlock();
                },
            }
        }
        self.leave();
    }
};

// ---- tests ---------------------------------------------------------------------------------------

const testing = std.testing;
const packet = @import("packet.zig");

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

/// Holds the reader before each open and read while `held` (a disk that does not answer).
const Hold = struct {
    var held: std.atomic.Value(bool) = .init(false);
    var asked: std.atomic.Value(u32) = .init(0);
    fn hook() bool {
        _ = asked.fetchAdd(1, .acq_rel);
        return !held.load(.acquire);
    }
};

/// Longest real time a test waits for the reader thread.
const wait_limit_ms: i64 = 5_000;
/// Wall-clock bound for a call that must not wait for the disk (loose for a loaded machine).
const no_wait_bound_ms: i64 = 400;
const chunk_len: u32 = 0x7000;

fn waitUntil(ctx: anytype, comptime pred: fn (@TypeOf(ctx)) bool) !void {
    const until = std.time.milliTimestamp() + wait_limit_ms;
    while (!pred(ctx)) {
        if (std.time.milliTimestamp() >= until) return error.TestTimeout;
        std.Thread.sleep(std.time.ns_per_ms);
    }
}

fn efdReadable(r: *FileReader, ms: i32) !bool {
    var p = [_]posix.pollfd{.{ .fd = r.efd.?, .events = posix.POLL.IN, .revents = 0 }};
    return (try posix.poll(&p, ms)) > 0;
}

const Tree = struct {
    tmp: testing.TmpDir,
    big: []u8,
    offer: files.Offer,

    /// Top/ (Sub/big 300 000 bytes, a, e1, e2 empty, x.txt), then big2 (5 chunks + 1 byte).
    fn init() !Tree {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const big = try testing.allocator.alloc(u8, 300_000);
        errdefer testing.allocator.free(big);
        for (big, 0..) |*b, i| b.* = @truncate(i *% 7 +% i / 251);
        try tmp.dir.makePath("Top/Sub");
        try tmp.dir.writeFile(.{ .sub_path = "Top/Sub/big", .data = big });
        try tmp.dir.writeFile(.{ .sub_path = "Top/a", .data = "" });
        try tmp.dir.writeFile(.{ .sub_path = "Top/e1", .data = "" });
        try tmp.dir.writeFile(.{ .sub_path = "Top/e2", .data = "" });
        try tmp.dir.writeFile(.{ .sub_path = "Top/x.txt", .data = "seven!!" });
        try tmp.dir.writeFile(.{ .sub_path = "big2", .data = big[0 .. 5 * chunk_len + 1] });
        var b1: [std.fs.max_path_bytes]u8 = undefined;
        var b2: [std.fs.max_path_bytes]u8 = undefined;
        const top = try tmp.dir.realpath("Top", &b1);
        const big2 = try tmp.dir.realpath("big2", &b2);
        const offer = try files.Offer.init(testing.allocator, &.{ top, big2 });
        return .{ .tmp = tmp, .big = big, .offer = offer };
    }

    fn deinit(self: *Tree) void {
        self.offer.deinit();
        testing.allocator.free(self.big);
        self.tmp.cleanup();
    }
};

const Packets = std.ArrayList([]u8);

fn freePackets(l: *Packets) void {
    for (l.items) |p| testing.allocator.free(p);
    l.deinit(testing.allocator);
}

/// Every packet of a job (0x85 code 1 after packet `skip_at`, a cancel after packet `cancel_at`).
fn collect(s: *files.Sender, skip_at: ?usize, cancel_at: ?usize) !Packets {
    var out: Packets = .empty;
    errdefer freePackets(&out);
    var buf: [chunk_len + 0x800]u8 = undefined;
    var seq: u8 = 1;
    while (s.next(&buf, 7, seq)) |p| : (seq +%= 1) {
        try out.append(testing.allocator, try testing.allocator.dupe(u8, p));
        if (skip_at == out.items.len) s.skipFile();
        if (cancel_at == out.items.len) s.cancel();
    }
    return out;
}

fn inlinePackets(offer: *const files.Offer, skip_at: ?usize, cancel_at: ?usize) !Packets {
    var s = try files.Sender.init(offer, chunk_len);
    defer s.deinit();
    return collect(&s, skip_at, cancel_at);
}

fn expectSame(a: *const Packets, b: *const Packets) !void {
    try testing.expectEqual(a.items.len, b.items.len);
    for (a.items, b.items) |x, y| try testing.expectEqualSlices(u8, x, y);
}

test "FileReader (thread): the packets built from the thread's chunks are those of inline reads, byte for byte: folders, empty files, several chunks, a skipped file, a cancel, a file that shrank or vanished" {
    var t = try Tree.init();
    defer t.deinit();
    var r = FileReader.init(testing.allocator, chunk_len);
    defer r.deinit();
    // Plain; skipped in the middle of the big file (packet 6: its second 0x88) and of big2; canceled
    // in the middle of the big file and on an empty file's 0x86.
    const cases = [_]struct { skip: ?usize, cancel: ?usize }{
        .{ .skip = null, .cancel = null }, .{ .skip = 6, .cancel = null }, .{ .skip = 21, .cancel = null },
        .{ .skip = null, .cancel = 7 },    .{ .skip = null, .cancel = 15 },
    };
    for (cases) |c| {
        var want = try inlinePackets(&t.offer, c.skip, c.cancel);
        defer freePackets(&want);
        var s = try files.Sender.initWith(&t.offer, chunk_len, &r, .normal);
        var got = try collect(&s, c.skip, c.cancel);
        defer freePackets(&got);
        s.deinit();
        try expectSame(&want, &got);
    }
    // The plain job: 0x44, 0x87 Top, 0x87 Sub, 0x86 + 11 x 0x88 (big), 0x86 x 3 (a, e1, e2),
    // 0x86 + 0x88 (x.txt), 0x86 + 6 x 0x88 (big2), 0x07 status 0.
    var plain = try inlinePackets(&t.offer, null, null);
    defer freePackets(&plain);
    try testing.expectEqual(@as(usize, 1 + 2 + 12 + 3 + 2 + 7 + 1), plain.items.len);
    try testing.expectEqual(@as(u8, 0), plain.items[plain.items.len - 1][0x10]);
    // Big shrank to 3 chunks and a bit after the walk; then x.txt vanished: status 2 at the same
    // packet both ways.
    try t.tmp.dir.writeFile(.{ .sub_path = "Top/Sub/big", .data = t.big[0 .. 3 * chunk_len + 5] });
    for (0..2) |k| {
        var want = try inlinePackets(&t.offer, null, null);
        defer freePackets(&want);
        var s = try files.Sender.initWith(&t.offer, chunk_len, &r, .normal);
        var got = try collect(&s, null, null);
        defer freePackets(&got);
        try testing.expectEqual(packet.FileEndStatus.read_error, s.status);
        s.deinit();
        try expectSame(&want, &got);
        if (k == 1) break;
        try t.tmp.dir.writeFile(.{ .sub_path = "Top/Sub/big", .data = t.big });
        try t.tmp.dir.deleteFile("Top/x.txt");
    }
}

test "FileReader (thread, G11-T2): more empty files than the item queue holds, with nobody taking: the queue fills to item_count and stops; drained, everything comes in order" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.makePath("Many");
    const n_files = item_count + 36;
    for (0..n_files) |i| {
        var nb: [16]u8 = undefined;
        try tmp.dir.writeFile(.{ .sub_path = try std.fmt.bufPrint(&nb, "Many/e{d:0>3}", .{i}), .data = "" });
    }
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var offer = try files.Offer.init(testing.allocator, &.{try tmp.dir.realpath("Many", &pb)});
    defer offer.deinit();
    var r = FileReader.init(testing.allocator, chunk_len);
    defer r.deinit();
    try r.start(&offer, chunk_len, .normal);
    var items: [item_count]Item = undefined;
    const deadline = std.time.milliTimestamp() + 5_000;
    var q = r.peek(&items);
    while (!q.stuck and std.time.milliTimestamp() < deadline) : (q = r.peek(&items)) std.Thread.sleep(std.time.ns_per_ms);
    try testing.expect(q.stuck);
    try testing.expectEqual(item_count, q.n);
    // A moment later still full, nothing overwritten.
    std.Thread.sleep(20 * std.time.ns_per_ms);
    try testing.expectEqual(item_count, r.peek(&items).n);
    // Drained: every file's "opened" once, in order (entry 0 is the folder).
    var next_idx: usize = 1;
    const end = std.time.milliTimestamp() + 5_000;
    while (next_idx <= n_files and std.time.milliTimestamp() < end) {
        const v = r.front() orelse {
            std.Thread.sleep(std.time.ns_per_ms);
            continue;
        };
        try testing.expectEqual(Kind.opened, v.item.kind);
        try testing.expectEqual(next_idx, v.item.idx);
        r.pop();
        next_idx += 1;
    }
    try testing.expectEqual(n_files + 1, next_idx);
    r.stop();
}

test "FileReader (thread): a skipped file is read no further: its queued chunks are dropped, the next file follows" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const n_chunks = 4 * slot_count;
    const big = try testing.allocator.alloc(u8, n_chunks * chunk_len);
    defer testing.allocator.free(big);
    @memset(big, 0x5a);
    try tmp.dir.writeFile(.{ .sub_path = "big", .data = big });
    try tmp.dir.writeFile(.{ .sub_path = "small", .data = "tail" });
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    var offer = try files.Offer.init(testing.allocator, &.{ try tmp.dir.realpath("big", &b1), try tmp.dir.realpath("small", &b2) });
    defer offer.deinit();
    var r = FileReader.init(testing.allocator, chunk_len);
    defer r.deinit();
    var s = try files.Sender.initWith(&offer, chunk_len, &r, .normal);
    defer s.deinit();
    var buf: [chunk_len + 0x800]u8 = undefined;
    _ = s.next(&buf, 1, 1).?; // 0x44
    _ = s.next(&buf, 1, 2).?; // 0x86 big
    try testing.expectEqual(@as(u8, 0x88), s.next(&buf, 1, 3).?[0x0C]);
    // The ring fills (16 chunks ahead), then the reader waits.
    const Full = struct {
        fn f(x: *FileReader) bool {
            x.mu.lock();
            defer x.mu.unlock();
            return x.data_count == slot_count;
        }
    };
    try waitUntil(&r, Full.f);
    s.skipFile();
    try packetsEqualInfo(s.next(&buf, 1, 4).?, 0x86);
    try testing.expectEqualStrings("tail", packet.dataPayload(s.next(&buf, 1, 5).?).?);
    try testing.expectEqual(@as(u8, 0x07), s.next(&buf, 1, 6).?[0x0C]);
    // 1 sent + 16 queued + at most the one being read when the skip came, then the small file.
    try testing.expect(r.reads.load(.monotonic) <= 1 + slot_count + 1 + 1);
    try testing.expectEqual(@as(u32, 2), s.files_done);
}

fn packetsEqualInfo(p: []const u8, ty: u8) !void {
    try testing.expectEqual(ty, p[0x0C]);
}

test "FileReader (thread): a held reader never makes front or ready wait; the eventfd turns readable when the held chunk comes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // More than the ring holds after the hold: the reading cannot end (and wake) on its own.
    const big = try testing.allocator.alloc(u8, 4 * slot_count * chunk_len + 3);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 11 +% i / 509);
    try tmp.dir.writeFile(.{ .sub_path = "big", .data = big });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var offer = try files.Offer.init(testing.allocator, &.{try tmp.dir.realpath("big", &pb)});
    defer offer.deinit();
    var r = FileReader.init(testing.allocator, chunk_len);
    defer r.deinit();
    Hold.held.store(false, .release);
    Hold.asked.store(0, .release);
    r.before_read = Hold.hook;
    // Before the deinit (a failed check must not leave the reader held).
    defer Hold.held.store(false, .release);
    var s = try files.Sender.initWith(&offer, chunk_len, &r, .normal);
    defer s.deinit();
    var buf: [chunk_len + 0x800]u8 = undefined;
    var seq: u8 = 1;
    // 0x44, 0x86, the first 0x88.
    while (seq <= 3) : (seq += 1) _ = s.next(&buf, 7, seq).?;
    // The disk stops answering; the ring drains.
    Hold.held.store(true, .release);
    const t0 = std.time.milliTimestamp();
    var waits: usize = 0;
    while (true) {
        switch (s.step(&buf, 7, seq)) {
            .pkt => seq +%= 1,
            .wait => {
                waits += 1;
                if (waits == 50) break;
                std.Thread.sleep(std.time.ns_per_ms);
            },
            .over => return error.TestUnexpectedResult,
        }
        if (std.time.milliTimestamp() - t0 > wait_limit_ms) return error.TestTimeout;
    }
    // Each step returned at once; nothing is ready, so ready() is false for any data at all.
    const t1 = std.time.milliTimestamp();
    try testing.expect(!s.ready(1));
    try testing.expect(s.step(&buf, 7, seq) == .wait);
    try testing.expect(std.time.milliTimestamp() - t1 < no_wait_bound_ms);
    r.clearWake();
    try testing.expect(!try efdReadable(&r, 0));
    Hold.held.store(false, .release);
    try testing.expect(try efdReadable(&r, @intCast(wait_limit_ms)));
    const Ready = struct {
        fn f(x: *files.Sender) bool {
            return x.ready(4 * chunk_len);
        }
    };
    try waitUntil(&s, Ready.f);
    // The rest arrives byte for byte.
    var rest: Packets = .empty;
    defer freePackets(&rest);
    while (s.next(&buf, 7, seq)) |p| : (seq +%= 1) try rest.append(testing.allocator, try testing.allocator.dupe(u8, p));
    var want = try inlinePackets(&offer, null, null);
    defer freePackets(&want);
    const tail = want.items[want.items.len - rest.items.len ..];
    for (tail, rest.items) |a, b| try testing.expectEqualSlices(u8, a, b);
    try testing.expectEqual(@as(usize, 1 + 1 + 4 * slot_count + 1 + 1), want.items.len);
}

test "FileReader: ready() counts the data that can go without the disk, up to the end of the job or a full ring" {
    var t = try Tree.init();
    defer t.deinit();
    var r = FileReader.init(testing.allocator, chunk_len);
    r.mode = .@"inline";
    defer r.deinit();
    Hold.held.store(false, .release);
    r.before_read = Hold.hook;
    var s = try files.Sender.initWith(&t.offer, chunk_len, &r, .normal);
    defer s.deinit();
    var buf: [chunk_len + 0x800]u8 = undefined;
    // Before the 0x44: the reader opens big and reads up to the full ring (16 slots), which is all
    // big has (11 chunks) and more: ready for any amount.
    try testing.expect(s.ready(std.math.maxInt(u64)));
    _ = s.next(&buf, 7, 1).?;
    // Nothing more read from now on. A full ring is ready for any amount (it cannot read more).
    Hold.held.store(true, .release);
    defer Hold.held.store(false, .release);
    try testing.expect(s.ready(std.math.maxInt(u64)));
    for (2..7) |k| _ = s.next(&buf, 7, @intCast(k)).?; // 0x87 x 2, 0x86, 2 x 0x88
    const queued_bytes = 300_000 - 2 * chunk_len;
    // The ring has room again but the disk is held: only what is queued counts.
    try testing.expect(s.ready(queued_bytes));
    try testing.expect(!s.ready(queued_bytes + 1 + 5 * chunk_len + 1 + 7));
}

test "FileReader (thread): the reader thread lowers and restores its own I/O priority; the calling thread's is never touched" {
    var t = try Tree.init();
    defer t.deinit();
    TidSys.reset();
    Hold.held.store(true, .release);
    var r = FileReader.init(testing.allocator, chunk_len);
    defer r.deinit();
    defer Hold.held.store(false, .release);
    r.ioprio.sys = TidSys.sys;
    r.before_read = Hold.hook;
    var s = try files.Sender.initWith(&t.offer, chunk_len, &r, .idle);
    // While the job is read (the reader waits at its first open): lowered, by the reader.
    const Lowered = struct {
        fn f(_: void) bool {
            return TidSys.count() >= 2;
        }
    };
    try waitUntil({}, Lowered.f);
    try testing.expectEqual(@as(usize, 2), TidSys.count());
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_idle, 0)), TidSys.current);
    Hold.held.store(false, .release);
    var got = try collect(&s, null, null);
    defer freePackets(&got);
    s.deinit();
    const Restored = struct {
        fn f(_: void) bool {
            return TidSys.count() >= 3;
        }
    };
    try waitUntil({}, Restored.f);
    // get, set IDLE, set the value from before: all on the reader thread, none on this one.
    try testing.expectEqual(@as(usize, 3), TidSys.count());
    const me = linux.gettid();
    const reader_tid = TidSys.calls[0].tid;
    try testing.expect(reader_tid != me);
    for (TidSys.calls[0..3]) |c| try testing.expectEqual(reader_tid, c.tid);
    try testing.expectEqual(throttle.Sys.get, TidSys.calls[0].op);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_idle, 0)), TidSys.calls[1].prio);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), TidSys.calls[2].prio);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), TidSys.current);
    try testing.expect(r.takePrioNote() == null);
}

test "FileReader (thread): deinit in the middle of a job stops the thread, closes the file and restores the priority on the reader thread" {
    var t = try Tree.init();
    defer t.deinit();
    TidSys.reset();
    var r = FileReader.init(testing.allocator, chunk_len);
    r.ioprio.sys = TidSys.sys;
    var s = try files.Sender.initWith(&t.offer, chunk_len, &r, .low);
    var buf: [chunk_len + 0x800]u8 = undefined;
    for (1..6) |k| _ = s.next(&buf, 7, @intCast(k)).?;
    // The reader has big open (its ring is full, it waits).
    const Open = struct {
        fn f(x: *FileReader) bool {
            x.mu.lock();
            defer x.mu.unlock();
            return x.count > 0 and x.data_count > 0;
        }
    };
    try waitUntil(&r, Open.f);
    // The daemon's order: the reader goes first (the sender only borrows it).
    r.deinit();
    try testing.expect(r.thread == null);
    try testing.expect(r.cur.fd == null);
    try testing.expectEqual(@as(usize, 3), TidSys.count());
    try testing.expect(TidSys.calls[2].tid != linux.gettid());
    try testing.expectEqual(TidSys.calls[0].tid, TidSys.calls[2].tid);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 7)), TidSys.calls[1].prio);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), TidSys.current);
    // The sender's own deinit after that only frees its buffers (stop on a stopped reader).
    s.own_reader = false;
    s.deinit();
}
