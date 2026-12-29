// SPDX-License-Identifier: GPL-3.0-or-later
//! The mouse-crossing state machine (docs/mouse-crossing.md sections 2, 5, 6).
//!
//! Pure: it talks to a `CaptureBackend` (the compositor) and to a `Sink` (the session's HID
//! stream), and takes the time as an argument. No I/O of its own, so every transition is
//! unit-tested with fakes.
//!
//! States:
//! - off: crossing disabled, the backend is denied or unavailable, or the compositor's escape
//!   switched it off (until `mouse enable`, or the automatic re-arm: `Config.rearm_after_ms`).
//! - starting: waiting for the backend's session, zones and barriers.
//! - idle: barriers set, but capturing is not enabled (no device, or the link policy forbids it).
//! - armed: capturing is enabled; the cursor is local.
//! - pending: the compositor activated the capture at the barrier (the cursor is hidden);
//!   nothing went to the peer yet. Edge resistance is counted here.
//! - forwarding: captured input goes to the peer as HID reports.
//!
//! The release guarantee (section 6): whenever forwarding ends, for any reason, the session's
//! stream is detached (the session sends the releases for what the wire holds) and the capture
//! is released, so local input comes back.

const std = @import("std");
const backend_mod = @import("capture_backend.zig");
const hidout = @import("hidout.zig");
const protocol = @import("protocol.zig");
const logging = @import("logging.zig");
const limits = @import("limits.zig");
const timing = @import("timing.zig");
const evdev = @import("evdev.zig");
const packet = @import("packet.zig");

const CaptureBackend = backend_mod.CaptureBackend;
pub const Edge = backend_mod.Edge;
const Zone = backend_mod.Zone;
const Barrier = backend_mod.Barrier;
const Point = backend_mod.Point;

pub const State = enum {
    off,
    starting,
    idle,
    armed,
    pending,
    /// Linked: the 0x50 MouseCross is on its way; the cursor stays hidden until it is sent.
    crossing,
    forwarding,

    pub fn name(self: State) []const u8 {
        return @tagName(self);
    }
};

/// Why the state is off, or why the last forwarding ended.
pub const Reason = enum {
    none,
    disabled,
    unavailable,
    denied,
    session_closed,
    io_error,
    no_barrier,
    escaped,
    /// The return hotkey (`ReturnHotkey`, default RSHIFT+RALT).
    hotkey,
    /// The app's LSHIFT+LALT (`AppReturnHotkey=1`).
    app_hotkey,
    compositor,
    link_lost,
    no_device,
    stream_error,
    device_lost,
    stopped,
    overflow,
    watchdog,
    idle_timeout,
    moved_back,
    pending_input,
    pending_timeout,
    too_soon,
    /// Input kept arriving after we released the capture: the session was closed.
    capture_stuck,
    /// The peer sent 0x50: the cursor went to it (or came back from it).
    peer_took,
    /// Unlinked: the tracked peer cursor was pushed back past its entry edge.
    edge_return,
    /// Our 0x50 could not be sent.
    cross_failed,
    /// The compositor activated the capture over and over (a release / activate loop): the
    /// session was closed and is opened again after a pause.
    activation_loop,
    /// The hover guard's overlay got a button or key press: the compositor was not capturing any
    /// more although no signal said so (gate P3 r6 G6-H1).
    capture_lost,

    pub fn name(self: Reason) []const u8 {
        return @tagName(self);
    }
};

/// A chord of up to 4 keys (evdev codes); all must be down, the last one pressed completes it.
pub const Chord = struct {
    codes: [max_keys]u32 = .{0} ** max_keys,
    len: u8 = 0,

    pub const max_keys = 4;
    pub const min_keys = 2;

    pub fn slice(self: *const Chord) []const u32 {
        return self.codes[0..self.len];
    }

    /// "LSHIFT+LALT", "RCTRL+RSHIFT", "LCTRL+F12" (case-insensitive). Names: L/R CTRL, SHIFT,
    /// ALT, META (or SUPER), ESC, F1..F12, SCROLLLOCK, PAUSE.
    pub fn parse(text: []const u8) ?Chord {
        var c = Chord{};
        var it = std.mem.splitScalar(u8, text, '+');
        while (it.next()) |raw| {
            const part = std.mem.trim(u8, raw, " \t");
            const code = keyCode(part) orelse return null;
            if (c.len == c.codes.len) return null;
            for (c.slice()) |x| if (x == code) return null;
            c.codes[c.len] = code;
            c.len += 1;
        }
        if (c.len < min_keys) return null;
        return c;
    }

    fn keyCode(n: []const u8) ?u32 {
        const names = [_]struct { []const u8, u32 }{
            .{ "LCTRL",      evdev.key_leftctrl },
            .{ "LSHIFT",     evdev.key_leftshift },
            .{ "LALT",       evdev.key_leftalt },
            .{ "LMETA",      evdev.key_leftmeta },
            .{ "LSUPER",     evdev.key_leftmeta },
            .{ "RCTRL",      evdev.key_rightctrl },
            .{ "RSHIFT",     evdev.key_rightshift },
            .{ "RALT",       evdev.key_rightalt },
            .{ "RMETA",      evdev.key_rightmeta },
            .{ "RSUPER",     evdev.key_rightmeta },
            .{ "ESC",        evdev.key_esc },
            .{ "SCROLLLOCK", evdev.key_scrolllock },
            .{ "PAUSE",      evdev.key_pause },
        };
        for (names) |e| if (std.ascii.eqlIgnoreCase(n, e[0])) return e[1];
        if (n.len >= 2 and (n[0] == 'F' or n[0] == 'f')) {
            const f = std.fmt.parseInt(u32, n[1..], 10) catch return null;
            if (f >= 1 and f <= evdev.function_keys.len) return evdev.function_keys[f - 1];
        }
        return null;
    }
};

/// Release points: this many px inside the exit edge; farther after a move back inside, a loop or
/// stray input.
const release_inset_px: f64 = 1;
const release_inset_back_px: f64 = 2;
/// The peer's entry point (0x50 coordinates, 0..`packet.max_cross_coord`): this far inside the
/// crossing axis; the middle without screen bounds; the span a position along the edge scales to.
const cross_entry_inset: u16 = 3;
const cross_middle: u16 = (packet.max_cross_coord + 1) / 2;
const cross_span: f64 = packet.max_cross_coord + 1;
/// The peer's entry point lands this many px inside our exit edge.
const peer_entry_inset_px: f64 = 5;
/// Unlinked crossing: the peer cursor is pushed this many px beyond its screen size onto its edge.
const slam_margin_px: f64 = 254;

/// The app's fixed return hotkey: Left Shift + Left Option, here Left Shift + Left Alt
/// (hotkey index 0 of the table @0x10d0c).
/// Opt-in only (`AppReturnHotkey=1`): Left Shift is the switch firmware's default KM hotkey
/// (KmKey L_SHIFT), so it takes no part by default.
pub const app_hotkey = Chord{ .codes = .{ evdev.key_leftshift, evdev.key_leftalt, 0, 0 }, .len = 2 };

/// The default return hotkey: Right Shift + Right Alt (user decision; no left-hand modifier).
pub const default_hotkey = Chord{ .codes = .{ evdev.key_rightshift, evdev.key_rightalt, 0, 0 }, .len = 2 };

pub const Config = struct {
    /// Where the cursor leaves this PC (from BoundaryMode).
    edge: Edge = .right,
    /// Pixels pushed past the edge before crossing (0 = at once).
    edge_resistance: f64 = 40,
    /// Cross into a peer that is not linked (ForceConnected), `MouseCrossingUnlinked`.
    unlinked: bool = false,
    /// The return chord (`ReturnHotkey`); null = none (then only the compositor's escape, the
    /// app hotkey if enabled, or `mouse disable` bring input back).
    hotkey: ?Chord = default_hotkey,
    /// Also accept the app's LSHIFT+LALT (`AppReturnHotkey`).
    app_hotkey: bool = false,
    /// Return after this long without input while forwarding (0 = never).
    idle_release_ms: u64 = 0,
    /// No new crossing for this long after a crossing attempt (@0xff17: 1 s).
    cooldown_ms: u64 = 1000,
    /// No edge logic for this long after becoming the owner again (@0xfe31: 0.3 s).
    quiet_ms: u64 = 300,
    /// Unlinked edge return: the peer's screen in pixels (0 = off). Needs a flat acceleration
    /// profile for the bridge mouse on the peer to be exact.
    peer_w: u32 = 0,
    peer_h: u32 = 0,
    /// Peer pixels per forwarded unit (the peer's pointer speed; 1.0 with a flat profile).
    peer_gain: f64 = 1.0,
    /// Linked: drop captured input for this long after our 0x50 went out (the peer's last
    /// reports still arrive on this PC's bridge mouse until it reads the 0x50).
    cross_grace_ms: u64 = 50,
    /// Linked: give up on a 0x50 that is not sent within this time.
    cross_timeout_ms: u64 = 5000,
    /// The portal answers zones and barriers within this time (the permission dialog before
    /// `ready` has no limit); else the session is closed and opened again.
    answer_ms: u64 = 10_000,
    /// Pending without motion for this long: give the cursor back.
    pending_timeout_ms: u64 = 1000,
    /// Forwarding but nothing drained for this long while input waits: give up.
    watchdog_ms: u64 = 1000,
    /// Input arriving continuously for this long while we do not capture: the compositor still
    /// captures (a Release that did not work). Close the session, which always releases.
    stuck_ms: u64 = 300,
    /// Stray input this long (continuous) before we send a Release for it. Not at once: input
    /// can arrive on the EIS socket before the portal's Activated (Hyprland, M4 hardware test),
    /// and on Hyprland a Release ends the current capture whatever its id.
    stray_release_ms: u64 = 100,
    /// More activations than this within one second: a loop; close the session.
    max_activations_per_s: u32 = 20,
    /// The compositor, for reading its Disabled (`DisabledWhy`): on Hyprland a Disabled while
    /// nothing is captured is never the escape bind.
    compositor: Compositor = .other,
    /// `RearmAfterEscapeS`: after an off that is not the user's (the compositor's escape, an
    /// activation loop, no barrier), crossing comes back on by itself this long after the off;
    /// doubled each time a re-armed session ends in such an off again within this long of
    /// arming (at most 64 times). 0 = never (off until `mouse enable`).
    rearm_after_ms: u64 = 60_000,
    /// A device reopen or a relink re-arms early, this long after it (doubled with the backoff).
    rearm_min_quiet_ms: u64 = 5000,
};

pub const Compositor = enum { other, hyprland };

/// Why the compositor disabled capturing. The portal's Disabled carries no reason; this is read
/// from what came around it (docs/mouse-crossing.md "Disabled and the re-arm"; Hyprland
/// `src/protocols/InputCapture.cpp`, xdph `src/portals/InputCapture.cpp`).
pub const DisabledWhy = enum {
    /// Our own Disable came back (the link or the device went away; Hyprland answers every
    /// Disable with a Disabled). Nothing was captured, so nothing was escaped from.
    own,
    /// A screen change: a zones signal within 2 s before or 1 s after it (Hyprland: a monitor
    /// connected or removed, monitor rules, mirroring, a config reload; DPMS, suspend, the lock
    /// screen and a VT switch disable capturing only through one of these).
    screen_change,
    /// Hyprland, while nothing was captured and no screen change: not the escape bind
    /// (`release_input_capture` only acts on an active capture).
    not_capturing,
    /// The compositor's escape: Hyprland's `release_input_capture` bind (Deactivated, then
    /// Disabled, no screen change), KWin's Meta+Shift+Esc.
    escape,

    pub fn text(self: DisabledWhy) []const u8 {
        return switch (self) {
            .own => "our own Disable came back (link or device gone); nothing was captured",
            .screen_change => "a screen change (monitor added, removed or reconfigured); setting it up again",
            .not_capturing => "nothing was captured and no screen change: not the escape bind; setting it up again",
            .escape => "the compositor's escape (Hyprland release_input_capture bind, KWin Meta+Shift+Esc)",
        };
    }
};

/// A pending automatic re-arm (`Config.rearm_after_ms`).
pub const Rearm = struct {
    /// The off reason it waits on.
    why: Reason,
    off_at: u64,
    /// The quiet time counts from here (the off, or the last captured input after it).
    since: u64,
    /// A device reopen or a relink came since the off (re-arm after `rearm_min_quiet_ms`).
    link: ?[]const u8 = null,
    /// Re-arm with no device reopen or relink, after the cooldown (not for every reason).
    timer: bool = true,
};

/// The session side: where the reports go.
pub const Sink = struct {
    ctx: *anyopaque,
    attach: *const fn (ctx: *anyopaque, src: SourceRef) anyerror!void,
    /// Stop pulling; the session sends the releases for what the wire holds.
    detach: *const fn (ctx: *anyopaque, why: anyerror) void,
    /// Linked: send a 0x50 MouseCross with the entry point (0..4095 each). The result comes back
    /// through `Capture.crossResult`.
    cross: *const fn (ctx: *anyopaque, x: u16, y: u16) anyerror!void,
    /// The 0x50 asked for is no longer wanted (timeout, collision, Deactivated): drop it if it
    /// has not gone out yet (gate X6).
    cancel_cross: *const fn (ctx: *anyopaque) void,
};

/// What the sink pulls from (the session wraps it in its `HidSource`).
pub const SourceRef = struct {
    cap: *Capture,

    pub fn next(self: SourceRef) ?protocol.HidReport {
        const r = self.cap.out.next() orelse return null;
        self.cap.drained +%= 1;
        return r;
    }
    pub fn pending(self: SourceRef) bool {
        return self.cap.state == .forwarding and self.cap.out.pending();
    }
    /// The session ended the stream (send error, device lost, stop).
    pub fn ended(self: SourceRef, why: anyerror) void {
        self.cap.streamEnded(why);
    }
};

pub const Counters = struct {
    activations: u64 = 0,
    /// 0x50 received from the peer.
    peer_crosses: u64 = 0,
    crossings: u64 = 0,
    returns: u64 = 0,
    starts: u64 = 0,
    /// Input events (motion, buttons, keys, scrolls) taken while forwarding.
    inputs: u64 = 0,
};

/// Forwarding this long without any input from the compositor is logged once per crossing (M7 on
/// 60b5523: 51 s forwarding with one report; the log tells "not moved here" from a lost capture).
pub const silent_forwarding_ms: u64 = 10_000;

