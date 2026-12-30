# Known issues

**Logs for a bug report:** the daemon logs only problems (warn and error) by default. The lines this
page asks for (`device gone`, `mouse:` lines, `re-arming crossing`, `files: disk read`) are info or
debug: run the daemon with `ugreen-link daemon --log-level debug` (or `ugreen-link config set
LogLevel debug`, applied by a running daemon at once) before you reproduce it. A trace file
(`--trace FILE`) always has every line, at every level.

## The bridge vanishes after a switch press (both PCs)

**Symptom:** after a press of the switch button, the bridge (05e3:0627, "590A01 USB Storage") is
missing on **both** PCs. On the KM side the switch's hubs come back but not the bridge behind
them. The daemons log `device: 05e3:0627 not present; waiting for it` and stay there.

**Trigger:** the user reports it after a fast double press of the switch button. UNVERIFIED as
the exact trigger: the logged incident below does not show how many presses there were.

**Recovery:** press the switch button twice more (or unplug and replug the switch). The bridge
comes back, both daemons reopen it and the link reconnects by itself (`hid: all keys and buttons
up after the device open`, then `link: Connected`). Nothing needs restarting.

**Seen once** (build 6f5106d, 2026-12-23 19:37:22Z, logs in `captures/bridge-vanish/`):
- NixOS was forwarding into CachyOS (crossing 56) when the button was pressed.
- NixOS kernel: every device of the switch disconnected (4-2, 4-2.1 = the bridge, 4-2.3,
  1-10.x). Within 2 s the switch's hubs and the KM devices (keyboard, mouse, USB disk) came
  back **on NixOS** (the KM did not move), but nothing appeared on port 4-2.1: no new-device
  line, no enumeration error (`-71`, `-110`, "Cannot enable"). The bridge never asserted a
  connection on its port.
- CachyOS: the bridge showed up for about 1 s (the daemon's open attempt at 19:37:23.640 got
  "permission denied", udev not done yet: no USB traffic from us), then was gone too.
- Both came back only at 19:40:12..15, after two more presses (first in the other KM position at
  4-2, role S, then back behind the hub at 4-2.1, role H).

**What ugreen-link sent, and whether it can hang the bridge (analysis; not reproducible on
demand):**
- After the press nothing of ours reached the bridge: it was gone on NixOS (every call ends in
  `DeviceLost` with no I/O), and on CachyOS the only access was an open that the kernel refused
  (EACCES). The kernel's own usb-storage / sr probe at the CachyOS plug-in is normal plug-in
  traffic, not ours.
- At the moment of the press: NixOS ran its normal loop (GetState polling and, while
  forwarding, IssueHidCmd type-2 reports every 10 ms when the mouse moved; a 0xC3 every 3 s).
  CachyOS polled GetState. That is the app's own pattern: `ReceiveCmdProc` polls GetState and
  `HidCmdProc` sends IssueHidCmd while `MousePosition == 3`. No file or clipboard transfer was
  running.
- One difference we cannot rule out from the logs: if a transfer timed out just before the
  disconnect, the transport sends a Bulk-Only Reset Recovery (class request `21 FF`, then two
  CLEAR_HALTs) to the old device. The app's stack (IOKit SCSITask over Apple's mass-storage
  driver) also resets on timeouts, so this is not app-foreign either. The old log did not show
  recoveries; since build 0b0c8b3 every recovery is logged
  (`…: Bulk-Only reset recovery sent to the bridge (after Timeout; N so far)`) and counted
  (`status`: `bot_resets`).
- The app at device removal (`DeviceDisappeared` @0x999a): `SetHostBridgeDevice(0)`,
  `destroyInterface`, then `uninitMacScsiDevice` on a thread; no command to the device. It waits
  for the next `DeviceAppeared` (`DetectMmcDevice` @0x9742). ugreen-link does the same: no I/O
  on a lost device, reopen when it reappears (INQUIRY check first), all keys up, reconnect.
