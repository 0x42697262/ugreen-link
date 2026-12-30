// SPDX-License-Identifier: GPL-3.0-or-later
//! The texts of the program: command-line output and usage, user-facing errors, socket reply
//! messages, and the texts handed to log events as arguments. One namespace per module that
//! uses them. The log lines themselves are in `events.zig`.

/// `cli.zig`: the client commands.
pub const cli = struct {
    pub const protocol_mismatch = "error: the running daemon speaks control protocol {d}, this ugreen-link speaks {d} (an upgrade with the old daemon still running): run `ugreen-link stop`, then start the daemon again\n";
    pub const reply_not_valid = "error: the daemon's reply is not valid ({s})\n";
    pub const daemon_not_running = "error: the ugreen-link daemon is not running (start it with `ugreen-link daemon`)\n";
    pub const socket_other_user = "error: the process on {s} runs as another user; not talking to it (remove it, or set XDG_RUNTIME_DIR)\n";
    pub const cannot_connect = "error: cannot connect to the daemon ({s})\n";
    pub const send_failed = "cannot send the request to the daemon";
    pub const closed_without_reply = "error: the daemon closed the connection without a reply (its log may say why)\n";
    pub const read_failed = "cannot read the daemon's reply";
    pub const error_cause = "error: {s} ({s})\n";
    pub const no_answer = "error: the daemon did not answer within {d} s; it may be stuck: see docs/known-issues.md \"The daemon does not answer\"\n";
    pub const call_no_daemon = "the daemon is not running";
    pub const call_no_reply = "the daemon did not answer in time";
    pub const call_failed = "cannot talk to the daemon";
    pub const role_note_master = " (H)            # this PC has the keyboard and mouse";
    pub const role_note_slave = " (S)             # the other PC has the keyboard and mouse";
    pub const held_key_and_button = " and a mouse button";
    pub const held_button = "a mouse button";
    pub const status_device = "device      : 05e3:0627 at {s} (bus {d}, dev {d}), firmware bcd {s}\n";
    pub const status_device_absent = "device      : not present (unplugged, or between re-enumerations)\n";
    pub const status_device_unresponsive = "              the bridge does not answer (INQUIRY fails since the open); unplug its cable from this PC for 5 s and plug it in again\n";
    pub const status_role = "role        : {s}{s}\n";
    pub const status_link = "link        : {s} (code {d}";
    pub const status_connect_error = ", connect_error {d}";
    pub const status_peer = "peer        : clipboard {s}, arrangement {s}, connect type {d}\n";
    pub const status_peer_none = "peer        : -\n";
    pub const status_leds = "keyboard LED: num {s}, caps {s}, scroll {s}\n";
    pub const status_transfer_idle = "transfer    : idle\n";
    pub const status_config = "config      : arrangement={s} clipboard={s} files={s} hotkey={s}\n";
    pub const status_session = "session     : phase {s}, last GetState {s}, poll {d} ms";
    pub const status_session_grant = ", waiting for a grant for {s} ({d} requests, {d} ms left)";
    pub const status_hid_held = "HID held    : {s}{s} may still be held down on the other PC; release with:{s}{s}\n";
    pub const held_key = "a key";
    pub const release_key_command = " ugreen-link debug hid key 0";
    pub const release_button_command = " ugreen-link debug hid mouse 0 0";
    pub const status_mouse = "mouse       : ";
    pub const status_counters = "counters    : GetState {d}, SendCmd {d}, grants {d}, timeouts {d}, packets out {d} / in {d}, dropped {d}, errors {d}, device opens {d}\n";
    pub const status_trace = "trace       : {s}\n";
    pub const arrangement_usage = "usage: ugreen-link arrangement left|right|top|down\n";
    pub const switch_bad_wait = "switch: --wait takes seconds (0..3600), got '{s}'\n";
    pub const switch_unexpected_argument = "switch: unexpected argument '{s}'\n";
    pub const switch_sent = "switch sent (link: {s})\n";
    pub const switch_not_linked = "warning: not linked with the peer; captures show the firmware ignores the switch without a session\n";
    pub const switch_moved = "the bridge re-enumerated on this side (the KM probably moved; check the keyboard and mouse)\n";
    pub const switch_not_moved = "no re-enumeration on this side within {d} s (check the keyboard and mouse)\n";
    pub const hotkey_current = "hotkey: {s}\n";
    pub const hotkey_from_file = "hotkey: {s} (config file; daemon not running)\n";
    pub const hotkey_usage = "usage: ugreen-link hotkey [set <KEY> [--extended] [--require-link]]\n";
    pub const hotkey_unknown_key = "hotkey: unknown key '{s}' (L_CTRL, L_SHIFT, L_ALT, R_CTRL, R_SHIFT, R_ALT)\n";
    pub const hotkey_unexpected_argument = "hotkey: unexpected argument '{s}'\n";
    pub const hotkey_not_saved = "warning: sent, but the config file could not be written ({s})\n";
    pub const hotkey_sent = "hotkey: {s} (sent)\n";
    /// The warning that the running daemon did not reload the written file, with `cause` inside.
    pub fn reloadWarning(comptime cause: []const u8) []const u8 {
        return "warning: the config file was written, but the running daemon did not reload it " ++ cause ++ "; it reads the file at its next start or reload\n";
    }
    pub const reload_no_reply = "no reply in time";
    pub const reload_other_protocol = "another control protocol";
    pub const reload_bad_reply = "no valid reply";
    pub const config_no_path = "config: neither XDG_CONFIG_HOME nor HOME is set; pass --config PATH\n";
    pub const config_unknown_key = "config: unknown key '{s}'\n";
    pub const config_invalid_value = "config: invalid value '{s}' for {s}\n";
    pub const config_newer = "config: {s} was written by a newer ugreen-link or has a broken ConfigVersion line; not changing it (upgrade ugreen-link, or fix or remove that line)\n";
    pub const config_not_changing = "config: {s}: {s}; not changing it\n";
    pub const config_cannot_write = "config: cannot write {s} ({s})\n";
    pub const config_cannot_read = "config: {s}: {s} ({s}); not changing it\n";
    pub const config_has_problems = "config: the daemon will not start or reload with this file until the `config problem` lines are fixed (`config warning` lines do not stop it)\n";
    pub const config_usage = "usage: ugreen-link config [get KEY | set KEY VALUE | path]\n";
    pub const files_usage = "usage: ugreen-link files [status | send PATH... | paste [DIR] [--policy ignore|overwrite|rename] [--no-wait] | cancel | auto on|off | policy ignore|overwrite|rename | limit [MBps|off]]\n";
    pub const files_not_found = "error: File(s) not found: {s}\n";
    pub const files_no_such_dir = "error: no such directory: {s}\n";
    pub const files_paste_folder = "pasting into a new folder: {s}\n";
    pub const files_offered = "offered {d} file(s), {d} bytes ({d} skipped); paste them on the other PC\n";
    pub const files_large_note = "note: large transfers are being re-tested after a bridge hang (docs/known-issues.md); if the bridge stops answering, unplug and replug it\n";
    pub const files_progress = "{d} / {d} files copied, {d:.2} MB of {d:.2} MB size copied, {d:.1}%, {d:.1} MB/sec\n";
    pub const files_offering = "offering: {d} file(s), {d} bytes\n";
    pub const files_peer_offers = "the other PC offers files: `ugreen-link files paste DIR`\n";
    pub const files_policy = "policy: {s}, auto paste: {s}\n";
    pub const files_limit_off = "limit: off";
    pub const files_limit = "limit: {d} MB/s";
    pub const files_io_priority = ", disk I/O priority: {s}\n";
    pub const files_transfer = "transfer: {s} {s}\n";
    pub const clipboard_usage = "usage: ugreen-link clipboard [status | share on|off | send --text TEXT [--force] | send --stdin [--force] | recv]\n";
    pub const clipboard_stdin_failed = "clipboard send: cannot read standard input ({s}); nothing sent\n";
    pub const clipboard_not_utf8 = "clipboard send: the text is not valid UTF-8\n";
    pub const clipboard_too_long = "clipboard send: at most {d} KiB (as JSON) through the command; copy larger texts on the desktop\n";
    pub const clipboard_sent = "sent {d} bytes (text)\n";
    pub const clipboard_status = "clipboard: sharing {s}, backend {s}, sent {d}, received {d}, secret items skipped {d}\n";
    pub const mouse_usage = "usage: ugreen-link mouse [status | enable | disable | hotkey [CHORD|none]]\n";
    pub const mouse_hotkey_usage = "usage: ugreen-link mouse hotkey [CHORD|none]   (default RSHIFT+RALT; e.g. RCTRL+RSHIFT; the app's LSHIFT+LALT: config set AppReturnHotkey 1)\n";
    pub const mouse_saved = "MouseCrossing={s} saved; it applies when the daemon starts\n";
    pub const mouse_permission_hint = "(KDE asks for permission the first time; on Hyprland bind release_input_capture as an escape, see docs/hardware-test-mouse.md)\n";
    pub const mouse_state = "mouse crossing: {s} (edge: {s}, backend: {s}";
    pub const mouse_reason = ", reason: {s}";
    pub const mouse_last_return = ", last return: {s}";
    pub const mouse_crossings = ", crossings: {d})\n";
    pub const mouse_denied = "  the permission was denied: Deny was pressed or the dialog was closed (Escape, or it lost focus).\n  Run `ugreen-link mouse enable` to ask again, and tick \"Allow ... without asking next time\".\n";
    pub const mouse_permission_once = "  permission: this run only (the desktop asks again at the next daemon start)\n";
    pub const watch_unknown_event = "watch: unknown event '{s}' (link, device, leds, transfer, clipboard, config, switch, hotkey)\n";
    pub const daemon_stopping = "daemon stopping (DpDisconnect if linked, then usb-storage is re-attached)\n";
    pub const version_line = "ugreen-link {s}\n";
    pub const version_protocol = "protocol    : DpConnect version 0x0300 / 0x0102 (Host_bridge_Framework 1.03)\n";
    pub const version_app = "mirrors app : UGREEN Data Link App {s}\n";
    pub const version_device = "device      : \"{s}\" {s}, bcd {s}\n";
};