pub const Capture = struct {
    backend: CaptureBackend,
    sink: Sink,
    cfg: Config = .{},
    out: hidout.HidOut = .{},

    state: State = .off,
    reason: Reason = .disabled,
    /// The last reason forwarding ended.
    last_return: Reason = .none,
    /// The user wants crossing (config or `mouse enable`).
    wanted: bool = false,
    /// From the daemon: a device is open, and the link status.
    has_device: bool = false,
    linked: bool = false,

    zones: [backend_mod.max_zones]Zone = undefined,
    n_zones: usize = 0,
    barriers: [backend_mod.max_zones]Barrier = undefined,
    n_barriers: usize = 0,
    /// `setBarriers` was sent; `enable` follows its answer.
    barriers_pending: bool = false,
    /// Capturing is enabled at the backend.
    enabled: bool = false,

    activation_id: u32 = 0,
    activation_at: ?Point = null,
    /// Pending: motion pushed past the edge (outward positive).
    pushed: f64 = 0,
    pending_since: u64 = 0,
    last_motion: u64 = 0,
    last_input: u64 = 0,
    cooldown_until: u64 = 0,
    quiet_until: u64 = 0,
    /// Retry a closed / broken backend session at this time.
    retry_at: ?u64 = null,
    /// Keys down in the current activation (for the hotkeys), as a small set.
    down: [limits.max_held_keys]u32 = .{0} ** limits.max_held_keys,
    n_down: usize = 0,
    /// Reports pulled by the session (watchdog).
    drained: u32 = 0,
    watch_mark: u32 = 0,
    watch_since: u64 = 0,
    /// Stray input (arriving while not pending or forwarding): start of the current run, and the
    /// last one. Gaps over `stray_gap_ms` start a new run.
    stray_since: ?u64 = null,
    /// Starts of the last stray-input runs (a run: events less than `stray_gap_ms` apart).
    stray_runs: [limits.stray_runs]u64 = .{0} ** limits.stray_runs,
    n_runs: usize = 0,
    /// Activation loops in the last minute (three: off until `mouse enable`).
    loops: [limits.max_activation_loops]u64 = .{0} ** limits.max_activation_loops,
    n_loops: usize = 0,
    /// Activation loop guard: activations in the current one-second window.
    loop_window_start: ?u64 = null,
    loop_count: u32 = 0,
    /// Unlinked edge return: the peer cursor's distance from its entry edge (null = not tracked)
    /// and how far it was pushed back past that edge.
    virt: ?f64 = null,
    back_push: f64 = 0,
    /// Linked crossing: when the 0x50 was requested, and input is dropped until `grace_until`.
    crossing_since: u64 = 0,
    grace_until: u64 = 0,
    /// A release point that overrides the activation point (the peer's entry point).
    release_override: ?Point = null,
    /// A pending activation may cross only from this time on (quiet time, cooldown).
    cross_not_before: u64 = 0,
    /// The edge the current barriers were set for (an edge change while busy is applied after).
    barrier_edge: ?Edge = null,
    /// Forwarding started with a 0x50 (linked): a link loss ends it even with unlinked crossing on.
    crossed_linked: bool = false,
    /// Stray input: the last Release we sent for it (rate limit).
    stray_release_at: ?u64 = null,
    /// The last zones event (Hyprland sends Disabled after a monitor layout change).
    zones_at: ?u64 = null,
    /// A Disabled that may still turn out to be a screen change (decided 1 s later).
    disabled_at: ?u64 = null,
    /// Something was captured when that Disabled came.
    disabled_capturing: bool = false,
    /// The compositor's Deactivated of our active capture (Hyprland sends it right before the
    /// Disabled of its escape bind or a layout change).
    deactivated_at: ?u64 = null,
    /// We called Disable (link policy, device lost) and have not enabled since.
    own_disabled: bool = false,
    /// Hyprland: the last times a Disabled while nothing was captured was set up again (more than
    /// three within a minute is taken as the escape).
    resetups: [limits.max_resetups]u64 = .{0} ** limits.max_resetups,
    n_resetups: usize = 0,
    /// The automatic re-arm waiting for its time, and the backoff of repeated ones.
    rearm: ?Rearm = null,
    rearm_backoff: u3 = 0,
    /// The current session was started by a re-arm.
    rearmed: bool = false,
    /// When capturing was last enabled (armed), for the backoff: a re-armed session that goes
    /// off again within `rearm_after_ms` of arming (or before it armed) doubles the cooldown.
    armed_since: ?u64 = null,
    /// The silent-forwarding line was logged for this crossing.
    silence_logged: bool = false,
    /// The last session's permission: presented from a stored token, and remembered for next time.
    permission_restored: bool = false,
    permission_remembered: bool = false,
    /// Capturing was disabled: barriers must be set again before enabling.
    needs_barriers: bool = false,
    /// Waiting for an answer that has a deadline (zones after ready, a barriers answer).
    waiting_since: ?u64 = null,
    last_stray: u64 = 0,
    now: u64 = 0,

    counters: Counters = .{},
    log_ctx: ?*anyopaque = null,
    log_fn: ?logging.Fn = null,

    pub fn init(backend: CaptureBackend, sink: Sink, cfg: Config) Capture {
        return .{ .backend = backend, .sink = sink, .cfg = cfg };
    }

    fn log(self: *Capture, level: logging.Level, comptime fmt: []const u8, args: anytype) void {
        const f = self.log_fn orelse return;
        var buf: [limits.log_line_bytes]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "mouse: " ++ fmt, args) catch return;
        f(self.log_ctx, level, msg);
    }

    // ---- control -------------------------------------------------------------------------

    /// `mouse enable` / MouseCrossing=1: open a capture session.
    pub fn enable(self: *Capture, now: u64) void {
        self.now = now;
        self.wanted = true;
        if (self.state != .off) return;
        self.startBackend();
    }

    /// `mouse disable`, MouseCrossing=0 or the daemon stops: end everything.
    pub fn disable(self: *Capture, now: u64, why: Reason) void {
        self.now = now;
        self.wanted = false;
        self.retry_at = null;
        self.rearm = null;
        self.rearmed = false;
        // A Disabled still being decided must not turn into an escape (and a re-arm) after the
        // user's own disable (gate P3 r8 G8-R1).
        self.disabled_at = null;
        self.deactivated_at = null;
        if (self.state == .off) {
            self.reason = why;
            return;
        }
        self.endForwarding(why, true);
        self.backend.stop();
        self.goOff(why);
    }

    /// The daemon's view of the device and the link changed.
    pub fn setLink(self: *Capture, now: u64, has_device: bool, linked: bool) void {
        self.now = now;
        if (self.rearm) |*q| if (q.link == null) {
            if (has_device and !self.has_device) q.link = "the device was reopened";
            if (linked and !self.linked) q.link = q.link orelse "the link came back";
            // The early re-arm counts from the reopen or relink (gate P3 r8 G8-R6).
            if (q.link != null) q.since = @max(q.since, now);
        };
        self.has_device = has_device;
        self.linked = linked;
        self.applyPolicy();
    }

    /// The arrangement changed: new barriers (after a crossing ends, if one is active).
    pub fn setEdge(self: *Capture, now: u64, edge: Edge) void {
        self.now = now;
        if (edge == self.cfg.edge) return;
        self.cfg.edge = edge;
        if (self.state == .idle or self.state == .armed) self.setBarriers();
    }

    fn allowed(self: *const Capture) bool {
        return self.has_device and (self.linked or self.cfg.unlinked);
    }

    fn applyPolicy(self: *Capture) void {
        switch (self.state) {
            .idle => if (self.allowed() and !self.barriers_pending and self.disabled_at == null) {
                // A disabled capture lost its barriers (KWin clears them): set them again first.
                if (self.needs_barriers) self.setBarriers() else self.enableBackend();
            },
            .armed => if (!self.allowed()) self.disableBackend(),
            .pending, .crossing, .forwarding => if (!self.allowed() or (self.crossed_linked and !self.linked and self.state == .forwarding)) {
                self.endForwarding(if (self.has_device) .link_lost else .no_device, true);
                self.disableBackend();
            },
            .off, .starting => {},
        }
    }

    fn startBackend(self: *Capture) void {
        self.waiting_since = null;
        self.disabled_at = null;
        self.rearm = null;
        self.own_disabled = false;
        self.counters.starts += 1;
        self.state = .starting;
        self.reason = .none;
        self.n_zones = 0;
        self.barriers_pending = false;
        self.enabled = false;
        self.backend.start() catch |e| {
            self.log(.err, "capture backend {s} failed to start: {s}", .{ self.backend.name(), @errorName(e) });
            self.logStartNote();
            self.goOff(.unavailable);
            return;
        };
        self.logStartNote();
    }

    /// A note from the start itself (the portal: a restore token file it deleted), whether or not
    /// the start then succeeded.
    fn logStartNote(self: *Capture) void {
        const note = self.backend.detail();
        if (note.len > 0) self.log(.warn, "{s}: {s}", .{ self.backend.name(), note });
    }

    fn goOff(self: *Capture, why: Reason) void {
        self.state = .off;
        self.reason = why;
        self.enabled = false;
        self.barriers_pending = false;
        self.log(.info, "off ({s})", .{why.name()});
    }

    fn logDisabled(self: *Capture, why: DisabledWhy) void {
        self.log(if (why == .own) .debug else .info, "capturing disabled ({s}): {s}", .{ @tagName(why), why.text() });
    }

    /// Hyprland: a Disabled while nothing was captured is set up again, at most three times a
    /// minute.
    fn noteResetup(self: *Capture, now: u64) bool {
        const last = limits.max_resetups - 1;
        if (self.n_resetups == limits.max_resetups and now -| self.resetups[0] <= timing.guard_window_ms) {
            self.n_resetups = 0;
            return false;
        }
        std.mem.copyForwards(u64, self.resetups[0..last], self.resetups[1..]);
        self.resetups[last] = now;
        self.n_resetups = @min(self.n_resetups + 1, limits.max_resetups);
        return true;
    }

    /// The cooldown in effect: `rearm_after_ms`, doubled per backoff step.
    fn rearmDelay(self: *const Capture) u64 {
        return self.cfg.rearm_after_ms << self.rearm_backoff;
    }

    fn rearmDue(self: *const Capture, q: Rearm) u64 {
        const full = if (q.timer) q.since +| self.rearmDelay() else std.math.maxInt(u64);
        if (q.link == null) return full;
        return @min(full, q.since +| @min(self.cfg.rearm_min_quiet_ms << self.rearm_backoff, self.rearmDelay()));
    }

    /// An off that is not the user's: crossing comes back by itself (`rearm_after_ms`). The
    /// escape re-arms after the cooldown or at a device reopen / relink; an activation loop or no
    /// barrier only at a reopen / relink (a timer would only repeat them). Never when a new
    /// session could show a permission dialog (the last one was not remembered).
    fn scheduleRearm(self: *Capture, now: u64, why: Reason) void {
        if (self.cfg.rearm_after_ms == 0) return;
        if (!self.permission_remembered) {
            self.log(.warn, "crossing is not re-armed by itself: a new capture session may ask for the permission again; run `ugreen-link mouse enable`", .{});
            return;
        }
        // A re-armed session that went off again before it armed: wait longer next time.
        const short = self.rearmed and (if (self.armed_since) |a| now -| a < self.cfg.rearm_after_ms else true);
        if (short) self.rearm_backoff = @intCast(@min(@as(u4, self.rearm_backoff) + 1, limits.max_rearm_backoff)) else self.rearm_backoff = 0;
        self.rearmed = false;
        const timer = why == .escaped;
        self.rearm = .{ .why = why, .off_at = now, .since = @max(now, @max(self.last_input, @max(self.last_motion, self.last_stray))), .timer = timer };
        if (timer)
            self.log(.info, "crossing comes back on by itself in {d} s, or soon after a device reopen or relink (RearmAfterEscapeS)", .{self.rearmDelay() / std.time.ms_per_s})
        else
            self.log(.info, "crossing comes back on by itself at a device reopen or relink (RearmAfterEscapeS)", .{});
    }

    fn setBarriers(self: *Capture) void {
        const b = backend_mod.barriersFor(self.zones[0..self.n_zones], self.cfg.edge, &self.barriers);
        self.n_barriers = b.len;
        if (b.len == 0) {
            self.log(.warn, "no screen edge on the {s} side can take a barrier", .{@tagName(self.cfg.edge)});
            self.backend.stop();
            self.goOff(.no_barrier);
            self.scheduleRearm(self.now, .no_barrier);
            return;
        }
        self.enabled = false;
        self.backend.setBarriers(b) catch |e| {
            self.log(.err, "setting barriers failed: {s}", .{@errorName(e)});
            self.backend.stop();
            self.goOff(.io_error);
            return;
        };
        self.barriers_pending = true;
        self.waiting_since = self.now;
        self.barrier_edge = self.cfg.edge;
        self.state = .idle;
    }

    fn enableBackend(self: *Capture) void {
        self.needs_barriers = false;
        self.backend.enable() catch |e| {
            self.log(.err, "enabling capture failed: {s}", .{@errorName(e)});
            return;
        };
        self.enabled = true;
        self.own_disabled = false;
        self.state = .armed;
        self.armed_since = self.now;
    }

    fn disableBackend(self: *Capture) void {
        if (self.enabled) {
            self.backend.disable() catch {};
            self.own_disabled = true;
        }
        self.needs_barriers = true;
        self.enabled = false;
        if (self.state != .off and self.state != .starting) self.state = .idle;
    }

    // ---- events from the backend -----------------------------------------------------------

    pub fn onEvent(self: *Capture, now: u64, ev: backend_mod.Event) void {
        self.now = now;
        switch (ev) {
            .ready => |r| {
                self.log(.info, "capture session ready ({s}{s})", .{ self.backend.name(), if (r.restored) ", restored" else "" });
                self.permission_restored = r.restored;
                self.permission_remembered = r.remembered;
                if (r.token_error) |e| self.log(.warn, "restore token problem ({s}): the desktop may ask for the permission again", .{@errorName(e)});
                if (!r.remembered and r.token_error == null) self.log(.warn, "the permission is not remembered: the desktop may ask again at the next start (KDE: tick \"Allow the application to do this without asking next time\")", .{});
                // The zones must follow within `answer_ms`.
                self.waiting_since = now;
            },
            .zones => |zs| {
                self.waiting_since = null;
                const n = @min(zs.len, self.zones.len);
                // A real screen change (not the first zones of a session).
                // On Hyprland any zones signal after the first counts (xdph sends one at every
                // wl_output done); elsewhere the zones must differ (gate P3 r8 G8-R7).
                const changed = n != self.n_zones or !std.mem.eql(u8, std.mem.sliceAsBytes(self.zones[0..n]), std.mem.sliceAsBytes(zs[0..n]));
                const again = self.n_zones > 0 and (self.cfg.compositor == .hyprland or changed);
                @memcpy(self.zones[0..n], zs[0..n]);
                self.n_zones = n;
                // Any zones signal after the first counts as a screen change for a Disabled, even
                // with the same zones: Hyprland's layout change (which disables capturing) makes
                // xdph send ZonesChanged at the next wl_output done, also when nothing moved (a
                // monitor that came back, DPMS hotplug, a config reload).
                if (again) self.zones_at = now;
                if (again and self.disabled_at != null) {
                    self.disabled_at = null;
                    self.logDisabled(.screen_change);
                }
                if (self.state == .pending or self.state == .crossing or self.state == .forwarding) {
                    // The compositor suspends capturing on a zone change. Release too: harmless if
                    // the capture is already gone, and it ends one that is not.
                    self.endForwarding(.compositor, true);
                }
                if (self.state != .off) self.setBarriers();
            },
            .barriers_set => |b| {
                if (!self.barriers_pending) return;
                self.barriers_pending = false;
                self.waiting_since = null;
                if (b.failed >= self.n_barriers) {
                    self.log(.warn, "the compositor refused all {d} barriers", .{self.n_barriers});
                    self.backend.stop();
                    self.goOff(.no_barrier);
                    self.scheduleRearm(now, .no_barrier);
                    return;
                }
                if (self.allowed()) self.enableBackend();
            },
            .activated => |a| self.onActivated(now, a.activation_id, a.cursor),
            .deactivated => |d| {
                if (d.activation_id != self.activation_id) return;
                if (self.state == .pending or self.state == .crossing or self.state == .forwarding) {
                    // Release as well (idempotent): a Deactivated that is not the compositor's
                    // own must not leave the capture on.
                    self.endForwarding(.compositor, true);
                    self.state = if (self.enabled) .armed else .idle;
                    self.deactivated_at = now;
                }
            },
            .disabled => {
                // Something was captured: now, or until the compositor's Deactivated just before
                // (Hyprland sends both at once for its escape bind and a layout change).
                const capturing = self.state == .pending or self.state == .crossing or self.state == .forwarding or
                    (if (self.deactivated_at) |d| now -| d <= timing.deactivated_recent_ms else false);
                self.deactivated_at = null;
                // Forwarding ends at once (releases first), whatever the reason.
                self.endForwarding(.escaped, false);
                self.needs_barriers = true;
                if (self.own_disabled and !capturing) {
                    // The answer to our own Disable: nothing to escape from, nothing to change
                    // (the link or device coming back enables capturing again).
                    self.logDisabled(.own);
                    return;
                }
                self.enabled = false;
                if (self.state != .off and self.state != .starting) self.state = .idle;
                // Hyprland also disables the session after a monitor layout change (with
                // ZonesChanged): then set it up again (gate N6). Otherwise decided in `tick` when
                // no zones signal follows within 1 s (`DisabledWhy`).
                if (self.zones_at) |z| if (now -| z <= timing.zones_recent_ms) {
                    self.logDisabled(.screen_change);
                    if (self.n_zones > 0) self.setBarriers();
                    return;
                };
                self.disabled_at = now;
                self.disabled_capturing = capturing;
            },
            .closed => |why| {
                self.endForwarding(.session_closed, false);
                self.backend.stop();
                const r: Reason = switch (why) {
                    .unavailable => .unavailable,
                    .denied => .denied,
                    .closed => .session_closed,
                    .io_error => .io_error,
                };
                self.goOff(r);
                const d = self.backend.detail();
                if (d.len > 0) self.log(.warn, "why: {s}", .{d});
                if (r == .unavailable) self.log(.err, "{s} offers no usable InputCapture; mouse crossing stays off until `ugreen-link mouse enable`", .{self.backend.name()});
                // A session that broke is reopened after a pause; a refusal is final.
                if (self.wanted and (r == .session_closed or r == .io_error)) self.retry_at = now + timing.capture_retry_ms;
                if (r == .denied or r == .unavailable) self.wanted = false;
                if (r == .denied) self.log(.warn, "the permission was denied: Deny was pressed or the dialog was closed (KDE closes it on Escape or when it loses the request). Run `ugreen-link mouse enable` to ask again", .{});
            },
            .motion => |m| self.onMotion(now, m.dx, m.dy),
            .button => |b| self.onInput(now, .{ .button = .{ .code = b.code, .pressed = b.pressed } }),
            .key => |k| self.onInput(now, .{ .key = .{ .code = k.code, .pressed = k.pressed } }),
            .scroll_discrete => |s| self.onInput(now, .{ .scroll_discrete = s.dy }),
            .scroll => |s| self.onInput(now, .{ .scroll = s.dy }),
            .scroll_stop => self.onInput(now, .scroll_stop),
            .frame => {},
        }
    }

    fn onActivated(self: *Capture, now: u64, id: u32, cursor: ?Point) void {
        self.counters.activations += 1;
        if (cursor) |c| self.log(.debug, "activated {d} at ({d:.1}, {d:.1})", .{ id, c.x, c.y }) else self.log(.debug, "activated {d} (no position)", .{id});
        // A loop (activate, release, activate, .. at every motion at the edge): stop it.
        if (self.loop_window_start == null or now -| self.loop_window_start.? >= timing.activation_window_ms) {
            self.loop_window_start = now;
            self.loop_count = 0;
        }
        self.loop_count += 1;
        if (self.loop_count > self.cfg.max_activations_per_s) {
            self.log(.warn, "{d} activations within a second: stopping the capture session (retry in 5 s)", .{self.loop_count});
            self.loop_window_start = null;
            self.endForwarding(.compositor, true);
            self.backend.release(id, self.releasePoint(release_inset_back_px));
            self.backend.stop();
            self.goOff(.activation_loop);
            // Three loops within a minute: stay off until `mouse enable` (gate P3 X-2).
            const last = limits.max_activation_loops - 1;
            std.mem.copyForwards(u64, self.loops[0..last], self.loops[1..]);
            self.loops[last] = now;
            self.n_loops = @min(self.n_loops + 1, limits.max_activation_loops);
            if (self.n_loops == limits.max_activation_loops and now -| self.loops[0] <= timing.guard_window_ms) {
                self.log(.warn, "three activation loops within a minute: crossing stays off until `ugreen-link mouse enable` or the re-arm", .{});
                self.wanted = false;
                self.n_loops = 0;
                self.scheduleRearm(now, .activation_loop);
            } else if (self.wanted) self.retry_at = now + timing.capture_retry_ms;
            return;
        }
        // The portal passes an Activated only when the previous capture ended (frontend 1.22
        // `on_activated_cb`: only in state ENABLED). While we are pending, crossing or forwarding
        // that means our capture ended without a Deactivated reaching us (the frontend drops it
        // after any Release of ours, and Hyprland ends the capture on a Release of any id): the
        // new activation continues ours. Releasing it would end it again, and Hyprland would
        // activate again at the next motion at the edge: the M4 hardware activation storm.
        if (self.allowed() and (self.state == .pending or self.state == .crossing or self.state == .forwarding)) {
            self.activation_id = id;
            self.stray_since = null;
            self.n_runs = 0;
            if (self.state == .pending) self.last_motion = now;
            return;
        }
        // A rejected activation is released by its own id and does not replace the current one.
        if (self.state != .armed or !self.allowed()) {
            self.backend.release(id, self.releasePoint(0));
            self.noteReleased(now);
            return;
        }
        // Inside the quiet time or the cooldown: keep the capture (releasing would make the
        // compositor activate again on the next motion at the edge, with a notification each time
        // on KDE; and Disable does not reach KWin, gate N1) but do not cross before it is over.
        self.cross_not_before = @max(self.quiet_until, self.cooldown_until);
        if (now < self.cross_not_before) self.last_return = .too_soon;
        self.activation_id = id;
        self.activation_at = self.sanePoint(cursor);
        self.stray_since = null;
        self.n_runs = 0;
        self.state = .pending;
        self.pushed = 0;
        self.pending_since = now;
        self.last_motion = now;
        self.n_down = 0;
        if (self.cfg.edge_resistance <= 0 and now >= self.cross_not_before) self.beginCross(now);
    }

    const Input = union(enum) {
        button: struct { code: u32, pressed: bool },
        key: struct { code: u32, pressed: bool },
        scroll_discrete: i32,
        scroll: f64,
        scroll_stop,
    };

    fn onMotion(self: *Capture, now: u64, dx: f64, dy: f64) void {
        switch (self.state) {
            .pending => {
                const outward: f64 = switch (self.cfg.edge) {
                    .right => dx,
                    .left => -dx,
                    .bottom => dy,
                    .top => -dy,
                };
                if (!std.math.isFinite(outward)) return;
                self.pushed += outward;
                self.last_motion = now;
                if (self.pushed <= -release_inset_back_px) {
                    // Moved back inside: give the cursor back where it left.
                    self.releaseTo(.moved_back, release_inset_back_px);
                    return;
                }
                if (self.pushed >= self.cfg.edge_resistance and now >= self.cross_not_before) self.beginCross(now);
            },
            .forwarding => {
                self.last_input = now;
                self.counters.inputs += 1;
                if (now < self.grace_until) return;
                self.forwardMotion(dx, dy);
            },
            .crossing => {},
            else => self.strayInput(now, "motion"),
        }
    }

    fn onInput(self: *Capture, now: u64, in: Input) void {
        switch (self.state) {
            .pending => {
                // Typing or clicking at the edge: not a crossing. The event itself was captured
                // and is lost locally; the cursor comes back at once.
                const is_press = switch (in) {
                    .key => |k| k.pressed,
                    .button => |b| b.pressed,
                    else => false,
                };
                if (is_press) self.releaseTo(.pending_input, release_inset_px);
            },
            .crossing => switch (in) {
                // The return hotkey works while the 0x50 waits for its grant (gate X4).
                .key => |k| if (k.pressed) {
                    self.noteDown(k.code);
                    const hit = (if (self.cfg.hotkey) |c| self.chordDone(c, k.code) else false) or (self.cfg.app_hotkey and self.chordDone(app_hotkey, k.code));
                    if (hit) self.releaseTo(.hotkey, release_inset_px); // cancels the 0x50 too
                } else self.noteUp(k.code),
                else => {},
            },
            .forwarding => {
                self.last_input = now;
                self.counters.inputs += 1;
                if (now < self.grace_until) return;
                switch (in) {
                    .key => |k| {
                        self.out.now = now;
                        if (k.pressed) {
                            self.noteDown(k.code);
                            if (self.cfg.hotkey) |c| if (self.chordDone(c, k.code)) return self.returnHome(.hotkey);
                            if (self.cfg.app_hotkey and self.chordDone(app_hotkey, k.code)) return self.returnHome(.app_hotkey);
                        } else self.noteUp(k.code);
                        self.out.keyEvent(k.code, k.pressed);
                    },
                    .button => |b| self.out.buttonEvent(b.code, b.pressed),
                    .scroll_discrete => |v| self.out.scrollDiscrete(v),
                    .scroll => |v| self.out.scrollSmooth(v),
                    .scroll_stop => self.out.scrollStop(),
                }
                if (self.out.overflowed) self.returnHome(.overflow);
            },
            else => {
                // A key or button press while we do not capture: a hidden capture eats the user's
                // typing; give it back at once (switch-twice-2: keyboard-only input resumes after
                // one lost key, no mouse move needed). Releases and scrolls count as stray input.
                const press = switch (in) {
                    .key => |k| k.pressed,
                    .button => |b| b.pressed,
                    else => false,
                };
                self.strayInputWith(now, @tagName(in), press);
            },
        }
    }

    const stray_gap_ms: u64 = 100;
    /// Three separate runs of stray input within 3 s also count as a capture we do not know about.
    const stray_sparse_ms: u64 = 3000;

    /// A Release of ours (not for stray input): its in-flight events start a new stray count.
    fn ownRelease(self: *Capture, id: u32, at: ?Point) void {
        self.backend.release(id, at);
        self.n_runs = 0;
    }

    fn noteReleased(self: *Capture, now: u64) void {
        _ = now;
        self.stray_since = null;
        self.n_runs = 0;
    }

    /// Input while we do not capture. A few events in flight right after a release, or just
    /// before an Activated signal, are normal; a continuous stream for `stuck_ms` is not.
    fn strayInput(self: *Capture, now: u64, kind: []const u8) void {
        self.strayInputWith(now, kind, false);
    }

    /// `urgent`: release at once (a key or button press), rate-limited like the rest.
    fn strayInputWith(self: *Capture, now: u64, kind: []const u8, urgent: bool) void {
        if (self.state == .off or self.state == .starting) return;
        // A new run only after a gap: events in the same millisecond are one run (gate P3 r3 G3-X1).
        const new_run = self.stray_since == null or now -| self.last_stray > stray_gap_ms;
        if (new_run) self.stray_since = now;
        self.last_stray = now;
        // Sparse input (slow typing) never makes a continuous run: count runs, the last
        // `stray_sparse_runs` within `stray_sparse_ms` (a sliding window; gate P3 X-1, r2 X2-2).
        // Our own releases start the count afresh (their in-flight events are one run; r2 X2-1).
        if (new_run) {
            if (self.n_runs == self.stray_runs.len) {
                std.mem.copyForwards(u64, self.stray_runs[0 .. self.stray_runs.len - 1], self.stray_runs[1..]);
                self.n_runs -= 1;
            }
            self.stray_runs[self.n_runs] = now;
            self.n_runs += 1;
        }
        const sparse_stuck = self.n_runs == self.stray_runs.len and now -| self.stray_runs[0] <= stray_sparse_ms;
        // The compositor captures although we think it does not (KDE: an Activated the portal
        // frontend dropped after our Disable, gate N1): give the cursor back, at most every 50 ms,
        // once the stray input lasts `stray_release_ms` (its Activated may just be on its way).
        if ((now -| self.stray_since.? >= self.cfg.stray_release_ms or sparse_stuck or urgent) and
            (self.stray_release_at == null or now -| self.stray_release_at.? >= timing.stray_release_gap_ms))
        {
            // One line per run: which input came without an Activated (diagnosis, switch-twice-2).
            if (self.stray_release_at == null or self.stray_release_at.? < self.stray_since.?)
                self.log(.debug, "{s} input arrives without an Activated from the portal ({s}); releasing", .{ kind, self.state.name() });
            self.stray_release_at = now;
            self.backend.release(self.activation_id, self.releasePoint(release_inset_back_px));
        }
        if (now -| self.stray_since.? < self.cfg.stuck_ms) return;
        self.log(.warn, "input still arrives {d} ms after the capture was released (last: {s}): closing the session", .{ now -| self.stray_since.?, kind });
        self.stray_since = null;
        self.backend.stop();
        self.goOff(.capture_stuck);
        if (self.wanted) self.retry_at = now + timing.capture_retry_ms;
    }

    fn noteDown(self: *Capture, code: u32) void {
        for (self.down[0..self.n_down]) |c| if (c == code) return;
        if (self.n_down < self.down.len) {
            self.down[self.n_down] = code;
            self.n_down += 1;
        }
    }

    fn noteUp(self: *Capture, code: u32) void {
        for (self.down[0..self.n_down], 0..) |c, i| if (c == code) {
            self.down[i] = self.down[self.n_down - 1];
            self.n_down -= 1;
            return;
        };
    }

    /// All keys of `c` are down and `last` (just pressed) is one of them.
    fn chordDone(self: *const Capture, c: Chord, last: u32) bool {
        var has_last = false;
        for (c.slice()) |code| {
            if (code == last) has_last = true;
            var found = false;
            for (self.down[0..self.n_down]) |d| found = found or d == code;
            if (!found) return false;
        }
        return has_last;
    }

    /// The push is through. Linked: announce it with 0x50 first (`checkMouseState` @0x10500:
    /// the app forwards only after `SendDpMouseCross` succeeded). Unlinked (opt-in): forward at
    /// once, the ForceConnected way (`GlCursorJumpToOtherPC` @0x16d47).
    fn beginCross(self: *Capture, now: u64) void {
        // Never cross when policy forbids it (gate P3 r3 G3-X2: applyPolicy alone guarded this).
        if (!self.allowed()) return self.releaseTo(.link_lost, release_inset_px);
        if (!self.linked) return self.cross(now);
        const e = self.entryPoint();
        // State first: a sink may answer at once (crossResult).
        self.state = .crossing;
        self.crossing_since = now;
        self.sink.cross(self.sink.ctx, e.x, e.y) catch |err| {
            // Never forward without the 0x50 while linked: the peer may be capturing too, and
            // both would echo each other's input (gate X5).
            self.log(.err, "cannot send the 0x50 MouseCross: {s}", .{@errorName(err)});
            self.releaseTo(.cross_failed, release_inset_px);
            return;
        };
    }

    /// The 0x50 went out (or not).
    pub fn crossResult(self: *Capture, now: u64, ok: bool) void {
        self.now = now;
        if (self.state != .crossing) return;
        if (!ok) {
            self.log(.warn, "the 0x50 MouseCross was not sent: the cursor stays here", .{});
            self.releaseTo(.cross_failed, release_inset_px);
            return;
        }
        self.cross(now);
        if (self.state == .forwarding) self.grace_until = now + self.cfg.cross_grace_ms;
    }

    /// The peer sent 0x50 (`ReceiveDpMouseCross` @0x174ef): the cursor is now on this PC at the
    /// entry point (x, y in 0..4095). End our forwarding, and place the cursor where it enters
    /// (`CursorGoToSideForDefault` @0xde1d: own exit edge, 5 px inside).
    pub fn onPeerCross(self: *Capture, now: u64, x: u16, y: u16) void {
        self.now = now;
        self.counters.peer_crosses += 1;
        const p = self.entryFromPeer(x, y);
        switch (self.state) {
            .forwarding, .pending => {
                self.release_override = p;
                self.endForwarding(.peer_took, true);
            },
            .crossing => {
                // Both crossed at once: both become owners (no loop).
                self.sink.cancel_cross(self.sink.ctx);
                self.release_override = p;
                self.ownRelease(self.activation_id, self.nextReleasePoint(release_inset_px));
                self.noteReleased(now);
                self.last_return = .peer_took;
                self.state = if (self.enabled) .armed else .idle;
            },
            // Not capturing: Wayland gives us no way to place the cursor.
            else => self.log(.debug, "the other PC sent the cursor here; it stays where it is", .{}),
        }
        self.quiet_until = now + self.cfg.quiet_ms;
    }

    /// Our entry point on the peer (`SetPositonForOutOfMonitorForDefault` @0xe778): 3 or 0xFFC on
    /// the crossing axis, the position along the edge as value · 4096 / size.
    fn entryPoint(self: *const Capture) struct { x: u16, y: u16 } {
        const b = self.unionBounds() orelse return .{ .x = cross_middle, .y = cross_middle };
        const p = self.activation_at orelse self.barrierMiddle() orelse Point{ .x = (b.x0 + b.x1) / 2, .y = (b.y0 + b.y1) / 2 };
        const along_y = norm(p.y - b.y0, b.y1 - b.y0);
        const along_x = norm(p.x - b.x0, b.x1 - b.x0);
        return switch (self.cfg.edge) {
            .right => .{ .x = cross_entry_inset, .y = along_y },
            .left => .{ .x = packet.max_cross_coord - cross_entry_inset, .y = along_y },
            .bottom => .{ .x = along_x, .y = cross_entry_inset },
            .top => .{ .x = along_x, .y = packet.max_cross_coord - cross_entry_inset },
        };
    }

    fn norm(v: f64, size: f64) u16 {
        if (!(size > 0)) return cross_middle;
        const n = @trunc(v * cross_span / size);
        return @intFromFloat(std.math.clamp(n, 0, @as(f64, packet.max_cross_coord)));
    }

    /// Where the peer's entry point lands here: our exit edge (the peer is on that side), 5 px
    /// inside, along the edge at value · size / 4096.
    fn entryFromPeer(self: *const Capture, x: u16, y: u16) ?Point {
        const b = self.unionBounds() orelse return null;
        const fx: f64 = @floatFromInt(@min(x, packet.max_cross_coord));
        const fy: f64 = @floatFromInt(@min(y, packet.max_cross_coord));
        return self.onEdgeScreen(switch (self.cfg.edge) {
            .right => .{ .x = b.x1 - 1 - peer_entry_inset_px, .y = b.y0 + fy * (b.y1 - b.y0) / cross_span },
            .left => .{ .x = b.x0 + peer_entry_inset_px, .y = b.y0 + fy * (b.y1 - b.y0) / cross_span },
            .bottom => .{ .x = b.x0 + fx * (b.x1 - b.x0) / cross_span, .y = b.y1 - 1 - peer_entry_inset_px },
            .top => .{ .x = b.x0 + fx * (b.x1 - b.x0) / cross_span, .y = b.y0 + peer_entry_inset_px },
        });
    }

    fn cross(self: *Capture, now: u64) void {
        self.sink.attach(self.sink.ctx, .{ .cap = self }) catch |e| {
            self.log(.err, "cannot forward: {s}", .{@errorName(e)});
            self.releaseTo(.no_device, release_inset_px);
            return;
        };
        self.state = .forwarding;
        self.silence_logged = false;
        self.counters.crossings += 1;
        self.crossed_linked = self.linked;
        self.cooldown_until = now + self.cfg.cooldown_ms;
        self.last_input = now;
        self.watch_mark = self.drained;
        self.watch_since = now;
        self.out.reset();
        self.virt = null;
        self.back_push = 0;
        // Unlinked with the peer's size known: put the peer cursor exactly on its entry edge (moves
        // beyond the edge are clamped by the peer, whatever its acceleration), then track it.
        const size: u32 = switch (self.cfg.edge) {
            .right, .left => self.cfg.peer_w,
            .bottom, .top => self.cfg.peer_h,
        };
        if (!self.linked and size > 0) {
            // The peer moves `peer_gain` px per unit: enough units to cross its whole screen.
            const gain = if (self.cfg.peer_gain > 0) @min(self.cfg.peer_gain, 1.0) else 1.0;
            const slam: f64 = -(@as(f64, @floatFromInt(size)) + slam_margin_px) / gain;
            switch (self.cfg.edge) {
                .right => self.out.motionRaw(slam, 0),
                .left => self.out.motionRaw(-slam, 0),
                .bottom => self.out.motionRaw(0, slam),
                .top => self.out.motionRaw(0, -slam),
            }
            self.virt = 0;
        }
        // The push beyond the resistance is the first motion on the peer.
        const extra = self.pushed - self.cfg.edge_resistance;
        if (extra > 0) switch (self.cfg.edge) {
            .right => self.forwardMotion(extra, 0),
            .left => self.forwardMotion(-extra, 0),
            .bottom => self.forwardMotion(0, extra),
            .top => self.forwardMotion(0, -extra),
        };
        self.log(.debug, "forwarding to the other PC (activation {d})", .{self.activation_id});
    }

    /// Forward motion; unlinked with a known peer size, track the peer cursor along the crossing
    /// axis and come back when it is pushed past its entry edge by the edge resistance.
    fn forwardMotion(self: *Capture, dx: f64, dy: f64) void {
        self.out.motion(dx, dy);
        const v = self.virt orelse return;
        const size: f64 = @floatFromInt(switch (self.cfg.edge) {
            .right, .left => self.cfg.peer_w,
            .bottom, .top => self.cfg.peer_h,
        });
        // Positive = into the peer, away from its entry edge.
        const axis: f64 = switch (self.cfg.edge) {
            .right => dx,
            .left => -dx,
            .bottom => dy,
            .top => -dy,
        };
        const d = axis * self.out.pointer_scale * self.cfg.peer_gain;
        if (!std.math.isFinite(d)) return;
        var nv = v + d;
        if (nv < 0) {
            self.back_push += -nv;
            nv = 0;
            if (self.back_push >= @max(self.cfg.edge_resistance, 1)) {
                self.virt = 0;
                self.log(.debug, "the cursor came back over the other PC's edge", .{});
                self.returnHome(.edge_return);
                return;
            }
        } else if (d > 0) self.back_push = 0;
        self.virt = @min(nv, size);
    }

    /// The hover guard saw a press on its overlay: the compositor no longer captures (a portal-side
    /// drop that sent no signal, G6-H1). Forwarding (or a pending crossing) ends as for any other
    /// return: the session sends the releases, we send the portal Release.
    pub fn captureLost(self: *Capture, now: u64) void {
        self.now = now;
        switch (self.state) {
            .pending, .crossing, .forwarding => {
                self.log(.warn, "input reached this PC's desktop while the capture was active: the compositor is not capturing", .{});
                self.returnHome(.capture_lost);
            },
            else => {},
        }
    }

    /// The user comes back (hotkey, overflow, watchdog, idle): releases, then local input.
    fn returnHome(self: *Capture, why: Reason) void {
        self.endForwarding(why, true);
        self.state = if (self.enabled) .armed else .idle;
    }

    /// Pending -> armed: the cursor reappears `inset` pixels inside the edge.
    fn releaseTo(self: *Capture, why: Reason, inset: f64) void {
        if (self.state == .crossing and why != .cross_failed) self.sink.cancel_cross(self.sink.ctx);
        self.ownRelease(self.activation_id, self.releasePoint(inset));
        self.last_return = why;
        self.cooldown_until = self.now + self.cfg.cooldown_ms;
        self.state = if (self.enabled) .armed else .idle;
    }

    /// End forwarding (if any): detach the stream (the session sends the releases), forget the
    /// input state, and give the cursor back (`release_capture`; false when the compositor
    /// already ended it).
    fn endForwarding(self: *Capture, why: Reason, release_capture: bool) void {
        const was = self.state;
        if (was != .pending and was != .forwarding and was != .crossing) return;
        if (was == .crossing) self.sink.cancel_cross(self.sink.ctx);
        if (was == .forwarding) {
            self.sink.detach(self.sink.ctx, reasonError(why));
            self.counters.returns += 1;
            self.log(.debug, "back on this PC ({s})", .{why.name()});
        }
        self.out.reset();
        self.n_down = 0;
        self.last_return = why;
        self.quiet_until = self.now + self.cfg.quiet_ms;
        if (release_capture) self.ownRelease(self.activation_id, self.nextReleasePoint(release_inset_px));
        self.release_override = null;
        self.state = if (self.enabled) .armed else .idle;
    }

    fn nextReleasePoint(self: *Capture, inset: f64) ?Point {
        if (self.release_override) |p| {
            self.release_override = null;
            return p;
        }
        return self.releasePoint(inset);
    }

    /// The session ended the stream (send error, device lost, stop): the releases are its job;
    /// local input comes back now.
    pub fn streamEnded(self: *Capture, why: anyerror) void {
        if (self.state != .forwarding) return;
        const r: Reason = switch (why) {
            error.DeviceLost => .device_lost,
            error.Canceled => .stopped,
            else => .stream_error,
        };
        self.log(.warn, "the session ended forwarding: {s}", .{@errorName(why)});
        self.counters.returns += 1;
        self.out.reset();
        self.n_down = 0;
        self.last_return = r;
        self.quiet_until = self.now + self.cfg.quiet_ms;
        self.ownRelease(self.activation_id, self.releasePoint(release_inset_px));
        self.state = if (self.enabled) .armed else .idle;
        if (r == .device_lost) {
            self.has_device = false;
            self.disableBackend();
        }
    }

    // ---- time ------------------------------------------------------------------------------

    /// Timers: pending timeout, watchdog, idle release, session retry. Returns the next time
    /// this wants to run.
    pub fn tick(self: *Capture, now: u64) u64 {
        self.now = now;
        var wake: u64 = now + timing.capture_tick_ms;
        if (self.disabled_at) |d| if (self.state != .off) {
            if (now -| d >= timing.disabled_decide_ms) {
                self.disabled_at = null;
                if (self.cfg.compositor == .hyprland and !self.disabled_capturing) {
                    if (self.noteResetup(now)) {
                        self.logDisabled(.not_capturing);
                        if (self.n_zones > 0) self.setBarriers();
                        return now + timing.capture_tick_ms;
                    }
                    self.log(.warn, "capturing was disabled while nothing was captured four times within a minute: treated as the escape", .{});
                }
                self.logDisabled(.escape);
                self.wanted = false;
                self.backend.stop();
                self.goOff(.escaped);
                self.scheduleRearm(now, .escaped);
                return now + timing.capture_tick_ms;
            }
            wake = @min(wake, d + timing.disabled_decide_ms);
        };
        // An edge change that came while busy (gate X1).
        if ((self.state == .armed or self.state == .idle) and !self.barriers_pending and self.n_zones > 0) {
            if (self.barrier_edge) |e| if (e != self.cfg.edge) self.setBarriers();
        }
        if (self.waiting_since) |w| if (self.state == .starting or self.state == .idle) {
            if (now -| w >= self.cfg.answer_ms) {
                self.log(.warn, "the capture backend did not answer within {d} ms: closing the session", .{self.cfg.answer_ms});
                self.waiting_since = null;
                self.backend.stop();
                self.goOff(.io_error);
                if (self.wanted) self.retry_at = now + timing.capture_retry_ms;
                return now + timing.capture_tick_ms;
            }
            wake = @min(wake, w + self.cfg.answer_ms);
        };
        if (self.state == .crossing) {
            const due = self.crossing_since + self.cfg.cross_timeout_ms;
            if (now >= due) {
                self.sink.cancel_cross(self.sink.ctx);
                self.releaseTo(.cross_failed, release_inset_px);
                return now + timing.capture_tick_ms;
            }
            wake = @min(wake, due);
        }
        switch (self.state) {
            .pending => {
                // A crossing held back by the quiet time / cooldown goes now if the push is through.
                if (self.pushed >= self.cfg.edge_resistance and now >= self.cross_not_before) {
                    self.beginCross(now);
                    return now + timing.capture_cross_soon_ms;
                }
                if (now < self.cross_not_before) wake = @min(wake, self.cross_not_before);
                const due = self.last_motion + self.cfg.pending_timeout_ms;
                if (now >= due) self.releaseTo(.pending_timeout, release_inset_px) else wake = @min(wake, due);
            },
            .forwarding => {
                if (self.drained != self.watch_mark or !self.out.pending()) {
                    self.watch_mark = self.drained;
                    self.watch_since = now;
                } else if (now -| self.watch_since >= self.cfg.watchdog_ms) {
                    self.log(.warn, "watchdog: no report went out for {d} ms", .{now - self.watch_since});
                    self.returnHome(.watchdog);
                    return now + timing.capture_tick_ms;
                }
                wake = @min(wake, self.watch_since + self.cfg.watchdog_ms);
                if (!self.silence_logged) {
                    const due = self.last_input + silent_forwarding_ms;
                    if (now >= due) {
                        self.silence_logged = true;
                        self.log(.info, "forwarding for {d} s without any input from the compositor (moved on the other PC's own mouse, or the capture gets nothing; {d} inputs since the start)", .{ (now - self.last_input) / std.time.ms_per_s, self.counters.inputs });
                    } else wake = @min(wake, due);
                }
                if (self.cfg.idle_release_ms > 0) {
                    const due = self.last_input + self.cfg.idle_release_ms;
                    if (now >= due) {
                        self.returnHome(.idle_timeout);
                        return now + timing.capture_tick_ms;
                    }
                    wake = @min(wake, due);
                }
            },
            .off => {
                if (self.retry_at) |r| {
                    if (now >= r) {
                        self.retry_at = null;
                        if (self.wanted) self.startBackend();
                    } else wake = @min(wake, r);
                }
                // RearmAfterEscapeS set to 0 meanwhile: no re-arm.
                if (self.cfg.rearm_after_ms == 0) self.rearm = null;
                if (self.rearm) |q| if (self.state == .off) {
                    const due = self.rearmDue(q);
                    if (now >= due) {
                        self.log(.info, "re-arming crossing: it was off ({s}) for {d} s; {s}", .{ q.why.name(), (now -| q.off_at) / std.time.ms_per_s, q.link orelse "the cooldown passed" });
                        self.rearm = null;
                        self.wanted = true;
                        self.startBackend();
                        self.rearmed = self.state != .off;
                        self.armed_since = null;
                    } else wake = @min(wake, due);
                };
            },
            else => {},
        }
        return @max(wake, now);
    }

    // ---- positions -------------------------------------------------------------------------

    const Bounds = struct { x0: f64, y0: f64, x1: f64, y1: f64 };

    fn unionBounds(self: *const Capture) ?Bounds {
        if (self.n_zones == 0) return null;
        var b = Bounds{ .x0 = std.math.inf(f64), .y0 = std.math.inf(f64), .x1 = -std.math.inf(f64), .y1 = -std.math.inf(f64) };
        for (self.zones[0..self.n_zones]) |z| {
            const x: f64 = @floatFromInt(z.x);
            const y: f64 = @floatFromInt(z.y);
            b.x0 = @min(b.x0, x);
            b.y0 = @min(b.y0, y);
            b.x1 = @max(b.x1, x + @as(f64, @floatFromInt(z.width)));
            b.y1 = @max(b.y1, y + @as(f64, @floatFromInt(z.height)));
        }
        return b;
    }

    /// The activation position, or null if it is not plausible (missing, non-finite, or more
    /// than one screen away from the zones: xdph may report it scaled, docs 3a.3).
    fn sanePoint(self: *const Capture, p: ?Point) ?Point {
        const q = p orelse return null;
        if (!std.math.isFinite(q.x) or !std.math.isFinite(q.y)) return null;
        const b = self.unionBounds() orelse return null;
        const w = b.x1 - b.x0;
        const h = b.y1 - b.y0;
        if (q.x < b.x0 - w or q.x > b.x1 + w or q.y < b.y0 - h or q.y > b.y1 + h) return null;
        return q;
    }

    /// Where the local cursor reappears: the activation point (or the middle of the first
    /// barrier), `inset` pixels inside the exit edge.
    fn releasePoint(self: *const Capture, inset: f64) ?Point {
        const b = self.unionBounds() orelse return null;
        var p: Point = self.activation_at orelse (self.barrierMiddle() orelse return null);
        p.x = std.math.clamp(p.x, b.x0, b.x1 - 1);
        p.y = std.math.clamp(p.y, b.y0, b.y1 - 1);
        switch (self.cfg.edge) {
            .right => p.x = b.x1 - 1 - inset,
            .left => p.x = b.x0 + inset,
            .bottom => p.y = b.y1 - 1 - inset,
            .top => p.y = b.y0 + inset,
        }
        return self.onEdgeScreen(p);
    }

    /// With several screens, the union's edge is only partly covered by screens (the ones that
    /// got a barrier). Move the point along the edge into the nearest of them, so the cursor never
    /// lands in a gap between screens.
    fn onEdgeScreen(self: *const Capture, p: Point) Point {
        if (self.n_barriers == 0) return p;
        const vertical = self.cfg.edge == .right or self.cfg.edge == .left;
        const along = if (vertical) p.y else p.x;
        var best: ?[2]f64 = null;
        var best_dist: f64 = std.math.inf(f64);
        for (self.barriers[0..self.n_barriers]) |bar| {
            const lo: f64 = @floatFromInt(if (vertical) @min(bar.y1, bar.y2) else @min(bar.x1, bar.x2));
            const hi: f64 = @floatFromInt(if (vertical) @max(bar.y1, bar.y2) else @max(bar.x1, bar.x2));
            const dist: f64 = if (along < lo) lo - along else if (along > hi) along - hi else 0;
            if (dist < best_dist) {
                best_dist = dist;
                best = .{ lo, hi };
            }
        }
        const r = best orelse return p;
        var q = p;
        if (vertical) q.y = std.math.clamp(p.y, r[0], r[1]) else q.x = std.math.clamp(p.x, r[0], r[1]);
        return q;
    }

    fn barrierMiddle(self: *const Capture) ?Point {
        if (self.n_barriers == 0) return null;
        const bar = self.barriers[0];
        return .{
            .x = (@as(f64, @floatFromInt(bar.x1)) + @as(f64, @floatFromInt(bar.x2))) / 2,
            .y = (@as(f64, @floatFromInt(bar.y1)) + @as(f64, @floatFromInt(bar.y2))) / 2,
        };
    }

    pub fn status(self: *const Capture) struct { state: State, reason: Reason, last_return: Reason } {
        return .{ .state = self.state, .reason = self.reason, .last_return = self.last_return };
    }
};

