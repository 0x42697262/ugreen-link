// SPDX-License-Identifier: GPL-3.0-or-later
//! Captured input -> the app's HID reports (docs/mouse-crossing.md section 4).
//!
//! Pure: no I/O, no clock. The capture feeds evdev-level events (`motion`, `button`, `key`,
//! `scroll*`); the session pulls one report per slot with `next`. Every report is one of the
//! shapes the gate allows (`protocol.isAllowedHidReport`): mouse `01 b w dx dy 00 00 00` with one
//! button value, keyboard `02 m u 00..` with one key slot.
//!
//! Rules:
//! - Motion accumulates with its fractional remainder and goes out clamped to +-127 per report;
//!   the rest carries over to the next slot. Nothing is truncated or lost.
//! - Buttons: one value at a time (the app's shape). A press reports its value; a release
//!   reports 0 only when the released button is the one being reported.
//! - Before a button, wheel or key report, the motion accumulated so far goes out first, so a
//!   click lands where the pointer is.
//! - Keys: one slot (the app). A press reports `02 mods usage`; a release reports `02 mods 00`
//!   only when the released key is the one in the slot. With `rollover` 6 (`KeyRollover=6`, the default)
//!   each held key has its own slot (up to 6, usages <= 0x65) and a release sends the rest.
//! - Lazy modifiers: a modifier press is sent only together with the next key, button or wheel
//!   report. A modifier pressed and released with nothing in between is sent as a press then a
//!   release (a tap). So a chord that ends the capture (the return hotkey, the compositor's
//!   escape) never reaches the peer half-pressed.
//! - Repeat folding: a release of key K followed by a press of K before the release went out
//!   cancels both (Hyprland synthesizes repeats as release + press pairs; the peer repeats a held
//!   key itself).
//! - Keys, buttons and modifiers that were already down when the capture started were never
//!   forwarded, so their releases are dropped.
//! - The queue of key / button reports is bounded; on overflow `overflowed` is set and the
//!   owner must end the capture (a press must never be lost after it was sent).

const std = @import("std");
const protocol = @import("protocol.zig");
const keymap = @import("keymap.zig");
const evdev = @import("evdev.zig");

const HidReport = protocol.HidReport;

pub const queue_len = 64;
/// A release and a press of the same key closer than this are one synthetic repeat.
pub const repeat_fold_ms: u64 = 2;
/// The bound of the motion and smooth-scroll accumulators (report units).
pub const accumulator_max: f64 = 1e6;
/// libei discrete scroll: 120 units per wheel click.
pub const v120_per_click: i32 = 120;
/// The most wheel clicks waiting to go out.
pub const wheel_backlog_max: i32 = 10_000;
/// The largest step of one mouse report, as a float for the accumulators.
const step_max_f: f64 = @floatFromInt(protocol.mouse_step_max);

pub const Item = struct {
    report: HidReport,
    /// For a key-up report: the evdev code released (repeat folding).
    released_code: ?u32 = null,
    /// When it was queued (ms; repeat folding).
    at: u64 = 0,
};

pub const Counters = struct {
    reports: u64 = 0,
    keys_dropped: u64 = 0,
    buttons_dropped: u64 = 0,
    repeats_folded: u64 = 0,
};

