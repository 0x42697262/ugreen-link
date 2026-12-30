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
pub const main = struct {
    pub const top_usage =
        \\usage: ugreen-link [--json] [--socket PATH] [--config PATH] [-q] <command> [ARGS]
        \\
        \\Commands:
        \\  daemon [--wait] [--trace FILE [--trace-payloads]] [--no-reattach] [--device auto]
        \\         [--log-level error|warn|info|debug]
        \\                           own the bridge and run the Data Link session (foreground);
        \\                           --log-level overrides LogLevel (default warn) for this run
        \\  status                   device, role, link state, last GetState, counters
        \\  switch [--require-link] [--wait SECONDS]
        \\                           "Invoke Port-Switching" (SwitchUFP 0x80)
        \\  hotkey [set KEY [--extended] [--require-link]]
        \\                           show / set the KM switching hotkey (L_CTRL ... R_ALT)
        \\  config [get KEY | set KEY VALUE | path]
        \\  arrangement left|right|top|down
        \\  mouse [status | enable | disable | hotkey [CHORD|none]]
        \\  clipboard [status | share on|off | send --text TEXT | send --stdin | recv]
        \\  files [status | send PATH... | paste [DIR] [--policy P] [--no-wait] | cancel | policy P | limit [MBps|off]]
        \\                           copy files between the PCs (P: ignore, overwrite, rename; limit: FileRateLimit)
        \\  watch [--events link,device,leds,config,switch,hotkey,mouse,cad,transfer]
        \\  stop                     stop the daemon (DpDisconnect if linked)
        \\  version
        \\  debug <command>          direct device access without a daemon (see `debug --help`)
        \\
    ;
    pub const debug_usage =
        \\usage: ugreen-link debug <command>
        \\
        \\Commands (each opens 05e3:0627 over usbfs, detaches usb-storage from interface 0,
        \\runs, then re-attaches usb-storage):
        \\  find                     locate the device in sysfs (no device I/O)
        \\  probe                    vendor INQUIRY + GetState; prints role H/S and raw bytes
        \\  state                    GetState (1 byte)
        \\  flush                    FlushCmdReq
        \\  switch [--arg 0x80|0x01] SwitchUFP (default 0x80 = "Invoke Port-Switching")
        \\  kmkey <KEY> [--extended] SwitchKmKey; KEY is one of the names from `debug keys`.
        \\                           Without opt-in only the 6 macOS menu keys are allowed;
        \\                           --extended (or [ugreen-link] AllowExtendedKmKeys=1 in
        \\                           ~/.config/ugreen-link/config.ini) allows all 27.
        \\  keys                     list KM hotkey names (no device I/O)
        \\  hid mouse <dx> <dy> [--buttons 0|1|2|4] [--wheel N]
        \\                           mouse report(s) through IssueHidCmd (type 2): they appear on
        \\                           the OTHER PC's bridge mouse. Moves over 127 are split.
        \\  hid key <usage> [--mod MASK]
        \\  hid key <usage> <usage>.. --multi-key   (2..6 keys held in one report: a hardware probe,
        \\                                          not app-evidenced, OBSERVED forwarded; docs/safety.md)
        \\                           keyboard press + release (HID usage from the app's KeyCodeTable,
        \\                           e.g. 0x04 = A; modifier bits 01 LCtrl 02 LShift 04 LAlt 08 LGUI ...)
        \\                           With a daemon running, `hid` goes through it instead of the device.
        \\
        \\Only commands the UGREEN app sends are allowed; everything else is refused.
        \\
    ;
    pub const kmkey_extended_refused = "kmkey: {s} is an extended key (firmware table, not in the macOS menu). " ++
        "Pass --extended or set [ugreen-link] AllowExtendedKmKeys=1 in the config file.\n";
    pub const hint_not_in_group = "the node is group ugreen-link but you are not in that group and have no ACL, so the " ++
        "uaccess tag did not apply. On NixOS, services.udev.extraRules runs after uaccess " ++
        "(99-local.rules): install the rule with services.udev.packages instead, or add yourself " ++
        "to the ugreen-link group and log in again (docs/udev.md)";
    pub const hint_rule_not_applied = "the ugreen-link udev rule has not been applied to this node (install it, then replug " ++
        "or run udevadm trigger; docs/udev.md)";
    /// `prefix` after the `daemon: ` of the daemon's start errors.
    pub fn daemonPrefixed(comptime prefix: []const u8) []const u8 {
        return "daemon: " ++ prefix;
    }
    pub const version_line = "ugreen-link {s}\n";
    pub const unknown_command = "unknown command '{s}'\n\n";
    pub const error_line = "error: {s}\n";
    pub const daemon_bad_log_level = "daemon: --log-level takes error, warn, info or debug, got '{s}'\n";
    pub const daemon_bad_device = "daemon: --device takes only 'auto' in this version (one bridge per PC, found by 05e3:0627)\n";
    pub const daemon_unexpected_argument = "daemon: unexpected argument '{s}'\n";
    pub const daemon_trace_payloads_needs_trace = "daemon: --trace-payloads needs --trace FILE (it only changes what the trace file contains)\n";
    pub const daemon_socket_path_too_long = "daemon: socket path too long\n";
    pub const daemon_config_refused = "daemon: not started; fix the config file (`ugreen-link config path`), or set the values with `ugreen-link config set`\n";
    pub const daemon_signalfd_failed = "daemon: signalfd failed\n";
    pub const daemon_out_of_memory = "daemon: out of memory\n";
    pub const daemon_already_running = "daemon: another daemon is running ({s})\n";
    pub const daemon_directory_insecure = "daemon: the directory of {s} must be yours, mode 0700 and not a symlink (an existing directory is never chmod-ed; use a new one)\n";
    pub const daemon_not_a_socket = "daemon: {s} exists and is not a socket; not touching it\n";
    pub const daemon_cannot_listen = "daemon: cannot listen on {s} ({s})\n";
    pub const daemon_cannot_create_trace = "daemon: cannot create the trace file {s} ({s})\n";
    pub const daemon_started_trace = ", trace ";
    pub const unknown_debug_command = "unknown debug command '{s}'\n\n";
    pub const switch_bad_arg = "switch: --arg must be 0x80 or 0x01 (the only values the app sends), got '{s}'\n";
    pub const switch_unexpected_argument = "switch: unexpected argument '{s}'\n";
    pub const kmkey_unexpected_argument = "kmkey: unexpected argument '{s}'\n";
    pub const kmkey_expected_key = "kmkey: expected one key name, see `ugreen-link debug keys`\n";
    pub const kmkey_unknown_key = "kmkey: unknown key '{s}', see `ugreen-link debug keys`\n";
    pub const hid_usage_not_allowed = "hid: that usage is not in the app's KeyCodeTable; the allowlist refuses it\n";
    pub const hid_buttons_not_allowed = "hid: --buttons must be 0, 1, 2 or 4 (the app sends one button value at a time)\n";
    pub const hid_move_too_large = "hid: move too large (at most 31 steps of 127)\n";
    pub const hid_usage = "usage: ugreen-link debug hid mouse <dx> <dy> [--buttons 0|1|2|4] [--wheel N] | hid key <usage> [--mod MASK] | hid key <usage> <usage>.. --multi-key (up to 6)\n";
    pub const daemon_reply_timeout = "error: no reply from the daemon within {d} ms\n";
    pub const daemon_socket_unusable = "error: cannot use the daemon socket {s} ({s})\n";
    pub const daemon_write_failed = "error: cannot talk to the daemon\n";
    pub const daemon_no_reply_error = "error: no reply from the daemon ({s})\n";
    pub const daemon_no_reply = "error: no reply from the daemon\n";
    pub const daemon_unreadable_reply = "error: unreadable reply from the daemon: {s}\n";
    pub const hid_via_daemon = "hid via the daemon: {s}\n";
    pub const extended_allowed_by_config = "allowed ([ugreen-link] AllowExtendedKmKeys=1 in the config file)";
    pub const extended_allowed_by_flag = "allowed (--extended)";
    pub const extended_not_allowed = "not allowed (only the 6 macOS menu keys; opt in with --extended or AllowExtendedKmKeys=1)";
    pub const extended_keys_line = "Extended KM keys: {s}\n";
    pub const keys_header = "KM hotkey names (GlSetKmKey index, payload [modifier, 0, keycode, 0 x 8]):\n";
    pub const key_allowed_menu = "allowed   macOS menu";
    pub const key_allowed_extended = "allowed   extended";
    pub const key_needs_opt_in = "needs opt-in";
    pub const key_line = "  {s:<10} index {d:>2}  modifier 0x{x:0>2} keycode 0x{x:0>2}  {s}{s}\n";
    pub const key_app_default = " (app default)";
    pub const find_device_line = "device: {s} bus {d:0>3} dev {d:0>3} -> {s}\n";
    pub const access_line = "access: {s}\n";
    pub const access_read_write = "read/write (ok)";
    pub const access_no_write = "no write access (install the udev rule, see docs/udev.md)";
    pub const hint_line = "hint: {s}\n";
    pub const hint_not_group_writable = "you are in group ugreen-link but the node is not group-writable; check the rule's MODE";
    pub const reattach_failed = "warning: could not re-attach {s} to interface 0: {s}\n";
    pub const device_opened = "device: {s} ({s}), interface 0 bulk-in 0x{x:0>2} bulk-out 0x{x:0>2}, detached driver: {s}\n";
    pub const cdb_line = "  CDB {x}";
    pub const cdb_data_out = "  data-out {x}";
    pub const inquiry_line = "inquiry: {d} bytes, CSW passed, residue {d}\n";
    pub const gene_at = "  \"GENE\" at 0x{x:0>2}\n";
    pub const gene_not_found = "  \"GENE\" not found (the app would reject this device)\n";
    pub const role_master = "H (Master: this host owns the KM)";
    pub const role_slave = "S (Slave: the other host owns the KM)";
    pub const role_line = "  role (byte 0x2e): 0x{x:0>2} {s}\n";
    pub const role_missing = "  role: not present (short INQUIRY data)\n";
    pub const version_byte_line = "  byte 0x2f: 0x{x:0>2}{s}\n";
    pub const version_byte_ok = " (ok)";
    pub const version_byte_mismatch = " (app expects 0x02: MisMatch)";
    pub const flush_ok = "FlushCmdReq: ok (CSW passed)\n";
    pub const switch_ok = "SwitchUFP 0x{x:0>2}: ok (CSW passed)\n";
    pub const switch_reenumerates = "  If the KM moved, the bridge re-enumerates with a new address.\n";
    pub const kmkey_ok = "SwitchKmKey {s} (index {d}): ok (CSW passed)\n";
    pub const hid_report_ok = "IssueHidCmd report {x}: ok (CSW passed)\n";
    pub const hid_report_forwarded = "  The report appears on the OTHER PC's bridge HID interface (if the firmware forwards it).\n";
    pub const hid_release_line = "IssueHidCmd release {x}: {s}\n";
    pub const hid_release_sent = "sent after the error";
    pub const hid_release_failed = "FAILED (a key or button may stay held on the other PC)";
    pub const hid_release_hint = "  to release it: ugreen-link debug hid {s}\n";
    pub const hid_release_key_args = "key 0";
    pub const hid_release_mouse_args = "mouse 0 0";
    pub const state_line = "state: 0x{x:0>2} (CSW passed; grant-send {d}, peer-data {d}, keyboard LEDs 0b{b:0>3})\n";
    pub const err_device_not_found = "05e3:0627 (UGREEN host bridge) not found in /sys/bus/usb/devices";
    pub const err_multiple_devices = "more than one 05e3:0627 device found; unplug the extra one";
    pub const err_permission_denied = "permission denied on the usbfs node: install packaging/udev/70-ugreen-link.rules and replug (see docs/udev.md)";
    pub const err_device_lost = "the device disappeared (it re-enumerates with a new address after every switch); run the command again";
    pub const err_interface_busy = "interface 0 is claimed by another process (another ugreen-link?)";
    pub const err_timeout = "the device did not answer in time (Bulk-Only reset done)";
    pub const err_command_failed = "the device reported command failure (CSW status 1)";
    pub const err_phase_error = "Bulk-Only phase error (reset recovery done)";
    pub const err_invalid_csw = "invalid or missing status wrapper (reset recovery done)";
    pub const err_short_data = "the device answered without the expected data bytes (no reset needed)";
    pub const err_refused = "refused by the command allowlist";
    pub const err_inquiry_check_failed = "this 05e3:0627 failed the INQUIRY check (\"GENE\" at 0x28, byte 0x2f == 2): no HID report is sent to it";
    pub const err_km_key_refused = "extended KM key refused: pass --extended or set [ugreen-link] AllowExtendedKmKeys=1";
    pub const err_unexpected_descriptors = "unexpected USB descriptors: is this really the CM691 host bridge?";
    pub const error_with_name = "error: {s} ({s})";
    pub const error_name = "error: {s}";
};