fn reasonError(r: Reason) anyerror {
    return switch (r) {
        .hotkey, .app_hotkey => error.ReturnHotkey,
        .compositor, .escaped => error.CompositorReleased,
        .link_lost => error.LinkLost,
        .no_device, .device_lost => error.DeviceLost,
        .overflow => error.QueueOverflow,
        .watchdog => error.Watchdog,
        .idle_timeout => error.IdleTimeout,
        .stopped, .disabled => error.Canceled,
        else => error.CaptureEnded,
    };
}

// ---- tests ----------------------------------------------------------------------------------

const testing = std.testing;

/// A backend that records calls; tests push events through `Capture.onEvent`.
pub const FakeBackend = struct {
    calls: [64]Call = undefined,
    n: usize = 0,
    fail_start: bool = false,
    /// Model Hyprland's capture (see `hyprMove`).
    hypr: bool = false,
    hypr_active: ?u32 = null,
    hypr_next: u32 = 0,
    hypr_activations: usize = 0,
    /// What `detail` returns (the reason for the log).
    detail_text: []const u8 = "",
    /// Events handed out by `nextEvent` (daemon tests push them).
    events: [64]backend_mod.Event = undefined,
    ev_head: usize = 0,
    ev_len: usize = 0,
    zone_buf: [backend_mod.max_zones]Zone = undefined,
    last_barriers: [backend_mod.max_zones]Barrier = undefined,
    n_last_barriers: usize = 0,

    pub const Call = union(enum) {
        start,
        stop,
        set_barriers: usize,
        enable,
        disable,
        release: struct { id: u32, cursor: ?Point },
    };

    fn rec(self: *FakeBackend, c: Call) void {
        if (self.n < self.calls.len) {
            self.calls[self.n] = c;
            self.n += 1;
        }
    }
    fn cast(p: *anyopaque) *FakeBackend {
        return @ptrCast(@alignCast(p));
    }
    fn start(p: *anyopaque) anyerror!void {
        const s = cast(p);
        s.rec(.start);
        if (s.fail_start) return error.NoPortal;
    }
    fn stop(p: *anyopaque) void {
        cast(p).rec(.stop);
    }
    fn setBarriersFn(p: *anyopaque, b: []const Barrier) anyerror!void {
        const s = cast(p);
        @memcpy(s.last_barriers[0..b.len], b);
        s.n_last_barriers = b.len;
        s.rec(.{ .set_barriers = b.len });
    }
    fn enableFn(p: *anyopaque) anyerror!void {
        cast(p).rec(.enable);
    }
    fn disableFn(p: *anyopaque) anyerror!void {
        cast(p).rec(.disable);
    }
    fn releaseFn(p: *anyopaque, id: u32, cursor: ?Point) void {
        const self = cast(p);
        self.rec(.{ .release = .{ .id = id, .cursor = cursor } });
        // Hyprland: a Release ends the current capture whatever its id (`onRelease`), and the
        // portal frontend drops the Deactivated that follows our own Release.
        if (self.hypr) self.hypr_active = null;
    }
    fn pollFds(_: *anyopaque, _: []std.posix.pollfd) usize {
        return 0;
    }
    fn dispatch(_: *anyopaque) void {}
    fn nextEvent(p: *anyopaque) ?backend_mod.Event {
        const s = cast(p);
        if (s.ev_len == 0) return null;
        const e = s.events[s.ev_head];
        s.ev_head = (s.ev_head + 1) % s.events.len;
        s.ev_len -= 1;
        return e;
    }
    /// Queue an event for `nextEvent`; a `zones` slice is copied.
    /// Hyprland 0.57 + xdph 1.5 + frontend 1.22 (M4 hardware test): the user moves the pointer
    /// at the barrier. Not captured: the compositor activates (activation ids step by 5) and its
    /// first EIS motion can arrive before the portal's Activated. Captured: motion only.
    pub fn hyprMove(self: *FakeBackend, dx: f64, at: Point) void {
        if (self.hypr_active == null) {
            self.hypr_next += 5;
            self.hypr_active = self.hypr_next;
            self.hypr_activations += 1;
            self.push(.{ .motion = .{ .dx = dx, .dy = 0 } });
            self.push(.{ .activated = .{ .activation_id = self.hypr_next, .cursor = at, .barrier_id = 1 } });
        } else self.push(.{ .motion = .{ .dx = dx, .dy = 0 } });
    }

    pub fn push(self: *FakeBackend, ev: backend_mod.Event) void {
        var e = ev;
        if (e == .zones) {
            const n = @min(e.zones.len, self.zone_buf.len);
            @memcpy(self.zone_buf[0..n], e.zones[0..n]);
            e = .{ .zones = self.zone_buf[0..n] };
        }
        if (self.ev_len == self.events.len) return;
        self.events[(self.ev_head + self.ev_len) % self.events.len] = e;
        self.ev_len += 1;
    }
    fn nameFn(_: *anyopaque) []const u8 {
        return "fake";
    }
    fn detailFn(p: *anyopaque) []const u8 {
        const self: *FakeBackend = @ptrCast(@alignCast(p));
        return self.detail_text;
    }
    const vtable = backend_mod.VTable{
        .start = start,
        .stop = stop,
        .set_barriers = setBarriersFn,
        .enable = enableFn,
        .disable = disableFn,
        .release = releaseFn,
        .poll_fds = pollFds,
        .dispatch = dispatch,
        .next_event = nextEvent,
        .name = nameFn,
        .detail = detailFn,
    };
    pub fn backend(self: *FakeBackend) CaptureBackend {
        return .{ .ptr = self, .vtable = &vtable };
    }
    pub fn last(self: *const FakeBackend) Call {
        return self.calls[self.n - 1];
    }
    pub fn count(self: *const FakeBackend, tag: std.meta.Tag(Call)) usize {
        var c: usize = 0;
        for (self.calls[0..self.n]) |x| {
            if (x == tag) c += 1;
        }
        return c;
    }
};