pub const HidOut = struct {
    /// Multiplier on captured motion (`PointerScale`).
    pointer_scale: f64 = 1.0,
    /// Smooth-scroll pixels per wheel click (`ScrollStep`).
    scroll_step: f64 = 15.0,
    /// The current time in ms, set by the owner before feeding events (repeat folding).
    now: u64 = 0,

    acc_x: f64 = 0,
    acc_y: f64 = 0,
    /// `motionRaw`, drained first.
    slam_x: f64 = 0,
    slam_y: f64 = 0,
    /// Wheel clicks waiting to go out (HID sign: positive = up).
    wheel: i32 = 0,
    /// Discrete scroll remainder in 1/120 units (ei sign: positive = down).
    wheel_v120: i32 = 0,
    /// Smooth scroll remainder in pixels (ei sign).
    smooth: f64 = 0,

    /// Button value of the last mouse report queued (what the peer will hold).
    button: u8 = 0,
    /// evdev code of the button being reported (0 = none).
    button_code: u32 = 0,

    /// Modifier keys down since the capture started (physical).
    mods_down: u8 = 0,
    /// Modifier byte of the last keyboard report queued.
    mods_sent: u8 = 0,
    /// Keys per report: 1 (the app's shape) or up to 6 (`KeyRollover=6`).
    rollover: u8 = 1,
    /// The rollover to use after the next `reset` (a reload while keys are held).
    rollover_next: ?u8 = null,
    /// Usage in the slot (0 = none) and its evdev code (rollover 1).
    slot: u8 = 0,
    slot_code: u32 = 0,
    /// The keys held, in press order, and their evdev codes (rollover > 1).
    keys: [protocol.key_slots]u8 = undefined,
    key_codes: [protocol.key_slots]u32 = undefined,
    n_keys: usize = 0,

    q: [queue_len]Item = undefined,
    q_head: usize = 0,
    q_len: usize = 0,
    overflowed: bool = false,

    counters: Counters = .{},

    /// Forget everything (after a release: the session sends the releases for what the wire
    /// holds). Settings and counters stay.
    pub fn reset(self: *HidOut) void {
        const keep = HidOut{ .pointer_scale = self.pointer_scale, .scroll_step = self.scroll_step, .rollover = self.rollover_next orelse self.rollover, .counters = self.counters, .now = self.now };
        self.* = keep;
    }

    /// Something is waiting to go out.
    pub fn pending(self: *const HidOut) bool {
        return self.q_len > 0 or self.wheel != 0 or @abs(self.acc_x) >= 1 or @abs(self.acc_y) >= 1 or @abs(self.slam_x) >= 1 or @abs(self.slam_y) >= 1;
    }

    // ---- input -----------------------------------------------------------------------------

    pub fn motion(self: *HidOut, dx: f64, dy: f64) void {
        if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return;
        // Bounded: a bogus huge delta cannot overflow the conversions below.
        self.acc_x = std.math.clamp(self.acc_x + dx * self.pointer_scale, -accumulator_max, accumulator_max);
        self.acc_y = std.math.clamp(self.acc_y + dy * self.pointer_scale, -accumulator_max, accumulator_max);
    }

    /// Motion in report units, without `pointer_scale`, on its own queue that goes out before
    /// anything else (the unlinked "slam" to the peer's edge; user motion must not cancel it,
    /// gate E2).
    pub fn motionRaw(self: *HidOut, dx: f64, dy: f64) void {
        if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return;
        self.slam_x = std.math.clamp(self.slam_x + dx, -accumulator_max, accumulator_max);
        self.slam_y = std.math.clamp(self.slam_y + dy, -accumulator_max, accumulator_max);
    }

    pub fn scrollDiscrete(self: *HidOut, v120: i32) void {
        self.wheel_v120 +|= v120;
        const clicks = @divTrunc(self.wheel_v120, v120_per_click);
        self.wheel_v120 -= clicks * v120_per_click;
        self.addWheel(-clicks);
    }

    pub fn scrollSmooth(self: *HidOut, dy: f64) void {
        if (!std.math.isFinite(dy) or self.scroll_step <= 0) return;
        self.smooth = std.math.clamp(self.smooth + dy, -accumulator_max, accumulator_max);
        const clicks: i32 = @intFromFloat(@trunc(self.smooth / self.scroll_step));
        self.smooth -= @as(f64, @floatFromInt(clicks)) * self.scroll_step;
        self.addWheel(-clicks);
    }

    pub fn scrollStop(self: *HidOut) void {
        self.smooth = 0;
        self.wheel_v120 = 0;
    }

    fn addWheel(self: *HidOut, clicks: i32) void {
        if (clicks == 0) return;
        self.syncModifiers();
        self.wheel = std.math.clamp(self.wheel +| clicks, -wheel_backlog_max, wheel_backlog_max);
    }

    pub fn buttonEvent(self: *HidOut, code: u32, pressed: bool) void {
        const v = keymap.button(code) orelse {
            self.counters.buttons_dropped += 1;
            return;
        };
        if (pressed) {
            self.syncModifiers();
            self.flushMotion();
            self.button = v;
            self.button_code = code;
            self.push(.{ .report = self.mouse(0, 0, 0) });
        } else {
            if (code != self.button_code) return;
            self.flushMotion();
            self.button = 0;
            self.button_code = 0;
            self.push(.{ .report = self.mouse(0, 0, 0) });
        }
    }

    pub fn keyEvent(self: *HidOut, code: u32, pressed: bool) void {
        const k = keymap.key(code) orelse {
            if (pressed) self.counters.keys_dropped += 1;
            return;
        };
        switch (k) {
            .modifier => |bit| {
                if (pressed) {
                    self.mods_down |= bit;
                    return;
                }
                const was_down = self.mods_down & bit != 0;
                self.mods_down &= ~bit;
                if (!was_down) return; // pressed before the capture started
                if (self.mods_sent & bit == 0) {
                    // A tap with nothing in between: press, then release.
                    self.pushKey(self.mods_sent | bit, null);
                }
                self.pushKey(self.mods_sent & ~bit, null);
            },
            .usage => |u| {
                if (self.rollover > 1) return self.multiKey(code, u, pressed);
                if (pressed) {
                    // Repeat folding: "release K" still queued and less than `repeat_fold_ms` old,
                    // then "press K": drop both. Hyprland's synthetic repeats come as such a pair from
                    // one timer callback; a human double tap ("ll") is tens of ms apart.
                    if (self.q_len > 0) {
                        const last = &self.q[(self.q_head + self.q_len - 1) % queue_len];
                        if (last.released_code == code and self.now -| last.at <= repeat_fold_ms) {
                            self.q_len -= 1;
                            self.slot = u;
                            self.slot_code = code;
                            self.counters.repeats_folded += 1;
                            return;
                        }
                    }
                    self.flushMotion();
                    self.slot = u;
                    self.slot_code = code;
                    self.pushKey(self.mods_down, null);
                } else {
                    if (code != self.slot_code or self.slot == 0) return;
                    self.slot = 0;
                    self.slot_code = 0;
                    self.pushKey(self.mods_sent, code);
                }
            },
        }
    }

    /// A key with rollover > 1: each held key has its own slot (up to `rollover`); a release
    /// sends the remaining keys. A press beyond the rollover is dropped (its release too). Only
    /// usages up to 0x65 take part (the descriptor's logical max); the others (Lang keys) go out
    /// alone as in the app, after the held keys are released.
    fn multiKey(self: *HidOut, code: u32, u: u8, pressed: bool) void {
        const idx = std.mem.indexOfScalar(u32, self.key_codes[0..self.n_keys], code);
        if (pressed) {
            if (idx != null) return; // already held
            if (self.q_len > 0) {
                const last = &self.q[(self.q_head + self.q_len - 1) % queue_len];
                if (last.released_code == code and self.now -| last.at <= repeat_fold_ms and self.n_keys < self.rollover and u <= protocol.key_slot_max_usage) {
                    self.q_len -= 1;
                    self.keys[self.n_keys] = u;
                    self.key_codes[self.n_keys] = code;
                    self.n_keys += 1;
                    self.counters.repeats_folded += 1;
                    return;
                }
            }
            if (u > protocol.key_slot_max_usage) {
                // Outside the slots' range: the app's one-key report, alone.
                self.flushMotion();
                self.n_keys = 0;
                self.mods_sent = self.mods_down;
                self.push(.{ .report = protocol.keyReport(self.mods_down, u), .at = self.now });
                self.push(.{ .report = protocol.keyReport(self.mods_down, 0), .released_code = code, .at = self.now });
                return;
            }
            if (self.n_keys >= self.rollover or self.n_keys >= protocol.key_slots) {
                self.counters.keys_dropped += 1;
                return;
            }
            self.flushMotion();
            self.keys[self.n_keys] = u;
            self.key_codes[self.n_keys] = code;
            self.n_keys += 1;
            self.pushKey(self.mods_down, null);
        } else {
            const i = idx orelse return;
            std.mem.copyForwards(u8, self.keys[i .. self.n_keys - 1], self.keys[i + 1 .. self.n_keys]);
            std.mem.copyForwards(u32, self.key_codes[i .. self.n_keys - 1], self.key_codes[i + 1 .. self.n_keys]);
            self.n_keys -= 1;
            self.pushKey(self.mods_sent, code);
        }
    }

    // ---- output ----------------------------------------------------------------------------

    /// The next report to send (one per slot), or null if nothing is waiting.
    pub fn next(self: *HidOut) ?HidReport {
        if (@abs(self.slam_x) >= 1 or @abs(self.slam_y) >= 1) {
            const sx = takeStep(&self.slam_x);
            const sy = takeStep(&self.slam_y);
            self.counters.reports += 1;
            return protocol.mouseReport(0, 0, sx, sy);
        }
        if (self.q_len > 0) {
            const it = self.q[self.q_head];
            self.q_head = (self.q_head + 1) % queue_len;
            self.q_len -= 1;
            self.counters.reports += 1;
            return it.report;
        }
        const dx = takeStep(&self.acc_x);
        const dy = takeStep(&self.acc_y);
        const w: i8 = @intCast(std.math.clamp(self.wheel, -protocol.mouse_step_max, protocol.mouse_step_max));
        self.wheel -= w;
        if (dx == 0 and dy == 0 and w == 0) return null;
        self.counters.reports += 1;
        return self.mouse(w, dx, dy);
    }

    // ---- helpers ---------------------------------------------------------------------------

    fn mouse(self: *const HidOut, w: i8, dx: i8, dy: i8) HidReport {
        return protocol.mouseReport(self.button, w, dx, dy);
    }

    /// Up to 127 whole units from an accumulator, toward zero; the rest stays.
    fn takeStep(acc: *f64) i8 {
        const whole = std.math.clamp(@trunc(acc.*), -step_max_f, step_max_f);
        acc.* -= whole;
        return @intFromFloat(whole);
    }

    /// Queue the accumulated motion (and wheel) ahead of a discrete report.
    fn flushMotion(self: *HidOut) void {
        while (true) {
            const dx = takeStep(&self.acc_x);
            const dy = takeStep(&self.acc_y);
            const w: i8 = @intCast(std.math.clamp(self.wheel, -protocol.mouse_step_max, protocol.mouse_step_max));
            self.wheel -= w;
            if (dx == 0 and dy == 0 and w == 0) return;
            self.push(.{ .report = self.mouse(w, dx, dy) });
            if (self.overflowed) return;
        }
    }

    /// Send the held modifiers before a button or wheel report (Ctrl+click, Ctrl+wheel).
    fn syncModifiers(self: *HidOut) void {
        if (self.mods_down == self.mods_sent) return;
        self.flushMotion();
        self.pushKey(self.mods_down, null);
    }

    /// Queue a keyboard report with `mods` and the keys held now.
    fn pushKey(self: *HidOut, mods: u8, released_code: ?u32) void {
        // Motion and wheel queued so far go out first (Ctrl+wheel: the wheel before Ctrl-up).
        self.flushMotion();
        self.mods_sent = mods;
        const r = if (self.rollover > 1) protocol.keyReportMulti(mods, self.keys[0..self.n_keys]) else protocol.keyReport(mods, self.slot);
        self.push(.{ .report = r, .released_code = released_code, .at = self.now });
    }

    fn push(self: *HidOut, it: Item) void {
        if (self.q_len == queue_len) {
            self.overflowed = true;
            return;
        }
        self.q[(self.q_head + self.q_len) % queue_len] = it;
        self.q_len += 1;
    }
};

