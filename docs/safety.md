# Safety rules in the transport

ugreen-link talks to the CM691 host bridge (05e3:0627) through usbfs. These rules hold for every
code path, including the `debug` commands.

## Allowlist (vendor commands)

Only the commands the UGREEN app sends can reach the wire (protocol.md section 2, the real-app
capture in `tests/fixtures/`):

- vendor INQUIRY `12 00 00 55 48 00`, 72 bytes in;
- F2 commands, checksum computed by the encoder, never passed in:
  GetState (type 4, 1 byte in), SendCmd 0x10 (type 3), FlushCmdReq (type 6),
  SwitchUFP 0x01 / 0x80 (type 7), SwitchKmKey (type 8, payload from the key table),
  IssueHidCmd (type 2) with the one evidenced report `00 01 00 00 00 00 00 00`.
- Phase 2: packet transmit (type 0) and receive (type 1), restricted as described in
  "Phase 2 widenings" below.
- Type 9 (file transfer command) is disabled; the allowlist rejects it (`CommandNotEnabled`), and
  `Command` has no variant for it. Type 5 (abort) is enabled in phase 3c, exactly as the app sends
  it (below).
- HID piggyback: CDB byte 3 and bytes 8..15 must be zero, except for the evidenced
  piggyback: the DpConnect report on GetState (below), and a mouse or keyboard report on types
  0, 1 and 4 ("HID piggyback on types 0, 1 and 4", below).

## Phase 2 widenings

Each widening is checked by `protocol.checkAllowed` on the final CBW bytes and the data-out
slice (`gate.checkCbw`), the same single choke point as in phase 1. Nothing else changed.

| Widening | Exact rule | Evidence | Why phase 2 needs it |
|---|---|---|---|
| Type 0 transmit | CDB `F2 06 00 00 00 00 08 00 00…` only (length 0x800, data-out). The 0x800-byte payload must pass `packet.checkOutbound`: Length 0x800, NextPacketSize 0, StreamId ≠ 0, RespCode 0, flags exactly 0x01, TxSeq 0, type 0xC1, 0xC2 or 0xC3. 0xC1: [0x10] = 0x00080000, [0x14] = 0x0300, [0x16] = 0x0102, [0x18] ∈ {0, 1}, [0x19] ∈ 1..4, [0x1A] = 2. Every other byte zero (0xC2/0xC3: everything after the header). | `GlTransmitPacket` @0x1886d (CDB @0x18aa5..0x18ab4, [0x10]/[0x14] @0x18abf..0x18ac7, StreamId @0x189fd), `SendDpConnect` @0x16ea2, `SendDpDisconnect` @0x17230, `SendDpAlive` @0x17b17; golden DpConnect bytes from protocol.md 8.1 | link up (DpConnect), keep-alive, clean shutdown / answer to an alive while unlinked (DpDisconnect) |
| Type 1 receive | data-in only, length a multiple of 0x800 from 0x800 to 0x80000 | `ReceiveData` @0x18f6c: first read 0x800 (@0x18fd0), then the stream's [0x04] (@0x19210), bounded by MaxPacketSize 0x80000 | read the peer's DpConnect / DpAlive / DpDisconnect, and drain any stream the peer sends (a read cannot change the device or the other PC) |
| HID piggyback on GetState | only `F2 00 04 08 00 00 00 01 00 01 00 00 00 00 00 00`: type 4, byte 3 = 8, bytes 8..15 = `00 01 00 00 00 00 00 00`. Not on any other type, not with any other report. | `SendDpConnect` @0x16f2d queues that report through `IssueHidCmd` @0x8e07 after every successful DpConnect; `GlIssueScsiCommand` @0x8d09..0x8d74 moves a queued report into the next type 0/1/4 CDB; the poll loop is woken at once (`GetHidRequestEvent`, @0x1850d), so in practice it rides on the next GetState | sent once after every successful DpConnect, like the app (purpose UNKNOWN; report ID 0 is not a mouse or keyboard report) |

Still refused in phase 2: every other packet type, transmit lengths other than 0x800, any other HID
report (type 2 or piggyback), types 5 and 9. Later phases add, each below with its evidence: 0x50
MouseCross (3b), 0x53 ChgOrien and the 0x85 code-4 ack (3a), the clipboard text stream 0x41 + 0x88
(3b), and in phase 3c the file job, 0x42, the 0x41 format-1 announcement, the 0x85 code-2 cancel and
type 5 (below). 0x85 codes 0, 1, 3, drag-and-drop 0x42 and type 9 stay refused.

The gate (`src/gate.zig`) runs on the exact 31 CBW bytes handed to the bulk-out endpoint:
signature, flags vs. direction, LUN 0, CB length 6 or 16 with zero padding,
dCBWDataTransferLength equal to the length the CDB declares, then the CDB and data-out payload
allowlist. The data phases use the direction and length the gate returned. Nothing else is
written to bulk-out.

## Non-app traffic (the only exceptions)

These are USB / Bulk-Only housekeeping, not vendor commands:

| What | When | Evidence |
|---|---|---|
| CLEAR_FEATURE(ENDPOINT_HALT) via `USBDEVFS_CLEAR_HALT` on interface 0's bulk-in / bulk-out | after a STALL (BOT 6.7), and in Reset Recovery | the real-app capture shows CLEAR_HALT after the bulk-in stall of the short INQUIRY |
| Bulk-Only Mass Storage Reset, setup `21 FF 0000 0000 0000` (class request, interface 0) | Reset Recovery only: phase error, invalid CSW, CBW failure, timeout; **at most one per 10 s** per device, and none after a reset that failed until a command passes again (a skipped one returns the command's own error, counted in `resets_skipped`) | standard BOT; **not** seen in the capture (no error happened there). The rate limit follows filetest-1 (a reset storm on both PCs after the bridge wedged; the app never resets the bridge itself, jobpace-findings 5) |

Host-side usbfs operations on interface 0 only: GETDRIVER, DISCONNECT (unbind usb-storage),
CLAIMINTERFACE, RELEASEINTERFACE, CONNECT (rebind usb-storage). The first four cause no USB
traffic. **CONNECT does, indirectly:** the kernel re-probes usb-storage and the SCSI/sr drivers,
which send their own standard traffic exactly as at plug-in (GET MAX LUN, TEST UNIT READY,
standard INQUIRY, READ CAPACITY, MODE SENSE, ...). That is kernel-driver traffic, not ours,
and it happens once per `debug` command (each one detaches and re-attaches). The Phase 2 daemon
keeps interface 0 claimed, so it re-attaches only on exit.

ugreen-link itself never sends: REQUEST SENSE, TEST UNIT READY, GET MAX LUN, any other SCSI
opcode, SET_CONFIGURATION, SET_INTERFACE, port reset (`USBDEVFS_RESET`), anything on interface 1.

## Interface 1 (HID) is never touched

The other PC's keyboard and mouse reach this PC through interface 1 (usbhid). `src/usbfs.zig`
hard-wires every interface-level operation to interface 0; interface 1 cannot be named through it.
Tests assert the interface number of every recorded ioctl.

## Code structure

- `src/usbfs.zig` keeps raw ioctls and control transfers file-private. Its public `Port` offers
  only the narrow operations above.
- Only `src/transport.zig` drives a `Port` (bulk, clear halt, reset). A test fails if another
  source file calls them.

## usb-storage is always given back

- Interface 0 is detached from usb-storage only while ugreen-link holds the device.
- `Device.close` always sends CONNECT after RELEASE (EBUSY = a driver is already bound = fine).
- Every error path after the detach re-attaches.
- A URB that cannot be reaped poisons the port: the fd is closed (killing the URB), and close
  reopens the node only to re-attach usb-storage.
- The daemon (phase 2) keeps interface 0 claimed for its whole life. When the bridge
  re-enumerates (every hardware switch), the old node is gone: close sends RELEASE and CONNECT
  on it, both fail with ENODEV, which counts as success (the new device gets its drivers from
  the kernel). The daemon then opens the new node, detaches usb-storage there and claims it.
- On exit (`stop`, SIGTERM/SIGINT/SIGHUP/SIGQUIT) the daemon sends DpDisconnect if linked
  (at most 5 s), then releases interface 0 and re-attaches usb-storage.
- `daemon --no-reattach` (cli-spec.md 3.1) is the one opt-out: on a clean exit it releases
  interface 0 and closes the fd without CONNECT (`Device.closeKeepDetached`). Crash paths
  (panic, fault signals) still re-attach.

## Signals and panics

- While interface 0 is detached, every blockable signal is blocked (`sigfillset`), so Ctrl-C,
  Ctrl-\, Ctrl-Z, SIGTERM or SIGHUP cannot end or stop the process with usb-storage unbound.
  Pending signals are delivered after the re-attach.
- SEGV, BUS, ILL, FPE, TRAP, SYS and ABRT stay unblocked (a blocked synchronous fault is
  force-delivered with the default action, so no handler would run). The signal mask is inherited
  across fork and exec, so `blockSignals` also actively unblocks SEGV, BUS, ILL, FPE, TRAP and SYS
  for the detached window, in case the parent started us with them blocked (ABRT is left as
  inherited: `panic` re-attaches before it aborts). The caller's mask is restored afterwards. `main` installs a
  `sigaction` for each of them at startup (SA_SIGINFO | SA_RESETHAND, all other signals masked).
  The handler calls `transport.panicReattach()`, which uses only ioctl, open and close
  (async-signal-safe). It then chains to the handler that was there before (Zig's segfault
  handler for SEGV/BUS/ILL/FPE in safe builds, which prints the fault and aborts) or, where that
  was SIG_DFL, re-raises the signal so the default action (termination, core dump) happens.
  Zig's `abort()` runs inside our handler with every signal masked; it resets SIGABRT to SIG_DFL
  and unblocks it, so the process dies by SIGABRT and our ABRT handler does not run again (the
  re-attach already happened).
  This covers faults in our code and the same signals sent by another process with `kill`.
- Inherited SIG_IGN: a process started with TRAP, SYS or ABRT ignored (dispositions survive
  exec) keeps them ignored; no handler is installed over that, so `kill -TRAP/-SYS/-ABRT` stays a
  no-op. SEGV/BUS/ILL/FPE are always handled. In safe builds (Debug, ReleaseSafe: what `zig build`
  and the flake produce) Zig's own segfault handler has already replaced an inherited SIG_IGN on
  those four before ours is installed, so the following only applies to ReleaseFast/ReleaseSmall.
  If one of them was ignored before and arrives from `kill`/`tkill`/`sigqueue` (si_code <= 0),
  the handler re-arms itself and returns without re-attaching, so the command keeps running on
  its claimed interface; later kills are ignored the same way and a later real fault still
  re-attaches. A real fault (si_code > 0)
  re-attaches first; then SIG_IGN is restored and the re-executed instruction faults again, which
  the kernel delivers with the default action.
- Note: Zig's segfault handler never calls the root `panic`; without our handler a fault would
  leave interface 0 detached.
- The panic handler (`src/main.zig`) first calls `transport.panicReattach()`: release interface 0
  and CONNECT, reopening the node if the fd is gone.
- SIGKILL cannot be handled: after `kill -9`, usb-storage stays detached until the next replug
  or button switch (re-enumeration), or until any `debug` command runs (its close always
  re-attaches).
- `debug` commands close the device on every path out, including a failed write to stdout.
- The daemon blocks every blockable signal for its whole run (the same `blockSignals`), and
  reads SIGTERM, SIGINT, SIGHUP and SIGQUIT from a signalfd in its poll loop: they start the
  clean stop above instead of ending the process. The fault handlers stay as described.

## Trace (`daemon --trace FILE`)

The trace hook in `Transport.run` is called only after the gate passed (CBW, data-out) or with
bytes the device returned (data-in, CSW). It observes; it cannot change or add a transfer. The
file holds every CDB and packet in hex (trailing zero bytes of a packet are elided as
`(+N zero)`), with a monotonic millisecond timestamp, plus every daemon log line as `# [LEVEL] ...` (all
levels, whatever `LogLevel` or `--log-level` says).
The first line names the format (guidelines 4.4): `# ugreen-link trace 1 (ugreen-link VERSION,
payloads redacted)`. User data is redacted by default (guidelines 4.6): the payload of clipboard (0x41), offered file
list (0x44), file and folder info (0x86, 0x87) and file data (0x88) packets is replaced by its size
and a 32-bit Wyhash after the first 0x18 bytes (header, offsets, sizes; the hash is seeded with a
random salt per trace file that is not written, so equal payloads match within one trace but a
short secret cannot be confirmed by hashing guesses), and a keyboard report, in a type-2 data phase
or piggybacked in a CDB (bytes 8..15 of a type 0, 1 or 4), keeps only its report id and modifiers
(`(keys redacted: N held)`). Mouse reports and link
packets stay in full. `daemon --trace FILE --trace-payloads` writes everything (for a protocol
bug that needs the bytes; the file is still created 0600). Share a trace only after checking it.

## KM hotkeys: 6 by default, 27 only on opt-in

The macOS app's settings menu offers six hotkeys: L_CTRL, L_SHIFT, L_ALT, R_CTRL, R_SHIFT,
R_ALT. The firmware table behind `GlSetKmKey` has 27 entries. By default the allowlist accepts
only the six (`KmKeyNotEnabled` otherwise; exit code 9). The check is in the allowlist
(`protocol.Policy`), not only in the CLI.

Opt in, either way:

- config file `~/.config/ugreen-link/config.ini` (or `$XDG_CONFIG_HOME/ugreen-link/config.ini`):
  ```ini
  [ugreen-link]
  AllowExtendedKmKeys=1
  ```
- per command: `ugreen-link debug kmkey F1 --extended`.

`ugreen-link debug keys` shows which keys are allowed right now.

## A bridge that fails the INQUIRY check gets nothing else

`checkFwContent` @0xa299 requires "GENE" at 0x28 and byte 0x2F = 2. When the check fails, the app
closes the device and never uses it (`createInterface` @0xa123..0xa151 returns 0). The daemon does
the same:
- No SwitchUFP, FlushCmdReq, GetState, SwitchKmKey or SendCmd follows the INQUIRY.
- Interface 0 is released and usb-storage is re-attached (unless `--no-reattach`).
- `status` reports MisMatch (0x10) with `"rejected": true`.
- That device instance (same bus address) is not opened again. The check runs again only after
  the bridge re-enumerates or is plugged in again.

## Write access to the bridge = a keyboard on the other PC, and this PC's input

On hardware, type-2 reports injected from **either** PC, the KM owner (H) or the other one (S),
reached the other PC as keyboard and mouse input. So anyone who can open the bridge's usbfs node
for writing can type into the other machine's active session. That session may be a root shell,
whether or not the user there is the one working right now.

- **It also works inbound.** Write access to the usbfs node lets any program of that user detach
  `usbhid` from interface 1 and claim it (`USBDEVFS_DISCONNECT` and claim need no capability; it is
  how ugreen-link detaches `usb-storage` from interface 0). Interface 1 carries the keyboard and
  mouse input that reaches **this** PC through the bridge (protocol.md section 2). Such a program
  can read everything typed into this PC on the shared keyboard (passwords included), block it,
  or send SwitchUFP. ugreen-link never names interface 1 (`usbfs.zig` hard-wires interface 0);
  other programs with the same access are not held to that.
- **The real boundary is the udev rule**, not the allowlist. The allowlist runs in user space: it
  limits what ugreen-link sends, not what another program of the same user can send through usbfs.
  - `70-ugreen-link.rules` (uaccess) gives this only to the user at the local seat.
  - The optional `71-ugreen-link-group.rules` gives it to **every member of the `ugreen-link`
    group, including SSH sessions and services**: each of them gets a remote keyboard on the other
    PC **and the ability to read or block the input this PC gets on the shared keyboard**.
    Install it only if that is acceptable (docs/udev.md).
- **The daemon's `hid` socket command is off by default** (`[ugreen-link] AllowSocketHid=0`). It
  adds no capability beyond uaccess (the socket is 0600 in a private 0700 directory, so only this
  user reaches it). It would still be a ready-made keystroke API in a long-running process, so it
  takes an explicit opt-in. Direct `debug hid` (no daemon) does not need the opt-in: it is the same
  uaccess capability, used by a command typed on purpose.

## HID reports (type 2), for mouse-crossing groundwork

A type-2 report shows up on the **other** PC as input from the bridge's keyboard and mouse
(INFERRED, protocol.md 9.2). The allowlist (`protocol.isAllowedHidReport`, checked by the gate on the
8-byte data-out) accepts exactly these shapes and nothing else:

| Report | Rule | Evidence |
|---|---|---|
| DpConnect report | `00 01 00 00 00 00 00 00` | `SendDpConnect` @0x16f2d |
| Mouse (ID 1) | `01 b w dx dy 00 00 00`. b ∈ {0, 1, 2, 4}: one button value, never ORed. w, dx, dy: any int8. Bytes 5..7 zero. | `SlaveMouseMoveCommand` @0xe6a6..0xe6c6 (`[01, monitorStruct, wheel, dX, dY]`); `SlaveMouseButtonCommand` @0x107ac..0x1083a (`monitorStruct` = 1, 2, 4 or 0; drag `01 01` @0x107ed) |
| Keyboard (ID 2) | `02 m u 00 00 00 00 00`. m: any modifier mask. u: 0 (key-up) or one of the 106 usages in `KeyCodeTable` @0x1b6e0 (108 entries of {macOS keycode, usage}). Bytes 3..7 zero (one key slot). | `SendKeyboardCommand` @0x10bb2..0x10bc5 (down), @0x10bff (up), table lookup @0x10b8b..0x10ba6 |

Still refused:
- other report IDs, and ORed or extra mouse buttons;
- bytes 5..7 of a mouse report (no horizontal wheel);
- usages outside the table: 0x32, 0x64, 0x66..0x6A, 0xE4 and 0xE6 (the app maps RCtrl and
  ROption to 0x10/0x40);
- a second key slot, unless 6-key rollover is opted in (below);
- any piggyback other than the DpConnect report on GetState and these same shapes on types 0, 1
  and 4 ("HID piggyback on types 0, 1 and 4", below).

Only an explicit user command sends these, or crossing (`MouseCrossing=1`), or the peer's 0x52
with `AllowPeerCtrlAltDel=1` (off by default; at most one sequence per 2 s, typed to the peer only,
phase 3d). `ugreen-link debug hid mouse|key` sends type-2
commands, 10 ms apart. That is never faster than the app: `HidCmdProc` drains its queue with
`RunHidCmd` @0x17e20 and usleep(1000) @0x17dfe, and `IssueHidCmd` waits up to 10 ms for a
piggyback (@0x8eb0), so the app sends about 1..11 ms apart (its usleep(10000) @0x17df4 runs only
after a release-all, @0x17dba; `ReceiveCtrlAltDel` sleeps 10 ms, @0x17c20). `debug hid` batches,
release sequences and Ctrl+Alt+Delete are never piggybacked; the mouse-crossing stream is, with
`HidPiggyback=1` (below).
- When a daemon runs, the request goes through its socket (`hid` command). The session sends the
  reports between polls, and does not wait for a pending transmit grant: `IssueHidCmd` @0x8e07
  takes no transmit lock.
- Without a daemon, the command opens the device like the other `debug` commands. It runs the
  vendor INQUIRY first and refuses (exit 9) unless the app's check passes ("GENE" at 0x28,
  byte 0x2F = 2), so a bridge that fails it gets nothing but the INQUIRY, as in the daemon (F1).
  The phase-1 `debug` commands (probe, state, flush, switch, kmkey) do not run this check.
