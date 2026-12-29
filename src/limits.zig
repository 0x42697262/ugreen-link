// SPDX-License-Identifier: GPL-3.0-or-later
//! Buffer sizes and caps of the application logic (guidelines 4.2): one named place per number.
//! Wire-format sizes stay in their protocol modules (`packet`, `protocol`); config file sizes
//! in `config`.

const std = @import("std");

/// One file system path (PATH_MAX).
pub const path_bytes = std.fs.max_path_bytes;

// --- Control socket -------------------------------------------------------------------------

/// Control-socket clients served at once.
pub const max_clients = 16;
/// The longest request or reply line on the control socket.
pub const socket_line_max = 16 * 1024;
/// The largest JSON-escaped text a request or reply may carry (lines are `socket_line_max`).
pub const max_text_json: usize = 12 * 1024;
/// A client's queued output; a client past it is closed (a watcher that does not read).
pub const client_out_max_bytes = 1 << 20;
/// Connections the control socket queues before `accept`.
pub const socket_backlog = 8;
/// A socket file name (the last path component of the control socket).
pub const socket_name_max = 64;
/// A short JSON request or reply built in a fixed buffer.
pub const json_short_bytes = 96;
/// A JSON request or reply built in a fixed buffer.
pub const json_bytes = 160;
/// A long JSON reply built in a fixed buffer (the `hid` reply with its reports).
pub const json_long_bytes = 512;
/// The reply to a config reload: the problem list.
pub const config_reply_bytes = 4096;
/// A reply the CLI reads only for its exit code.
pub const discard_reply_bytes = 256;
/// The `mouse` command's quiet config write (its output is dropped).
pub const discard_config_out_bytes = 512;
/// The `debug hid` request line.
pub const hid_request_bytes = 256;

// --- Logs and output ------------------------------------------------------------------------

/// One daemon or mouse log line (longer lines are cut).
pub const log_line_bytes = 512;
/// One link-session log line (longer lines are cut).
pub const session_log_line_bytes = 256;
/// An ISO 8601 UTC timestamp (`2024-01-02T03:04:05.678Z`).
pub const timestamp_bytes = 32;
/// The buffer of the trace file writer.
pub const trace_buf_bytes = 64 * 1024;
/// Arguments of a client command kept (more are dropped).
pub const max_command_args = 64;
/// The buffer of the CLI's stdout writer.
pub const stdout_buf_bytes = 4096;
/// The buffer of the CLI's stderr writer.
pub const stderr_buf_bytes = 1024;
/// The buffer of the CLI's stdin reader.
pub const stdin_buf_bytes = 4096;
/// The status message of a file job.
pub const job_msg_bytes = 200;

// --- Files read whole -----------------------------------------------------------------------

/// One read of the kernel's uevent netlink socket.
pub const uevent_buf_bytes = 8192;
/// /etc/group, read for the device diagnosis.
pub const group_file_max_bytes = 64 * 1024;
/// A group name kept for the device diagnosis.
pub const group_name_bytes = 64;
/// Supplementary groups read for the device diagnosis.
pub const max_groups = 256;
/// The user-dirs.dirs file (for the default PasteDir).
pub const user_dirs_max_bytes = 4096;
/// /proc/self/io.
pub const proc_io_max_bytes = 1024;
/// The usbfs device node read: the device and configuration descriptors.
pub const usb_descriptors_max_bytes = 4096;
/// One getdents64 read while listing an offered directory.
pub const dir_read_bytes = 16 * 1024;

// --- Mouse capture --------------------------------------------------------------------------

/// Keys tracked as held during one activation (for the hotkeys).
pub const max_held_keys = 8;
/// Activation loops within `timing.guard_window_ms` that turn crossing off.
pub const max_activation_loops = 3;
/// Hyprland: re-setups of a Disabled within `timing.guard_window_ms`; one more is the escape.
pub const max_resetups = 3;
/// Stray-input runs remembered.
pub const stray_runs = 3;
/// The re-arm delay doubles at most this many times.
pub const max_rearm_backoff = 6;

// --- Config values --------------------------------------------------------------------------

/// A config value held in the config (AutoPasteDir, PasteDir, a normalized value).
pub const config_value_bytes = 256;

// --- Automatic paste budget (AutoPasteDir) --------------------------------------------------

/// Per armed link: at most this many automatic pastes.
pub const auto_max_pastes: u32 = 50;
/// Per armed link: at most this many bytes of automatic pastes.
pub const auto_max_bytes: u64 = 20 * 1024 * 1024 * 1024;
/// Each automatic paste keeps this much free space.
pub const auto_min_free: u64 = 1024 * 1024 * 1024;
/// Files and folders per automatic paste.
pub const auto_max_entries: usize = 100_000;
/// Each automatic paste keeps this percentage of the filesystem's inodes free.
pub const auto_inode_reserve_pct: u8 = 5;
/// A new paste folder per timestamp: `STAMP`, then `STAMP-2` .. below this number.
pub const max_fresh_folders: u32 = 1000;