const testing = std.testing;

fn drain(h: *HidOut, out: []HidReport) []HidReport {
    var n: usize = 0;
    while (h.next()) |r| {
        out[n] = r;
        n += 1;
    }
    return out[0..n];
}

fn mr(b: u8, w: i8, dx: i8, dy: i8) HidReport {
    return protocol.mouseReport(b, w, dx, dy);
}

fn kr(mods: u8, u: u8) HidReport {
    return protocol.keyReport(mods, u);
}

fn expectReports(h: *HidOut, want: []const HidReport) !void {
    var buf: [256]HidReport = undefined;
    const got = drain(h, &buf);
    for (got) |r| try testing.expect(protocol.isAllowedHidReport(&r));
    try testing.expectEqualSlices(HidReport, want, got);
}

test "hidout: motion is split into +-127 steps and nothing is lost" {
    var h = HidOut{};
    h.motion(300, -200);
    try expectReports(&h, &.{ mr(0, 0, 127, -127), mr(0, 0, 127, -73), mr(0, 0, 46, 0) });
}

test "hidout: fractions accumulate across events" {
    var h = HidOut{};
    h.motion(0.4, -0.3);
    try testing.expect(h.next() == null);
    h.motion(0.4, -0.3);
    try testing.expect(h.next() == null);
    h.motion(0.4, -0.5);
    try expectReports(&h, &.{mr(0, 0, 1, -1)});
    // 0.2 / -0.1 remain.
    h.motion(0.8, -0.9);
    try expectReports(&h, &.{mr(0, 0, 1, -1)});
}