- Moves larger than 127 are split into steps (`protocol.mouseMove`; the app truncates, FW-014). A held button is released with a final
  `01 00 00…`. A key is pressed, then released with `02 00 00…`.

**When the app sends them (I1, for phase 3).** `HidCmdProc` drains the HID queue only while
`GetMousePosition() == 3`, the cursor being on the other PC (@0x17e16..0x17e20); otherwise it
flushes the queue unsent (@0x17e27..0x17e40). Position 3 is set by `GlCursorJumpToOtherPC`
@0x16d47..0x16d6d (with `SetMasterMode(0)`). The one exception is `ReceiveCtrlAltDel` (@0x17c0c),
which sends its keyboard sequence when the 0x52 packet arrives. `debug hid` sends in any role,
link or cursor state: the shapes are the app's exactly, the timing is wider, which is acceptable
for a command typed on purpose. Phase-3 mouse crossing must mirror the `MousePosition == 3` gate.

### HID piggyback on types 0, 1 and 4

**Rule** (`protocol.isAllowedPiggyback`, checked by the gate on the final CBW): CDB byte 3 = 8 and
bytes 8..15 = a report that passes the type-2 rule above with the same policy
(`isAllowedHidReportWith`: the app's mouse and keyboard shapes, and up to 6 keys only with
`KeyRollover`), on command types 0 (transmit), 1 (receive) and 4 (GetState) only. The DpConnect
report stays on GetState only (narrower than the app, which may put it on types 0 and 1 too;
docs/facts/wire.md FW-007). Refused: every other type, byte 3 other than 8 with a non-zero
tail, byte 3 = 8 with a zero tail, a report the type-2 rule refuses. The data phase is checked as
before (a type 0 still carries only a packet `packet.checkOutbound` allows; type 1 only the app's
read lengths).