/// `main.zig`: the entry point, the usage and the `debug` commands.
pub const main = struct {};

/// `daemon.zig`: socket reply messages, transfer end texts, status texts.
pub const daemon = struct {};

/// `config.zig`: config problems, warnings and the allowed values.
pub const config = struct {
    pub const problem_line = "line {d}: ";
    pub const problem_prefix = "config problem: ";
    pub const warning_prefix = "config warning: ";
    pub const and_more = "{s}... and {d} more\n";
    pub const allowed_boundary_mode = "allowed left, right, top, down (or 0..3)";
    pub const allowed_clipboard_mode = "allowed off, on (or 0, 1)";
    pub const allowed_file_mode = "allowed ignore, overwrite, rename (or 0..2)";
    pub const allowed_bool = "allowed 0 or 1 (also off/on, no/yes, false/true)";
    pub const allowed_clipboard_backend = "allowed auto, wayland, none (no X11 backend is built; X11 sessions: none)";
    pub const allowed_path = "allowed an absolute path (starting with /), or empty";
    pub const allowed_return_hotkey = "allowed none, or 2 to 4 different keys joined by + (LCTRL, LSHIFT, LALT, LMETA, RCTRL, RSHIFT, RALT, RMETA, ESC, F1..F12, SCROLLLOCK, PAUSE)";
    pub const unit_pixels = " (pixels)";
    pub const unit_pixels_per_click = " (pixels per wheel click)";
    pub const unit_milliseconds = " (milliseconds)";
    pub const allowed_io_priority = "allowed idle, low, normal";
    pub const allowed_log_level = "allowed error, warn, info, debug";
    /// What KmKey accepts; `none_name` is the name of "no hotkey".
    pub fn allowedKmKey(comptime none_name: []const u8) []const u8 {
        return "allowed a KM hotkey (L_CTRL, L_SHIFT, L_ALT, R_CTRL, R_SHIFT, R_ALT; the others of `debug keys` with AllowExtendedKmKeys=1), its number, or none (" ++ none_name ++ ")";
    }
    /// What a key with two named values accepts.
    pub fn allowedEither(comptime first: []const u8, comptime second: []const u8) []const u8 {
        return "allowed " ++ first ++ " or " ++ second;
    }
    /// What FileRateLimit accepts; `range` is the "MIN..MAX" of the rate.
    pub fn allowedRateLimit(comptime range: []const u8) []const u8 {
        return "allowed off (0) or " ++ range ++ " (MB/s)";
    }
    /// What PeerScreen accepts; `range` is the "MIN..MAX" of each side.
    pub fn allowedPeerScreen(comptime range: []const u8) []const u8 {
        return "allowed off, or WIDTHxHEIGHT with each side " ++ range;
    }
    /// What a number key accepts: its "MIN..MAX" `range`, then its `unit` text.
    pub fn allowedRange(comptime range: []const u8, comptime unit: []const u8) []const u8 {
        return "allowed " ++ range ++ unit;
    }
    /// The warning for a FileRateLimit below the minimum `floor`, which is read as `floor`.
    pub fn rateLimitRaised(comptime floor: []const u8) []const u8 {
        return "below the minimum of " ++ floor ++ " MB/s: read as " ++ floor ++ " (`ugreen-link config set FileRateLimit " ++ floor ++ "` updates the file)";
    }
    /// The problem of a ConfigVersion above `version`, the newest this build reads.
    pub fn versionNewer(comptime version: []const u8) []const u8 {
        return "the file was written by a newer ugreen-link (ConfigVersion above " ++ version ++ "); upgrade ugreen-link, or remove the ConfigVersion line to use the file anyway";
    }
    pub const unit_seconds = " (seconds; 0 = never)";
    pub const allowed_scale = "allowed {d}.{d:0>2}..{d}.{d:0>2} (at most two decimals)";
    pub const header_unterminated = "unterminated section header (a line starting with [ needs a closing ])";
    pub const unknown_section = "unknown section (the only section is [ugreen-link]; the keys under this one are not read)";
    pub const not_key_value = "not a KEY=VALUE line (inside [ugreen-link] a line is KEY=VALUE, a # or ; comment, or empty)";
    pub const version_broken = "ConfigVersion must be a whole number from 1 up; fix or remove the line";
    pub const unknown_key = "unknown key (see `ugreen-link config get` for the keys)";
    pub const top_level_key = "this key belongs at the top of the file, above [ugreen-link]";
    pub const too_large = "the config file is too large ({d} bytes at most)";
    pub const result_too_large = "the file would be too large with this change ({d} bytes at most)";
    pub const cannot_read = "the config file cannot be read";
};