test "hidout: pointer scale" {
    var h = HidOut{ .pointer_scale = 0.5 };
    h.motion(10, -4);
    try expectReports(&h, &.{mr(0, 0, 5, -2)});
}

test "hidout: a click carries the motion before it first; drag motion carries the button" {
    var h = HidOut{};
    h.motion(5, 0);
    h.buttonEvent(evdev.btn_left, true);
    h.motion(3, 3);
    h.buttonEvent(evdev.btn_left, false);
    try expectReports(&h, &.{ mr(0, 0, 5, 0), mr(1, 0, 0, 0), mr(1, 0, 3, 3), mr(0, 0, 0, 0) });
}

test "hidout: one button value; releasing a button that is not reported sends nothing" {
    var h = HidOut{};
    h.buttonEvent(evdev.btn_left, true);
    h.buttonEvent(evdev.btn_right, true); // the peer sees left released, right down
    h.buttonEvent(evdev.btn_left, false); // not reported: nothing
    h.buttonEvent(evdev.btn_right, false);
    try expectReports(&h, &.{ mr(1, 0, 0, 0), mr(2, 0, 0, 0), mr(0, 0, 0, 0) });
    // A release of a button pressed before the capture started.
    h.buttonEvent(evdev.btn_middle, false);
    try testing.expect(h.next() == null);
    // Side buttons are dropped.
    h.buttonEvent(0x113, true);
    try testing.expect(h.next() == null);
    try testing.expectEqual(@as(u64, 1), h.counters.buttons_dropped);
}

