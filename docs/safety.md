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
- Types 0, 1, 5 and 9 (packet transmit/receive, abort, file transfer) are disabled until a
  phase needs them; the allowlist rejects them (`CommandNotEnabled`), and `Command` has no
  variant for them.
- No HID piggyback: CDB byte 3 and bytes 8..15 must be zero.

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
| Bulk-Only Mass Storage Reset, setup `21 FF 0000 0000 0000` (class request, interface 0) | Reset Recovery only: phase error, invalid CSW, CBW failure, timeout | standard BOT; **not** seen in the capture (no error happened there) |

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
