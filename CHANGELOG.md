# Changelog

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