test "hidout: wheel v120 clicks with the HID sign, remainder kept, stop clears it" {
    var h = HidOut{};
    h.scrollDiscrete(120); // one click down
    try expectReports(&h, &.{mr(0, -1, 0, 0)});
    h.scrollDiscrete(-60);
    try testing.expect(h.next() == null);
    h.scrollDiscrete(-60); // one click up
    try expectReports(&h, &.{mr(0, 1, 0, 0)});
    h.scrollDiscrete(60);
    h.scrollStop();
    h.scrollDiscrete(60);
    try testing.expect(h.next() == null);
}

test "hidout: smooth scroll in ScrollStep units" {
    var h = HidOut{};
    h.scrollSmooth(10);
    try testing.expect(h.next() == null);
    h.scrollSmooth(25); // 35 px: 2 clicks down, 5 px left
    try expectReports(&h, &.{mr(0, -2, 0, 0)});
    h.scrollSmooth(-20); // -15: one click up
    try expectReports(&h, &.{mr(0, 1, 0, 0)});
}

test "hidout: keys use one slot; a release only clears its own key" {
    var h = HidOut{};
    h.keyEvent(30, true); // A
    h.keyEvent(48, true); // B replaces A on the peer
    h.keyEvent(30, false); // A is not in the slot: nothing, B stays held on the peer
    try expectReports(&h, &.{ kr(0, 0x04), kr(0, 0x05) });
    h.keyEvent(48, false);
    try expectReports(&h, &.{kr(0, 0)});
}

test "hidout: modifiers are lazy: sent with the next key, released after it" {
    var h = HidOut{};
    h.keyEvent(29, true); // LCtrl: nothing yet
    try testing.expect(h.next() == null);
    h.keyEvent(46, true); // C
    h.keyEvent(46, false);
    h.keyEvent(29, false);
    try expectReports(&h, &.{ kr(0x01, 0x06), kr(0x01, 0), kr(0, 0) });
}

test "hidout: a modifier chord with nothing between sends nothing until released, then taps" {
    var h = HidOut{};
    // The return hotkey LShift + LAlt: the capture ends on the second press; nothing was sent.
    h.keyEvent(42, true);
    h.keyEvent(56, true);
    try testing.expect(h.next() == null);
    // A Meta tap still reaches the peer as press + release.
    var t = HidOut{};
    t.keyEvent(125, true);
    t.keyEvent(125, false);
    try expectReports(&t, &.{ kr(0x08, 0), kr(0, 0) });
}