/// `daemon.zig`: socket reply messages, transfer end texts, status texts.
pub const daemon = struct {
    pub const request_not_json = "request is not valid JSON";
    pub const request_not_object = "request must be a JSON object";
    pub const request_missing_cmd = "missing \"cmd\"";
    pub const request_cmd_not_string = "\"cmd\" must be a string";
    pub const unknown_command = "unknown command";
    pub const hid_socket_off = "the hid socket command is off: it types on the other PC. Set [ugreen-link] AllowSocketHid=1 in the config (then `ugreen-link config set AllowSocketHid 1`), or stop the daemon and use `debug hid` directly";
    pub const switch_bad_wait = "\"wait\" must be a finite number of seconds";
    pub const daemon_stopping = "the daemon is stopping";
    pub const device_not_open_detail = "05e3:0627 is not open (not present, or between re-enumerations)";
    pub const switch_not_linked = "no Data Link session with the peer (link is not Connected)";
    pub const switch_pending = "a switch is already pending";
    pub const no_device = "no device";
    pub const hotkey_unknown_key = "unknown key (L_CTRL, L_SHIFT, L_ALT, R_CTRL, R_SHIFT, R_ALT)";
    pub const hotkey_extended_refused = "extended KM key: pass --extended or set [ugreen-link] AllowExtendedKmKeys=1";
    pub const hotkey_not_master = "the link is not Connected with this PC as Master";
    pub const device_not_open = "05e3:0627 is not open";
    pub const hotkey_pending = "a hotkey change is already pending";
    pub const hid_usage = "hid: kind mouse (dx, dy, buttons 0|1|2|4, wheel -127..127) or key (usage 0..255, mod 0..255)";
    pub const hid_usage_not_allowed = "usage not in the app's KeyCodeTable (refused by the allowlist)";
    pub const hid_bad_buttons = "buttons must be 0, 1, 2 or 4";
    pub const hid_move_too_large = "move too large (at most 31 steps of 127)";
    pub const hid_pending = "a hid request is already pending";
    pub const hid_too_many_reports = "too many reports";
    pub const reload_refused = "the config file has problems; the running settings stay. ";
    pub const reload_more_problems = "; ... and {d} more";
    pub const watch_events_not_array = "\"events\" must be an array of names";
    pub const watch_event_not_string = "event names are strings";
    pub const watch_unknown_event = "unknown event name (device, link, leds, transfer, clipboard, config, switch, hotkey, mouse)";
    pub const auto_paste_no_dir = "set [ugreen-link] AutoPasteDir first (an absolute folder)";
    pub const auto_paste_not_linked = "the link is not Connected (auto paste lasts while one link does)";
    pub const files_cancel_closing = "the received job is over; its last data is being written";
    pub const files_cancel_nothing = "no file transfer is running";
    pub const not_linked = "the link is not Connected";
    pub const files_send_no_paths = "files send: no paths";
    pub const files_send_running = "a file send is running";
    pub const files_send_closing = "the last file send is still closing; try again";
    pub const files_send_paths_not_strings = "files send: paths must be strings";
    pub const out_of_memory = "out of memory";
    pub const files_not_readable = "File(s) not found or not readable: {s}";
    pub const files_not_found = "File(s) not found";
    pub const files_nothing_readable = "File(s) not found (nothing readable to offer)";
    pub const files_paste_no_dir = "files paste: no directory";
    pub const files_bad_policy = "policy: ignore, overwrite or rename";
    pub const files_transfer_running = "a file transfer is running";
    pub const files_paste_not_absolute = "files paste: the directory must be an absolute path";
    pub const files_bad_action = "files: action send, paste, cancel or status";
    pub const paste_fresh_needs_rename = "files paste without a directory always uses the rename policy (a new folder per paste)";
    pub const paste_no_paste_dir = "no PasteDir: set [ugreen-link] PasteDir to an absolute folder, or pass a directory";
    pub const paste_dir_volatile = "PasteDir is under /tmp, /run or /dev/shm (RAM, lost at reboot); set AllowVolatilePasteDir=1 to use it anyway, or choose another PasteDir";
    pub const paste_dir_create_failed = "cannot create PasteDir";
    pub const paste_new_folder_failed = "cannot make a new folder in PasteDir";
    pub const clipboard_recv_too_large = "the received text is larger than the command socket carries ({d} KiB as JSON); paste it from the desktop clipboard";
    pub const clipboard_bad_action = "clipboard: action status, send or recv";
    pub const clipboard_send_empty = "clipboard send: no text";
    pub const clipboard_sharing_off = "clipboard sharing is off (ClipboardMode=0, or the peer turned it off); use --force to send anyway";
    pub const clipboard_send_pending = "a clipboard send is in progress";
    pub const clipboard_not_utf8 = "not valid UTF-8 text, or larger than 4 MiB of UTF-16";
    pub const mouse_unavailable = "mouse crossing is not available in this daemon (no input-capture backend)";
    pub const mouse_bad_action = "mouse: action status, enable or disable";
    pub const xfer_open_failed = "cannot open {s}: {s}";
    pub const xfer_auto_budget_used = "the automatic paste budget of this link ({d} GiB) is used up";
    pub const xfer_job_refused = "refused the job: {s}";
    pub const xfer_writer_thread_failed = "cannot start the writer thread: {s}";
    pub const xfer_peer_stalled = "the other PC stopped sending (nothing for {d} s)";
    pub const xfer_receive_ended = "receiving ended: {s}";
    pub const xfer_peer_offers_nothing = "File(s) not found (the other PC offers nothing)";
    pub const xfer_peer_read_error = "Error reading file (on the other PC); {d} file(s) received";
    pub const xfer_received = "received {d} file(s), {d} bytes";
    pub const writer_overflow = "the disk did not keep up: the writer's queue was full";
    pub const writer_overflow_unpaced = "the disk did not keep up: the writer's queue was full (set ReceiverPacing=1: the other PC is then paused instead)";
    pub const writer_stuck = "the disk did not take the data for {d} s";
    pub const reason_no_space = "Not enough space on disk to copy";
    pub const reason_too_large = "File size is larger than 4GB";
    pub const reason_bad_name = "a file name is not valid";
    pub const reason_unsafe_path = "a file name points outside the target folder (refused)";
    pub const reason_name_too_long = "Filename is too long";
    pub const reason_open_error = "Error opening file";
    pub const reason_write_error = "Error writing file";
    pub const reason_unexpected = "the other PC sent something unexpected";
    pub const reason_sender_error = "Error reading file (on the other PC)";
    pub const reason_over_declared = "the other PC sent more files or bytes than it announced";
    pub const xfer_send_ended = "sending ended: {s}";
    pub const xfer_sent = "sent {d} file(s), {d} bytes";
    pub const xfer_paste_timeout = "the other PC sent no files within {d} s";
    pub const auto_paste_on = "on for this link";
    pub const xfer_paste_canceled = "paste canceled";
    pub const trace_header = "# ugreen-link trace {d} (ugreen-link {s}{s})\n";
    pub const trace_with_payloads = ", with payloads";
    pub const trace_payloads_redacted = ", payloads redacted";
    pub const trace_zero_tail = " (+{d} zero)";
    pub const trace_key_report_redacted = "{x:0>2}{x:0>2} (keys redacted: {d} held)";
    pub const trace_payload_redacted = " (+{d} bytes redacted, wyhash {x:0>8})";
    pub const trace_cdb_keys_redacted = " (keys redacted: {d} held)";
    pub const trace_cbw = "CBW tag={x:0>8} len={d} dir={s} cdb=";
    pub const trace_data_out = "OUT {d}: ";
    pub const trace_data_in = "IN  {d}: ";
    pub const trace_csw = "CSW status={d} residue={d}";
    pub const trace_failed = "ERR {s}";
    pub const usb_storage_reattached = ", usb-storage re-attached";
    pub const usb_storage_left_detached = " (--no-reattach: usb-storage left detached)";
    pub const stop_signal = "signal {d}";
    pub const stop_request = "stop request";
};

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
pub const portal = struct {
    pub const legacy_name = "portal (InputCapture version 1)";
    pub const unexpected_answer = "unexpected answer to {s}: {s}";
    pub const create_session_v1_send_failed = "CreateSession (version 1) could not be sent: {s}";
    pub const create_session2_failed = "InputCapture.CreateSession2 failed: {s}: {s}";
    pub const create_session_v1_failed = "InputCapture.CreateSession (version 1) failed: {s}: {s}";
    pub const release_failed = "InputCapture.Release failed: {s}: {s}";
    pub const call_failed = "InputCapture.{s} failed: {s}: {s}";
    pub const portal_answered = "InputCapture.{s}: the portal answered {d} ({s})";
    pub const answer_canceled = "canceled by the user";
    pub const answer_other_error = "other error";
    pub const create_session_v1_malformed = "InputCapture.CreateSession (version 1): malformed answer ({s})";
    pub const create_session_v1_capabilities = "InputCapture.CreateSession (version 1) granted capabilities {d}, need keyboard and pointer (3)";
    pub const legacy_detail = "InputCapture version 1 (legacy CreateSession; no restore token)";
    pub const token_file_broken = "the restore token file has a broken header line; deleted it, so the desktop asks for the permission once more";
    pub const token_file_newer = "the restore token file was written by a newer ugreen-link; deleted it, so the desktop asks for the permission once more";
    /// The failure when the portal's bus name `dest` has no owner.
    pub fn noPortal(comptime dest: []const u8) []const u8 {
        return "no portal: GetNameOwner(" ++ dest ++ ") failed: {s}: {s}";
    }
};

