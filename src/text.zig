// SPDX-License-Identifier: GPL-3.0-or-later
//! The texts of the program: command-line output and usage, user-facing errors, socket reply
//! messages, and the texts handed to log events as arguments. One namespace per module that
//! uses them. The log lines themselves are in `events.zig`.

/// `cli.zig`: the client commands.
pub const cli = struct {};

/// `main.zig`: the entry point, the usage and the `debug` commands.
pub const main = struct {};

/// `daemon.zig`: socket reply messages, transfer end texts, status texts.
pub const daemon = struct {};

/// `config.zig`: config problems, warnings and the allowed values.
pub const config = struct {};

/// `portal.zig`: the InputCapture portal's detail and failure texts.
pub const portal = struct {};

/// `capture.zig`: why capturing was disabled, and the re-arm reasons.
pub const capture = struct {};

/// `hoverguard.zig`: why the hover guard has no pointer lock.
pub const hoverguard = struct {};

/// `session.zig`: the texts of the session's log events.
pub const session = struct {};

/// `throttle.zig`: the I/O priority failure texts.
pub const throttle = struct {};