- The evidence (KM stayed, the bridge silent on its port on both hosts, recovered only by more
  presses) points to the switch / CM691 not finishing its switch sequence, not to a host-side
  state. Without a USB analyzer it cannot be proven either way.

**If it happens again:** note the time, keep both daemon logs (look for `Bulk-Only reset
recovery` lines just before `device gone`) and `journalctl -k` from both PCs, then press the button
twice. Pressing the button while the cursor is on this PC (not forwarding) is the conservative
habit until we know more.

## Typing freezes for a moment after a switch press while crossed (KDE)

**Symptom:** crossed from NixOS into CachyOS, then the switch button pressed (twice): afterwards
typing on NixOS did nothing for a moment; moving the mouse made everything work again.

**Cause (same family as gate X-1):** around the bridge re-enumeration KWin can keep (or start) an
input capture our daemon does not know about (a hidden capture: the Activated never reaches us, or
our Release crossed it). Its input arrives as "stray" input. Continuous motion released it after
100 ms; sparse key presses needed three runs within 3 s, so a few keys were lost.

**Fixed (this round):** a stray key or button press now releases at once; at most the first key
is lost. The daemon logs `key input arrives without an Activated from the portal (armed);
releasing`, which tells this case apart in future logs.

## The receiving PC closes its capture session (`capture_stuck`) while the other PC forwards

**Seen once** (CachyOS, 2026-12-23 19:47:43Z, `captures/switch-twice-2/`): NixOS forwarded into
CachyOS; CachyOS (not capturing) logged `input still arrives 305 ms after the capture was released:
closing the session (capture_stuck)`, then reopened its session 5 s later. No Activated was logged.

**Analysis:** Hyprland sends EIS input only while one of its capture sessions is active, and it
activates only when the pointer crosses a barrier (`CInputCaptureProtocol::motion`,
`InputCapture.cpp:376-392`): the bridge-driven CachyOS pointer most likely pushed into CachyOS's
own exit edge. xdph always emits the Activated signal (`InputCapture.cpp:546`), but the portal
frontend passes it only in its ENABLED state (`input-capture.c:1516-1543`), so the daemon saw input
without an activation, released (Hyprland ends the capture on any id, `InputCapture.cpp:196-206`),
and Hyprland activated again at the next push into the edge; after 300 ms of that the safety net
closed the session. Why the frontend was not ENABLED could not be determined from the daemon logs.

**Impact:** CachyOS's crossing is off for 5 s; the NixOS → CachyOS input is not affected.
**If it happens again:** keep the daemon log (it now says which input arrived) and Hyprland's
`[input-capture]` lines (`hyprctl rollinglog`, or the hyprland.log of the session) and the
`xdg-desktop-portal-hyprland` journal from the same minute.

## A large file transfer hung the bridge (fixed, awaiting a hardware re-test)

**Seen once** (build 6f5106d, `captures/filetest-1/`): a 200 MB file CachyOS → NixOS stopped at
about 32 MB; afterwards both PCs got only timeouts from the bridge, even INQUIRY, until it was
unplugged and replugged.

