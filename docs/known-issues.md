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
