// SPDX-License-Identifier: GPL-3.0-or-later
//! The input-capture backend interface (docs/mouse-crossing.md, "Backends").
//!
//! The crossing state machine (`capture.zig`) only talks to this interface, so another way to
//! capture input (an evdev hotkey-only mode, X11 pointer barriers, ...) can be added without
//! touching it. Today the only implementation is the xdg-desktop-portal InputCapture backend
//! (`portal.zig`).
//!
//! Contract:
//! - Everything is non-blocking. The owner polls the descriptors from `pollFds`, then calls
//!   `dispatch`, then drains `nextEvent` until it returns null.
//! - `start` asks for a capture session (it may show a permission dialog). The answer comes as
//!   an event: `.ready` (then `.zones`), or `.closed`.
//! - Input events are delivered only while a capture is active (between `.activated` and
//!   `.deactivated` / `.disabled` / `.closed`). The backend drops input that does not belong to
//!   the current activation.
//! - The compositor may end a capture at any time (its own escape key, a crash of ours): the
//!   backend reports that as `.deactivated` or `.disabled`, never silently.
//! - `release` gives the pointer and keyboard back to the local desktop. It must not block and
//!   must not fail visibly: if the backend cannot reach the compositor, local input comes back
//!   when the backend's connection closes (`stop`).

const std = @import("std");
const posix = std.posix;

/// One output (screen) in the backend's coordinate space.
pub const Zone = struct {
    width: u32,
    height: u32,
    x: i32,
    y: i32,
};

/// A horizontal (y1 == y2) or vertical (x1 == x2) line on the outer edge of the zones,
/// inclusive, in the portal's convention: a right / bottom edge sits at x + width / y + height.
pub const Barrier = struct {
    id: u32,
    x1: i32,
    y1: i32,
    x2: i32,
    y2: i32,
};

pub const Point = struct { x: f64, y: f64 };

pub const max_zones = 16;

pub const CloseReason = enum {
    /// No backend on this desktop (no portal, or the portal has no InputCapture).
    unavailable,
    /// The user refused the permission dialog.
    denied,
    /// The session was closed by the compositor or the portal.
    closed,
    /// The connection to the portal / compositor failed or broke.
    io_error,
};

pub const Event = union(enum) {
    /// The capture session exists and is permitted. `restored`: no dialog was shown.
    /// `restored`: a stored permission was presented (no dialog expected). `remembered`: the
    /// permission will be remembered for the next start (the user allowed it to be).
    /// `token_error`: the restore token could not be saved (so it is not remembered), or the
    /// stored one came from a newer version (removed).
    ready: struct { restored: bool, remembered: bool = false, token_error: ?anyerror = null },
    /// The current zones (after `ready` and after every change). The slice is valid until the
    /// next `dispatch`.
    zones: []const Zone,
    /// Answer to `setBarriers`: how many barriers the backend refused.
    barriers_set: struct { failed: u32 },
    /// The compositor activated the capture: the cursor hit a barrier and is now hidden.
    activated: struct { activation_id: u32, cursor: ?Point, barrier_id: ?u32 },
    /// The capture ended (released by us, or by the compositor).
    deactivated: struct { activation_id: u32 },
    /// Capturing was switched off by the compositor (for example its own escape key). No new
    /// activation until `enable` is called again.
    disabled,
    /// The session is gone. A new `start` is needed.
    closed: CloseReason,

    // ---- input, only while activated -----------------------------------------------------
    /// Relative pointer motion in logical pixels (already accelerated by the compositor).
    motion: struct { dx: f64, dy: f64 },
    /// evdev button code (BTN_LEFT = 0x110, ...).
    button: struct { code: u32, pressed: bool },
    /// Wheel clicks in 1/120 units; positive = down / right.
    scroll_discrete: struct { dx: i32, dy: i32 },
    /// Smooth scroll (touchpad) in logical pixels; positive = down / right.
    scroll: struct { dx: f64, dy: f64 },
    scroll_stop,
    /// evdev key code (KEY_A = 30, ...).
    key: struct { code: u32, pressed: bool },
    /// End of a group of input events that belong together.
    frame,
};

