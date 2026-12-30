# Changelog

## 0.2.0 (unreleased)

A refactor-only release: the code now follows the engineering guidelines' rules on comments
(4.1) and magic values (4.2). The daemon behaves as in 0.1.0: the same USB commands and packets,
the same command-line output, config and log texts, and the same timing. One addition to the
socket protocol is listed under **Socket protocol** below.

**Socket protocol**
- The transfer object in `files` replies has a new field, `"timed_out"` (additive; the socket
  protocol stays version 1). `files paste` now takes its exit code 8 (timed out) from this field
  instead of matching the message text. A 0.2.0 CLI talking to a 0.1.0 daemon exits 1 instead of
  8 on a paste timeout.

**Code (no behavior change)**
- Named values instead of inline numbers and strings: `limits.zig`, `timing.zig`, `exit.zig` (the
  one exit-code table), `evdev.zig`, `keys.zig` (commands, subcommands and flags as enums), one
  per-key spec table for config defaults and ranges, and named wire tables in the codec and
  vendor modules.
- Every log line is an event in `events.zig`, with its level and its text unchanged.
- The code carries no explanatory comments; the reasons moved to the docs.
- New rule tests: no string-literal comparisons, no production code in a test section, every log
  call names an event (with its level checked at compile time), and no explanatory comments.

**Docs**
- New docs on how the code works: `daemon.md`, `session.md`, `input-capture.md`,
  `hover-guard.md`, `codecs.md`, `lints.md`, and fact tables in `docs/facts/` (215 facts, each
  tagged OBSERVED or INFERRED, with its source).
- Fixed: paste folders are named in local time; the clipboard shares images; the panic re-attach
  window in `safety.md`; several stale statements.
- `docs/roadmap.md`: the plan for 0.2.x.

## 0.1.0 (2026-12-30)

First release, for the owner's two machines (NixOS and CachyOS).

**Device and link**
- A daemon that owns the CM691 bridge (05e3:0627) through usbfs, links up with the other PC's
  daemon with the app's protocol, and reopens the bridge after every re-enumeration.
- `status`, `watch`, `switch`, `hotkey`, `config`, `stop`, `version` and `debug` commands. `switch`
  sends the app's command, but the tested firmware does not move the KM with it.
- A bridge that stops answering INQUIRY for 30 s is reported in the log and in `status`, with
  the fix (replug).

**Mouse crossing**
- Edge crossing through the xdg-desktop-portal InputCapture portal on KDE Plasma and Hyprland;
  linked crossing both ways with the app's 0x50 packet; opt-in unlinked crossing.
- Return with Right Shift + Right Alt, the edge, or the compositor's escape; automatic re-arm
  after an escape (`RearmAfterEscapeS`); every press gets its release on every exit path.
- 6-key rollover by default, a hover guard on KDE, and reports that ride in transfer commands so
  the cursor stays smooth during a file copy (`HidPiggyback`).

**Clipboard**
- Text and images both ways through `ext_data_control_v1`, in the app's formats; secret-marked
  items are never sent.

**Files**
- `files send`, `paste`, `auto`, `cancel`, `policy` and `limit`, with the app's protocol; a new
  private folder per paste; atomic file writes; a 50 MB/s default rate limit and idle disk
  priority.

**Safety**
- An allowlist and a final byte gate for every bus command; usb-storage re-attached on exit;
  an owner-only control socket with peer checks; traces redact user data.

**Config**
- The macOS app's four keys plus a validated `[ugreen-link]` section (`ConfigVersion`), fail
  fast with exit code 12.
- Log levels: `LogLevel=error|warn|info|debug` (default warn: only problems), applied by a
  running daemon on `config_reload`; `daemon --log-level LEVEL` overrides it for one run. The
  trace file keeps every line at every level.
