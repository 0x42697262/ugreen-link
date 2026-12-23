# Known issues

## The bridge vanishes after a switch press (both PCs)

**Symptom:** after a press of the switch button, the bridge (05e3:0627, "590A01 USB Storage") is
missing on **both** PCs. On the KM side the switch's hubs come back but not the bridge behind
them. The daemons log `device: 05e3:0627 not present; waiting for it` and stay there.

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