test "hidout: Ctrl+click and Ctrl+wheel send the modifier first" {
    var h = HidOut{};
    h.keyEvent(29, true);
    h.buttonEvent(evdev.btn_left, true);
    h.buttonEvent(evdev.btn_left, false);
    h.scrollDiscrete(-120);
    h.keyEvent(29, false);
    try expectReports(&h, &.{ kr(0x01, 0), mr(1, 0, 0, 0), mr(0, 0, 0, 0), mr(0, 1, 0, 0), kr(0, 0) });
}

test "hidout: releases of keys and modifiers held before the capture are dropped" {
    var h = HidOut{};
    h.keyEvent(30, false);
    h.keyEvent(42, false);
    try testing.expect(h.next() == null);
}

test "hidout: Hyprland repeat pairs (release + press of the held key) are folded" {
    var h = HidOut{};
    h.keyEvent(30, true);
    try expectReports(&h, &.{kr(0, 0x04)});
    for (0..5) |_| {
        h.keyEvent(30, false);
        h.keyEvent(30, true);
    }
    try testing.expect(h.next() == null);
    try testing.expectEqual(@as(u64, 5), h.counters.repeats_folded);
    h.keyEvent(30, false);
    try expectReports(&h, &.{kr(0, 0)});
}

test "hidout: unknown keys are dropped and counted" {
    var h = HidOut{};
    h.keyEvent(86, true); // 102ND
    h.keyEvent(86, false);
    try testing.expect(h.next() == null);
    try testing.expectEqual(@as(u64, 1), h.counters.keys_dropped);
}

test "hidout: queue overflow is flagged, never silently wraps" {
    var h = HidOut{};
    for (0..queue_len) |i| h.keyEvent(if (i % 2 == 0) 30 else 48, true);
    try testing.expect(!h.overflowed);
    h.keyEvent(30, true);
    try testing.expect(h.overflowed);
    try testing.expectEqual(@as(usize, queue_len), h.q_len);
}

test "hidout: reset forgets the state but keeps settings and counters" {
    var h = HidOut{ .pointer_scale = 2 };
    h.keyEvent(30, true);
    h.motion(5, 5);
    h.reset();
    try testing.expect(!h.pending());
    try testing.expect(h.next() == null);
    try testing.expectEqual(@as(f64, 2), h.pointer_scale);
    h.keyEvent(30, false); // the slot is forgotten: no release from hidout (the session sends it)
    try testing.expect(h.next() == null);
}

test "hidout: bogus input cannot overflow" {
    var h = HidOut{};
    h.motion(std.math.nan(f64), std.math.nan(f64));
    h.motion(1, std.math.nan(f64));
    try testing.expect(!h.pending()); // non-finite motion is ignored
    h.motion(std.math.inf(f64), 1);
    h.motion(1e300, -1e300);
    h.scrollSmooth(std.math.nan(f64));
    h.scrollDiscrete(std.math.maxInt(i32));
    h.scrollDiscrete(std.math.maxInt(i32));
    var n: usize = 0;
    while (h.next()) |r| : (n += 1) {
        try testing.expect(protocol.isAllowedHidReport(&r));
        if (n > 20000) break;
    }
}

test "hidout: a real double tap is not folded, even with its release still queued" {
    var h = HidOut{};
    h.now = 1000;
    h.keyEvent(38, true); // L
    h.keyEvent(38, false);
    h.now = 1040; // 40 ms later, the release has not gone out yet (queued behind motion)
    h.keyEvent(38, true);
    h.keyEvent(38, false);
    try expectReports(&h, &.{ kr(0, 0x0F), kr(0, 0), kr(0, 0x0F), kr(0, 0) });
    try testing.expectEqual(@as(u64, 0), h.counters.repeats_folded);
}

fn expectReports6(h: *HidOut, want: []const HidReport) !void {
    var buf: [256]HidReport = undefined;
    const got = drain(h, &buf);
    for (got) |r| try testing.expect(protocol.isAllowedHidReportWith(.{ .key_rollover = 6 }, &r));
    try testing.expectEqualSlices(HidReport, want, got);
}

fn km(mods: u8, us: []const u8) HidReport {
    return protocol.keyReportMulti(mods, us);
}

