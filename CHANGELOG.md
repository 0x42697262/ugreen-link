# Changelog

## 0.2.3 (2026-12-31)

Code upkeep only. The release binary is byte for byte the one of 0.2.2, apart from the version
number, so the daemon, the command line, every text and the wire behave as in 0.2.2.

**Code**
- All texts of the program are in one catalog, `src/text.zig`: command-line output and usage,
  user-facing errors, socket reply messages, transfer end texts, the portal's detail texts, the
  config problem texts and the other texts handed to log lines. Log lines stay in `events.zig`.
- A lint test keeps every text in a catalog (docs/lints.md "Text lives in text.zig").

## 0.2.2 (2026-12-31)

Code upkeep only: the daemon and the command line behave as in 0.2.1, with the same output, and
the wire to the device is unchanged.

**Build**
- `zig build test` (and so `nix build`) checks the formatting first; `zig build fmt` formats.
  Tables aligned by hand are marked for the formatter (docs/lints.md).
- The version is set in one place, `build.zig.zon`; the program and `flake.nix` read it from
  there (docs/building.md).
- `flake.nix` declares the license (`gpl3Plus`), and `build.zig.zon` names it too.

**Code**
- No nested conditional expressions any more, and a lint test keeps it so.
- One spelling, "canceled", in our own names, comments and docs (the Wayland `cancelled` event
  and the kernel's `cancelled_write_bytes` keep theirs).
- About 40 internal names that were unclear without their old comments are renamed; the docs
  that name them follow.

## 0.2.1 (2026-12-31)

Bug fixes. The wire to the device is unchanged.

**Command line**
- A command no longer waits forever for a stuck daemon: after 30 s without an answer it prints
  `error: the daemon did not answer within 30 s; it may be stuck` and exits **13** (`no_reply`,
  new). `switch --wait N` waits 30 s plus N; `files send` waits 10 min, since the daemon walks
  the paths before it replies; `watch` limits only its first line (docs/known-issues.md "The
  daemon does not answer").
- `clipboard send --stdin` sends nothing and exits 1 when standard input cannot be read (before,
  it sent the text read so far).
- `config set` (and the shortcuts that write the config) warns when the running daemon refuses
  or does not answer the reload; the exit code stays 0 because the file was written.
- A daemon that closes the connection or sends an unreadable reply is now named as such.
- `debug hid` through the daemon gives up after 15 s when the daemon takes no connection.
- `switch --wait nan` is a usage error (exit 2); before, the daemon refused the request (exit 1).

**Daemon**
- Mouse crossing that went off with `no_barrier` after a screen-layout change comes back on by
  itself about 5 s after the layout has a usable edge on the configured side again (the capture
  session stays open to watch the screens, so no permission dialog). `RearmAfterEscapeS=0` turns
  this off too. If that session cannot be told to stop capturing, or the compositor closes it, it
  is handled as before: closed, and a new session only when the permission was remembered.
- New log lines for errors that were dropped silently: a reply lost to out-of-memory (that
  client is closed instead of waiting), a kernel uevent socket that cannot be opened (warn), a
  capture Disable that could not be sent.
- An empty file offer to the other PC no longer depends on a memory allocation, so the request is
  always answered.

**Tests**
- No test can hang: every wait in the tests has a time limit.
- Timing tests no longer depend on a fast or idle machine: they use the simulator's virtual clock
  or the thread's own time, with generous limits (docs/building.md).

## 0.2.0 (2026-12-31)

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