/// A sink that records attach / detach and drains reports like the session.
const FakeSink = struct {
    src: ?SourceRef = null,
    cap: ?*Capture = null,
    /// Answer each 0x50 request at once with success.
    auto_cross: bool = true,
    fail_cross: bool = false,
    cancels: usize = 0,
    crosses: usize = 0,
    cross_x: u16 = 0,
    cross_y: u16 = 0,
    attaches: usize = 0,
    detaches: usize = 0,
    detach_why: ?anyerror = null,
    fail_attach: bool = false,
    sent: [128]protocol.HidReport = undefined,
    n_sent: usize = 0,

    fn cast(p: *anyopaque) *FakeSink {
        return @ptrCast(@alignCast(p));
    }
    fn attach(p: *anyopaque, src: SourceRef) anyerror!void {
        const s = cast(p);
        if (s.fail_attach) return error.NoDevice;
        s.src = src;
        s.attaches += 1;
    }
    fn detach(p: *anyopaque, why: anyerror) void {
        const s = cast(p);
        s.src = null;
        s.detaches += 1;
        s.detach_why = why;
    }
    fn cancelFn(p: *anyopaque) void {
        cast(p).cancels += 1;
    }
    fn crossFn(p: *anyopaque, x: u16, y: u16) anyerror!void {
        const s = cast(p);
        if (s.fail_cross) return error.NotLinked;
        s.crosses += 1;
        s.cross_x = x;
        s.cross_y = y;
        if (s.auto_cross) if (s.cap) |c| c.crossResult(c.now, true);
    }
    fn sink(self: *FakeSink) Sink {
        return .{ .ctx = self, .attach = attach, .detach = detach, .cross = crossFn, .cancel_cross = cancelFn };
    }
    fn drain(self: *FakeSink) void {
        const s = self.src orelse return;
        while (s.next()) |r| {
            self.sent[self.n_sent] = r;
            self.n_sent += 1;
        }
    }
};

const screen = [_]Zone{.{ .width = 1920, .height = 1080, .x = 0, .y = 0 }};

const Rig = struct {
    fb: FakeBackend = .{},
    fs: FakeSink = .{},
    cap: Capture = undefined,
    keep_grace: bool = false,

    fn init(self: *Rig, cfg: Config) void {
        self.cap = Capture.init(self.fb.backend(), self.fs.sink(), cfg);
        self.fs.cap = &self.cap;
        // Most tests check what happens right after the crossing: no grace unless asked for.
        if (!self.keep_grace) self.cap.cfg.cross_grace_ms = 0;
    }

    /// Enable, ready, zones, barriers accepted, device + link: armed.
    fn arm(self: *Rig, cfg: Config) !void {
        self.init(cfg);
        self.cap.setLink(0, true, true);
        self.cap.enable(0);
        try testing.expectEqual(State.starting, self.cap.state);
        self.cap.onEvent(0, .{ .ready = .{ .restored = false } });
        self.cap.onEvent(0, .{ .zones = &screen });
        try testing.expectEqual(State.idle, self.cap.state);
        self.cap.onEvent(0, .{ .barriers_set = .{ .failed = 0 } });
        try testing.expectEqual(State.armed, self.cap.state);
    }

    /// After a rest: the timer sets the barriers again; the compositor answers; armed.
    fn rearm(self: *Rig, now: u64) !void {
        _ = self.cap.tick(now);
        try testing.expect(self.cap.barriers_pending);
        self.cap.onEvent(now, .{ .barriers_set = .{ .failed = 0 } });
        try testing.expectEqual(State.armed, self.cap.state);
    }

    /// Activate at the right edge and push through the resistance.
    fn crossRight(self: *Rig, now: u64, id: u32) !void {
        self.cap.onEvent(now, .{ .activated = .{ .activation_id = id, .cursor = .{ .x = 1920, .y = 500 }, .barrier_id = 1 } });
        try testing.expectEqual(State.pending, self.cap.state);
        self.cap.onEvent(now, .{ .motion = .{ .dx = 25, .dy = 0 } });
        self.cap.onEvent(now, .{ .motion = .{ .dx = 25, .dy = 3 } });
        try testing.expectEqual(State.forwarding, self.cap.state);
    }
};

