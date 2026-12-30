# Flags and settings (guidelines 4.5)

Every key of `[ugreen-link]` and every switch that turns optional, risky or unfinished behavior on or
off. **Flags** gate risky, optional or not-yet-proven behavior: each has an owner and a review date,
and at the review the flag is either kept (with a new date and a reason), turned into a permanent
setting, or removed. **Settings** are permanent user choices with no review date.

All flags are runtime config (`ugreen-link config set KEY VALUE`, applied by a running daemon at
once through `config_reload`), so none needs a rebuild. Owner of every flag: the user (the
project's single maintainer). Review dates are the planned v0.2 review unless noted.

Checked by a test (`config.zig`, "flags (4.5)"): every row of the two flag tables has an owner and a
review date (YYYY-MM-DD) at the start of its Review cell; every config key is listed in this file;
and every backticked word here that looks like a config key (a CamelCase word) is one. Switches that are
not config keys are written with their command (`daemon --trace-payloads`, `debug ...`).

## Risk flags (default off)

| Key / switch | Default | What it allows | Decision | Owner | Review |
|---|---|---|---|---|---|
| `AllowSocketHid` | 0 | the daemon's `hid` socket command (types on the other PC) | G2, safety.md "hid socket command" | user | 2027-03-31 |
| `AllowPeerCtrlAltDel` | 0 | the peer's Ctrl-Alt-Del packet (0x52) is replayed here | W-1, W-3 (safety.md) | user | 2027-03-31 |
| `AllowExtendedKmKeys` | 0 | all 27 firmware KM hotkeys, not only the app's 6 | safety.md "KM hotkeys" | user | 2027-03-31 |
| `AllowVolatilePasteDir` | 0 | a PasteDir in RAM (/tmp, /run, /dev/shm): lost at reboot | p3-pastedir, files.md "PasteDir" | user | 2027-03-31 |
| `MouseCrossingUnlinked` | 0 | crossing into a PC without ugreen-link (loop hazard) | D4 (mouse-crossing.md 14) | user | 2027-03-31 |
| `AppReturnHotkey` | 0 | the app's LSHIFT+LALT as a return chord (Left Shift is the switch's KM hotkey) | mouse-crossing.md 14 | user | 2027-03-31 |
| `daemon --trace-payloads` | off | user data (clipboard, file contents, typed keys) in the trace file | 4.6, safety.md "Trace" | user | 2027-03-31 |
| `debug hid key … --multi-key` | off | up to 6 keys in one report from `debug hid` (a hardware probe) | 6KRO hardware test | user | 2027-03-31: remove if `KeyRollover=6` stays proven |
| `debug dragprobe` | — | drag-and-drop probe (3e is not planned) | user decision (release brief) | user | 2026-12-30: removed from the release; kept on branch `dragprobe` |

## Opt-in features and decided defaults (flags with a review)

| Key | Default | Decision | Owner | Review |
|---|---|---|---|---|
| `MouseCrossing` | 0 | D3: the user runs `mouse enable` once (it shows KDE's dialog) | user | 2027-03-31: keep opt-in or turn into a setting |
| `HoverGuard` | 1 (KDE only) | user decision; OBSERVED working on KWin 6.8.2 (mouse-crossing.md 15.2b) | user | 2027-03-31 |
| `KeyRollover` | 6 | user decision; not app-evidenced (the app holds 1); hardware-proven | user | 2027-03-31 |
| `ReceiverPacing` | 1 | R5 (a): app-exact pacing of a received job | user | 2027-03-31 |
| `HidPiggyback` | 1 | the app's GlIssueScsiCommand @0x8d22: crossing reports ride in the next type 0/1/4 CDB (safety.md "HID piggyback on types 0, 1 and 4"); 0 = type 2 only | user | 2027-03-31 |
| `FileIoPriority` | idle | p3-throttle (user decision); applies to the receive writer thread and the send reader thread, never the daemon thread (G8-P4); idle vs low to be measured on hardware | user | 2027-03-31, or earlier after the throttle hardware test |
| `FileRateLimit` | 50 (MB/s) | p3-throttle (user decision); values 1..9 in an older file are read as 10 (G9-C1) | user | 2027-03-31, or earlier after the throttle hardware test |
| `RearmAfterEscapeS` | 60 | p3-rearm; since 0.2.1 it also keeps the capture session open while off for `no_barrier` and re-arms it 5 s after the layout has a usable edge again (mouse-crossing.md section 15.8); 0 = the old "off until `mouse enable`" for both | user | 2027-03-31, or earlier after the rearm and layout-change hardware tests |

## Permanent settings (no review date)

`BoundaryMode`, `ClipboardMode`, `FileMode`, `KmKey` (the app's four keys, top level),
`ClipboardBackend`, `AutoPasteDir`, `PasteDir`, `ReturnHotkey`, `EdgeResistance`, `PointerScale`,
`ScrollStep`, `IdleReleaseS`, `MouseReportMs`, `PeerScreen`, `PeerPointerGain`, `LogLevel`.
Their values and ranges: `docs/cli-spec.md` section 4 and `ugreen-link config get`.

`LogLevel` (error, warn, info, debug; default warn, user decision before v0.1.0): the daemon writes
log lines at this level and below to stderr. `daemon --log-level LEVEL` overrides it for one run,
also over a `config_reload`. The trace file (`daemon --trace`) gets every line at every level.

## Not built

`ClipboardBackend=x11` is refused with a hint (no X11 backend is built) instead of quietly
meaning `none`. File drag-and-drop (3e) and a file-manager "send" are not planned
(`docs/file-drag.md`); the CLI is the file UI.

A new key or switch is added here in the same commit that adds it.