**Evidence** (fw.asm, `GlIssueScsiCommand` @0x8c80..0x8e02): `movl $0x13,%edx; btl %ecx,%edx`
@0x8d22 selects types 0, 1 and 4; if a HID request is queued the app takes the newest one
(`ReqListLast` @0x8d33), copies its length into CDB byte 3 (@0x8d4b) and the report into bytes
8..15 (@0x8d57), marks it taken, and completes the HID request at once for type 4
(@0x8d64..0x8d6f), after the SCSI command completes (whatever its result) for types 0/1
(@0x8dd4..0x8dfd). The checksum (byte 1) is computed after (@0x8d79..0x8d9a). `IssueHidCmd`
offers each report for 10 ms (@0x8eb0) before it sends it as type 2 (@0x8ebd..0x8f01). So the app
keeps mouse and keyboard input flowing during a transfer by riding each queued report on the next
transmit, receive or GetState CDB.

**Why we need it.** Without it, a PC that forwards the mouse while a file job streams in sends its
reports only between its chained reads, so the cursor on the other PC moved in bursts about
100 ms apart (2gb-run2 follow-up). With it, each read (and each transmit of our own job) carries
the next report.

**What ugreen-link piggybacks** (`[ugreen-link] HidPiggyback=1`, the default; 0 = type 2 only, the
behavior before): reports of the mouse-crossing stream only, at the stream's pace (`MouseReportMs` on
average, never two closer than half of it; the app's own reports go 1..11 ms apart), in order with
the type-2 reports of the same stream. Never a `debug hid` batch, a release sequence
(stop, send error, device open) or Ctrl+Alt+Delete: those go as type 2 only, so a release always
gets the type-2 error path (retry, owed reset run early). A report that rode on a command that then
failed (CSW not passed, transport error) counts as maybe held (as a failed type 2 does), and when it
carried a key or button state a copy with motion and wheel zeroed goes out again first (an
idempotent state resend), so a lost press or release cannot stick. A report whose CBW never went out
(owed reset, gate refusal) is offered again first. A gate refusal of the CDB with the report never
fails the command itself: `runInner` sends the command again without the report when
`transport.isRefusal` says the error is the gate's and no CBW was sent. INFERRED: the firmware
presents a piggybacked report like a type-2 one (protocol.md 9.2); UNVERIFIED on the hardware.

OBSERVED on the hardware (M7 run on 60b5523, NixOS, `captures/m7-60b5523/`): 256 mouse and keyboard
reports piggybacked on GetState during a crossing without a transfer, every one answered with CSW
status 0, the crossing working. Piggybacked reports on type 1 (receive) and type 0 (transmit) were
not exercised in that run: no input was forwarded while the file came in (see p3-fix12 §4).

OBSERVED on the hardware (M7 re-run, NixOS e9c4bf4 receiving a 2 GB file from CachyOS while
forwarding the external mouse, `captures/m7b-e9c4bf4/`): 1948 type-1 reads carried a piggybacked
report (CDB byte 3 = 8), every one answered with CSW status 0; `hid_piggyback` +1966,
`hid_piggyback_failed` 0; the copy at about 50 MB/s, sha256 matching, the cursor smooth. So the
bridge presents reports piggybacked on reads. Type 0 (transmit, the forwarding PC sending) is
still not observed on the hardware.

A command that carried a report and failed cleanly (CSW failed, no transport error) does not end
the stream, unlike a failed type 2, so forwarding goes on. A transport error owes a reset, so the
next type-2 attempt gets `RecoveryPending` and ends the stream (local input back); the compositor's
escape works in any case.

### 6-key rollover: on by default, NOT app-evidenced (descriptor + hardware)

The app fills only the first key slot (`SendKeyboardCommand` @0x10b57), so the app's peer gets
1-key rollover: of two overlapping keys only the newer one is held. The bridge's HID descriptor (interface 1, boot keyboard, report ID 2; OBSERVED on the
hardware) has **6 key slots** (6 x u8 usages, logical max 0x65). Reports with 2..6 keys use that
descriptor shape, but no app code ever sends one. **OBSERVED on the hardware** (reports/p3-6kro.md):
with `KeyRollover=6`, NixOS crossed into CachyOS, the CM691 forwarded multi-key reports
unchanged; held diagonals (A+W, S+D) worked in a game on CachyOS. On that evidence (descriptor +
hardware, still not app-evidenced) the user made `KeyRollover=6` the **default**; `KeyRollover=1`
restores the app's one-slot shape.