/// `capture.zig`: why capturing was disabled, and the re-arm reasons.
pub const capture = struct {
    pub const disabled_own = "our own Disable came back (link or device gone); nothing was captured";
    pub const disabled_screen_change = "a screen change (monitor added, removed or reconfigured); setting it up again";
    pub const disabled_not_capturing = "nothing was captured and no screen change: not the escape bind; setting it up again";
    pub const disabled_escape = "the compositor's escape (Hyprland release_input_capture bind, KWin Meta+Shift+Esc)";
    pub const rearm_edge_back = "a usable edge came back";
    pub const rearm_device_reopened = "the device was reopened";
    pub const rearm_link_back = "the link came back";
    pub const session_restored = ", restored";
    pub const rearm_cooldown_passed = "the cooldown passed";
};

/// `hoverguard.zig`: why the hover guard has no pointer lock.
pub const hoverguard = struct {
    pub const another_surface = "another surface";
    pub const no_lock_no_constraints = "the compositor has no zwp_pointer_constraints_v1";
    pub const no_lock_layer_shell_too_old = "layer shell below v4 has no on-demand keyboard focus, which a lock needs";
    pub const no_lock_no_pointer = "the seat has no pointer";
    pub const overlay_lock_requested = ", pointer lock requested";
    pub const overlay_no_lock = ", no pointer lock";
};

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