test "hidout 6KRO: overlapping keys are held together; each release sends the rest; 7th key dropped" {
    var h = HidOut{ .rollover = 6 };
    h.keyEvent(30, true); // A
    h.keyEvent(48, true); // B: A stays held
    h.keyEvent(30, false); // A up: B alone
    h.keyEvent(48, false);
    try expectReports6(&h, &.{ km(0, &.{0x04}), km(0, &.{ 0x04, 0x05 }), km(0, &.{0x05}), km(0, &.{}) });
    // Seven keys: the 7th is dropped, and so is its release.
    const codes = [_]u32{ 30, 48, 46, 32, 18, 33, 34 }; // A B C D E F G
    for (codes) |c| h.keyEvent(c, true);
    try testing.expectEqual(@as(u64, 1), h.counters.keys_dropped);
    h.keyEvent(34, false); // G was dropped: nothing
    var buf: [16]HidReport = undefined;
    const got = drain(&h, &buf);
    try testing.expectEqual(@as(usize, 6), got.len);
    try testing.expectEqualSlices(u8, &km(0, &.{ 0x04, 0x05, 0x06, 0x07, 0x08, 0x09 }), &got[5]);
    for (codes[0..6]) |c| h.keyEvent(c, false);
    const rel = drain(&h, &buf);
    try testing.expectEqualSlices(u8, &km(0, &.{}), &rel[rel.len - 1]);
    // A key pressed again while held is not repeated in two slots.
    h.keyEvent(30, true);
    h.keyEvent(30, true);
    try expectReports6(&h, &.{km(0, &.{0x04})});
}

test "hidout 6KRO: modifiers with held keys; repeat folding keeps the other keys; reset keeps the rollover" {
    var h = HidOut{ .rollover = 6 };
    h.keyEvent(42, true); // LShift (lazy)
    h.keyEvent(30, true); // A
    h.keyEvent(48, true); // B
    h.keyEvent(42, false); // Shift up: A and B still held
    try expectReports6(&h, &.{ km(0x02, &.{0x04}), km(0x02, &.{ 0x04, 0x05 }), km(0, &.{ 0x04, 0x05 }) });
    // A synthetic repeat of B (release + press within 2 ms) folds away.
    h.now = 100;
    h.keyEvent(48, false);
    h.keyEvent(48, true);
    try testing.expectEqual(@as(u64, 1), h.counters.repeats_folded);
    try testing.expect(h.next() == null);
    try testing.expectEqual(@as(usize, 2), h.n_keys);
    h.reset();
    try testing.expectEqual(@as(u8, 6), h.rollover);
    try testing.expectEqual(@as(usize, 0), h.n_keys);
}

test "hidout: rollover 1 is unchanged (the app's one slot)" {
    var h = HidOut{};
    h.keyEvent(30, true);
    h.keyEvent(48, true);
    h.keyEvent(30, false);
    h.keyEvent(48, false);
    try expectReports(&h, &.{ kr(0, 0x04), kr(0, 0x05), kr(0, 0) });
}

test "hidout: a rollover below 6 drops the key beyond it" {
    var h = HidOut{ .rollover = 2 };
    h.keyEvent(30, true);
    h.keyEvent(48, true);
    h.keyEvent(46, true); // C: beyond 2
    try testing.expectEqual(@as(u64, 1), h.counters.keys_dropped);
    try expectReports6(&h, &.{ km(0, &.{0x04}), km(0, &.{ 0x04, 0x05 }) });
}

test "hidout 6KRO (gate P3 r5 G5-K3): F16 (0x6B) goes out alone and releases the held keys; a same-ms repeat of it never enters the slots" {
    var h = HidOut{ .rollover = 6 };
    h.keyEvent(30, true); // A
    h.keyEvent(186, true); // F16
    try expectReports6(&h, &.{ km(0, &.{0x04}), kr(0, 0x6b), kr(0, 0) });
    try testing.expectEqual(@as(usize, 0), h.n_keys);
    h.keyEvent(30, false); // A was released by F16's report already: nothing
    try testing.expect(h.next() == null);
    // F16 down, a synthetic repeat pair in the same ms, then A: every report stays allowed.
    var h2 = HidOut{ .rollover = 6 };
    h2.keyEvent(186, true);
    h2.keyEvent(186, false);
    h2.keyEvent(186, true);
    h2.keyEvent(30, true);
    var buf: [32]HidReport = undefined;
    for (drain(&h2, &buf)) |r| try testing.expect(protocol.isAllowedHidReportWith(.{ .key_rollover = 6 }, &r));
    try testing.expect(std.mem.indexOfScalar(u8, h2.keys[0..h2.n_keys], 0x6b) == null);
}