The wider shape is allowed only through the policy (`protocol.Policy.key_rollover`; the gate's
built-in default stays 1, the app's shape):
- `ugreen-link debug hid key <usage> <usage>.. --multi-key` (one press report with all keys held,
  then the all-up `02 00..`), for that batch only; through the daemon the same (`hid` socket
  command with `more`, still behind `AllowSocketHid=1`);
- `[ugreen-link] KeyRollover` for crossing: 6 by default, 1 to opt out. The gate follows the report
  builder: a change while keys are held takes effect after the return to this PC (gate P3 r5 G5-K4).
- F16 (usage 0x6B, above the slots' range) goes out alone in the app's one-key shape, which also
  releases the held keys on the peer (G5-K3).

| Rule (keyboard report, 2..N keys) | Why |
|---|---|
| Usages packed from slot 1, the rest zero (no gaps) | the descriptor's array; one meaning per report |
| Each usage in `KeyCodeTable` and at most 0x65 | the app's usages, within the descriptor's logical max |
| Distinct usages; at most `key_rollover` (and 6) | no duplicate keys, no overflow |
| Any modifier mask | as the one-key shape |

One-key reports keep the app's rule (also usages over 0x65, e.g. 0x6B..0x6E). The release
guarantee is unchanged: `HidHeld` counts any non-zero byte (modifiers or any slot) as a held key,
and the one all-up report `02 00..` releases every slot.

### A press is always followed by its release

The app has an explicit release-all path: `HidCmdProc` @0x17d76..0x17de8 flushes the queue, then
`ReleaseSlaveMouseButton` @0xe590 sends `01 00..` and `ReleaseOtherSideKey` @0xe5e5 sends
`02 00..`. ugreen-link tracks what the reports already sent hold down (`protocol.HidHeld`).
Whenever a sequence is cut short, the rest is replaced by the matching release report(s):

| Path | What happens |
|---|---|
| `stop`, SIGTERM/SIGINT/SIGHUP (daemon) | `beginStop` cuts the queue to the releases; the stop completes only after they are out (or after the daemon's 5 s stop limit), linked or not: neither a sent nor a failed DpDisconnect ends the stop while releases are queued, and the daemon itself also waits for them. Nothing pressed yet: nothing is sent. |
| Send error (daemon) | The failed report counts as possibly delivered (a press may have reached the other PC before the error), so its release is sent. A failed release is retried once after BOT recovery, then given up (`hid_held` stays set, shown in `status`); the next release (key, then button) is still attempted, as the app runs them independently (HidCmdProc @0x17da9, @0x17de3). A gate refusal never reached the wire and counts as nothing. |
| Device lost (daemon) | `hid_held` survives the reopen. After the bridge re-enumerates and passes the INQUIRY check, the releases are the first type-2 commands sent. |
| Client disconnects mid-request | The request keeps running; its releases go out. A request and EOF that arrive together are still executed. |
| Send error (direct `debug hid`) | Before the device closes, the releases are sent best effort, each tried twice. Signals are blocked during the sequence, so Ctrl-C cannot interrupt it. |
| Device lost (direct) | No send on the dead device. The command prints `ugreen-link debug hid key 0` / `mouse 0 0` as the way to release. |

## Mouse crossing (phase 3b)

Crossing sends the same type-2 report shapes as above, automatically, while the user's input is
forwarded. Nothing was widened in the gate: the allowlist, `protocol.isAllowedHidReport` and the
single choke point stay as they are. `src/hidout.zig` builds only those shapes (one button value,
one key slot, usages from `KeyCodeTable`, modifiers in the modifier byte), and a test checks every
mapped key against the allowlist.

**Local input is never lost permanently.** Input is captured by the compositor through the
xdg-desktop-portal InputCapture portal, never with EVIOCGRAB or uinput, and the daemon needs no
access to `/dev/input`. The capture ends:
- when the daemon releases it (return hotkey `ReturnHotkey`, default RSHIFT+RALT; LSHIFT+LALT with `AppReturnHotkey=1`; `mouse disable`,
  `IdleReleaseS`, a send error, a device loss or re-enumeration, the link policy, a full report
  queue, the 1 s watchdog, `stop` and every stop signal);
- when the daemon dies (crash, `kill -9`): KDE through the EIS socket closing and the portal
  frontend closing our sessions; Hyprland through the frontend closing the session (xdph then
  destroys its Wayland object);
- with the compositor's escape: KWin Meta+Shift+Esc (built in, works even if unbound); Hyprland has
  none by default, the setup adds a `release_input_capture` bind (docs/mouse-crossing.md 3a.3).

If the compositor keeps sending input for 300 ms after we released the capture (a Release that did
not work), the daemon closes the portal session, which always releases (`capture_stuck`); a
refused Release closes it at once. Only the portal's own signals (checked by its unique bus name)
are trusted.

**Every press gets its release** (docs/mouse-crossing.md section 6): forwarding always ends through
the session's `HidHeld` ledger, which sends `02 00..` / `01 00..` for what the wire holds before a
stop completes, after a send error (one retry), and first thing after a reopen. With
`MouseCrossing=1` the daemon also sends both all-up reports after every device open, which clears a
key left held by a daemon that was killed. Lazy modifiers keep the return chord and the compositor's
escape from ever reaching the other PC.

**Opt-ins.** Crossing is off by default (`MouseCrossing=0`; `ugreen-link mouse enable`). Crossing
into a PC that does not run ugreen-link needs `MouseCrossingUnlinked=1` as well. The socket `hid`
command keeps its own opt-in (`AllowSocketHid`) and is refused while a crossing streams reports.

**Restore token.** KDE's permission can be restored without a dialog with a single-use token,
stored in `$XDG_STATE_HOME/ugreen-link/inputcapture.token` (mode 0600, not following a symlink).
Anyone who can read it and run as this user could start a capture session without a dialog; that
user could also run ugreen-link itself, so the boundary is unchanged.

### Phase 3b widening: 0x50 MouseCross transmit

| Widening | Exact rule | Evidence | Why |
|---|---|---|---|
| Type 0 transmit of a 0x50 packet | The same CDB as the phase-2 packets (`F2 06 00 00 00 00 08 00 …`, 0x800 bytes). Payload (`packet.checkOutbound`): Length 0x800, NextPacketSize 0, StreamId ≠ 0, RespCode 0, flags exactly 0x01, TxSeq 0, type 0x50; [0x10] u16 X ≤ 0x0FFF; [0x12] u16 Y ≤ 0x0FFF; [0x14] drag = 0; every other byte zero. | `SendDpMouseCross` @0x173c9 (`movb $0x50, 0xc`), @0x173cd (StreamId 0 → new), @0x173d4 (`movq $0x800`), @0x173db (`orb $0x1, 0xe`), @0x173df / @0x173e4 (X / Y words), @0x173e9 (drag byte, forced 0 at @0x17406 unless file drag is on); the range 0..4095 from `SetPositonForOutOfMonitorForDefault` @0xe778 (value · 4096 / size, 3 or 0xFFC on the crossing axis) | linked mouse crossing (M4): tell the peer that the cursor enters it, so the peer gives up its own forwarding and places its cursor |

A file drag (drag = 1) is refused: file transfer is not built. Receiving 0x50 needs no widening
(type-1 reads were already allowed); it is accepted only while linked: `ReceiveData` @0x19059..0x190af drops everything but 0xC1 while
disconnected, and dispatches 0x50 at @0x190c8.

### Phase 3a widenings: 0x53 ChgOrien and the 0x85 end-of-stream ack

| Widening | Exact rule | Evidence | Why |
|---|---|---|---|
| Type 0 transmit of a 0x53 packet | header as the other 0x800-byte packets (flags 0x01, StreamId ≠ 0, RespCode 0, TxSeq 0); [0x10] ∈ 1..4 (arrangement + 1); [0x11] ∈ {0, 1} (clipboard); every other byte zero | `SendDpChgOrien` @0x16f91 (`movb $0x53, 0xc`), @0x16f95 (StreamId 0 → new), @0x16f9c (`movq $0x800`), @0x16fa3 (`orb $0x1, 0xe`), @0x16fae..0x16fbf (arrangement + 1, 1 if ≥ 4), @0x16fc7..0x16fd0 (clipboard bit from `s_cfg+4`) | tell the linked peer that the arrangement or the clipboard setting changed (`SetHbConfigOnDefaultValue` @0x1670e..0x1678b) |
| Type 0 transmit of a 0x85 with RespCode 4 | header as above but RespCode = 4; [0x10] u32 = the acknowledged StreamId (≠ 0); every other byte zero. RespCodes 0..3 (resume, skip, cancel) stay refused here (code 2: phase 3c; code 0: "Receiver pacing") | `ReceiveData` @0x19176..0x191bb (`movb $-0x7b` type, `movl $0x0` StreamId, `movl %eax` target, `movq $0x800`, `orb $0x1`, `movb $0x4` code), sent for every received packet with flags bits 0 and 1 set (@0x19154..0x19167) | the app's sender of a sequenced stream (clipboard, files) expects this ack |

Receiving 0x53 and 0x85 needs no widening (type-1 reads). Both are accepted only while linked.

### Phase 3b widening: the clipboard text stream (0x41 + 0x88)

| Widening | Exact rule | Evidence | Why |
|---|---|---|---|
| Type 0 lengths above 0x800 | a multiple of 0x800 up to 0x80000, and the payload must be a clipboard data packet (below); every other packet type stays exactly 0x800 | `GlTransmitPacket` @0x1892a..0x1893d (Length rounded to 0x800) and @0x18aa5 (type-0 CDB with that Length); MaxPacketSize 0x80000 | text longer than 2 KiB |
| 0x41 clipboard header | 0x800 bytes; flags exactly 0x02; TxSeq 1; RespCode 0; StreamId ≠ 0; [0x04] a valid read length (the first data packet's length); [0x10] u64 total 1..0x400002 (4 MiB + NUL); [0x18] format = 7 (text); every other byte zero | `SendDpClipboard` @0x17693 (type), @0x17697 (StreamId new), @0x17703..0x17708 ([0x04] = first chunk + 0x18, rounded by @0x1893f), @0x1770b (total), @0x1770f (format), @0x17713 (`orb $0x2`); TxSeq by `GlTransmitPacket` @0x18acd | announce the text |
| 0x88 clipboard data | Length = [0x00] = roundUp(DataSize + 0x18) = the transfer size; flags 0x02, or 0x03 on the last packet; TxSeq ≥ 1 (clipboard data starts at 2, a file job's TxSeq wraps 255 → 1); [0x04] = 0 exactly on the last packet, else a valid read length; [0x10] u32 DataSize ≥ 1; [0x14..0x18] zero; bytes after the data zero. The data bytes themselves are the user's clipboard text (UTF-16LE). | @0x17754 (`movb $-0x78`, type 0x88), @0x1775b (the header's StreamId), @0x17763 (Length), @0x17765 (DataSize), @0x17769 (`orb $0x2`), @0x1777e (data at 0x18), @0x177b6 / @0x177eb..0x177f2 ([0x04], last flag) | the text itself |

Formats other than 7 stay refused here; later sections add format 1 (files, 3c) and format 2 (images); format 5 stays refused. Text is sent only while
clipboard sharing is on, the link is Connected and this PC owns the cursor, never for items marked
`x-kde-passwordManagerHint: secret` (docs/clipboard.md).

### Phase 3d: 0x52 CtrlAltDel received, no widening

Receiving 0x52 needs no change: type-1 reads were already allowed, and `ReceiveData` dispatches it
only while connected. The answer is five keyboard reports to the peer (`02 01 00`, `02 05 00`,
`02 05 4C`, `02 05 00`, `02 00 00`), all inside the existing HID rule (modifiers in the modifier
byte, usage 0x4C Delete is one of the app's key usages). The app's own reports with E0/E2 in the
key slot and its stray Ctrl+Alt+A (`ReceiveCtrlAltDel` @0x17c0c, @0x17c81) are not sent. Effect:
only the PC that asked gets Ctrl+Alt+Delete; this PC's input is untouched. The press is released
by the sequence itself or, on an error, by the ledger's all-up. Sending 0x52 stays refused.

### Phase 3c widening: the file job, PasteFiles, the format-1 announcement, abort

Evidence: `/tmp/files-re.md` (copied to `docs/files-re.md`), all from fw.asm. Every packet below
is checked byte for byte by `packet.checkOutbound`; anything else stays refused.

| Packet | Shape allowed | Builder in the app |
|---|---|---|
| 0x41 format 1 | 0x800, [0x04] 0, flags 0x01, TxSeq 0, total 0, [0x18] 1, rest zero | `SendDpClipboard` @0x176aa..0x176bd via `SendClipboardDataWithFiles` @0x662c |
| 0x42 PasteFiles | 0x800, [0x04] 0, flags 0x01, [0x10] 0 (clipboard paste; drag 1 refused), rest zero | `SendDpPasteFiles` @0x17992..0x17a46 |
| 0x44 SendFiles | 0x800, [0x04] 0x800, flags 0x02, TxSeq 1, [0x10] total, [0x18] file count, [0x1C] 1, rest zero | `MAC_sendFilesPacket` @0x15853 |
| 0x87 FolderInfo | 0x800, flags 0x02 with [0x04] 0x800, or 0x03 (cancelled) with 0; TxSeq ≠ 0; [0x10..0x33] zero; name `\…\` (UTF-16LE, ≥ 3 units for a folder, ≥ 2 for a file; plain relative components, no NUL, fits the packet); rest zero | `MAC_sendFolderInfoPacket` @0x15a0e |
| 0x86 FileInfo | as 0x87 but name `\…` (no trailing `\`); [0x04] 0x800 for an empty file, else at most the first data packet's length; three whole-second FILETIMEs; [0x30] 0x20 | `MAC_sendFileInfoPacket` @0x15bd1 |
| 0x88 data | as for the clipboard, TxSeq ≥ 1 (a job's TxSeq wraps 255 → 1, @0x573e) | `MAC_sendFileDataPacket` @0x15dbd |
| 0x07 FileEnd | 0x800, [0x04] 0, flags 0x03, TxSeq ≠ 0, [0x10] status 0..2, rest zero | `MAC_sendFileEndPacket` @0x1592f |
| 0x84 StreamAnnounce | 0x800, [0x04] a longer valid read length, StreamId ≠ 0, flags 0x02, TxSeq 0, rest zero | `GlTransmitPacket` @0x18986..0x1899f |
| 0x85 code 2 | as the code-4 ack, RespCode 2 (cancel a job we receive); codes 1 and 3 stay refused (code 0: "Receiver pacing: 0x85 code 0" below) | `SendRespPacket` @0x4e25, `SendDpResponse` @0x172e2 |
| type 5 abort | CDB `F2 09 05 00…`, no data | `GlAbortTransfer` @0x19689 (@0x1973f..0x19760) |

Resends (user decision P1 (a), app-exact; docs/protocol.md 12b): a job packet goes out a second
time only after the peer's 0x85 code 0 (or code 1 when the backup is not a 0x88): first the backup,
the last packet that was taken, byte for byte as it went out (its TxSeq kept, `GlTransmitPacket`
with retrans=1 @0x18dc3), after a new grant and with an 0x84 first when longer than 0x800, up to
3 tries; then the packet that was not taken. No resend without an 0x85; a packet not taken 3 times
or 40 s without an 0x85 ends the job. No new packet shapes: the gate checks these packets like
every other job packet. While a peer stream comes in, nothing but HID reports and (to end a job
we cancel or refuse, or to pause it: "Receiver pacing" below) the type 5 goes out from this PC.

What a peer can make us do: nothing new on the wire. A received 0x44 is accepted only after our
own 0x42 (the app accepts any); a refused or cancelled job gets type 5 + 0x85 code 2. Received
names are sanitized before any file is created (the app's receiver has a path traversal: it joins
`..` and absolute parts as they come, files-re 4.2): `..`, `.`, `/`, NUL and control characters
cancel the job, and every directory below the target is opened with O_NOFOLLOW, so a symlink
there is never followed. The 4 GiB limit on FAT targets and the free-space check are the app's.

### Gate P3 fix round (reports/p3-fix1.md)

- **Job names (W-2):** the gate now admits only names both the app's Mac and Windows receivers take
  as a plain relative path: `\A\B\` / `\A\b`, non-empty components, none `.` or `..`, no `/`, no
  control unit (< 0x20, 0x7F..0x9F), no unpaired surrogate; folders at least 3 units. The app's own
  receiver would otherwise join `..` (files-re 4.2).
- **Clipboard header (W-4):** [0x04] at most the first data packet the total needs
  (@0x176df..0x17708). **Data (W-8):** a DataSize above 0x80000 is refused before any arithmetic.
- **Receiving files (F-1..F-8):** see docs/files.md "Safety": automatic pastes only after
  `files auto on` and into a new folder; atomic temp-file publishing; declared totals enforced.
- **Ctrl+Alt+Delete (W-1, W-3):** typed only with `AllowPeerCtrlAltDel=1` (default 0), at most one
  sequence per 2 s, never while stopping; a stop mid-sequence releases what it holds first.

### Packet rule details (`packet.checkOutbound`)

- `checkJobName` also refuses the bidi embeddings U+202A..U+202E and isolates U+2066..U+2069: a
  name that looks different in a file manager (gate P3 r2 W2-11). A folder's trailing separator
  ends the last component; nothing may follow it.
- A format-2 header needs a total of at least `packet.min_dib_bytes` (a 40-byte header and a
  pixel): the Mac receiver reads biSize unchecked (gate P3 r3 G3-W3; facts FW-036).
- RespCode is non-zero only in an 0x85, and there only 0 (resume), 2 (cancel) or 4 (ack); the
  transport adds the order of code 0 (`Transport.resume_armed`).
- `packet.filetime` saturates a far-future time (a file dated year 60000) at the largest
  whole-second FILETIME: the multiplication overflowed before (gate P3 r2 F2-6).

### Clipboard images: format 2 (phase 3b images)

The 0x41 header may now carry format 2 (a DIB) besides 7 (text): same shape (0x800, flags 0x02,
TxSeq 1, [0x04] bounded by the first data packet, rest zero), TotalSize 1..`max_clip_image`
(64 MiB + 64) instead of the text cap. Evidence: `SendDpClipboard` @0x1770b / @0x1770f with the
format from `SendClipboardDataWithImage` @0x6c98..0x6caa (docs/clip-img-re.md 1.4). Format 5
stays refused: the app receives it but never sends it (the format byte is written only at
@0x176b9 and @0x1770f). The data packets are the existing 0x88 shape. Received images are decoded
by `src/image.zig`, which bounds every size before allocating and is fuzz-tested.

### Receiver pacing: 0x85 code 0

User decision R5 (a): the receiver of a file job paces the sender as the app does
(jobpace-findings section 1, `/var/tmp/jobpace-findings.md`; docs/files.md "How it works" 6).
One new packet shape; the type 5 that comes before it was already allowed (phase 3c).

| Widening | Exact rule | Evidence | Why |
|---|---|---|---|
| Type 0 transmit of a 0x85 with RespCode 0 | The bytes of the code-2 cancel with [0x0D] = 0: Length 0x800, [0x04] 0, StreamId ≠ 0 (a fresh one), type 0x85, RespCode 0, flags exactly 0x01, TxSeq 0; [0x10] u32 = the paused job's StreamId (≠ 0); every other byte zero (`packet.checkOutbound`). Codes 1 and 3 stay refused. | `SendRespPacket` @0x4e25, bytes @0x4e62..0x4e99: `ZeroMemory(0x800)`, `movb $-0x7b,0xc`, `movl $0,0x8`, `movl %ebx,0x10`, `movq $0x800,(%r15)` (so [0x04] = 0), `orb $1,0xe`, `movb %r14b,0xd`; sent with `GlTransmitPacket(pkt, retrans=0)` @0x4eae, flags&2 = 0 so no TxSeq (@0x18ad2). The code-0 sites: `ReceiveFileData` @0x4cbe (LastResponseCode 0 after a pause), `GlReceivePacket` @0x19b1d, the 0x89 handler @0x12e0e | resume the sender after our pause |
| Order (transport, on top of the shape) | An 0x85 code 0 goes out only after our own type 5 **passed**, and only one per type 5; any 0x85 code 0 or code 2 (the abort's answer) uses the type 5 up, a code-4 ack does not. Otherwise the transport refuses it before the bus (`PacketNotAllowed`, counted as `refused`). | Every code-0 site comes after a `GlAbortTransfer` for the same stream: @0x542c → @0x4cbe (`GlReceiveAndWriteFile`, the pause every ~0.4 s), @0x5034 → @0x19b1d (`PauseFileStream`), @0x12dec → @0x12e0e (0x89). A failed type 5 sends no 0x85 (@0x5539: job error; @0x5034..0x503e) | a code 0 never goes out on its own |

When the session sends them (src/session.zig `pauseIncoming`, the `job_resume` transmit):

- Only for the job we receive (`job_in`), only before a read whose packet is that job's next
  **0x88** (the app checks before every `ReceiveFileData`, @0x536b), and only when more than
  `pace_ms` (400) passed since `CommandStartTime`: set on every command packet received (type &
  0x40, @0x1940b) and, while unset, on the first 0x86..0x88 delivered (@0x19582..0x195ac); unset
  at each pause (`ClearCmmandStartTime` @0x54ae). The app's second reason, a writer ring short of
  free chunks (@0x53e8), applies too (the writer thread's ring, below); its third, a writer error,
  ends the job here instead.
- The type 5 is the one thing of ours that goes out while the job's stream is mid-way: it is what
  ends the stream (`GlAbortTransfer` sets TransferAbort, `ReceiveData` leaves @0x18fea). The 0x85
  code 0 goes after it with a normal SendCmd and grant, once nothing is mid-way. Before it, other
  queued packets of ours (0x50, acks, clipboard, 0x53) may use the pause.
- A failed type 5 ends the job with an error and sends no 0x85 (`GlReceiveAndWriteFile` @0x5539).
- `[ugreen-link] ReceiverPacing=0` turns it off (default 1): then nothing of this goes out and the
  receiver never pauses a sender, as before.

What a peer can make us do: nothing new. A pause is our own timer on a job we asked for (our 0x42);
a peer cannot cause more than one type 5 + 0x85 code 0 per `pace_ms` of its own streaming, and the
code 0 names only the stream we are receiving.

`FileRateLimit` (docs/files.md "Throttling") adds no shape and no gate change: on the receive side
it is a second reason for the same pause (the received data ran ahead of the limit, in place of the
app's full writer ring, @0x53e8), with the same type 5 → 0x85 code 0 order the transport enforces;
a peer streaming faster than the limit causes at most one pause per 100 ms worth of its data. On
the send side it only delays our own next job packet (unchanged bytes). S3 (no GetState between
the packets of our active stream) removes commands, it adds none.

The writer thread (gate P3 r8 G8-P4, docs/files.md "Throttling") adds no shape and no gate change
either: when its ring of 8 packets has fewer than 3 free slots, the next 0x88 is preceded by the
same pause (type 5, then the 0x85 code 0 only once the ring is half free again), counted in
`backlog_pauses`. That is the app's own reason (`GlReceiveAndWriteFile` @0x53e8, @0x543e..0x5473).
The `packet.checkOutbound` and transport `resume_armed` rules are unchanged.

## Reset Recovery: rate limit and the owed reset (`transport.Transport`)

- **Rate limit.** At most one Reset Recovery per `reset_min_gap_ms` (10 s) per transport: after the
  bridge firmware wedged in filetest-1, a reset storm hit both PCs every few seconds, and the macOS
  app never resets the bridge itself (facts FW-048).
- **The owed reset.** A recovery the rate limit skipped, or one that failed, is owed
  (`owed_reset`). The next command runs it first once the gap has passed and sends no CBW before:
  with the pipes out of phase, the next CBW could be taken as the tail of a half-sent data stage
  (gate P3 r6 G6-T1). Until then a command fails with `RecoveryPending`; a skipped recovery returns
  the command's own error (`resets_skipped`).
- **The early reset for a release.** While a key or button is held on the other PC, its release
  (`sendHidRelease`, `release_call`) may run the owed reset `release_reset_gap_ms` (500 ms) after
  the last one instead of 10 s, because the other PC auto-repeats the held key (gate P3 r7 G7-T2,
  facts FW-049). It runs at most once per `reset_min_gap_ms` (`last_early_at`, `early_resets`), so
  a wedged bridge gets no reset storm (gate P3 r8 G8-T1).
- **Logged.** `recoveries` and `recovery_cause` are logged by the session because a recovery can
  race a hardware switch (bridge-vanish incident, facts FW-050); so is `owed_resets_run` (I4).
- **Which errors recover.** A failed clear-halt leaves the endpoint state unknown, so it leads to a
  Reset Recovery (`clearHaltOrRecover`). Timeouts and bus errors leave the device in an unknown
  phase: reset it, then report the original error (`recoverAfter`); a lost device is reported as
  is.
- **CSW checks (BOT 6.3).** A CSW is valid when its tag matches, and meaningful when it is a phase
  error or its residue is at most dCBWDataTransferLength. A CSW with status 1 (`CommandFailed`)
  gets no REQUEST SENSE: it is not in the app's command set.

## The order inside one command (`Transport.runInner`, `Transport.runWire`)

1. An owed Reset Recovery runs first, or nothing is sent.
2. Then the HID piggyback is offered (`Piggyback.take`): after the owed-reset check, so nothing is
   taken while no CBW can go out, and before the CBW is built and gated. A report the gate refuses
   never fails the command: the command goes without it. `cbw_sent` is set once the CBW is handed
   to the bus; from then on the command may have reached the device, whatever the result.
3. `gate.checkCbwWith` runs on the exact CBW bytes and data-out slice; the data phases use the
   direction and length it returns.
4. The order on top of the shape: an 0x85 code 0 goes out only right after our own type 5 that
   passed, one per type 5; an 0x85 code 0 or 2 (the abort's answer) uses it up
   (`resume_armed`, "Receiver pacing: 0x85 code 0" above).
5. The data-out slice is passed to `bus.bulk` through `@constCast`: usbfs only reads an OUT
   buffer, so nothing writes to it.

## usbfs details (`usbfs.Port`)

- The struct layouts and ioctl numbers follow `<linux/usbdevice_fs.h>`; the tests pin the x86_64
  values, taken from the kernel UAPI header with `zig cc`. `Urb.number_of_packets` shares its
  place with stream_id, unused for plain bulk; the iso_frame_desc flexible array is left out.
- `Port.bulk` submits one URB instead of using USBDEVFS_BULK, because USBDEVFS_BULK drops the
  bytes that arrived before a STALL (the INQUIRY's 55 bytes, facts FW-002).
- A failed submit leaves nothing in flight. A reaped URB that is not ours is impossible while the
  one-URB rule holds; if it happens anyway, the port is poisoned.
- `abandon` discards the URB (EINVAL when it already completed) and reaps it with the blocking
  USBDEVFS_REAPURB. If the URB completed normally before the discard (status 0 or a stall) and the
  reason was a timeout, its result is still valid and returned. A discarded URB reports -ENOENT
  or -ECONNRESET, mapped to `Timeout`. If it cannot be reaped, the port is poisoned.
- `poison` closes the fd: closing a usbfs fd kills every URB of that file synchronously.
- `crash_port` holds the one port whose interface 0 is detached (one device per process).
  `Port.close` marks that copy closed and `Port.take` moves the fd's ownership, so neither a crash
  handler nor a second close ever uses a stale fd number that may have been reused.
- `FakeSys` records a close as an event, so tests can assert that no ioctl hits a closed fd. A
  poll that sees nothing complete sleeps a little (`poll_sleep_max_ms`) so timeout tests run on
  real monotonic time; closing the fake fd drops the pending URB as the kernel does.

## Opening and closing the bridge (`device`, `transport.Device`)

- `device.findIn` looks the bridge up by VID:PID in sysfs at every open, because every hardware
  switch gives it a new bus address (facts FW-051). Entries with a colon are interfaces
  ("4-2:1.0") and are skipped; devices and root hubs ("usb4") have none. sysfs writes `idVendor`
  and `idProduct` in hex, the other numbers in decimal.
- Endpoints are never hard-coded: `device.parseStorageEndpoints` takes them from the descriptor
  blob that usbfs read() returns (the device descriptor and every configuration descriptor),
  alternate setting 0 of interface 0 only.
- `Device.open` maps a node that vanished between the sysfs walk and open() to `DeviceLost`: the
  bridge re-enumerated. An interface claimed through usbfs by another process (driver name
  `usbfs`) is `InterfaceBusy`.
- `Device.attach` arms `errdefer reattach` before `getDriver`, so every failure after the port is
  taken re-attaches usb-storage, `InterfaceBusy` included (CONNECT answers EBUSY when a driver is
  still bound, which counts as success).
- `Device.attach` sets `usbfs.crash_port` before `disconnectDriver` detaches usb-storage, and again
  before `claim` (the path where no driver was bound). So a panic at any point after the detach
  re-attaches (`transport.panicReattach`). Setting it only after the claim would reopen a window
  in which a crash leaves usb-storage unbound.
- `Device.close` sends CONNECT even when this process detached nothing: another process may have
  detached usb-storage and lost the claim race to us, and it then leaves re-attaching to the
  owner. CONNECT itself counts only EBUSY (`Busy`) and a lost device (`DeviceLost`) as success.
- `transport.reattach` reopens a poisoned port just to send CONNECT. ENOENT, ENODEV and ENXIO from
  that `open()` mean the bridge re-enumerated, and `reattach` returns without error: the new
  device gets its drivers from the kernel.
