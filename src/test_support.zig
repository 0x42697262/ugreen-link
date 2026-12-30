// SPDX-License-Identifier: GPL-3.0-or-later
//! Helpers for the tests that run in real time (test builds only): the calling thread's own time
//! and temporary folders in RAM. See docs/building.md, "Running the tests on a slow or busy
//! machine".

const std = @import("std");
const posix = std.posix;
const testing = std.testing;

const schedstat_path = "/proc/thread-self/schedstat";

/// Time the calling thread spent runnable but waiting for a CPU (ns; 0 without schedstat).
fn runDelayNs() u64 {
    const f = std.fs.openFileAbsolute(schedstat_path, .{}) catch return 0;
    defer f.close();
    var buf: [128]u8 = undefined;
    const n = f.read(&buf) catch return 0;
    return parseRunDelay(buf[0..n]) orelse 0;
}

/// The second field of a schedstat line: the time spent runnable but waiting for a CPU (ns).
fn parseRunDelay(text: []const u8) ?u64 {
    var it = std.mem.tokenizeAny(u8, text, " \n");
    _ = it.next() orelse return null;
    return std.fmt.parseInt(u64, it.next() orelse return null, 10) catch null;
}

fn monotonicNs() u64 {
    const ts = posix.clock_gettime(.MONOTONIC) catch unreachable;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// The calling thread's clock without the time it waited for a CPU: running, sleeping and blocking
/// count, a busy machine does not.
pub fn ownNs() u64 {
    return ownFrom(monotonicNs, runDelayNs);
}

/// How often `ownFrom` reads the clock again when a wait for a CPU came between its reads.
const own_read_tries = 8;

/// `clock` minus `delay`, with the same delay read before and after the clock: a wait for a CPU
/// between the two reads would count on one side only.
fn ownFrom(comptime clock: fn () u64, comptime delay: fn () u64) u64 {
    var before = delay();
    for (0..own_read_tries) |_| {
        const wall = clock();
        const after = delay();
        if (after == before) return wall -| after;
        before = after;
    }
    return clock() -| delay();
}

test "ownNs: a wait for a CPU between the clock read and the run-delay read is not taken off the time before it" {
    const Fake = struct {
        var wall: u64 = 100 * std.time.ns_per_ms;
        var delay: u64 = 10 * std.time.ns_per_ms;
        var delay_reads: u32 = 0;
        var clock_reads: u32 = 0;
        var waited = false;
        fn clock() u64 {
            clock_reads += 1;
            return wall;
        }
        // A 5 ms wait for a CPU right after the first clock read.
        fn runDelay() u64 {
            delay_reads += 1;
            if (clock_reads == 1 and !waited) {
                waited = true;
                wall += 5 * std.time.ns_per_ms;
                delay += 5 * std.time.ns_per_ms;
            }
            return delay;
        }
    };
    try testing.expectEqual(@as(u64, 90 * std.time.ns_per_ms), ownFrom(Fake.clock, Fake.runDelay));
    try testing.expectEqual(@as(u32, 3), Fake.delay_reads);
}

test "ownNs: a sleep counts, and the time spent waiting for a CPU is read from schedstat" {
    const t0 = ownNs();
    std.Thread.sleep(20 * std.time.ns_per_ms);
    try testing.expect(ownNs() - t0 >= 20 * std.time.ns_per_ms);
    try testing.expectEqual(@as(?u64, 456), parseRunDelay("123 456 7\n"));
    try testing.expectEqual(@as(?u64, null), parseRunDelay("123"));
    try testing.expectEqual(@as(?u64, null), parseRunDelay(""));
}

/// The files of the real-time tests go to a RAM file system when there is one: what they time is
/// a hand-off between threads, and a busy disk (another build's writeback) must not stretch it.
const ram_tmp_root = "/dev/shm";
const ram_tmp_dir = "ugreen-link-tests";

/// `testing.tmpDir` in RAM (`/dev/shm`), or on disk when there is no RAM file system.
pub fn ramTmpDir(opts: std.fs.Dir.OpenOptions) testing.TmpDir {
    var root = std.fs.openDirAbsolute(ram_tmp_root, .{}) catch return testing.tmpDir(opts);
    defer root.close();
    var parent = root.makeOpenPath(ram_tmp_dir, .{}) catch return testing.tmpDir(opts);
    var sub: @FieldType(testing.TmpDir, "sub_path") = undefined;
    var rnd: [sub.len / 4 * 3]u8 = undefined;
    std.crypto.random.bytes(&rnd);
    _ = std.fs.base64_encoder.encode(&sub, &rnd);
    const dir = parent.makeOpenPath(&sub, opts) catch {
        parent.close();
        return testing.tmpDir(opts);
    };
    return .{ .dir = dir, .parent_dir = parent, .sub_path = sub };
}