**Cause (ranked, from the logs and the app's code, reports/p3-filetest-fix.md):** our receiver
left the peer's packet stream after 64 packets and waited for a GetState hint that does not come
mid-stream, then sent a 0xC3 of its own into the running stream; our sender then resent on its own
(the app never does) while the receiver read with the stream's old long length; the two failed in
the same millisecond and the transport's Bulk-Only resets (one every few seconds, on both PCs)
followed.

**Fixed:** the receiver follows a stream to its end and sends nothing of its own meanwhile; a
failed read starts over at 0x800; duplicates are dropped by TxSeq; the sender never resends
without the other PC's 0x85 and resends the last good packet first, as the app; Bulk-Only resets
are limited to one per 10 s. Until a re-test confirms it, `files send` prints a note above 64 MiB.
**If it happens again:** unplug and replug the bridge; keep both daemon logs (and run the daemons
with `--trace FILE` for the re-test).

## Bridge does not answer (INQUIRY Timeout after a daemon restart)

**Seen twice** (builds a1733ec/f6efa22, `captures/restart-wedge-2/`, and after the filetest-1
hang): after a daemon was restarted, the new daemon got only `INQUIRY: Timeout` and its owed
Bulk-Only resets (one per 10 s) did not help; only a physical replug recovered it.

**What the restart-wedge-2 logs show:**
- The bridge stopped answering **both** PCs at about the same moment: the NixOS daemon's GetState
  (sent at about 00:33:59Z) timed out at 00:34:05Z, the same second the old CachyOS daemon released
  the device and usb-storage was bound again (kernel `USB Mass Storage device detected` 09:34:05
  local). From then on NixOS got timeouts too, until the replug at 00:38:20Z re-enumerated the
  bridge on both PCs.
- usb-storage's own first SCSI commands then timed out and the kernel **reset the USB device**
  (`usb 2-1: reset SuperSpeed USB device`, 09:34:08). The reset did not help either: the SCSI scan
  kept timing out (CD-ROM found 7 s later, `sr0` attached only after 81 s).
- The new CachyOS daemon (started 09:34:08) could only take interface 0 after usb-storage's scan
  finished (claimed 09:35:35: the kernel holds the device during the scan); its first INQUIRY then
  timed out, and every later one.
- So the bridge was already stuck when the new daemon sent its first command; the INQUIRY was not
  too early (87 s after the re-attach). Whether the old daemon's stop or something before it (both
  daemons were restarted within about 25 s) set it off cannot be told from these logs: the old
  CachyOS daemon's log of its last seconds is missing.

**What the daemon does now (p3-fix10):** after 30 s of failed INQUIRYs since a device open,
it logs once "the bridge has not answered INQUIRY for N s … it needs a replug" and `status`
shows "the bridge does not answer … unplug its cable from this PC for 5 s and plug it in again".

**Safe restart procedure (until the cause is known):**
1. Restart one PC's daemon at a time. Don't restart during a file transfer.
2. Before restarting the second PC's daemon, wait until `ugreen-link status` on the first shows
   the link settled (`Connected`, or `ForceConnected` while the other side is stopped), and give
   the stopped side at least 10 s after `ugreen-link stop` returned (usb-storage scans the bridge
   after the re-attach).
3. If `status` says the bridge does not answer: unplug the bridge's cable from that PC for 5 s
   and plug it in again. Then keep both daemon logs (`journalctl --user` of the old and the new
   daemon) and, for the next try, run both daemons with `--trace FILE`.