pub const VTable = struct {
    /// Begin a capture session (asynchronous; answered by `.ready` or `.closed`).
    start: *const fn (ptr: *anyopaque) anyerror!void,
    /// End the session and close every connection. Always succeeds; ends any capture.
    stop: *const fn (ptr: *anyopaque) void,
    /// Replace the barriers (answered by `.barriers_set`). Capturing is suspended until
    /// `enable`.
    set_barriers: *const fn (ptr: *anyopaque, barriers: []const Barrier) anyerror!void,
    enable: *const fn (ptr: *anyopaque) anyerror!void,
    disable: *const fn (ptr: *anyopaque) anyerror!void,
    /// End the capture `activation_id`; `cursor`: where the local cursor should reappear.
    release: *const fn (ptr: *anyopaque, activation_id: u32, cursor: ?Point) void,
    /// Descriptors to poll (at most `out.len`); returns how many were written.
    poll_fds: *const fn (ptr: *anyopaque, out: []posix.pollfd) usize,
    /// Read and handle whatever is readable (after poll). Never blocks.
    dispatch: *const fn (ptr: *anyopaque) void,
    next_event: *const fn (ptr: *anyopaque) ?Event,
    /// Short name for status and logs ("portal").
    name: *const fn (ptr: *anyopaque) []const u8,
    /// Why the last session failed, in words (D-Bus error name and message), or "".
    detail: ?*const fn (ptr: *anyopaque) []const u8 = null,
};

pub const CaptureBackend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub fn start(self: CaptureBackend) !void {
        return self.vtable.start(self.ptr);
    }
    pub fn stop(self: CaptureBackend) void {
        self.vtable.stop(self.ptr);
    }
    pub fn setBarriers(self: CaptureBackend, barriers: []const Barrier) !void {
        return self.vtable.set_barriers(self.ptr, barriers);
    }
    pub fn enable(self: CaptureBackend) !void {
        return self.vtable.enable(self.ptr);
    }
    pub fn disable(self: CaptureBackend) !void {
        return self.vtable.disable(self.ptr);
    }
    pub fn release(self: CaptureBackend, activation_id: u32, cursor: ?Point) void {
        self.vtable.release(self.ptr, activation_id, cursor);
    }
    pub fn pollFds(self: CaptureBackend, out: []posix.pollfd) usize {
        return self.vtable.poll_fds(self.ptr, out);
    }
    pub fn dispatch(self: CaptureBackend) void {
        self.vtable.dispatch(self.ptr);
    }
    pub fn nextEvent(self: CaptureBackend) ?Event {
        return self.vtable.next_event(self.ptr);
    }
    pub fn detail(self: CaptureBackend) []const u8 {
        const f = self.vtable.detail orelse return "";
        return f(self.ptr);
    }
    pub fn name(self: CaptureBackend) []const u8 {
        return self.vtable.name(self.ptr);
    }
};

/// The barriers for an exit edge: one per zone whose edge lies on the outer boundary of the
/// union of all zones (nothing can sit beyond it, so the portal accepts it).
/// `exit_edge`: where the cursor leaves this PC. Ids are 1-based zone indexes.
pub const Edge = enum { left, right, top, bottom };