test "capture: start, zones, barriers on the exit edge, enable: armed" {
    var r = Rig{};
    try r.arm(.{ .edge = .right });
    try testing.expectEqual(@as(usize, 1), r.fb.n_last_barriers);
    try testing.expectEqual(@as(i32, 1920), r.fb.last_barriers[0].x1);
    try testing.expectEqual(FakeBackend.Call.enable, r.fb.last());
}

test "capture: crossing after the edge resistance; the push beyond it is the first motion" {
    var r = Rig{};
    try r.arm(.{ .edge = .right, .edge_resistance = 40 });
    r.cap.onEvent(10, .{ .activated = .{ .activation_id = 7, .cursor = .{ .x = 1920, .y = 500 }, .barrier_id = 1 } });
    r.cap.onEvent(11, .{ .motion = .{ .dx = 30, .dy = 0 } });
    try testing.expectEqual(State.pending, r.cap.state);
    try testing.expectEqual(@as(usize, 0), r.fs.attaches);
    r.cap.onEvent(12, .{ .motion = .{ .dx = 15, .dy = 0 } });
    try testing.expectEqual(State.forwarding, r.cap.state);
    try testing.expectEqual(@as(usize, 1), r.fs.attaches);
    r.cap.onEvent(13, .{ .motion = .{ .dx = 1, .dy = 2 } });
    r.fs.drain();
    try testing.expectEqualSlices(protocol.HidReport, &.{protocol.mouseReport(0, 0, 6, 2)}, r.fs.sent[0..r.fs.n_sent]);
}

test "capture: the resistance counts outward motion for each edge" {
    for ([_]struct { Edge, f64, f64 }{ .{ .left, -50, 0 }, .{ .bottom, 0, 50 }, .{ .top, 0, -50 } }) |c| {
        var r = Rig{};
        try r.arm(.{ .edge = c[0], .edge_resistance = 40 });
        r.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
        r.cap.onEvent(2, .{ .motion = .{ .dx = c[1], .dy = c[2] } });
        try testing.expectEqual(State.forwarding, r.cap.state);
    }
}

