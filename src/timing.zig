// SPDX-License-Identifier: GPL-3.0-or-later
//! Fixed durations of the application logic, in milliseconds (guidelines 4.2). Tunable timings
//! stay named fields of their settings (`session.Timing`, `capture.Config`); unit conversions
//! use `std.time` (`ms_per_s`, `ns_per_ms`, ...).

/// One tenth of a second (the decimal of a duration logged in seconds).
pub const ms_per_tenth_s: u64 = 100;

// --- Daemon ---------------------------------------------------------------------------------

/// The longest the daemon's main loop waits in poll.
pub const poll_max_ms: u64 = 1000;
/// The Wayland clipboard connection ended: connect again after this.
pub const wayland_retry_ms: u64 = 5000;
/// No Wayland compositor answered: try again after this.
pub const wayland_retry_slow_ms: u64 = 30_000;

// --- Link session ---------------------------------------------------------------------------

/// The session's next tick without a device, after a loss, or while idle.
pub const session_idle_tick_ms: u64 = 1000;

// --- Mouse capture --------------------------------------------------------------------------

/// The longest a capture tick sleeps.
pub const capture_tick_ms: u64 = 1000;
/// A pending crossing that may go now: run again after this.
pub const capture_cross_soon_ms: u64 = 10;
/// A capture session that broke (closed, I/O error, loop, stuck) is reopened after this.
pub const capture_retry_ms: u64 = 5000;
/// A Disabled without a zones signal within this long is decided (escape or re-setup).
pub const disabled_decide_ms: u64 = 1000;
/// A Disabled this soon after the compositor's Deactivated counts as capturing.
pub const deactivated_recent_ms: u64 = 500;
/// A Disabled this soon after a zones signal is a screen change.
pub const zones_recent_ms: u64 = 2000;
/// The window in which `capture.Config.max_activations_per_s` is counted.
pub const activation_window_ms: u64 = 1000;
/// The window of the loop and re-setup guards (`limits.max_activation_loops`,
/// `limits.max_resetups`).
pub const guard_window_ms: u64 = 60_000;
/// The shortest gap between two Releases for stray input.
pub const stray_release_gap_ms: u64 = 50;

// --- CLI ------------------------------------------------------------------------------------

/// `files ... --wait`: how often the CLI asks for the transfer state.
pub const transfer_poll_ms: u64 = 500;
