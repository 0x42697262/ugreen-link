# Facts: the daemon, the CLI, the config file and the clipboard wiring

Reverse-engineering facts and hardware observations behind `daemon.zig`, `main.zig`, `cli.zig`,
`config.zig` and `clipboard.zig`. Index: [docs/README.md](../README.md). App addresses are in the
macOS app's framework unless marked `app:`; the method is in
[reverse-engineering.md](../reverse-engineering.md).

Tag (how the fact is known; AGENTS.md "Working rules"): **OBSERVED** = read directly at the cited
place: in the app at an address or function (static analysis of the framework or the app binary,
`@0x…`, `app:0x…`), in a capture (`cap:N`), on the hardware (a named run or test), or in a cited
source file, specification or document (`SOURCE`); a reference to another doc takes the tag of
the cited section. **INFERRED** = reasoned from observed facts (a gate or review finding, a code
note, platform behavior nobody looked up), with the reason in the Fact or the Source.
**UNVERIFIED** is added where nobody checked the inference.

| ID | Fact | Source | Tag | Consequence in the code |
|---|---|---|---|---|
| FD-001 | When the peer pastes and nothing is offered, the app sends an empty job: a 0x44 with no files, then a 0x07 "not found". | `SendfilesProcess` @0x13582 | OBSERVED | `Daemon.startSend` sends `empty_offer` |
| FD-002 | The app sends no paste request (0x42) while it sends a job itself. | `SendDpPasteFiles` @0x179e3..0x179f3; gate P3 r2 W2-8 | OBSERVED | `Daemon.startPaste` returns `Busy` while a send runs |
| FD-003 | The app reads the clipboard in the order files, text, image: an image goes out only when there is no text. | `GetClipboardData` @0x6f9d..0x702d | OBSERVED | `Daemon.pumpClip` reads text first, an image only without text |
| FD-004 | The app sends local clipboard changes only while sharing is on, the link is Connected and this PC owns the cursor. | `PollPasteboard` @0xeb3b | OBSERVED | `Daemon.localClip`, `Daemon.ownsCursor`, `clipboard.Clipboard.localText` |
| FD-005 | BoundaryMode maps to the edge where the cursor leaves: 0 Left -> right edge, 1 Right -> left edge, 2 Top -> bottom edge, 3 Down -> top edge. | `OutOfMonitorForDefault` @0xe6fb | OBSERVED | `daemon.exitEdgeFor` |
| FD-006 | Only a bridge that passes the app's INQUIRY check gets any command after the INQUIRY. | `checkFwContent` @0xa299; safety.md (F1) | OBSERVED | the session's `release` and `UsbProvider.reject`; main's `perform` (`InquiryCheckFailed`) |
| FD-007 | The app gives up on a received job after 3 s without packets; a paused Mac sender resumes within about a second. | gate P3 F-6 | INFERRED | `daemon.job_idle_ms` (15 s), `Daemon.checkStall` |
| FD-008 | The app's first status check pass reports the current state before any change. | the app's first `checkStatus` pass | OBSERVED | `Daemon.cmdWatch` sends the current `device` and `link` first |
| FD-009 | The app writes its settings file as `BoundaryMode=%d\nClipboardMode=%d\nFileMode=%d\nKmKey=%d`, with no sections. | `updateSetupIni` app:0x100005ac0 | OBSERVED | `config.Key` keeps the four keys at the top level; any section but `[ugreen-link]` is a problem |
| FD-010 | The app receives clipboard format 5 (image file bytes) but never sends it. | `SetClipboard` @0x73db | OBSERVED | `clipboard.Clipboard.peerBegin` refuses format 5; only format 2 is sent |
| FD-011 | The app records the clipboard change count when it applies a received item, so it does not send it back. | `SetClipboard` @0x70de | OBSERVED | `clipboard.Clipboard.last_hash` (echo protection) |
| FD-012 | The app applies a received text only while its own sharing flag is on. | `SetClipboard` @0x7117 | OBSERVED | `clipboard.Clipboard.peerData` (`sharing`) |
| FD-013 | The app's clipboard receiver ends at exactly the stream's TotalSize. | @0x1790e | OBSERVED | `clipboard.Clipboard.peerData` requires the last flag at TotalSize |
| FD-014 | After a re-enumeration, udev applies the access ACL on the new device node after it appears. | v0.1 code note on `reopen_delay_ms`; not measured (UNVERIFIED) | INFERRED, UNVERIFIED | `daemon.reopen_delay_ms` (300 ms) |
| FD-015 | A 200 MB file job hung the bridge in a hardware test. | hardware test filetest-1 (known-issues.md "A large file transfer hung the bridge") | OBSERVED | `cli.large_job_warn_bytes`: `files send` prints a note above 64 MiB |
| FD-016 | The sending PC's disk read more than the `FileRateLimit` cap during a 2 GB job. | hardware run 2gb-run2 | OBSERVED | `daemon.ProcIo`: `xferEnd` logs the job's disk reads and writes |
| FD-017 | Paste folder names in UTC confused the user: a 09:30 paste was named 0030. | hardware re-test | OBSERVED | `Daemon.freshFolder` stamps local time (`localtime.nowStamp`; exception E1) |
| FD-018 | The CM691 forwards all six key slots of the keyboard report descriptor; the app uses one. | 6KRO hardware test; safety.md "6-key rollover" (OBSERVED, not app-evidenced) | OBSERVED | `config.Config.key_rollover` default 6 (`KeyRollover`) |
| FD-019 | The hover guard's locked overlay keeps KWin's hidden pointer from hovering windows. | OBSERVED on KWin 6.8.2 (mouse-crossing.md 15.2b) | OBSERVED | `config.Config.hover_guard` default on, KDE only (`Daemon.applyHoverGuard`) |
| FD-020 | While crossed, the app lets each HID report ride in the CDB of the next type 0, 1 or 4 command. | `GlIssueScsiCommand` @0x8d22 (safety.md "HID piggyback on types 0, 1 and 4") | OBSERVED | `config.Config.hid_piggyback` default on (`HidPiggyback`) |
| FD-021 | The app's HID pace is its poll interval, about 10 ms. | `IssueHidCmd` @0x8e07 (mouse-fw-notes.md) | OBSERVED | `MouseReportMs` (`config.Config.mouse_report_ms`, 4..20) |
| FD-022 | The app's Windows build types Ctrl+Alt+Delete when the peer sends 0x52; a Linux peer never needs it. | safety.md "Phase 3d"; gate P3 W-3 | INFERRED | `config.Config.allow_peer_cad` default off (`AllowPeerCtrlAltDel`) |
| FD-023 | The macOS UI offers 6 of the firmware's 27 KM hotkeys. | safety.md "KM hotkeys" | OBSERVED | `config.Config.allow_extended_km_keys` default off |
| FD-024 | The app sends 0x88 file data at its max packet size; it has no rate limit. | files-re.md (chunk = M - 0x18); files.md "Throttling" | OBSERVED | `Daemon.jobChunk` sizes chunks for `FileRateLimit` (ours) |