/// `portal.zig`: the InputCapture portal's detail and failure texts.
pub const portal = struct {};

/// `capture.zig`: why capturing was disabled, and the re-arm reasons.
pub const capture = struct {};

/// `hoverguard.zig`: why the hover guard has no pointer lock.
pub const hoverguard = struct {};

/// `session.zig`: the texts of the session's log events.
pub const session = struct {
    pub const abort_transfer_pause = "AbortTransfer (pause)";
    pub const transmit_announce = "transmit (0x84)";
    pub const transmit_file_job = "transmit (file job)";
    pub const transmit_announce_backup = "transmit (0x84 of the backup)";
    pub const transmit_file_job_backup = "transmit (file job backup)";
    pub const inquiry_mismatch = "FAILED (MisMatch)";
    pub const recovery_early = " early, for a key release";
    pub const recovery_cause_unknown = "a protocol error";
    pub const recovery_skipped_owed = "owed: nothing is sent until it has run, at most one per 10 s";
    pub const recovery_skipped_rate = "at most one per 10 s";
};

/// `throttle.zig`: the I/O priority failure texts.
pub const throttle = struct {
    pub const restore_none_too = "ioprio_set (restore, also class NONE)";
    pub const restore_none_instead = "ioprio_set (restore; class NONE set instead)";
};