**Not done: a USB port reset (USBDEVFS_RESET) from the daemon.** The kernel already did exactly
that at 09:34:08 (usb-storage's error handling), and the bridge stayed stuck, so there is no
evidence that it would help; it would also re-enumerate interface 1 (the bridge mouse and
keyboard) on this PC. Revisit only with a trace where a port reset recovers the bridge.

## Permission denied outside the active desktop session (TTY, SSH)

**Symptom:** the daemon logs `device: permission denied on the usbfs node (udev rule missing, or
not applied yet); retrying`, or `ugreen-link debug find` says `no write access`, although the udev
rule is installed. Reported on CachyOS for a daemon started from a text console (TTY) or over SSH.

**Cause:** `70-ugreen-link.rules` uses `TAG+="uaccess"` (docs/udev.md). systemd-logind gives the
ACL on the usbfs node only to the user of the session that is **active** on the seat, the one in
front. An SSH login is never on a seat, so it gets no ACL. INFERRED from logind's uaccess rules:
a daemon started on a TTY keeps its open device, but every switch press re-enumerates the bridge,
and the new node gets the ACL of whoever is in front then (for example the display manager's
login screen), so the reopen fails. UNVERIFIED on the hardware beyond the user's report.

**Fix:**
- Start the daemon from inside the graphical session (a terminal in that session, or the
  session's autostart). Check with `ugreen-link debug find` (`access: read/write (ok)`) and
  `loginctl show-session "$XDG_SESSION_ID" -p Active -p Seat` (`Active=yes`, `Seat=seat0`).
- For SSH-only or headless use, install the optional group rule `71-ugreen-link-group.rules`
  (docs/udev.md). Read its warning first: every group member becomes a keyboard on the other PC.

## A second compositor on another TTY takes over the portal services

**Symptom (user report):** a second graphical session of the same user, started on another TTY
(for example Hyprland on tty2 while KDE runs on tty1), breaks mouse crossing and the clipboard in
the first session. `ugreen-link mouse` then shows an `off` reason or stays `starting`.

**Cause (INFERRED, UNVERIFIED):** xdg-desktop-portal and its backends (-kde, -hyprland) run once
per user, as systemd user services on the one session bus that all of the user's logins share. A
compositor that starts imports its `WAYLAND_DISPLAY` and `XDG_CURRENT_DESKTOP` into the systemd
user environment and starts its own portal backend. From then on the portal answers for the second
compositor, and user services started later get its display. The InputCapture session of the
first session's daemon then points at the wrong compositor, or ends.

**Fix (UNVERIFIED):**
1. Log out of the second session. Don't run two graphical sessions of the same user while you use
   ugreen-link.
2. Log out of the first session and back in. Or, from a terminal in the first session:
   `systemctl --user import-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP`, then
   `systemctl --user restart xdg-desktop-portal` and its backend (`xdg-desktop-portal-kde` or
   `xdg-desktop-portal-hyprland`).
3. Restart the daemon from the first session, following the safe restart procedure in "Bridge
   does not answer" above.

If it happens, keep the daemon log and `journalctl --user -u 'xdg-desktop-portal*'` from the same
minute.

## A stop waits for a hung disk read (rare)

If the source or target disk of a file job hangs inside the kernel (a dead USB stick, a hard NFS
mount, a stuck FUSE file system), `ugreen-link stop` releases the bridge and gives local input
back, but the process exits only when the reader or writer thread's read or write returns (the
threads are joined at exit). The bridge and input are not affected; kill the process if needed.

## The daemon does not answer

**Symptom:** a command prints `error: the daemon did not answer within 30 s; it may be stuck` and
exits 13 (since 0.2.1; before, it waited forever). The daemon took the connection, or did not even
take it, but sent no reply within `timing.cli_reply_ms` (docs/cli-spec.md section 1, "Reply
timeout"). `files send` waits 10 min instead (`timing.cli_files_send_reply_ms`), since the
daemon walks the paths before it replies.

**First check for a `files send` in progress:** while the daemon walks a large tree (a slow disk,
a network mount), it answers no other command, so other commands can give up after 30 s although
the daemon is healthy. Wait for that `files send` to return before you stop the daemon.

**Causes (INFERRED):** the daemon's one thread is blocked. A bridge that stops answering holds it
for each vendor command's 6 s timeout plus a Bulk-Only reset; a hung disk or file system under a
`files send` path holds it while it walks the paths. A bug that loops is the other possibility.

**What to do:**
1. Run the command again. If it answers, it was a slow moment (keep the daemon log if it repeats).
2. If the daemon log shows INQUIRY or GetState timeouts, see "Bridge does not answer" above.
3. Otherwise stop the daemon: `ugreen-link stop` needs a reply too, so send it SIGTERM (`pkill -x
   ugreen-link` stops every ugreen-link process of the user, clients included), and kill it with
   SIGKILL if it does not exit within 10 s. Then start it again (`ugreen-link daemon`). After a
   SIGKILL, usb-storage is not re-attached to the bridge: replug it, or start the daemon and
   `ugreen-link stop` it.
4. For a bug report, keep the daemon log and, if you can, `cat /proc/$(pgrep -x -n ugreen-link)/stack`
   (as root) or a `gdb -p` backtrace taken while it hangs.