pub fn barriersFor(zones: []const Zone, exit_edge: Edge, out: []Barrier) []Barrier {
    if (zones.len == 0) return out[0..0];
    // Union bounds.
    var min_x: i64 = std.math.maxInt(i64);
    var min_y: i64 = std.math.maxInt(i64);
    var max_x: i64 = std.math.minInt(i64);
    var max_y: i64 = std.math.minInt(i64);
    for (zones) |z| {
        min_x = @min(min_x, z.x);
        min_y = @min(min_y, z.y);
        max_x = @max(max_x, @as(i64, z.x) + z.width);
        max_y = @max(max_y, @as(i64, z.y) + z.height);
    }
    var n: usize = 0;
    for (zones, 0..) |z, i| {
        if (z.width == 0 or z.height == 0) continue;
        const x0: i64 = z.x;
        const y0: i64 = z.y;
        const x1: i64 = x0 + z.width;
        const y1: i64 = y0 + z.height;
        const b: ?Barrier = switch (exit_edge) {
            .right => if (x1 == max_x) .{ .id = 0, .x1 = @intCast(x1), .y1 = @intCast(y0), .x2 = @intCast(x1), .y2 = @intCast(y1 - 1) } else null,
            .left => if (x0 == min_x) .{ .id = 0, .x1 = @intCast(x0), .y1 = @intCast(y0), .x2 = @intCast(x0), .y2 = @intCast(y1 - 1) } else null,
            .bottom => if (y1 == max_y) .{ .id = 0, .x1 = @intCast(x0), .y1 = @intCast(y1), .x2 = @intCast(x1 - 1), .y2 = @intCast(y1) } else null,
            .top => if (y0 == min_y) .{ .id = 0, .x1 = @intCast(x0), .y1 = @intCast(y0), .x2 = @intCast(x1 - 1), .y2 = @intCast(y0) } else null,
        };
        var bar = b orelse continue;
        if (n == out.len) break;
        bar.id = @intCast(i + 1);
        out[n] = bar;
        n += 1;
    }
    return out[0..n];
}

const testing = std.testing;

test "barriersFor: one screen, each edge in the portal's convention" {
    const z = [_]Zone{.{ .width = 1920, .height = 1080, .x = 0, .y = 0 }};
    var buf: [4]Barrier = undefined;
    try testing.expectEqualDeep(&[_]Barrier{.{ .id = 1, .x1 = 1920, .y1 = 0, .x2 = 1920, .y2 = 1079 }}, barriersFor(&z, .right, &buf));
    try testing.expectEqualDeep(&[_]Barrier{.{ .id = 1, .x1 = 0, .y1 = 0, .x2 = 0, .y2 = 1079 }}, barriersFor(&z, .left, &buf));
    try testing.expectEqualDeep(&[_]Barrier{.{ .id = 1, .x1 = 0, .y1 = 1080, .x2 = 1919, .y2 = 1080 }}, barriersFor(&z, .bottom, &buf));
    try testing.expectEqualDeep(&[_]Barrier{.{ .id = 1, .x1 = 0, .y1 = 0, .x2 = 1919, .y2 = 0 }}, barriersFor(&z, .top, &buf));
}

test "barriersFor: two screens side by side; the inner edges get no barrier" {
    const z = [_]Zone{
        .{ .width = 1920, .height = 1080, .x = 0, .y = 0 },
        .{ .width = 2560, .height = 1440, .x = 1920, .y = 0 },
    };
    var buf: [4]Barrier = undefined;
    try testing.expectEqualDeep(&[_]Barrier{.{ .id = 2, .x1 = 4480, .y1 = 0, .x2 = 4480, .y2 = 1439 }}, barriersFor(&z, .right, &buf));
    try testing.expectEqualDeep(&[_]Barrier{.{ .id = 1, .x1 = 0, .y1 = 0, .x2 = 0, .y2 = 1079 }}, barriersFor(&z, .left, &buf));
    // Bottom: the left screen's bottom (1080) is not the union's bottom (1440).
    try testing.expectEqualDeep(&[_]Barrier{.{ .id = 2, .x1 = 1920, .y1 = 1440, .x2 = 4479, .y2 = 1440 }}, barriersFor(&z, .bottom, &buf));
    // Top: both screens touch y = 0.
    try testing.expectEqual(@as(usize, 2), barriersFor(&z, .top, &buf).len);
}

test "barriersFor: only screens on the union's edge qualify" {
    // Screen 1 ends at 1920, screen 2 at 3840: only screen 2 is on the union's right edge.
    const z = [_]Zone{
        .{ .width = 1920, .height = 1080, .x = 0, .y = 0 },
        .{ .width = 1920, .height = 1080, .x = 1920, .y = 540 },
    };
    var buf: [4]Barrier = undefined;
    const r = barriersFor(&z, .right, &buf);
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(@as(u32, 2), r[0].id);
    try testing.expectEqual(@as(usize, 0), barriersFor(&[_]Zone{}, .right, &buf).len);
}