test "capture: moving back inside while pending gives the cursor back, nothing forwarded" {
    var r = Rig{};
    try r.arm(.{ .edge = .right });
    r.cap.onEvent(1, .{ .activated = .{ .activation_id = 3, .cursor = .{ .x = 1925, .y = 400 }, .barrier_id = 1 } });
    r.cap.onEvent(2, .{ .motion = .{ .dx = 5, .dy = 0 } });
    r.cap.onEvent(3, .{ .motion = .{ .dx = -8, .dy = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(@as(usize, 0), r.fs.attaches);
    const rel = r.fb.last().release;
    try testing.expectEqual(@as(u32, 3), rel.id);
    try testing.expectEqual(@as(f64, 1917), rel.cursor.?.x); // 2 px inside the right edge
    try testing.expectEqual(@as(f64, 400), rel.cursor.?.y);
    try testing.expectEqual(Reason.moved_back, r.cap.last_return);
}

test "capture: a key or click while pending releases at once; pending times out without motion" {
    var r = Rig{};
    try r.arm(.{});
    r.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(2, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.pending_input, r.cap.last_return);
    r.cap.onEvent(2000, .{ .activated = .{ .activation_id = 2, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(State.pending, r.cap.state);
    _ = r.cap.tick(2500);
    try testing.expectEqual(State.pending, r.cap.state);
    _ = r.cap.tick(3000);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.pending_timeout, r.cap.last_return);
    try testing.expectEqual(@as(usize, 0), r.fs.attaches);
}


test "capture: the default hotkey RShift+RAlt returns; nothing of it reaches the peer" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.cap.onEvent(2, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    r.cap.onEvent(3, .{ .key = .{ .code = evdev.key_a, .pressed = false } });
    r.fs.drain();
    try testing.expectEqual(@as(usize, 3), r.fs.n_sent); // the push motion, A down, A up
    r.cap.onEvent(4, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    r.cap.onEvent(5, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.hotkey, r.cap.last_return);
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    try testing.expectEqual(@as(?anyerror, error.ReturnHotkey), r.fs.detach_why);
    try testing.expectEqual(@as(usize, 3), r.fs.n_sent); // the modifiers were never sent
    const rel = r.fb.last().release;
    try testing.expectEqual(@as(f64, 1918), rel.cursor.?.x);
    try testing.expectEqual(@as(f64, 500), rel.cursor.?.y);
    // Either order of the chord.
    try r.crossRight(2000, 2);
    r.cap.onEvent(2001, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    r.cap.onEvent(2002, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    try testing.expectEqual(State.armed, r.cap.state);
}

test "capture: LShift+LAlt is the app's hotkey only with AppReturnHotkey; by default it is forwarded" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.fs.drain();
    const before = r.fs.n_sent;
    r.cap.onEvent(2, .{ .key = .{ .code = evdev.key_leftshift, .pressed = true } });
    r.cap.onEvent(3, .{ .key = .{ .code = evdev.key_leftalt, .pressed = true } });
    r.cap.onEvent(4, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    try testing.expectEqual(State.forwarding, r.cap.state);
    r.fs.drain();
    // Shift+Alt+A reached the peer.
    try testing.expectEqualSlices(protocol.HidReport, &.{protocol.keyReport(0x06, 0x04)}, r.fs.sent[before..r.fs.n_sent]);
    var a = Rig{};
    try a.arm(.{ .app_hotkey = true });
    try a.crossRight(1, 1);
    a.cap.onEvent(2, .{ .key = .{ .code = evdev.key_leftshift, .pressed = true } });
    a.cap.onEvent(3, .{ .key = .{ .code = evdev.key_leftalt, .pressed = true } });
    try testing.expectEqual(State.armed, a.cap.state);
    try testing.expectEqual(Reason.app_hotkey, a.cap.last_return);
    // No return hotkey at all: RShift+RAlt is forwarded too.
    var n = Rig{};
    try n.arm(.{ .hotkey = null });
    try n.crossRight(1, 1);
    n.cap.onEvent(2, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    n.cap.onEvent(3, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    try testing.expectEqual(State.forwarding, n.cap.state);
}

test "capture: a chord key pressed before the crossing does not count" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    // RShift was held before the activation: its press was never seen; RAlt alone returns not.
    r.cap.onEvent(2, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    try testing.expectEqual(State.forwarding, r.cap.state);
    // Released and pressed again: counts only once both are down in this activation.
    r.cap.onEvent(3, .{ .key = .{ .code = evdev.key_rightalt, .pressed = false } });
    r.cap.onEvent(4, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    try testing.expectEqual(State.forwarding, r.cap.state);
    r.cap.onEvent(5, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    try testing.expectEqual(State.armed, r.cap.state);
}

test "capture: another return hotkey from the config replaces the default" {
    var r = Rig{};
    try r.arm(.{ .hotkey = Chord.parse("RCtrl+RShift").? });
    try r.crossRight(1, 1);
    r.cap.onEvent(2, .{ .key = .{ .code = evdev.key_rightctrl, .pressed = true } });
    r.cap.onEvent(3, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.hotkey, r.cap.last_return);
}

test "capture: Chord.parse" {
    const c = Chord.parse("lctrl + F12").?;
    try testing.expectEqualSlices(u32, &.{ 29, 88 }, c.slice());
    try testing.expectEqualSlices(u32, &.{ 1, 59, 68, 87 }, Chord.parse("ESC+F1+F10+F11").?.slice());
    try testing.expect(Chord.parse("LCTRL") == null); // one key is not a chord
    try testing.expect(Chord.parse("LCTRL+LCTRL") == null);
    try testing.expect(Chord.parse("LCTRL+X") == null);
    try testing.expect(Chord.parse("A+B+C+D+E") == null);
    try testing.expect(Chord.parse("") == null);
    try testing.expect(Chord.parse("LCTRL+F13") == null);
}

test "capture: the compositor's escape (Disabled) ends forwarding, off until enable" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.cap.onEvent(2, .{ .disabled = {} });
    // Forwarding ends at once; "off (escaped)" follows when no screen change comes within 1 s.
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    try testing.expectEqual(State.idle, r.cap.state);
    _ = r.cap.tick(1001);
    try testing.expectEqual(State.idle, r.cap.state);
    _ = r.cap.tick(1002);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.escaped, r.cap.reason);
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    try testing.expect(!r.cap.wanted);
    try testing.expectEqual(FakeBackend.Call.stop, r.fb.last());
    // The compositor ended the capture itself: no Release call.
    try testing.expectEqual(@as(usize, 0), r.fb.count(.release));
    _ = r.cap.tick(100_000);
    try testing.expectEqual(State.off, r.cap.state); // no retry
    r.cap.enable(100_001);
    try testing.expectEqual(State.starting, r.cap.state);
}

test "capture: Deactivated from the compositor ends forwarding with releases, stays armed" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 4);
    r.cap.onEvent(2, .{ .deactivated = .{ .activation_id = 3 } }); // an older activation: ignored
    try testing.expectEqual(State.forwarding, r.cap.state);
    r.cap.onEvent(3, .{ .deactivated = .{ .activation_id = 4 } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    try testing.expectEqual(@as(usize, 1), r.fb.count(.release)); // idempotent Release (gate L2)
}

test "capture: link lost or device gone while forwarding: releases, capture released, disabled" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.cap.setLink(2, true, false); // unlinked, MouseCrossingUnlinked off
    try testing.expectEqual(State.idle, r.cap.state);
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    try testing.expectEqual(@as(?anyerror, error.LinkLost), r.fs.detach_why);
    try testing.expectEqual(@as(usize, 1), r.fb.count(.release));
    try testing.expectEqual(FakeBackend.Call.disable, r.fb.last());
    // Linked again: barriers again (the disable cleared them), then armed.
    r.cap.setLink(3, true, true);
    try testing.expectEqual(State.idle, r.cap.state);
    r.cap.onEvent(3, .{ .barriers_set = .{ .failed = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    try r.crossRight(2000, 2);
    r.cap.setLink(2001, false, false);
    try testing.expectEqual(@as(?anyerror, error.DeviceLost), r.fs.detach_why);
    try testing.expectEqual(State.idle, r.cap.state);
}

test "capture: unlinked crossing only with the opt-in" {
    var r = Rig{};
    r.init(.{});
    r.cap.setLink(0, true, false);
    r.cap.enable(0);
    r.cap.onEvent(0, .{ .zones = &screen });
    r.cap.onEvent(0, .{ .barriers_set = .{ .failed = 0 } });
    try testing.expectEqual(State.idle, r.cap.state);
    try testing.expectEqual(@as(usize, 0), r.fb.count(.enable));
    var u = Rig{};
    u.init(.{ .unlinked = true });
    u.cap.setLink(0, true, false);
    u.cap.enable(0);
    u.cap.onEvent(0, .{ .zones = &screen });
    u.cap.onEvent(0, .{ .barriers_set = .{ .failed = 0 } });
    try testing.expectEqual(State.armed, u.cap.state);
}

test "capture: the session ends the stream (device lost, stop, error): capture released" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.fs.src.?.ended(error.DeviceLost);
    try testing.expectEqual(Reason.device_lost, r.cap.last_return);
    try testing.expectEqual(@as(usize, 1), r.fb.count(.release));
    try testing.expectEqual(State.idle, r.cap.state);
    try testing.expectEqual(@as(usize, 0), r.fs.detaches); // the session did it itself
    r.cap.setLink(5, true, true);
    r.cap.onEvent(5, .{ .barriers_set = .{ .failed = 0 } });
    try r.crossRight(2000, 2);
    r.fs.src.?.ended(error.Timeout);
    try testing.expectEqual(Reason.stream_error, r.cap.last_return);
    try testing.expectEqual(State.armed, r.cap.state);
}

test "capture: disable while forwarding: releases, capture released, session stopped" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.cap.disable(2, .stopped);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    try testing.expectEqual(@as(usize, 1), r.fb.count(.release));
    try testing.expectEqual(FakeBackend.Call.stop, r.fb.last());
}

test "capture: watchdog when nothing drains, idle release, queue overflow" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.fs.drain();
    r.cap.onEvent(2, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    _ = r.cap.tick(500); // the drain above counts: the watchdog starts over here
    _ = r.cap.tick(1400);
    try testing.expectEqual(State.forwarding, r.cap.state);
    _ = r.cap.tick(1501);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.watchdog, r.cap.last_return);
    // Draining keeps it alive.
    try r.crossRight(3000, 2);
    for (0..10) |i| {
        r.cap.onEvent(3000 + i * 500, .{ .motion = .{ .dx = 1, .dy = 0 } });
        _ = r.cap.tick(3000 + i * 500);
        r.fs.drain();
    }
    try testing.expectEqual(State.forwarding, r.cap.state);
    // Idle release.
    var q = Rig{};
    try q.arm(.{ .idle_release_ms = 60_000 });
    try q.crossRight(1, 1);
    q.fs.drain();
    _ = q.cap.tick(60_000);
    try testing.expectEqual(State.forwarding, q.cap.state);
    _ = q.cap.tick(60_002);
    try testing.expectEqual(Reason.idle_timeout, q.cap.last_return);
    // Overflow.
    var o = Rig{};
    try o.arm(.{});
    try o.crossRight(1, 1);
    for (0..hidout.queue_len + 1) |i| o.cap.onEvent(2, .{ .key = .{ .code = if (i % 2 == 0) 30 else 48, .pressed = true } });
    try testing.expectEqual(Reason.overflow, o.cap.last_return);
    try testing.expectEqual(State.armed, o.cap.state);
}

test "capture: a closed session is retried after 5 s; a denial is final" {
    var r = Rig{};
    try r.arm(.{});
    r.cap.onEvent(1, .{ .closed = .io_error });
    try testing.expectEqual(State.off, r.cap.state);
    _ = r.cap.tick(4000);
    try testing.expectEqual(State.off, r.cap.state);
    _ = r.cap.tick(5001);
    try testing.expectEqual(State.starting, r.cap.state);
    r.cap.onEvent(5002, .{ .closed = .denied });
    try testing.expectEqual(Reason.denied, r.cap.reason);
    _ = r.cap.tick(20_000);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expect(!r.cap.wanted);
}

test "capture: zones change: barriers again; all refused: off" {
    var r = Rig{};
    try r.arm(.{});
    const two = [_]Zone{ screen[0], .{ .width = 1280, .height = 1024, .x = 1920, .y = 0 } };
    r.cap.onEvent(1, .{ .zones = &two });
    try testing.expectEqual(State.idle, r.cap.state);
    try testing.expectEqual(@as(i32, 3200), r.fb.last_barriers[0].x1);
    r.cap.onEvent(2, .{ .barriers_set = .{ .failed = 1 } });
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.no_barrier, r.cap.reason);
}

test "capture: a start failure is off(unavailable)" {
    var r = Rig{};
    r.fb.fail_start = true;
    r.init(.{});
    r.cap.enable(0);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.unavailable, r.cap.reason);
}

test "capture: an implausible activation position is replaced by the barrier middle" {
    var r = Rig{};
    try r.arm(.{});
    // xdph may report wl_fixed values (x256).
    r.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = .{ .x = 1920 * 256, .y = 500 * 256 }, .barrier_id = 1 } });
    r.cap.onEvent(2, .{ .motion = .{ .dx = -5, .dy = 0 } });
    const rel = r.fb.last().release;
    try testing.expectEqual(@as(f64, 1917), rel.cursor.?.x);
    try testing.expectEqual(@as(f64, 539.5), rel.cursor.?.y);
}

test "capture: no device to forward to: the cursor comes back" {
    var r = Rig{};
    try r.arm(.{});
    r.fs.fail_attach = true;
    r.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(2, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(@as(usize, 1), r.fb.count(.release));
}

test "capture: input outside forwarding is ignored; reports only while forwarding" {
    var r = Rig{};
    try r.arm(.{});
    r.cap.onEvent(1, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    r.cap.onEvent(1, .{ .motion = .{ .dx = 30, .dy = 0 } });
    try testing.expect(!r.cap.out.pending());
    try r.crossRight(5, 1);
    const src = r.fs.src.?;
    try testing.expect(src.pending());
}

test "capture: a fast double letter while forwarding stays two letters (repeat folding uses the time)" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.fs.drain();
    const before = r.fs.n_sent;
    r.cap.onEvent(1000, .{ .key = .{ .code = evdev.key_l, .pressed = true } });
    r.cap.onEvent(1030, .{ .key = .{ .code = evdev.key_l, .pressed = false } });
    r.cap.onEvent(1060, .{ .key = .{ .code = evdev.key_l, .pressed = true } });
    r.cap.onEvent(1090, .{ .key = .{ .code = evdev.key_l, .pressed = false } });
    r.fs.drain();
    try testing.expectEqual(before + 4, r.fs.n_sent);
}

test "capture: Deactivated and a zone change while forwarding also send Release (idempotent)" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 4);
    r.cap.onEvent(2, .{ .deactivated = .{ .activation_id = 4 } });
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    try testing.expectEqual(@as(u32, 4), r.fb.last().release.id);
    try r.crossRight(2000, 5);
    r.cap.onEvent(2001, .{ .zones = &screen });
    try testing.expectEqual(@as(usize, 2), r.fs.detaches);
    try testing.expectEqual(@as(usize, 2), r.fb.count(.release));
}

test "capture: a session closed while forwarding detaches the stream (releases) at once" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.cap.onEvent(2, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    r.cap.onEvent(3, .{ .closed = .io_error });
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    try testing.expectEqual(State.off, r.cap.state);
}

test "capture: a new activation while forwarding continues it (the portal passes one only after the old capture ended); one while idle is released" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 4);
    const rel0 = r.fb.count(.release);
    // The frontend passes Activated only after the previous capture ended (its Deactivated may
    // have been dropped): forwarding goes on under the new id, nothing is released.
    r.cap.onEvent(2, .{ .activated = .{ .activation_id = 9, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(rel0, r.fb.count(.release));
    try testing.expectEqual(State.forwarding, r.cap.state);
    try testing.expectEqual(@as(u32, 9), r.cap.activation_id);
    // A Deactivated for the old one changes nothing; the current one's ends forwarding.
    r.cap.onEvent(3, .{ .deactivated = .{ .activation_id = 4 } });
    try testing.expectEqual(State.forwarding, r.cap.state);
    r.cap.onEvent(3, .{ .deactivated = .{ .activation_id = 9 } });
    try testing.expectEqual(State.armed, r.cap.state);
    // Activated while idle (the link policy forbids crossing): released.
    r.cap.setLink(4, true, false);
    try testing.expectEqual(State.idle, r.cap.state);
    const n = r.fb.count(.release);
    r.cap.onEvent(5, .{ .activated = .{ .activation_id = 11, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(n + 1, r.fb.count(.release));
    try testing.expectEqual(@as(u32, 11), r.fb.last().release.id);
}

test "capture: input that keeps arriving after a release closes the session; short bursts do not" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.cap.onEvent(2, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    r.cap.onEvent(3, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    try testing.expectEqual(State.armed, r.cap.state);
    // A few events in flight: fine.
    for (0..5) |i| r.cap.onEvent(4 + i, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    // Much later, a short burst (the next activation's early EIS events): still fine.
    for (0..5) |i| r.cap.onEvent(5000 + i, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    // A continuous stream for 300 ms: the Release did not work.
    var t: u64 = 9000;
    while (t < 9400) : (t += 20) r.cap.onEvent(t, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.capture_stuck, r.cap.reason);
    try testing.expectEqual(FakeBackend.Call.stop, r.fb.last());
    // Reopened later.
    _ = r.cap.tick(t + 5000);
    try testing.expectEqual(State.starting, r.cap.state);
}

test "capture: no zones or no barriers answer within 10 s: the session is closed and opened again" {
    var r = Rig{};
    r.init(.{});
    r.cap.setLink(0, true, true);
    r.cap.enable(0);
    r.cap.onEvent(1, .{ .ready = .{ .restored = false } });
    _ = r.cap.tick(9000);
    try testing.expectEqual(State.starting, r.cap.state);
    _ = r.cap.tick(10_001);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(FakeBackend.Call.stop, r.fb.last());
    _ = r.cap.tick(15_002);
    try testing.expectEqual(State.starting, r.cap.state);
    // Zones, then no barriers answer.
    r.cap.onEvent(15_003, .{ .ready = .{ .restored = false } });
    r.cap.onEvent(15_004, .{ .zones = &screen });
    try testing.expectEqual(State.idle, r.cap.state);
    _ = r.cap.tick(25_003);
    try testing.expectEqual(State.idle, r.cap.state);
    _ = r.cap.tick(25_005);
    try testing.expectEqual(State.off, r.cap.state);
    // Without ready (the permission dialog is open) there is no limit.
    var d = Rig{};
    d.init(.{});
    d.cap.enable(0);
    _ = d.cap.tick(600_000);
    try testing.expectEqual(State.starting, d.cap.state);
}

// ---- M4: linked crossing with 0x50 ----------------------------------------------------------

test "capture (M4): linked, the push sends 0x50 with the entry point first; forwarding starts when it is out" {
    var r = Rig{};
    try r.arm(.{});
    r.fs.auto_cross = false;
    r.cap.onEvent(10, .{ .activated = .{ .activation_id = 1, .cursor = .{ .x = 1920, .y = 500 }, .barrier_id = 1 } });
    r.cap.onEvent(11, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.crossing, r.cap.state);
    try testing.expectEqual(@as(usize, 1), r.fs.crosses);
    try testing.expectEqual(@as(u16, 3), r.fs.cross_x); // the peer's left side (@0xe778, arrangement Left)
    try testing.expectEqual(@as(u16, 1896), r.fs.cross_y); // 500 * 4096 / 1080
    try testing.expectEqual(@as(usize, 0), r.fs.attaches);
    // Input while the 0x50 is on its way goes nowhere.
    r.cap.onEvent(12, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    try testing.expect(!r.cap.out.pending());
    r.cap.crossResult(20, true);
    try testing.expectEqual(State.forwarding, r.cap.state);
    try testing.expectEqual(@as(usize, 1), r.fs.attaches);
}

test "capture (M4): the 0x50 fails or times out: the cursor comes back, nothing forwarded" {
    var r = Rig{};
    try r.arm(.{});
    r.fs.auto_cross = false;
    r.cap.onEvent(10, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(11, .{ .motion = .{ .dx = 50, .dy = 0 } });
    r.cap.crossResult(12, false);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.cross_failed, r.cap.last_return);
    try testing.expectEqual(@as(usize, 1), r.fb.count(.release));
    try testing.expectEqual(@as(usize, 0), r.fs.attaches);
    r.cap.onEvent(2000, .{ .activated = .{ .activation_id = 2, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(2001, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.crossing, r.cap.state);
    _ = r.cap.tick(6000);
    try testing.expectEqual(State.crossing, r.cap.state);
    _ = r.cap.tick(7002);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(@as(usize, 2), r.fb.count(.release));
    // The sink refuses at once (not linked after all): released, unless unlinked crossing is on.
    r.fs.fail_cross = true;
    r.cap.onEvent(9000, .{ .activated = .{ .activation_id = 3, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(9001, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    // Even with unlinked crossing on: never forward without the 0x50 while linked (gate X5).
    r.cap.cfg.unlinked = true;
    r.cap.onEvent(11000, .{ .activated = .{ .activation_id = 4, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(11001, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(@as(usize, 0), r.fs.attaches);
}

test "capture (M4): entry points for each edge; unlinked crossing sends no 0x50" {
    for ([_]struct { Edge, f64, f64, u16, u16 }{
        .{ .left, -50, 0, 0xFFC, 2048 },
        .{ .bottom, 0, 50, 2048, 3 },
        .{ .top, 0, -50, 2048, 0xFFC },
    }) |c| {
        var r = Rig{};
        try r.arm(.{ .edge = c[0] });
        r.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = .{ .x = 960, .y = 540 }, .barrier_id = 1 } });
        r.cap.onEvent(2, .{ .motion = .{ .dx = c[1], .dy = c[2] } });
        try testing.expectEqual(c[3], r.fs.cross_x);
        try testing.expectEqual(c[4], r.fs.cross_y);
    }
    var u = Rig{};
    u.init(.{ .unlinked = true });
    u.cap.setLink(0, true, false);
    u.cap.enable(0);
    u.cap.onEvent(0, .{ .zones = &screen });
    u.cap.onEvent(0, .{ .barriers_set = .{ .failed = 0 } });
    u.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    u.cap.onEvent(2, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.forwarding, u.cap.state);
    try testing.expectEqual(@as(usize, 0), u.fs.crosses);
}

test "capture (M4): input in the first 50 ms after our 0x50 is dropped (the peer's last reports)" {
    var r = Rig{ .keep_grace = true };
    try r.arm(.{});
    r.fs.auto_cross = false;
    r.cap.onEvent(10, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(11, .{ .motion = .{ .dx = 40, .dy = 0 } });
    r.cap.crossResult(100, true);
    r.cap.onEvent(120, .{ .motion = .{ .dx = 5, .dy = 0 } });
    r.cap.onEvent(140, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    try testing.expect(!r.cap.out.pending());
    r.cap.onEvent(151, .{ .motion = .{ .dx = 5, .dy = 0 } });
    try testing.expect(r.cap.out.pending());
}

test "capture (M4): the peer's 0x50 ends our forwarding and puts the cursor at the entry point" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.cap.onEvent(2, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    r.cap.onPeerCross(3, 0xFFC, 2048);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.peer_took, r.cap.last_return);
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    const rel = r.fb.last().release;
    try testing.expectEqual(@as(u32, 1), rel.id);
    try testing.expectEqual(@as(f64, 1914), rel.cursor.?.x); // own right edge, 5 px inside
    try testing.expectEqual(@as(f64, 540), rel.cursor.?.y); // 2048 * 1080 / 4096
    // The cursor came in at the edge: no instant bounce (quiet time).
    r.cap.onEvent(100, .{ .activated = .{ .activation_id = 2, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(State.pending, r.cap.state); // held: no crossing before the quiet time ends
    try testing.expectEqual(Reason.too_soon, r.cap.last_return);
}

test "capture (M4): both crossed at once (0x50 while ours is on its way): both become owners" {
    var r = Rig{};
    try r.arm(.{});
    r.fs.auto_cross = false;
    r.cap.onEvent(10, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(11, .{ .motion = .{ .dx = 50, .dy = 0 } });
    r.cap.onPeerCross(12, 3, 100);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(@as(usize, 1), r.fb.count(.release));
    try testing.expectEqual(@as(usize, 0), r.fs.detaches);
    // Our 0x50 then goes out: too late, nothing starts.
    r.cap.crossResult(13, true);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(@as(usize, 0), r.fs.attaches);
    // A 0x50 while only armed: nothing to release, counted; the edge stays quiet for 0.3 s.
    r.cap.onPeerCross(5000, 3, 100);
    try testing.expectEqual(@as(usize, 1), r.fb.count(.release));
    try testing.expectEqual(@as(u64, 2), r.cap.counters.peer_crosses);
    r.cap.onEvent(5100, .{ .activated = .{ .activation_id = 2, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(State.pending, r.cap.state); // held
    try testing.expectEqual(Reason.too_soon, r.cap.last_return);
}

// ---- M5: unlinked edge return ---------------------------------------------------------------

fn unlinkedRig(r: *Rig, cfg: Config) !void {
    var c = cfg;
    c.unlinked = true;
    r.init(c);
    r.cap.setLink(0, true, false);
    r.cap.enable(0);
    r.cap.onEvent(0, .{ .zones = &screen });
    r.cap.onEvent(0, .{ .barriers_set = .{ .failed = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
}

fn sumDx(fs: *const FakeSink, from: usize) i64 {
    var s: i64 = 0;
    for (fs.sent[from..fs.n_sent]) |rep| if (rep[0] == 1) {
        s += @as(i8, @bitCast(rep[3]));
    };
    return s;
}

test "capture (M5): unlinked with PeerScreen: the peer cursor is put on its entry edge, then tracked" {
    var r = Rig{};
    try unlinkedRig(&r, .{ .peer_w = 1920, .peer_h = 1080 });
    r.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(2, .{ .motion = .{ .dx = 50, .dy = 0 } }); // 10 beyond the resistance
    try testing.expectEqual(State.forwarding, r.cap.state);
    r.fs.drain();
    // Slam left by the peer width + 254, then the 10 px push.
    try testing.expectEqual(@as(i64, -(1920 + 254) + 10), sumDx(&r.fs, 0));
    try testing.expectEqual(@as(f64, 10), r.cap.virt.?);
    // Into the peer and back to its edge: still there.
    r.cap.onEvent(3, .{ .motion = .{ .dx = 500, .dy = 0 } });
    r.cap.onEvent(4, .{ .motion = .{ .dx = -510, .dy = 0 } });
    r.cap.onEvent(5, .{ .motion = .{ .dx = -39, .dy = 0 } });
    try testing.expectEqual(State.forwarding, r.cap.state);
    // An inward move resets the push back.
    r.cap.onEvent(6, .{ .motion = .{ .dx = 1, .dy = 0 } });
    r.cap.onEvent(7, .{ .motion = .{ .dx = -39, .dy = 0 } });
    try testing.expectEqual(State.forwarding, r.cap.state);
    r.cap.onEvent(8, .{ .motion = .{ .dx = -3, .dy = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.edge_return, r.cap.last_return);
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    // Clamped at the far side: moving 5000 right then 1920 left reaches the edge again.
    try r.crossRight(5000, 2);
    r.cap.onEvent(5001, .{ .motion = .{ .dx = 5000, .dy = 0 } });
    try testing.expectEqual(@as(f64, 1920), r.cap.virt.?);
    r.cap.onEvent(5002, .{ .motion = .{ .dx = -1920 - 41, .dy = 0 } });
    try testing.expectEqual(Reason.edge_return, r.cap.last_return);
}

test "capture (M5): tracking uses PointerScale and the peer gain; vertical edges use the height" {
    var r = Rig{};
    try unlinkedRig(&r, .{ .peer_w = 1920, .peer_h = 1080, .peer_gain = 3.0 });
    r.cap.out.pointer_scale = 0.5;
    try r.crossRight(1, 1);
    r.cap.onEvent(2, .{ .motion = .{ .dx = 100, .dy = 0 } });
    try testing.expectEqual(@as(f64, (10 + 100) * 0.5 * 3.0), r.cap.virt.?);
    var t = Rig{};
    try unlinkedRig(&t, .{ .edge = .top, .peer_w = 1920, .peer_h = 1080 });
    t.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    t.cap.onEvent(2, .{ .motion = .{ .dx = 0, .dy = -50 } });
    t.fs.drain();
    var dy: i64 = 0;
    for (t.fs.sent[0..t.fs.n_sent]) |rep| dy += @as(i8, @bitCast(rep[4]));
    try testing.expectEqual(@as(i64, 1080 + 254 - 10), dy); // slam down to the peer's bottom edge, then 10 up
    t.cap.onEvent(3, .{ .motion = .{ .dx = 0, .dy = 1080 } }); // back down: past the bottom edge
    try testing.expectEqual(Reason.edge_return, t.cap.last_return);
}

test "capture (M5): no tracking when linked or without PeerScreen" {
    var r = Rig{};
    try r.arm(.{ .peer_w = 1920, .peer_h = 1080 });
    try r.crossRight(1, 1);
    try testing.expect(r.cap.virt == null);
    r.fs.drain();
    try testing.expectEqual(@as(i64, 10), sumDx(&r.fs, 0));
    var u = Rig{};
    try unlinkedRig(&u, .{});
    try u.crossRight(1, 1);
    try testing.expect(u.cap.virt == null);
}

test "capture (M5): two screens of different height: the cursor never lands in the gap beside the smaller one" {
    var r = Rig{};
    r.init(.{});
    r.cap.setLink(0, true, true);
    r.cap.enable(0);
    const two = [_]Zone{
        .{ .width = 1920, .height = 1080, .x = 0, .y = 0 },
        .{ .width = 1280, .height = 720, .x = 1920, .y = 0 },
    };
    r.cap.onEvent(0, .{ .zones = &two });
    r.cap.onEvent(0, .{ .barriers_set = .{ .failed = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    try r.crossRight(1, 1);
    // The peer sends the cursor back low on the edge (3000 / 4096 of the union height = 791):
    // only the right screen has the edge, and it ends at 719.
    r.cap.onPeerCross(2, 0xFFC, 3000);
    const rel = r.fb.last().release;
    try testing.expectEqual(@as(f64, 3200 - 1 - 5), rel.cursor.?.x);
    try testing.expectEqual(@as(f64, 719), rel.cursor.?.y);
    // A return with the hotkey from an activation point beyond the small screen: clamped too.
    r.cap.onEvent(2000, .{ .activated = .{ .activation_id = 2, .cursor = .{ .x = 3200, .y = 900 }, .barrier_id = 2 } });
    r.cap.onEvent(2001, .{ .motion = .{ .dx = -5, .dy = 0 } });
    try testing.expectEqual(@as(f64, 719), r.fb.last().release.cursor.?.y);
}

test "capture: an activation inside the cooldown or the quiet time keeps the capture and crosses only after it" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(10, 1);
    // Return with the hotkey, then hit the edge again 100 ms later.
    r.cap.onEvent(20, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    r.cap.onEvent(21, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    try testing.expectEqual(State.armed, r.cap.state);
    const releases = r.fb.count(.release);
    r.cap.onEvent(120, .{ .activated = .{ .activation_id = 2, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(Reason.too_soon, r.cap.last_return);
    // No release and no Disable: the compositor would only activate again at the next motion
    // (a notification each time on KDE), and Disable does not reach KWin (gate N1).
    try testing.expectEqual(State.pending, r.cap.state);
    try testing.expectEqual(releases, r.fb.count(.release));
    try testing.expectEqual(@as(usize, 0), r.fb.count(.disable));
    r.cap.onEvent(121, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.pending, r.cap.state); // the push is through, but not yet
    try testing.expect(r.cap.tick(500) <= 1010);
    try testing.expectEqual(State.pending, r.cap.state);
    _ = r.cap.tick(1010);
    try testing.expectEqual(State.forwarding, r.cap.state);
    // Moving back during the hold gives the cursor back as usual.
    r.cap.onEvent(1011, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    r.cap.onEvent(1012, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    r.cap.onEvent(1100, .{ .activated = .{ .activation_id = 3, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(1101, .{ .motion = .{ .dx = -5, .dy = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.moved_back, r.cap.last_return);
}

// ---- gate M4 findings ------------------------------------------------------------------------

test "capture (gate N1, M4 hardware): input that keeps arriving while we think nothing is captured is released after 100 ms (rate limited)" {
    var r = Rig{};
    try r.arm(.{});
    const before = r.fb.count(.release);
    // The first events: their Activated may be on its way (Hyprland). No Release yet.
    r.cap.onEvent(100, .{ .motion = .{ .dx = 1, .dy = 0 } });
    r.cap.onEvent(150, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(before, r.fb.count(.release));
    r.cap.onEvent(200, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(before + 1, r.fb.count(.release));
    try testing.expectEqual(@as(f64, 1917), r.fb.last().release.cursor.?.x); // 2 px inside
    r.cap.onEvent(220, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(before + 1, r.fb.count(.release)); // within 50 ms: no second one
    r.cap.onEvent(251, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(before + 2, r.fb.count(.release));
    // The Activated arrives late: accepted, the early events did not end it.
    var q = Rig{};
    try q.arm(.{});
    const b2 = q.fb.count(.release);
    q.cap.onEvent(100, .{ .motion = .{ .dx = 3, .dy = 0 } });
    q.cap.onEvent(101, .{ .motion = .{ .dx = 3, .dy = 0 } });
    q.cap.onEvent(102, .{ .activated = .{ .activation_id = 35, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(State.pending, q.cap.state);
    try testing.expectEqual(b2, q.fb.count(.release));
}

test "capture (gate X1): an edge change while forwarding moves the barriers once forwarding ends" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 1);
    r.cap.setEdge(2, .top);
    try testing.expectEqual(@as(i32, 1920), r.fb.last_barriers[0].x1); // not yet
    r.cap.onEvent(3, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    r.cap.onEvent(4, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    try testing.expectEqual(State.armed, r.cap.state);
    _ = r.cap.tick(5);
    try testing.expect(r.cap.barriers_pending);
    try testing.expectEqual(@as(i32, 0), r.fb.last_barriers[0].y1); // the top edge
    try testing.expectEqual(@as(i32, 0), r.fb.last_barriers[0].y2);
}

test "capture (gate X2, X3, X4, X6): Deactivated, a zone change or the hotkey during crossing end it and cancel the 0x50" {
    var r = Rig{};
    try r.arm(.{});
    r.fs.auto_cross = false;
    r.cap.onEvent(10, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(11, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.crossing, r.cap.state);
    r.cap.onEvent(12, .{ .deactivated = .{ .activation_id = 1 } });
    try testing.expect(r.cap.state != .crossing);
    try testing.expectEqual(@as(usize, 1), r.fs.cancels);
    r.cap.crossResult(13, true); // too late: nothing starts
    try testing.expect(r.cap.state != .forwarding);
    // A zone change during crossing: Release and cancel.
    const rel = r.fb.count(.release);
    r.cap.onEvent(2000, .{ .activated = .{ .activation_id = 2, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(2001, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.crossing, r.cap.state);
    r.cap.onEvent(2002, .{ .zones = &screen });
    try testing.expectEqual(rel + 1, r.fb.count(.release));
    try testing.expectEqual(@as(usize, 2), r.fs.cancels);
    r.cap.onEvent(2003, .{ .barriers_set = .{ .failed = 0 } });
    // The hotkey during crossing.
    r.cap.onEvent(4000, .{ .activated = .{ .activation_id = 3, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(4001, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.crossing, r.cap.state);
    r.cap.onEvent(4002, .{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    r.cap.onEvent(4003, .{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.hotkey, r.cap.last_return);
    try testing.expectEqual(@as(usize, 3), r.fs.cancels);
    // The crossing timeout cancels too.
    r.cap.onEvent(6000, .{ .activated = .{ .activation_id = 4, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(6001, .{ .motion = .{ .dx = 50, .dy = 0 } });
    _ = r.cap.tick(11_002);
    try testing.expectEqual(@as(usize, 4), r.fs.cancels);
}

test "capture (gate X5): a crossing made with a 0x50 ends when the link drops, even with unlinked crossing on" {
    var r = Rig{};
    try r.arm(.{ .unlinked = true });
    try r.crossRight(1, 1);
    r.cap.setLink(2, true, false);
    try testing.expect(r.cap.state != .forwarding);
    try testing.expectEqual(Reason.link_lost, r.cap.last_return);
}

test "capture (gate E1): the slam covers the peer screen even with a low PeerPointerGain" {
    var r = Rig{};
    try unlinkedRig(&r, .{ .peer_w = 1920, .peer_h = 1080, .peer_gain = 0.5 });
    r.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(2, .{ .motion = .{ .dx = 40, .dy = 0 } });
    r.fs.drain();
    try testing.expectEqual(@as(i64, -(1920 + 254) * 2), sumDx(&r.fs, 0));
}

test "capture (gate N6): Disabled followed by a screen change sets capturing up again; alone it is the escape" {
    var r = Rig{};
    try r.arm(.{});
    r.cap.onEvent(10, .{ .disabled = {} });
    const two = [_]Zone{ screen[0], .{ .width = 1280, .height = 1024, .x = 1920, .y = 0 } };
    r.cap.onEvent(20, .{ .zones = &two });
    try testing.expect(r.cap.barriers_pending);
    r.cap.onEvent(21, .{ .barriers_set = .{ .failed = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    _ = r.cap.tick(5000);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expect(r.cap.wanted);
    // The zone change first, then Disabled: also a screen change.
    r.cap.onEvent(6000, .{ .zones = &screen });
    r.cap.onEvent(6001, .{ .barriers_set = .{ .failed = 0 } });
    r.cap.onEvent(6010, .{ .disabled = {} });
    try testing.expect(r.cap.barriers_pending);
    _ = r.cap.tick(9000);
    try testing.expect(r.cap.state != .off);
}

test "capture (gate E2): user motion during the slam goes out after it and is tracked exactly" {
    var r = Rig{};
    try unlinkedRig(&r, .{ .peer_w = 1920, .peer_h = 1080 });
    r.cap.onEvent(1, .{ .activated = .{ .activation_id = 1, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(2, .{ .motion = .{ .dx = 40, .dy = 0 } });
    // Three slam reports went out, then the user moves right by 100.
    for (0..3) |_| _ = r.fs.src.?.next().?;
    r.cap.onEvent(3, .{ .motion = .{ .dx = 100, .dy = 0 } });
    r.fs.drain();
    // Every slam report is a full -127 until the slam is done, then the user's +100.
    var slam: i64 = -3 * 127;
    var user: i64 = 0;
    var seen_user = false;
    for (r.fs.sent[0..r.fs.n_sent]) |rep| {
        const dx: i64 = @as(i8, @bitCast(rep[3]));
        if (dx > 0) seen_user = true;
        if (seen_user) user += dx else slam += dx;
    }
    try testing.expectEqual(@as(i64, -(1920 + 254)), slam);
    try testing.expectEqual(@as(i64, 100), user);
    try testing.expectEqual(@as(f64, 100), r.cap.virt.?);
}


// ---- Disabled reasons and the automatic re-arm (docs/mouse-crossing.md "Disabled and the re-arm")

test "capture (rearm): the Disabled answering our own Disable (link lost while armed) is not the escape; the relink arms again" {
    var r = Rig{};
    try r.arm(.{});
    r.cap.setLink(10, true, false);
    try testing.expectEqual(FakeBackend.Call.disable, r.fb.last());
    try testing.expectEqual(State.idle, r.cap.state);
    // Hyprland answers every Disable with a Disabled.
    r.cap.onEvent(20, .{ .disabled = {} });
    _ = r.cap.tick(5000);
    try testing.expectEqual(State.idle, r.cap.state);
    try testing.expect(r.cap.wanted);
    r.cap.setLink(6000, true, true);
    try testing.expect(r.cap.barriers_pending);
    r.cap.onEvent(6001, .{ .barriers_set = .{ .failed = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
}

test "capture (Hyprland): a Disabled while nothing is captured is set up again; after the Deactivated of a capture it is the escape; KWin unchanged" {
    var r = Rig{};
    try r.arm(.{ .compositor = .hyprland });
    r.cap.onEvent(10, .{ .disabled = {} });
    _ = r.cap.tick(1011);
    try testing.expect(r.cap.state != .off);
    try testing.expect(r.cap.barriers_pending);
    r.cap.onEvent(1012, .{ .barriers_set = .{ .failed = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
    // release_input_capture: Deactivated, then Disabled (one dispatch), no zones signal.
    try r.crossRight(2000, 5);
    r.cap.onEvent(2001, .{ .deactivated = .{ .activation_id = 5 } });
    try testing.expectEqual(State.armed, r.cap.state);
    r.cap.onEvent(2004, .{ .disabled = {} }); // a few ms later over D-Bus
    _ = r.cap.tick(3005);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.escaped, r.cap.reason);
    // More than three set-ups within a minute: the escape after all (no endless loop).
    var h = Rig{};
    try h.arm(.{ .compositor = .hyprland });
    var t: u64 = 10;
    for (0..3) |_| {
        h.cap.onEvent(t, .{ .disabled = {} });
        _ = h.cap.tick(t + 1001);
        h.cap.onEvent(t + 1002, .{ .barriers_set = .{ .failed = 0 } });
        try testing.expectEqual(State.armed, h.cap.state);
        t += 2000;
    }
    h.cap.onEvent(t, .{ .disabled = {} });
    _ = h.cap.tick(t + 1001);
    try testing.expectEqual(State.off, h.cap.state);
    // Another compositor (KWin): a Disabled alone is the escape, as before.
    var k = Rig{};
    try k.arm(.{});
    k.cap.onEvent(10, .{ .disabled = {} });
    _ = k.cap.tick(1011);
    try testing.expectEqual(State.off, k.cap.state);
    try testing.expectEqual(Reason.escaped, k.cap.reason);
}

test "capture (N6, Hyprland): a zones signal with the same zones after the Disabled is a screen change, not the escape" {
    var r = Rig{};
    try r.arm(.{ .compositor = .hyprland });
    try r.crossRight(1, 3);
    r.cap.onEvent(10, .{ .deactivated = .{ .activation_id = 3 } });
    r.cap.onEvent(10, .{ .disabled = {} });
    r.cap.onEvent(30, .{ .zones = &screen });
    try testing.expect(r.cap.barriers_pending);
    r.cap.onEvent(31, .{ .barriers_set = .{ .failed = 0 } });
    _ = r.cap.tick(3000);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expect(r.cap.wanted);
}

/// Armed, the permission remembered, a crossing, then the compositor's escape at `t`: off.
fn escapeRig(r: *Rig, cfg: Config, t: u64) !void {
    try r.arm(cfg);
    r.cap.permission_remembered = true;
    try r.crossRight(t - 2, 9);
    r.cap.onEvent(t, .{ .disabled = {} });
    _ = r.cap.tick(t + 1000);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.escaped, r.cap.reason);
}

/// A re-armed session comes up: ready, zones, barriers accepted (armed).
fn armAgain(r: *Rig, t: u64) !void {
    r.cap.onEvent(t, .{ .ready = .{ .restored = false, .remembered = true } });
    r.cap.onEvent(t, .{ .zones = &screen });
    r.cap.onEvent(t, .{ .barriers_set = .{ .failed = 0 } });
    try testing.expectEqual(State.armed, r.cap.state);
}

/// A crossing, then the compositor's escape at `t`: off (escaped) at `t + 1000`.
fn escapeAt(r: *Rig, t: u64, id: u32) !void {
    try r.crossRight(t - 2, id);
    r.cap.onEvent(t, .{ .disabled = {} });
    _ = r.cap.tick(t + 1000);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.escaped, r.cap.reason);
}

test "capture (rearm): after the escape crossing comes back RearmAfterEscapeS after the off; logged with the reason; a quick second escape doubles the wait" {
    var r = Rig{};
    try escapeRig(&r, .{}, 1000);
    LogSink.len = 0;
    r.cap.log_fn = LogSink.f;
    try testing.expectEqual(@as(u64, 62_000), r.cap.tick(61_999));
    try testing.expectEqual(State.off, r.cap.state);
    _ = r.cap.tick(62_000);
    try testing.expectEqual(State.starting, r.cap.state);
    try testing.expect(r.cap.wanted);
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "re-arming crossing: it was off (escaped) for 60 s; the cooldown passed") != null);
    try armAgain(&r, 62_001);
    // The re-armed session is escaped again within 60 s of arming: 120 s next time (G8-R5).
    try escapeAt(&r, 70_000, 11);
    try testing.expectEqual(@as(u64, 120_000), r.cap.rearmDelay());
    _ = r.cap.tick(71_000 + 119_999);
    try testing.expectEqual(State.off, r.cap.state);
    _ = r.cap.tick(71_000 + 120_000);
    try testing.expectEqual(State.starting, r.cap.state);
    // This time it lives longer than 60 s armed: the next escape waits the plain 60 s again.
    try armAgain(&r, 191_001);
    try escapeAt(&r, 300_000, 12);
    try testing.expectEqual(@as(u64, 60_000), r.cap.rearmDelay());

    // RearmAfterEscapeS=0: off until `mouse enable`, as before.
    var z = Rig{};
    try escapeRig(&z, .{ .rearm_after_ms = 0 }, 1000);
    try testing.expect(z.cap.rearm == null);
    _ = z.cap.tick(10_000_000);
    try testing.expectEqual(State.off, z.cap.state);
    // Set to 0 while a re-arm waits (a config reload): it is dropped.
    var c = Rig{};
    try escapeRig(&c, .{}, 1000);
    c.cap.cfg.rearm_after_ms = 0;
    _ = c.cap.tick(10_000_000);
    try testing.expectEqual(State.off, c.cap.state);
    // A permission that was not remembered: no re-arm (a new session could show the dialog).
    var p = Rig{};
    try p.arm(.{});
    try p.crossRight(1, 2);
    p.cap.onEvent(2, .{ .disabled = {} });
    _ = p.cap.tick(1002);
    try testing.expectEqual(State.off, p.cap.state);
    try testing.expect(p.cap.rearm == null);
    _ = p.cap.tick(10_000_000);
    try testing.expectEqual(State.off, p.cap.state);
}

test "capture (rearm): a relink or device reopen re-arms early, not within 5 s of the escape; `mouse disable` cancels it" {
    var r = Rig{};
    try escapeRig(&r, .{}, 1000);
    r.cap.setLink(1500, true, false);
    r.cap.setLink(2000, true, true);
    // The off came at 2000 (1 s after the Disabled): 5 s quiet from there.
    _ = r.cap.tick(6000);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(@as(u64, 7000), r.cap.tick(6999));
    _ = r.cap.tick(7000);
    try testing.expectEqual(State.starting, r.cap.state);
    // A device reopen counts too.
    var d = Rig{};
    try escapeRig(&d, .{}, 1000);
    d.cap.setLink(1500, false, false);
    d.cap.setLink(1600, true, false);
    _ = d.cap.tick(7000);
    try testing.expectEqual(State.starting, d.cap.state);
    // The user's `mouse disable` while it waits: no re-arm, not even at a relink.
    var u = Rig{};
    try escapeRig(&u, .{}, 1000);
    u.cap.disable(1500, .disabled);
    u.cap.setLink(1600, true, false);
    u.cap.setLink(1700, true, true);
    _ = u.cap.tick(10_000_000);
    try testing.expectEqual(State.off, u.cap.state);
    try testing.expectEqual(Reason.disabled, u.cap.reason);
}

test "capture (rearm): no barrier re-arms only at a relink, with a longer cooldown when the re-armed session fails the same way" {
    var r = Rig{};
    try r.arm(.{});
    r.cap.permission_remembered = true;
    // A zone change whose barriers are all refused: off (no_barrier).
    const two = [_]Zone{ screen[0], .{ .width = 1280, .height = 1024, .x = 1920, .y = 0 } };
    r.cap.onEvent(10, .{ .zones = &two });
    r.cap.onEvent(11, .{ .barriers_set = .{ .failed = 1 } });
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.no_barrier, r.cap.reason);
    _ = r.cap.tick(10_000_000);
    try testing.expectEqual(State.off, r.cap.state);
    r.cap.setLink(10_000_001, true, false);
    r.cap.setLink(10_000_002, true, true);
    _ = r.cap.tick(10_005_011);
    try testing.expectEqual(State.starting, r.cap.state);
    // The re-armed session fails the same way before it armed: the cooldown doubles.
    r.cap.onEvent(10_005_012, .{ .ready = .{ .restored = false, .remembered = true } });
    r.cap.onEvent(10_005_012, .{ .zones = &screen });
    r.cap.onEvent(10_005_013, .{ .barriers_set = .{ .failed = 1 } });
    try testing.expectEqual(Reason.no_barrier, r.cap.reason);
    try testing.expectEqual(@as(u64, 120_000), r.cap.rearmDelay());
    // The early re-arm after the relink scales too (5 s doubled), counted from the relink.
    r.cap.setLink(10_005_100, true, false);
    r.cap.setLink(10_005_101, true, true);
    _ = r.cap.tick(10_015_100);
    try testing.expectEqual(State.off, r.cap.state);
    _ = r.cap.tick(10_015_101);
    try testing.expectEqual(State.starting, r.cap.state);
    // It arms and lives longer than 60 s: the next such off waits the plain cooldown.
    try armAgain(&r, 10_015_102);
    r.cap.onEvent(10_100_000, .{ .zones = &two });
    r.cap.onEvent(10_100_001, .{ .barriers_set = .{ .failed = 1 } });
    try testing.expectEqual(Reason.no_barrier, r.cap.reason);
    try testing.expectEqual(@as(u64, 60_000), r.cap.rearmDelay());
}

test "capture (G8-R1): `mouse disable` right after a Disabled is never turned into an escape or a re-arm" {
    for ([_]Compositor{ .other, .hyprland }) |comp| {
        // Escaped during a capture, and the not-captured Hyprland case.
        for ([_]bool{ true, false }) |captured| {
            var r = Rig{};
            try r.arm(.{ .compositor = comp });
            r.cap.permission_remembered = true;
            if (captured) try r.crossRight(1, 3);
            r.cap.onEvent(10, .{ .disabled = {} });
            r.cap.disable(210, .disabled);
            var t: u64 = 211;
            while (t < 120_000) : (t += 250) {
                _ = r.cap.tick(t);
                r.cap.setLink(t, true, t % 1000 < 500);
            }
            try testing.expectEqual(State.off, r.cap.state);
            try testing.expectEqual(Reason.disabled, r.cap.reason);
            try testing.expect(r.cap.rearm == null);
            try testing.expect(!r.cap.wanted);
            try testing.expectEqual(@as(usize, 0), r.fb.count(.set_barriers) - 1);
        }
    }
}

test "capture (G9-T1, PROBE-R1b): a session Closed within 1 s of a Disabled is never turned into an escape or a re-arm" {
    for ([_]Compositor{ .other, .hyprland }) |comp| {
        for ([_]bool{ true, false }) |captured| {
            var r = Rig{};
            try r.arm(.{ .compositor = comp });
            r.cap.permission_remembered = true;
            if (captured) try r.crossRight(1, 3);
            r.cap.onEvent(10, .{ .disabled = {} });
            r.cap.onEvent(300, .{ .closed = .io_error });
            // Past the 1 s of the Disabled, before the session retry (5 s after the close).
            var t: u64 = 301;
            while (t < 4_000) : (t += 100) _ = r.cap.tick(t);
            errdefer std.debug.print("compositor {s}, captured {}: state {s}, reason {s}\n", .{ @tagName(comp), captured, @tagName(r.cap.state), @tagName(r.cap.reason) });
            try testing.expectEqual(State.off, r.cap.state);
            try testing.expectEqual(Reason.io_error, r.cap.reason);
            try testing.expect(r.cap.rearm == null);
            // Not an escape: the broken session is still reopened.
            try testing.expect(r.cap.wanted);
        }
    }
}

test "capture (G8-R3, G8-R6): unchanged setLink calls do not re-arm early; the early re-arm counts from the reopen; `mouse enable` drops a pending re-arm" {
    // The daemon calls setLink on every pass with the same values: only the 60 s count.
    var r = Rig{};
    try escapeRig(&r, .{}, 1000);
    var t: u64 = 2000;
    while (t < 61_999) : (t += 100) {
        r.cap.setLink(t, true, true);
        _ = r.cap.tick(t);
        try testing.expectEqual(State.off, r.cap.state);
    }
    // A reopen 19 s after the off: 5 s from the reopen, not at once.
    var o = Rig{};
    try escapeRig(&o, .{}, 1000);
    o.cap.setLink(20_000, false, false);
    o.cap.setLink(21_000, true, false);
    _ = o.cap.tick(25_999);
    try testing.expectEqual(State.off, o.cap.state);
    _ = o.cap.tick(26_000);
    try testing.expectEqual(State.starting, o.cap.state);
    // `mouse enable` while a re-arm waits, and that session is denied: it stays off.
    var d = Rig{};
    try escapeRig(&d, .{}, 1000);
    d.cap.enable(3000);
    try testing.expect(d.cap.rearm == null);
    d.cap.onEvent(3001, .{ .closed = .denied });
    _ = d.cap.tick(10_000_000);
    try testing.expectEqual(State.off, d.cap.state);
    try testing.expectEqual(Reason.denied, d.cap.reason);
}

test "capture (G8-R7): on KWin a zones signal with the same zones after a Disabled is not a screen change" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(1, 3);
    r.cap.onEvent(10, .{ .disabled = {} });
    r.cap.onEvent(30, .{ .zones = &screen });
    _ = r.cap.tick(1011);
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.escaped, r.cap.reason);
}

test "capture (rearm): three activation loops: off with no timer; a relink re-arms" {
    var r = Rig{};
    try r.arm(.{});
    r.cap.permission_remembered = true;
    r.fb.hypr = true;
    r.cap.setLink(999, true, false);
    var t: u64 = 1000;
    var loops: usize = 0;
    while (loops < 3 and t < 60_000) : (t += 1) {
        if (r.cap.state == .off and r.cap.reason == .activation_loop) {
            loops += 1;
            if (loops == 3) break;
            t += 5001;
            _ = r.cap.tick(t);
            r.cap.onEvent(t, .{ .ready = .{ .restored = false, .remembered = true } });
            r.cap.onEvent(t, .{ .zones = &screen });
            r.cap.onEvent(t, .{ .barriers_set = .{ .failed = 0 } });
            r.fb.hypr_active = null;
            continue;
        }
        r.fb.hyprMove(2, .{ .x = 1921, .y = 500 });
        pumpFake(&r, t);
    }
    try testing.expectEqual(@as(usize, 3), loops);
    try testing.expect(!r.cap.wanted);
    _ = r.cap.tick(t + 10_000_000);
    try testing.expectEqual(State.off, r.cap.state);
    r.cap.setLink(t + 10_000_001, true, true);
    _ = r.cap.tick(t + 10_005_001);
    try testing.expectEqual(State.starting, r.cap.state);
}

const LogSink = struct {
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    fn f(_: ?*anyopaque, _: logging.Level, msg: []const u8) void {
        const n = @min(msg.len, buf.len - len);
        @memcpy(buf[len..][0..n], msg[0..n]);
        len += n;
    }
    fn text() []const u8 {
        return buf[0..len];
    }
};

test "capture: a restore token that could not be saved is logged with its error" {
    var r = Rig{};
    r.init(.{});
    LogSink.len = 0;
    r.cap.log_fn = LogSink.f;
    r.cap.setLink(0, true, true);
    r.cap.enable(0);
    r.cap.onEvent(0, .{ .ready = .{ .restored = false, .token_error = error.NotDir } });
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "mouse: restore token problem (NotDir)") != null);
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "is not remembered") == null);
}

test "HR-8: a note from the backend's start (a deleted restore token file) is logged at the start" {
    var r = Rig{};
    try r.arm(.{});
    LogSink.len = 0;
    r.cap.log_fn = LogSink.f;
    r.cap.disable(10, .disabled);
    r.fb.detail_text = "the restore token file was written by a newer ugreen-link; deleted it";
    r.cap.enable(20);
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "mouse: fake: the restore token file was written by a newer ugreen-link; deleted it") != null);
}

test "L-3: a token file deleted by a portal start that then fails (no session bus) is still logged as the note" {
    const portal = @import("portal.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "inputcapture.token", .data = "ugreen-link-token 99\nfuture\n" });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tpath = try std.fmt.bufPrint(&tb, "{s}/inputcapture.token", .{root});
    var pbk = portal.PortalBackend.init(testing.allocator, .{ .token_path = tpath, .env = .{} });
    defer pbk.deinit();
    var fs = FakeSink{};
    var cap = Capture.init(pbk.backend(), fs.sink(), .{});
    fs.cap = &cap;
    LogSink.len = 0;
    cap.log_fn = LogSink.f;
    cap.setLink(0, true, true);
    cap.enable(0);
    try testing.expectEqual(State.off, cap.state);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile("inputcapture.token"));
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "mouse: capture backend portal failed to start: NoSessionBus") != null);
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "mouse: portal: the restore token file was written by a newer ugreen-link; deleted it") != null);
}

test "capture (M7 on 60b5523): inputs taken while forwarding are counted; 10 s forwarding without input is logged once per crossing" {
    var r = Rig{};
    try r.arm(.{});
    LogSink.len = 0;
    r.cap.log_fn = LogSink.f;
    try r.crossRight(1, 1);
    const n0 = r.cap.counters.inputs;
    r.cap.onEvent(100, .{ .motion = .{ .dx = 1, .dy = 0 } });
    r.cap.onEvent(200, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    r.cap.onEvent(300, .{ .key = .{ .code = evdev.key_a, .pressed = false } });
    try testing.expectEqual(n0 + 3, r.cap.counters.inputs);
    r.fs.drain();
    // Quiet: nothing logged before 10 s after the last input, once after.
    _ = r.cap.tick(10_299);
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "without any input from the compositor") == null);
    _ = r.cap.tick(10_300);
    _ = r.cap.tick(30_000);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, LogSink.text(), "without any input from the compositor"));
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "forwarding for 10 s without any input") != null);
    try testing.expectEqual(State.forwarding, r.cap.state);
}

test "capture: 'off (unavailable)' is logged with the backend's exact reason" {
    var r = Rig{};
    try r.arm(.{});
    LogSink.len = 0;
    r.cap.log_fn = LogSink.f;
    const why = "InputCapture.CreateSession (version 1) failed: org.freedesktop.DBus.Error.UnknownMethod: " ++ ("x" ** 200);
    r.fb.detail_text = why;
    r.cap.onEvent(10, .{ .closed = .unavailable });
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "mouse: why: " ++ why) != null);
    try testing.expect(std.mem.indexOf(u8, LogSink.text(), "offers no usable InputCapture") != null);
}

// ---- M4 hardware: Hyprland activation storm -----------------------------------------------

/// Hand the fake backend's queued events to the capture, as the daemon's pump does.
fn pumpFake(r: *Rig, now: u64) void {
    while (r.fb.backend().nextEvent()) |e| r.cap.onEvent(now, e);
    // The session takes the reports.
    if (r.fs.src) |s| while (s.next()) |_| {};
    _ = r.cap.tick(now);
}

test "capture (M4 hardware, Hyprland): early EIS input and later activations do not start a release/activate storm" {
    var r = Rig{};
    try r.arm(.{});
    r.fb.hypr = true;
    // The user pushes at the right edge for two seconds, one motion per millisecond.
    var t: u64 = 1000;
    while (t < 3000) : (t += 1) {
        r.fb.hyprMove(2, .{ .x = 1921, .y = 500 });
        pumpFake(&r, t);
    }
    // One activation, one crossing; the capture was never released.
    try testing.expectEqual(@as(usize, 1), r.fb.hypr_activations);
    try testing.expectEqual(State.forwarding, r.cap.state);
    try testing.expectEqual(@as(usize, 0), r.fb.count(.release));
}

test "capture (M4 hardware, Hyprland): the capture ends without a Deactivated while pending or forwarding: the next activation continues it" {
    var r = Rig{};
    try r.arm(.{});
    r.fb.hypr = true;
    r.fb.hyprMove(2, .{ .x = 1921, .y = 500 });
    pumpFake(&r, 1000);
    try testing.expectEqual(State.pending, r.cap.state);
    // The capture ends behind our back (another client's Release, a quirk): no Deactivated.
    r.fb.hypr_active = null;
    var t: u64 = 1001;
    while (t < 1100) : (t += 1) {
        r.fb.hyprMove(2, .{ .x = 1921, .y = 500 });
        pumpFake(&r, t);
    }
    try testing.expectEqual(@as(usize, 2), r.fb.hypr_activations);
    try testing.expectEqual(State.forwarding, r.cap.state);
    try testing.expectEqual(@as(u32, 10), r.cap.activation_id);
    // Again while forwarding.
    r.fb.hypr_active = null;
    while (t < 1200) : (t += 1) {
        r.fb.hyprMove(2, .{ .x = 1921, .y = 500 });
        pumpFake(&r, t);
    }
    try testing.expectEqual(@as(usize, 3), r.fb.hypr_activations);
    try testing.expectEqual(State.forwarding, r.cap.state);
    try testing.expectEqual(@as(usize, 0), r.fb.count(.release));
    try testing.expectEqual(@as(usize, 1), r.fs.attaches);
}

test "capture (M4 hardware): an activation loop is stopped: session closed, reopened after 5 s" {
    var r = Rig{};
    try r.arm(.{});
    r.fb.hypr = true;
    // Not allowed to cross (link down): every activation is released, Hyprland activates again.
    r.cap.setLink(999, true, false);
    var t: u64 = 1000;
    while (t < 1100) : (t += 1) {
        r.fb.hyprMove(2, .{ .x = 1921, .y = 500 });
        pumpFake(&r, t);
        if (r.cap.state == .off) break;
    }
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.activation_loop, r.cap.reason);
    try testing.expect(r.fb.hypr_activations <= 21);
    try testing.expectEqual(@as(usize, 1), r.fb.count(.stop));
    try testing.expect(r.cap.wanted);
    _ = r.cap.tick(t + 5001);
    try testing.expectEqual(State.starting, r.cap.state);
}

test "capture (M4 hardware): many activations spread over time are not a loop" {
    var r = Rig{};
    try r.arm(.{});
    var t: u64 = 1000;
    var id: u32 = 5;
    for (0..30) |_| {
        r.cap.onEvent(t, .{ .activated = .{ .activation_id = id, .cursor = .{ .x = 1921, .y = 500 }, .barrier_id = 1 } });
        try testing.expectEqual(State.pending, r.cap.state);
        // No push: the pending capture is given back after a second.
        _ = r.cap.tick(t + 1001);
        try testing.expectEqual(State.armed, r.cap.state);
        t += 1500;
        id += 5;
    }
    try testing.expect(r.cap.reason != .activation_loop);
}


test "capture (gate P3 X-2): three activation loops within a minute: off until enable" {
    var r = Rig{};
    try r.arm(.{});
    r.fb.hypr = true;
    r.cap.setLink(999, true, false);
    var t: u64 = 1000;
    var loops: usize = 0;
    while (loops < 3 and t < 60_000) : (t += 1) {
        if (r.cap.state == .off and r.cap.reason == .activation_loop) {
            loops += 1;
            if (loops == 3) break;
            t += 5001;
            _ = r.cap.tick(t);
            r.cap.onEvent(t, .{ .ready = .{ .restored = false } });
            r.cap.onEvent(t, .{ .zones = &screen });
            r.cap.onEvent(t, .{ .barriers_set = .{ .failed = 0 } });
            r.fb.hypr_active = null;
            continue;
        }
        r.fb.hyprMove(2, .{ .x = 1921, .y = 500 });
        pumpFake(&r, t);
    }
    try testing.expectEqual(@as(usize, 3), loops);
    try testing.expect(!r.cap.wanted);
    _ = r.cap.tick(t + 10_000);
    try testing.expectEqual(State.off, r.cap.state);
    r.cap.enable(t + 10_001);
    try testing.expectEqual(State.starting, r.cap.state);
}

test "capture (gate P3 X-6): a new activation while the 0x50 is on its way continues the crossing" {
    var r = Rig{};
    try r.arm(.{});
    r.fs.auto_cross = false;
    r.cap.onEvent(10, .{ .activated = .{ .activation_id = 5, .cursor = null, .barrier_id = 1 } });
    r.cap.onEvent(11, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expectEqual(State.crossing, r.cap.state);
    const rel = r.fb.count(.release);
    r.cap.onEvent(12, .{ .activated = .{ .activation_id = 10, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(State.crossing, r.cap.state);
    try testing.expectEqual(@as(u32, 10), r.cap.activation_id);
    try testing.expectEqual(rel, r.fb.count(.release));
    r.cap.crossResult(13, true);
    try testing.expectEqual(State.forwarding, r.cap.state);
}

test "capture (gate P3 X-1, r2 X2-1, X2-2): sparse stray input is released after 3 runs within 3 s; our own release starts the count afresh" {
    var r = Rig{};
    try r.arm(.{});
    const before = r.fb.count(.release);
    // Sparse input (a nudge every 1.1 s, each its own run; key presses release at once, below):
    // the third run releases.
    r.cap.onEvent(1000, .{ .motion = .{ .dx = 1, .dy = 0 } });
    r.cap.onEvent(2100, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(before, r.fb.count(.release));
    r.cap.onEvent(3200, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(before + 1, r.fb.count(.release));
    // Runs further apart than 3 s for three: none.
    var q = Rig{};
    try q.arm(.{});
    const b2 = q.fb.count(.release);
    for (0..6) |i| q.cap.onEvent(1000 + i * 1600, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(b2, q.fb.count(.release));
    // A quick burst is one run.
    var b = Rig{};
    try b.arm(.{});
    const b3 = b.fb.count(.release);
    for (0..6) |i| b.cap.onEvent(5000 + i, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(b3, b.fb.count(.release));
    // r2 X2-1: forwarding ends by the peer's 0x50 (our release); 3 in-flight motions, then the
    // next activation's early motion 300 ms later: two runs, no stray release.
    var p = Rig{};
    try p.arm(.{});
    try p.crossRight(10, 1);
    p.cap.onPeerCross(1500, 100, 100);
    const b4 = p.fb.count(.release);
    for (0..3) |i| p.cap.onEvent(1501 + i, .{ .motion = .{ .dx = 1, .dy = 0 } });
    p.cap.onEvent(1800, .{ .motion = .{ .dx = 2, .dy = 0 } });
    try testing.expectEqual(b4, p.fb.count(.release));
}

test "capture (gate P3 r2 X2-3): the loop guard trips on the 21st activation within a second, ends forwarding first" {
    var r = Rig{};
    try r.arm(.{});
    try r.crossRight(10, 1);
    // 19 more within the second: forwarding continues (each continues the capture).
    var id: u32 = 1;
    var t: u64 = 100;
    for (0..19) |_| {
        id += 5;
        r.cap.onEvent(t, .{ .activated = .{ .activation_id = id, .cursor = null, .barrier_id = 1 } });
        t += 10;
    }
    try testing.expectEqual(State.forwarding, r.cap.state);
    // A 21st activation 990 ms after the first: the guard trips; the stream is detached first.
    r.cap.onEvent(1005, .{ .activated = .{ .activation_id = id + 5, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(State.off, r.cap.state);
    try testing.expectEqual(Reason.activation_loop, r.cap.reason);
    try testing.expectEqual(@as(usize, 1), r.fs.detaches);
    // The window is one second: 20 activations, then one 1.1 s after the first, is no loop.
    var q = Rig{};
    try q.arm(.{});
    try q.crossRight(10, 1);
    id = 1;
    t = 100;
    for (0..19) |_| {
        id += 5;
        q.cap.onEvent(t, .{ .activated = .{ .activation_id = id, .cursor = null, .barrier_id = 1 } });
        t += 10;
    }
    q.cap.onEvent(1111, .{ .activated = .{ .activation_id = id + 5, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(State.forwarding, q.cap.state);
}

test "capture (gate P3 r3 G3-X1, G3-X2): stray events in one millisecond are one run; a pending crossing is not made when policy forbids it" {
    var r = Rig{};
    try r.arm(.{});
    const before = r.fb.count(.release);
    for (0..5) |_| r.cap.onEvent(1000, .{ .motion = .{ .dx = 1, .dy = 0 } });
    try testing.expectEqual(before, r.fb.count(.release));
    try testing.expectEqual(@as(usize, 1), r.cap.n_runs);
    // G3-X2: pending, the link drops before the push completes (applyPolicy not run yet).
    var p = Rig{};
    try p.arm(.{});
    p.cap.onEvent(2000, .{ .activated = .{ .activation_id = 5, .cursor = null, .barrier_id = 1 } });
    p.cap.linked = false;
    p.cap.has_device = false;
    p.cap.onEvent(2001, .{ .motion = .{ .dx = 50, .dy = 0 } });
    try testing.expect(p.cap.state != .forwarding);
    try testing.expectEqual(@as(usize, 0), p.fs.attaches);
}

test "capture (switch-twice-2): a key or button press under a hidden capture releases at once; key-ups and scrolls do not" {
    var r = Rig{};
    try r.arm(.{});
    const before = r.fb.count(.release);
    // One key-up, one scroll (single runs, far apart): nothing.
    r.cap.onEvent(1000, .{ .key = .{ .code = evdev.key_a, .pressed = false } });
    r.cap.onEvent(5000, .{ .scroll_discrete = .{ .dx = 0, .dy = 120 } });
    try testing.expectEqual(before, r.fb.count(.release));
    // The first stray key press (its own first run): released at once.
    var k = Rig{};
    try k.arm(.{});
    const k0 = k.fb.count(.release);
    k.cap.onEvent(1000, .{ .key = .{ .code = evdev.key_a, .pressed = true } });
    try testing.expectEqual(k0 + 1, k.fb.count(.release));
    // Rate-limited: a second press within 50 ms does not release again.
    k.cap.onEvent(1020, .{ .key = .{ .code = evdev.key_s, .pressed = true } });
    try testing.expectEqual(k0 + 1, k.fb.count(.release));
    var b = Rig{};
    try b.arm(.{});
    const b0 = b.fb.count(.release);
    b.cap.onEvent(1000, .{ .button = .{ .code = evdev.btn_left, .pressed = true } });
    try testing.expectEqual(b0 + 1, b.fb.count(.release));
}

test "captureLost (gate P3 r7 G7-M1 C-fwdonly): also in pending and crossing the capture comes home" {
    var r = Rig{};
    try r.arm(.{});
    r.cap.onEvent(1000, .{ .activated = .{ .activation_id = 7, .cursor = null, .barrier_id = 1 } });
    try testing.expectEqual(State.pending, r.cap.state);
    const before = r.fb.count(.release);
    r.cap.captureLost(1010);
    try testing.expectEqual(State.armed, r.cap.state);
    try testing.expectEqual(Reason.capture_lost, r.cap.last_return);
    try testing.expectEqual(before + 1, r.fb.count(.release));
    // Armed (not capturing): nothing.
    r.cap.captureLost(1020);
    try testing.expectEqual(before + 1, r.fb.count(.release));
}
