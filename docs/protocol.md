# UGREEN Data Link protocol reference (for implementers)

Device: UGREEN CM691 "USB-C Sharing Switch 2 In 4 Out", Genesys host bridge **05e3:0627**
(manufacturer "590A01", product "USB Storage", bcdDevice 0x7802).
Reference software: macOS "UGREEN Data Link App" v1.0.001 (code string "1.0.005"), embedded
`Host_bridge_Framework` 1.03 (bundle id `GLI.Host-bridge-Framework`), from the pkg "v1.005A" on the
switch's built-in flash drive.

How this was recovered, and how to check it yourself: `docs/reverse-engineering.md`.
What the user sees and which call each UI item makes: `docs/ui-inventory.md`.

## 0. Conventions

- Addresses: x86_64 virtual addresses in `Host_bridge_Framework` (`@0x197aa`), or in the main app binary
  (`app:0x100005552`). arm64 cross-checks are marked `arm64:`.
- Capture references: `cap:N` = frame N of the reference capture `20261221-103528-dev.pcapng`
  (real macOS app in a VM, bridge passed through, no app on the other PC; usbmon on the Linux host;
  device bus 4 / address 31). The capture is not in this repo.
- Evidence tags on every claim:
  - **OBSERVED**: read directly in code or data at the given address, or seen in the capture.
  - **INFERRED**: reasoned from observed code; the reason is given.
  - **UNKNOWN**: not decidable from static analysis or the capture.
- Byte order: CDB length fields are big-endian. Everything inside Data Link packets, HID reports and the
  INQUIRY fields noted below is little-endian unless stated.
- "This PC" = the host running our code. "Peer" = the other PC, which talks to its own side of the bridge.

## 1. Layers at a glance

```
 PC A                                     bridge 05e3:0627                                   PC B
 app ──► vendor SCSI CDB (F2 …) ──► USB Mass Storage BOT ──► firmware ──► … ◄── same, from PC B
         type 0 transmit  ───────── Data Link packet (0x800..0x80000 bytes) ─────────► type 1 receive
         type 2 / piggyback ─────── 8-byte HID report ──────────► appears on PC B's HID interface
         type 7 SwitchUFP, type 8 KmKey ── act on the switch itself
```

1. USB: interface 0 = Mass Storage Bulk-Only (the "CD-ROM"). Interface 1 = HID (mouse + keyboard) that
   carries input injected **by the peer**. Section 2.
2. Vendor command layer: 16-byte SCSI CDBs starting with 0xF2, plus one vendor INQUIRY. Section 3.
3. Session: startup sequence, GetState polling, link state machine. Sections 4 to 6.
4. Data Link packets between the two PCs (connect, alive, clipboard, files, mouse crossing). Sections 7, 8.
5. HID injection and mouse crossing. Section 9.

## 2. USB layer

| Item | Value | Evidence |
|---|---|---|
| Interface 0 | class 08 / subclass 05 / protocol 50: Mass Storage, Bulk-Only Transport (CBW 31 bytes "USBC", CSW 13 bytes "USBS") | OBSERVED (sysfs; cap all frames) |
| LUN | 0 | OBSERVED cap:351 |
| Interface 1 | HID: report 1 = 5-button mouse + wheel, report 2 = boot keyboard with LED output; no vendor reports | OBSERVED (sysfs report descriptor) |
| Linux node | interface 0 binds usb-storage → `/dev/sr0` ("Virtual CD-ROM", 1 GB, no media) | OBSERVED |
| macOS match | IOKit `SCSITaskDeviceCategory = SCSITaskAuthoringDevice` (optical personality) | OBSERVED `DetectMmcDevice` @0x97dc |
| Exclusive access | the app calls `ObtainExclusiveAccess` before any vendor command | OBSERVED `createInterface` @0x9dd5 |
| Re-enumeration | every hardware switch re-enumerates the bridge with a new device address; the inactive PC still sees the bridge (directly on the root port, hubs gone) | OBSERVED (runtime, journey step 12) |

Implementer notes:
- Find the device by VID:PID at open time; never cache the bus address.
- Detach usb-storage from interface 0 only. Never claim interface 1: the peer's injected input arrives there.
- Background traffic from the OS is normal: macOS sends TEST UNIT READY (fails, sense 02/3A "no media")
  and REQUEST SENSE every 1 s (cap:1..345). It is not part of the protocol.
- The vendor INQUIRY returns a short read: 55 of 72 bytes, then the bulk-IN endpoint stalls (usbmon -32);
  after clear-halt the CSW is GOOD with residue 17. OBSERVED cap:351. Handle stall-then-CSW.

## 3. Vendor command layer

### 3.1 CDB format

All vendor commands go through `GlIssueScsiCommand(int, cdb, cdbLen, data, dataLen, dir)` @0x8c6e
→ `IssueScsiCmd` @0x914a (IOKit SCSITask).

| Byte | Content | Evidence |
|---|---|---|
| 0 | 0xF2 | OBSERVED every builder (10 x86, 10 arm64); cap |
| 1 | checksum: chosen so the sum of all 16 bytes ≡ 0 mod 256 (computed with byte1 = 0, then negated) | OBSERVED @0x8d79..0x8d9a; every F2 CDB in cap |
| 2 | command type 0..9 (3.2) | OBSERVED |
| 3 | 0, or HID piggyback report length (3.4) | OBSERVED @0x8d09..0x8d74 |
| 4..7 | type-specific; lengths are big-endian u32 | OBSERVED |
| 8 | forced to 0 before piggyback and checksum | OBSERVED @0x8d04 |
| 8..15 | 0, or the 8-byte piggybacked HID report | OBSERVED |

Checksum in one line: `cdb[1] = (-(sum(cdb[0..15]) with cdb[1]=0)) & 0xFF`.

| Transport parameter | Value | Evidence |
|---|---|---|
| CDB length on the wire | 16 (`SetCommandDescriptorBlock(…, 0x10)`) | OBSERVED @0x9201; cap (CBW CDB length 16) |
| Direction arg | 0 → data-out, 1 → data-in, 2 → none | OBSERVED @0x8ce2 |
| Timeout | 6000 ms | OBSERVED @0x9275 |
| Retries | a loop for `GetLastError()==2`, 100 ms apart, is present but dead: `mTaskStatus` is only ever set to 0, 1, 3 or 4 (@0x932e, @0x9356, @0x9375, @0x8dcb; gate P3 r6 G6-W1). ugreen-link's SendCmd retry after a failed CSW is its own, not the app's | OBSERVED @0x8d9e..0x8dd2 |

### 3.2 Command table

Checksums below are verified (and match the capture where marked).

| Type | Name / function | CDB (16 bytes, no piggyback) | Data | When the app sends it | Evidence |
|---|---|---|---|---|---|
| 0 | Transmit packet `GlTransmitPacket` @0x1886d | `F2 cs 00 00 L3 L2 L1 L0 00…`; 0x800: `F2 06 00 00 00 00 08 00 00…` | out: packet, L = packet[0x00] | after a transmit grant (7.4) | OBSERVED @0x18aa5..0x18ab4; never in cap (no grant) |
| 1 | Receive packet `ReceiveData` @0x18f6c | `F2 cs 01 00 L3..L0`; 0x800: `F2 05 01 00 00 00 08 00 00…` | in: L bytes (first read 0x800, then packet[0x04]) | GetState bit4 | OBSERVED @0x19010; never in cap |
| 2 | Inject HID report `IssueHidCmd` @0x8e07 | `F2 04 02 00 00 00 00 08 00…` (len 8) | out: 8-byte report | 10 ms after queuing a report that found no command to ride on (9.2) | OBSERVED @0x8ee3; never in cap |
| 3 | Request to transmit `SendCmd(x)` @0x1861e | `F2 0A 03 00 00 00 00 01 00…` | out: 1 byte, always 0x10 | before every new packet stream | OBSERVED @0x189e1; cap:377, 1471, 2579 |
| 4 | `GetState(buf,len)` @0x17fc4 | `F2 09 04 00 00 00 00 01 00…` | in: 1 byte | every 10..20 ms, forever (6.1) | OBSERVED; cap:383.. (515 times, mean gap 22 ms) |
| 5 | Abort transfer `GlAbortTransfer` @0x19689 | `F2 09 05 00 00 00 00 00 00…` | none | receiver flow control, skip, cancel (8.12) | OBSERVED; never in cap |
| 6 | `FlushCmdReq` @0x1809c | `F2 08 06 00 00 00 00 00 00…` | none | startup; after a failed transmit request; after wake | OBSERVED; cap:373, 1439, 2545 |
| 7 | `GlSwitchUFP(arg)` @0x197aa | 0x01: `F2 06 07 01 00…`; 0x80: `F2 87 07 80 00…` | none | 0x01 at init and 10 s after re-appearance; 0x80 = user "Invoke Port-Switching" | OBSERVED; cap:369 (0x01), cap:1443 (0x80) |
| 8 | `GlSwitchKmKey(mod,b1,key)` @0x19876 | `F2 FB 08 00 00 00 00 0B 00…` | out: 11 bytes `[mod, 0, key, 0×8]` | link-status change, settings window open, key change (10) | OBSERVED; cap:363 (`02 00…` = L_SHIFT) |
| 9 | `GlCmdFileTransfer(x)` @0x1996b | `F2 04 09 00 00 00 00 01 00…` | out: 1 byte `(x^1)<<4` (enable 0x00, disable 0x10) | **never**: only caller `SetFileTransferEnable` @0x16d83 has no callers, and the app does not import it | OBSERVED; meaning for firmware UNKNOWN |

Plus one standard-opcode command, the **vendor INQUIRY** (3.3).

Bounded negative (OBSERVED): every CDB builder in both slices was enumerated; no other type exists.
`GlSwitchUFP` is only ever called with 0x01 or 0x80 (callers @0x8b46, @0x9ce6, @0x16b20, @0x8447).
Do not send other values.

### 3.3 Vendor INQUIRY `12 00 00 55 48 00`

Sent by `createInterface` @0xa076 (and again on wake by `PowerOnProcess`), 6-byte CDB, 0x48 bytes in,
1000 ms timeout. byte3 = 0x55 is non-standard (a normal INQUIRY has 0 there); INFERRED vendor page
select. OBSERVED cap:351.

Response as received (cap:351, 55 bytes; bytes 55..71 not sent, the app's buffer stays zero there):

| Off | Bytes (cap:351) | Meaning | Used by `checkFwContent` @0xa299 | Tag |
|---|---|---|---|---|
| 0x00 | `05 80 00 21 32 00 00 00` | standard INQUIRY header (type 5 = CD/DVD, removable) | no | OBSERVED |
| 0x08 | "Virtual " | vendor id | no | OBSERVED |
| 0x10 | "CD-ROM DEVICE   " | product id | no | OBSERVED |
| 0x20 | "0000" | revision | no | OBSERVED |
| 0x24 | `05 E3` | USB VID, big-endian | compared with the expected-IC struct if non-zero (app passes 0 → skipped) | OBSERVED @0xa2de, @0xa336 |
| 0x26 | `06 27` | USB PID, big-endian | same | OBSERVED @0xa2ed, @0xa349 |
| 0x28 | "GENE" | Genesys tag | must contain "GENE" (checked through `ScsiInterface+0x28`), else init fails | OBSERVED @0xa29f..0xa2b7; INFERRED that +0x28 is copied from this field |
| 0x2C | `00 2A` | UNKNOWN | no | OBSERVED bytes |
| 0x2E | `48` ('H') | **role**: 'H' = Master (this PC currently has the KM), 'S' 0x53 = Slave | stored as `connectionInfo[0]` | OBSERVED @0xa2c1 |
| 0x2F | `02` | must be 2, else `ConnectError |= 1` (MisMatch) | yes | OBSERVED @0xa320 |
| 0x30 | `4A` | stored, meaning UNKNOWN | stored only | OBSERVED @0xa2d5 |
| 0x31 | `02 78` | u16 LE 0x7802 = the USB bcdDevice | stored only | OBSERVED @0xa2fc; INFERRED meaning (matches sysfs) |
| 0x33..0x46 | zeros (partly not sent) | stored, UNKNOWN | stored only | OBSERVED |
| 0x6C..0x72 | not sent (zero) | IC version fields | compared only if the expected-IC struct is non-zero (the app zeroes it, `setIcConfig:` app:0x10000413e) | OBSERVED @0xa363..0xa3d0 |

Implementer rule: require "GENE" at 0x28 and 0x02 at 0x2F; take the role from 0x2E. The capture proves
this response passes the app's checks: the app went on to request a DpConnect transmit (cap:377), which
`AliveProc` only does with `ConnectError == 0`. OBSERVED.

### 3.4 HID piggyback

For command types 0, 1 and 4 only (mask 0x13), if a HID report is queued, `GlIssueScsiCommand` moves the
newest one into the CDB: byte3 = report length (8), bytes 8..15 = the report. It completes the HID request at
once for type 4, after completion for types 0/1. OBSERVED @0x8d09..0x8d74, @0x8dd8..0x8dfd.
So with input forwarding active, most GetState CDBs look like `F2 cs 04 08 00 00 00 01 r0 r1 … r7`.
INFERRED from the 10–20 ms poll rate. None in cap (no forwarding). Details: `movl $0x13,%edx;
btl %ecx,%edx` @0x8d22 (the type mask), `ReqListLast` @0x8d33 (the newest queued report), byte 3
@0x8d4b, bytes 8..15 @0x8d57, completion for type 4 @0x8d64..0x8d6f and for types 0/1 after the
command, whatever its result, @0x8dd4..0x8dfd; the checksum after, @0x8d79..0x8d9a. OBSERVED.

ugreen-link uses it: the DpConnect report rides on the next GetState, and with
`[ugreen-link] HidPiggyback=1` (the default) each mouse-crossing report rides on the next type 0, 1
or 4 command when one goes out at its slot (else it goes as type 2). That keeps the cursor moving
while a file job streams in: the receive loop's chained reads each carry a report. Gate rule and
safety argument: docs/safety.md "HID piggyback on types 0, 1 and 4".

## 4. GetState (type 4)

The app reads **1 byte** (`ReceiveCmdProc` @0x182d5); the length is 1 because the ext-module field that
could raise it is never set in this build. OBSERVED.

| Bit | Meaning | Evidence |
|---|---|---|
| 7 (0x80) | transmit grant: the device accepts the pending `SendCmd(0x10)` → `SetGrantSend(1)` | OBSERVED @0x1841d..0x184be |
| 4 (0x10) | a packet from the peer is waiting → `ReceiveData()` (type 1 read) | OBSERVED |
| 0..2 (0x07) | on change → `LedChanged` @0xb1b1: keyboard LED output state. INFERRED: the LED report the *other* host wrote to the bridge keyboard; bit1 = Caps Lock is applied to this Mac's Caps Lock while the cursor is on the peer | OBSERVED code; INFERRED meaning |
| 3 (0x08) | forces the LED sync even when the cursor is local (`LedChanged`); meaning UNKNOWN | OBSERVED use |
| 5, 6 | unused by this build | UNKNOWN |

On failure the code keeps `byte0 & 7` and retries 3 times (@0x1802f). OBSERVED.
Capture: always `00` (cap:383..3491): no grant, no data, LEDs off. An 8-byte read done by hand earlier
returned `00 00 02 00 00 00 00 0a`; the app never reads bytes 1..7 (UNKNOWN meaning).

## 5. Startup sequence and timing

App side (OBSERVED): `applicationDidFinishLaunching` app:0x100003cb0 → `checkAccessibility` (exits if
not trusted) → `checkMacOsVersion` → `appHasOpened` (single instance: binds UDP 127.0.0.1:49001,
exits if taken) → `initGUI` (reads the ini, builds the menu) → `setIcConfig:` (zeroes the expected-IC
struct) → `GlInitHostBridgeAp` @0x168c7 (config, pipe server) → `GlExecuteHostBridgeAp` @0xeccc
(MaxPacketSize 0x80000, RcvCmdInterval 20 ms, event tap, starts `DetectDevice`) → thread `checkStatus`
(100 ms UI loop). No USB I/O until the device is matched.

Wire sequence, real app (cap timestamps are seconds into the capture):

| # | t (cap) | Command | Code path | Tag |
|---|---|---|---|---|
| 1 | 34.401 | vendor INQUIRY `12 00 00 55 48 00`, 72 in (55 received) | `createInterface` @0xa076 | OBSERVED cap:351 |
| 2 | 34.577 | KmKey `F2 FB 08 … 0B` + `02 00 00 00 00 00 00 00 00 00 00` (L_SHIFT) | `checkStatus`: status changed 0 → 4 (ForceConnected, because the app sets `s_cfg+0xC=1` and the role is 'H') → `SetKmkey(1,false)` sends because the settings copy `mKmKey` starts at 0 (app:0x100009e14) | OBSERVED cap:363; INFERRED trigger (status 4 vs 0x10 not visible on the wire) |
| 3 | 34.911 | SwitchUFP `F2 06 07 01 00…` | `InitSlotCmd` @0x8b10: sleep 400 ms, `GlSwitchUFP(1)` @0x8b46 | OBSERVED cap:369 |
| 4 | 35.015 | FlushCmdReq `F2 08 06 00…` | `InitDataTransfer` @0x181de, after 100 ms | OBSERVED cap:373 |
| 5 | 35.018 | SendCmd `F2 0A 03 … 01` + `10` | `AliveProc` (role 'H', not connected) → `SendDpConnect` → `GlTransmitPacket` | OBSERVED cap:377 |
| 6 | 35.116 → | GetState `F2 09 04 … 01`, every ~22 ms | `ReceiveCmdProc`: 100 ms start delay, then loop | OBSERVED cap:383.. |
| 7 | 39.020 | FlushCmdReq | SendCmd got no grant within 4 s → fail path: `CursorResume`, `SetConnected(0)`, `FlushCmdReq` @0x18bc1 | OBSERVED cap:1439 |
| 8 | 39.021 | SwitchUFP `F2 87 07 80 00…` | user clicked "Invoke Port-Switching" | OBSERVED cap:1443. INFERRED: the click was held behind the 4 s transmit attempt (it went out 1.3 ms after the Flush) |
| 9 | 39.122 | SendCmd + `10` | next DpConnect attempt (~100 ms after the Flush) | OBSERVED cap:1471 |
| 10 | 43.125 / 43.232 | FlushCmdReq / SendCmd | same 4.1 s cycle, until the capture ends at 46.57 | OBSERVED cap:2545, 2579 |

Result: the KM did **not** switch (cap:1443 got CSW GOOD). GetState stayed 0x00, so no grant ever
came and no 0x800-byte packet was transmitted. OBSERVED.

Re-init (device re-appeared while the callback exists): only `DelaySendSwitchUFP` @0x9cd3 = sleep 10 s,
then `GlSwitchUFP(1)`. Wake from sleep: `PowerOnProcess` @0x9d1e sends the INQUIRY again and
`FlushCmdReq`. Sleep: `SleepProcess` @0x9bce sends DpDisconnect (0xC2) if linked, then drops the device.
OBSERVED.

### Minimal implementer sequence (what ugreen-link phase 2 sends)

1. INQUIRY; check "GENE" and 0x2F == 2; read the role.
2. 400 ms, `F2 06 07 01`; 100 ms, `F2 08 06`.
3. Start GetState polling (1 byte, 20 ms idle / 10 ms busy / 50 ms after a failure).
4. Send KmKey on every link-status change (section 10).
5. Role 'H': DpConnect attempts until linked (7.2). Role 'S': wait for the peer's 0xC1 and answer.
6. On device loss: wait, reopen, step 1, then `F2 06 07 01` after 10 s.

## 6. Link state

### 6.1 Polling loop

`ReceiveCmdProc` @0x182d5: GetState len 1, then: bit7 → grant; bit4 → `ReceiveData` (the
"ownership" event is reset around the read so a switch command does not interleave with it); bits 0..2
change → `LedChanged`. Gap: `RcvCmdInterval` = 10 ms while busy, 20 ms idle, 50 ms after a failure.
OBSERVED.

"Ownership granted" (`OwnershipGrantedEvent`) is a local auto-reset event created signaled
(@0x18142), not a device grant. `GlSwitchUFP` only waits on it; it checks nothing else (no `IsConnected`,
no role, no grant). OBSERVED @0x197db..0x19805.

### 6.2 Status codes (`GlGetHbConnectionStatus` @0x16664)

| Code | Condition | Pipe / UI string | Icon |
|---|---|---|---|
| 0x10 | `ConnectError` bit0 (INQUIRY check failed) | MisMatch | error.png |
| 0x20 | `ConnectError` other bits (bit1 = peer DpConnect had wrong version) | MisMatch | error.png |
| 3 | connected, role 'H' | Connected | connect.png |
| 1 | connected, role 'S' | Connected | connect.png (`setConnectIcon:` maps 1 to the same item as 3) |
| 4 | not connected, `s_cfg+0xC` != 0 and role 'H' (`GetConnectedStatus` @0x8f69 `[3]`) | ForceConnected | (no icon change: `setConnectIcon:` ignores 4) |
| 0 | otherwise | Disconnected | disconnect.png |

OBSERVED (@0x16664, pipe strings, app:0x100004155). The macOS app always sets `s_cfg+0xC = 1`
(`getSetupIni` sets HB byte 0xC = 1, copied by `SetHbConfigOnDefaultValue` @0x166f8), so on the 'H'
side "not linked" shows as **4 ForceConnected**. OBSERVED.

"Connected" becomes true **only** when a 0xC1 packet is received from the peer (`ReceiveData`
@0x192d0 → `SetConnected(1)` @0x193c4). OBSERVED.

### 6.3 Alive and disconnect (`AliveProc` @0x46a0)

| Rule | Value | Evidence |
|---|---|---|
| Master ('H') not connected, no ConnectError, not sleeping | `SendDpConnect` about every 100 ms (in practice one attempt per 4.1 s while the peer is silent, because each attempt waits 4 s for a grant) | OBSERVED @0x4895..0x48b4; cap |
| Master connected and idle ≥ 3 s | send 0xC3 DpAlive | OBSERVED @0x4876, @0x48c8 |
| No traffic for 13 s (either side) | `SetConnected(0)` | OBSERVED @0x47e9 |
| Slave ('S') | sends nothing until it receives 0xC1, then answers with 0xC1 | OBSERVED `RecieveDpConnect` @0x171c8 |
| 0xC3 received while disconnected | answer with 0xC2 (thread `Send_disconnect`) | OBSERVED @0x19081..0x190a1 |
| 3 packets other than 0xC1/0xC2 received while disconnected | `DoDisConnectDevice` | OBSERVED `ReceiveThread` @0xaf7c..0xafc1 |
| Transmit fails (SendCmd no grant) | `SetConnected(0)` + `FlushCmdReq` | OBSERVED @0x18b9d..0x18bc1 |

## 7. Data Link packet layer: transport rules

### 7.1 Common header (16 bytes)

| Off | Size | Field | Meaning | Evidence |
|---|---|---|---|---|
| 0x00 | u32 | Length | bytes moved by this type-0 / type-1 transfer; rounded up to a multiple of 0x800 by the sender | OBSERVED @0x1892a..0x1893d |
| 0x04 | u32 | NextPacketSize | size of the next packet of the same stream (rounded to 0x800); the receiver reads exactly this many bytes next without a new grant; 0 = nothing follows | OBSERVED @0x1893f..0x18956, receiver @0x191ed..0x19210 |
| 0x08 | u32 | StreamId | 0 from a builder = "assign new": `s_u32StreamIndex++` (starts at 1, wraps to 1) | OBSERVED @0x189f6..0x18a1c, data @0x26218 |
| 0x0C | u8 | Type | section 8 | OBSERVED |
| 0x0D | u8 | RespCode | in 0x85 responses; locally the sender stores the peer's response here | OBSERVED @0x19339 |
| 0x0E | u8 | Flags | bit0 = last packet of the stream; bit1 = sequenced stream (0x0F valid, end-of-stream ack expected) | OBSERVED |
| 0x0F | u8 | TxSeq | per-stream sequence 1..255 (0 skipped); set only if bit1, type ≠ 0x84, not a retransmission | OBSERVED @0x18acd..0x18ae6 |
| 0x10.. | | payload | type-specific; data packets (0x88): u32 DataSize at 0x10, data from 0x18 | OBSERVED |

`GlTransmitPacket` overwrites two DpConnect fields itself: [0x10] = `GlGetMaxTransferLength()` = 0x80000,
[0x14] u16 = 0x0300 (only for type 0xC1). OBSERVED @0x18ab9..0x18ac7.

### 7.2 Sending a packet (`GlTransmitPacket` @0x1886d)

1. While disconnected, only 0xC1 and 0xC2 may be sent (`(u8)(type + 0x3F) > 1` → refuse).
   OBSERVED @0x188c1..0x188d1.
2. If the stream is not the currently active stream: `SendCmd(0x10)` (type 3 + data byte 0x10), then wait
   up to 4 s for GetState bit7. No grant → fail (Flush, disconnected). OBSERVED; cap shows the 4 s timeout.
3. If Length ≠ 0x800 and the stream is new, first send a 0x800-byte **0x84 StreamAnnounce** carrying the
   real Length in [0x04] (the receiver's first read is always 0x800). OBSERVED @0x18959..0x189a9.
4. Type 0 CDB with the (rounded) Length, data-out = the packet. OBSERVED @0x18aa5.
5. If [0x04] ≠ 0 and bit0 is clear, the stream stays **active**: its next packet skips steps 2–3 and goes
   straight out as type 0. OBSERVED @0x189cb..0x189da, @0x18c35..0x18c4f.
6. On a type-0 SCSI failure: up to 40 tries; on ProtocolTimeout wait up to 1 s for a 0x85; resend the
   backup on code 0 (or code 1 when the backup is not a 0x88), up to 2 times; else RespCode = 3.
   OBSERVED `GlTransmitPacketEnd` @0x18c9f..0x18de9.
7. A successful 0xC1 / 0xC3 send resets the alive timer; a successful 0xC2 send sets disconnected.
   OBSERVED @0x18e9a..0x18eb9.

Retry wrappers: `GlTransmitPacketWithRetryAndSleep` @0x17007 (3 tries, 200 ms apart, while connected);
`TransmitDataWithResp` @0x16dc5 (3 retries, 1 ms apart, for code 0 or code 1 on non-0x88; else code 3
and `DoDisConnectDevice`). OBSERVED.

### 7.3 Receiving (`ReceiveData` @0x18f6c, `GlReceivePacket` @0x19a83, `ReceiveThread` @0xaf50)

1. GetState bit4 → type 1 read of 0x800 bytes. Then, inside one stream, read [0x04] bytes per packet,
   back to back, until the last packet, [0x04] == 0, an abort or a failed read (@0x18fd0..0x1921a;
   ugreen-link: 12b).
2. While disconnected: 0xC3 → answer 0xC2; anything except 0xC1 → drop. OBSERVED @0x19081..0x190af.
3. 0x50 → own thread `RcvMouseCrossThread` (no sequence check). 0xC3 while connected → alive reset only.
   OBSERVED @0x190c8..0x1912c.
4. Sequence check: bit1 set and `(int8)(seq - expected) < 0` → drop as duplicate. OBSERVED @0x1922f..0x1924c.
5. 0x84 → read [0x04] next. 0x85 → response handling. 0xC1 → MaxPacketSize = min(0x80000, peer [0x10]),
   realloc, `SetConnected(1)`. 0xC2 → `SetConnected(0)`. OBSERVED @0x19286..0x193c4.
6. Packets with flags bit1 and bit0 set (end of a sequenced stream) → automatic **0x85 code 4** ack.
   OBSERVED @0x1914f..0x191d3.
7. Command packets (`type & 0x40`) go to the dispatcher thread (`ReceiveThread`, table @0xb0d0);
   stream packets (0x07, 0x86..0x89) go to the pending `GlReceivePacket` / file-write request with the
   same StreamId. 4 s without a matching request → "Receiver timeout", disconnected. OBSERVED @0x19400..0x194ca.

### 7.4 Sizes

- Minimum and first read: 0x800. Max: 0x80000 after init; negotiated down by the peer's DpConnect [0x10].
  OBSERVED.
- Payload chunks: at most `MaxPacketSize − 0x18` (0x7FFE8) per data packet; Length = chunk + 0x18,
  rounded up to 0x800. OBSERVED (`SendDpClipboard` @0x176df, `MAC_sendFileDataPacket` @0x15e79).

### 7.5 Sequence numbers, acks, response codes

- Tx: per StreamId, starts at 1, advances after each successful sequenced send; the last packet is kept
  as a backup for retransmission. Rx: per StreamId, expected starts at 1. OBSERVED @0x566c..0x588e.
- **0x85 Response** codes (packet [0x0D]):

| Code | Meaning | Evidence |
|---|---|---|
| 0 | resume / resend: the sender re-sends its backup packet | OBSERVED sender @0x18da6; INFERRED "resume" from the receiver's pause logic |
| 1 | skip this file | OBSERVED `RespSkip` @0x16e97, `MAC_skipHandle` @0x15180 |
| 2 | cancel the job | OBSERVED `RespCancel` @0x16e8c |
| 3 | local only: transmit error / device changed | OBSERVED @0x18d81 |
| 4 | end-of-stream ack (automatic) | OBSERVED @0x191bb |

- Flow control (OBSERVED @0x536b..0x54b3, jobpace-findings 1): before every 0x88 read of a file job the
  receiver issues **type 5** `GlAbortTransfer` when more than 0.4 s passed since `CommandStartTime`, its
  writer ring has no free chunk, or its writer failed; marks the stream paused, waits until 15 ring
  chunks are free, and sends 0x85 code 0 before its next read (@0x4cbe). The sender's type 0 fails, it
  waits for the 0x85, resends its backup and then the failed packet; the sequence check drops the
  backup if it was already taken. ugreen-link does the same (12c).

## 8. Packet catalog

All packets are at least 0x800 bytes; unused bytes are zero. "Sender" and "Handler" are framework
functions. Dispatch = `ReceiveThread` jump table @0xb0d0 (0x41..0x44, 0x50..0x53, 0xC1..0xC3; 0x45..0x4F ignored).

### 8.0 Summary

| Type | Name | Sender | Handler | Purpose | Tag |
|---|---|---|---|---|---|
| 0x07 | FileEnd | `MAC_sendFileEndPacket` @0x1592f | `MAC_getFileName` @0x13808, `FileOpSync` | end of a file job | OBSERVED |
| 0x41 | Clipboard | `SendDpClipboard` @0x17631 | `ReceiveDpClipboard` @0x17844 | clipboard header | OBSERVED |
| 0x42 | PasteFiles | `SendDpPasteFiles` @0x17992 | `ReceiveDpPasteFiles` @0x17ada → `SendfilesProcess` @0x132d7 | "send me your copied files" | OBSERVED |
| 0x43 | AbortFiles | `SendDpAbortFiles` @0x17a4b (no callers) | `ReceiveDpAbortFiles` @0x17ac3 | abort flag | OBSERVED |
| 0x44 | SendFiles | `MAC_sendFilesPacket` @0x15853 | `ReceiveDpSendFiles` @0x17aee → `PasteFilesProcess` @0x12bcc | file job header | OBSERVED |
| 0x50 | MouseCross | `SendDpMouseCross` @0x17372 | `RcvMouseCrossThread` @0x17cd2 → `ReceiveDpMouseCross` @0x174ef | cursor leaves this PC | OBSERVED |
| 0x51 | MouseCrossRsp | `SendDpMouseCrossRsp` @0x17463 (no callers) | `ReceiveDpMouseCrossRsp` @0x1761f (no-op) | unused | OBSERVED |
| 0x52 | CtrlAltDel | none in the macOS build | `ReceiveCtrlAltDel` @0x17bde | inject Ctrl+Alt+Del through the bridge HID | OBSERVED handler; INFERRED sender = Windows build |
| 0x53 | ChgOrien | `SendDpChgOrien` @0x16f63 | `ReceiveDpChgOrien` @0x1709a | arrangement / clipboard flag changed | OBSERVED |
| 0x84 | StreamAnnounce | `GlTransmitPacket` @0x18986 | `ReceiveData` @0x19296 | size of the next packet | OBSERVED |
| 0x85 | Response / Ack | `SendRespPacket` @0x4e25, `SendDpResponse` @0x172e2, `ReceiveData` @0x1918a | `ReceiveData` @0x1929d | 7.5 | OBSERVED |
| 0x86 | FileInfo | `MAC_sendFileInfoPacket` @0x15bd1 | `MAC_getFileName` @0x13828 | one file's metadata | OBSERVED |
| 0x87 | FolderInfo | `MAC_sendFolderInfoPacket` @0x15a0e | `MAC_getFileName` @0x13832 | one folder | OBSERVED |
| 0x88 | Data | `SendDpClipboard` @0x17754, `MAC_sendFileDataPacket` @0x15ef4 | clipboard loop / `CopyPacketToRingBuffer` @0x4b97 | payload chunk | OBSERVED |
| 0x89 | (peer pause) | none in the macOS build | `PasteFilesProcess` @0x12de2 | abort + resume | OBSERVED handler |
| 0xC1 | DpConnect | `SendDpConnect` @0x16ea2 | `ReceiveData` @0x192d0 + `RecieveDpConnect` @0x17134 | link up | OBSERVED |
| 0xC2 | DpDisconnect | `SendDpDisconnect` @0x17230 | `ReceiveData` @0x192c5 + `ReceiveDpDisconnect` @0x172ab | link down | OBSERVED |
| 0xC3 | DpAlive | `SendDpAlive` @0x17b17 | `ReceiveData` @0x19122 (alive reset) | keep-alive | OBSERVED |

Every `movb $imm, 0xc(%reg)` type store in the x86 slice was enumerated (16 sites); no other type is
built. OBSERVED.

### 8.1 0xC1 DpConnect

Trigger: role 'H' while not connected (`AliveProc`); role 'S' as the answer to a received 0xC1.

| Off | Size | Field | Value | Evidence |
|---|---|---|---|---|
| 0x00 | u32 | Length | 0x800 | @0x16ed9 |
| 0x04 | u32 | NextPacketSize | 0 | @0x16ed9 (8-byte store) |
| 0x08 | u32 | StreamId | 0 → new id | @0x16ed6 |
| 0x0C | u8 | Type | 0xC1 | @0x16ed0 |
| 0x0E | u8 | Flags | 0x01 | @0x16ee0 |
| 0x10 | u32 | MaxTransferLength | 0x00080000 (written by `GlTransmitPacket`) | @0x18ac4 |
| 0x14 | u16 | Version A | 0x0300 (written by `GlTransmitPacket`) | @0x18ac7 |
| 0x16 | u16 | Version B | 0x0102 | @0x16ee7 |
| 0x18 | u8 | bit0 = clipboard sharing (`s_cfg+4`) | | @0x16ef2..0x16efb |
| 0x19 | u8 | arrangement + 1 (1..4; 1 if out of range) | | @0x16f02..0x16f1a |
| 0x1A | u8 | ConnectType | 2 | @0x16efe |

The version pair is the framework's `GlGetHbVersion` @0x1696b constant 0x01020300 (u16 0x0300 at +8,
u16 0x0102 at +0xA). OBSERVED.

Expected bytes of the macOS app's first DpConnect with default config (arrangement Left = 0,
clipboard on), first 0x20 bytes, rest zero (INFERRED from the code above):

```
00: 00 08 00 00  00 00 00 00  01 00 00 00  C1 00 01 00
10: 00 00 08 00  00 03 02 01  01 01 02 00  00 00 00 00
```

**Capture cross-check:** the reference capture has **no** DpConnect packet: the device never granted a
transmit (GetState stayed 0x00), so only the type-3 request (`F2 0A 03 … 01` + `10`, cap:377) appears.
There is no host name, user name or app version string in the DpConnect layout; the only version fields
are 0x0300 / 0x0102. A capture with the app running on both PCs is needed to confirm the bytes (open
question 1). OBSERVED (absence), INFERRED (layout).

After a successful send the sender queues HID report `00 01 00 00 00 00 00 00` (report ID 0) through
`IssueHidCmd` (@0x16f2d). Purpose UNKNOWN.

Handler (`RecieveDpConnect` @0x17134), OBSERVED:
- requires [0x14] == 0x0300 and [0x16] == 0x0102, else `ConnectError |= 2` (MisMatch), a Slave still
  answers, then disconnected;
- [0x18] bit0 → local clipboard sharing (the peer's setting wins);
- [0x1A] → ConnectType (4 disables image clipboard sends, `GetClipboardData` @0x701f);
- Slave only: arrangement = mirror([0x19] − 1) with table @0x1ba80 = {1, 0, 3, 2} (Left↔Right,
  Top↔Down), then answer with its own 0xC1. So the Master's arrangement wins at connect.

### 8.2 0xC2 DpDisconnect

0x800 bytes, type 0xC2, flags 0x01, no payload (@0x1725e..0x17270). Sent by: quit
(`GlDestroyHostBridgeAp`), sleep (`SleepProcess`), answer to 0xC3 while disconnected, fatal file error on
a Slave. Handler: disconnected; `ReceiveDpDisconnect` gives the cursor back to this PC. OBSERVED.

### 8.3 0xC3 DpAlive

0x800 bytes, type 0xC3, flags 0x01, no payload (@0x17b45..0x17b57). Master sends after ≥ 3 s idle.
Receiver: alive-timer reset only. OBSERVED.

### 8.4 0x85 Response / Ack

| Off | Size | Field | Value |
|---|---|---|---|
| 0x00 | u32 | Length | 0x800 |
| 0x08 | u32 | StreamId | 0 (new id for the response itself) |
| 0x0C | u8 | Type | 0x85 |
| 0x0D | u8 | RespCode | 0..4 (7.5) |
| 0x0E | u8 | Flags | 0x01 |
| 0x10 | u32 | Target StreamId | the stream being answered |

OBSERVED @0x4e76..0x4e99, @0x17319..0x17336, @0x1918a..0x191bb.

### 8.5 0x84 StreamAnnounce

0x800 bytes: [0x04] = Length of the packet that follows, [0x08] = its StreamId, type 0x84, flags |= 2,
no TxSeq. OBSERVED @0x18986..0x1899f.

### 8.6 0x53 ChgOrien

Sent when the arrangement or the clipboard flag changes (`SetHbConfigOnDefaultValue` @0x1670e..0x1678b,
i.e. after the menu items or the pipe `Set…` commands). OBSERVED.

| Off | Size | Field | Value |
|---|---|---|---|
| 0x0C | u8 | Type | 0x53 |
| 0x0E | u8 | Flags | 0x01 |
| 0x10 | u8 | arrangement + 1 | 1..4 |
| 0x11 | u8 | bit0 = clipboard sharing | |

Handler: arrangement = mirror([0x10] − 1) ({1,0,3,2}); clipboard flag = [0x11] bit0; if sharing turned
off, clear the pasteboard. OBSERVED @0x170a4..0x1710a.

### 8.7 0x50 MouseCross

Sent when the cursor leaves this PC at the configured edge (9.3). Retry wrapper, 3 × 200 ms. OBSERVED.

| Off | Size | Field | Value |
|---|---|---|---|
| 0x0C | u8 | Type | 0x50 |
| 0x0E | u8 | Flags | 0x01 |
| 0x10 | u16 | X | entry point on the peer, normalized 0..4095 (3 or 0xFFC on the crossing axis) |
| 0x12 | u16 | Y | same |
| 0x14 | u8 | Drag | 1 = a Finder file drag is in progress (forced 0 unless `s_cfg+0xE` and file transfer enabled) |

OBSERVED @0x173c9..0x17406. Handler (own thread): optional boundary strip, ping-pong guard (meant as 100–300 ms if this PC
crossed less than 300 ms ago, but the sleeps are `usleep(300/200/100)`, i.e. **microseconds**
@0x17587..0x175ab, so in practice there is none), this PC becomes the cursor owner, stores the entry point,
then sends all-keys-up / all-buttons-up HID reports through its own bridge to the PC that just lost
control. OBSERVED @0x174ef..0x1760a. There is no acknowledgement (0x51 is never sent). OBSERVED.

### 8.8 0x52 CtrlAltDel

No sender in the macOS build. Handler `ReceiveCtrlAltDel` @0x17bde queues six 8-byte keyboard reports
through `IssueHidCmd`, 10 ms apart (bypasses the forwarding gate), so they reach the **other** PC through
the bridge keyboard. Payload of the 0x52 packet is ignored. OBSERVED.

| # | Report | Meaning |
|---|---|---|
| 1 | `02 01 E0 00 00 00 00 00` | LCtrl down |
| 2 | `02 05 E2 00 00 00 00 00` | + LAlt |
| 3 | `02 05 4C 00 00 00 00 00` | + Delete |
| 4 | `02 05 00 00 00 00 00 00` | Delete up |
| 5 | `02 05 04 00 00 00 00 00` | as coded: Ctrl+Alt+'A' (usage 0x04); INFERRED slip for `02 04 00…` |
| 6 | `02 00 00 00 00 00 00 00` | all up |

INFERRED purpose: a Windows peer cannot synthesize the Secure Attention Sequence in software, so it asks
this PC to type it through the bridge's hardware keyboard. ugreen-link should send a clean sequence
(skip report 5) when it implements the receiver, and may send 0x52 to a Windows peer (open question).

ugreen-link (phase 3d) implements the receiver with a clean sequence that fits the HID rule:
`02 01 00`, `02 05 00`, `02 05 4C`, `02 05 00`, `02 00 00`, 10 ms apart, between the reports of a
mouse stream; one sequence at a time (a 0x52 during one is dropped); a failed report is followed by
the all-up release. It does not send 0x52.

### 8.9 0x41 Clipboard (+ 0x88 data)

Trigger: `PollPasteboard` @0xeb3b sees the pasteboard change count grow (polled about every 200 ms), and
clipboard sharing is on, the link is Connected, and this PC owns the cursor. Priority: file URLs, then
string, then TIFF/PNG image (unless ConnectType 4). OBSERVED @0x6fb1..0x702d.

Header packet:

| Off | Size | Field | Value |
|---|---|---|---|
| 0x00 | u32 | Length | 0x800 |
| 0x04 | u32 | NextPacketSize | format 1: 0; else min(Max − 0x18, size) + 0x18, rounded |
| 0x08 | u32 | StreamId | new |
| 0x0C | u8 | Type | 0x41 |
| 0x0E | u8 | Flags | format 1: 0x01; else 0x02 |
| 0x0F | u8 | TxSeq | 1 (format ≠ 1) |
| 0x10 | u64 | TotalSize | format 1: 0; else payload size |
| 0x18 | u8 | Format | 1, 2 or 7 |

Formats:

| Format | Payload | Sent by macOS | Applied on receive |
|---|---|---|---|
| 1 | none: "I have files on my clipboard" (paths stay local) | `SendClipboardDataWithFiles` @0x662c | receiver puts a placeholder file `sharelink.txt` URL on its pasteboard (`CopyFileUrlToPasteboard`) |
| 2 | BMP without the 14-byte BITMAPFILEHEADER (DIB) | `SendClipboardDataWithImage` @0x6a62 | header rebuilt, converted to PNG |
| 5 | any image file bytes | no (receive only) | converted to PNG |
| 7 | UTF-16LE text + 2-byte NUL | `SendClipboardDataWithString` @0x691c | NUL stripped, set as string |

Data packets (type 0x88), same StreamId: [0x10] u32 DataSize, data at 0x18, flags 0x02, last one 0x03,
[0x04] = next chunk + 0x18 or 0. OBSERVED @0x17754..0x177f2.
The receiver's `SetClipboard` @0x70de does nothing unless its own sharing flag is on, and records the
change count so it does not echo the item back. OBSERVED @0x7117, @0x7535.

### 8.10 0x42 PasteFiles, 0x43 AbortFiles

0x42: 0x800 bytes, flags 0x01, [0x10] u8 = drag (0 = clipboard paste, 1 = drag-and-drop). Sent when
the placeholder file is pasted in Finder (FSEvents `fileCreateCallback` @0x7bf8 → `SendPasteFileCmd`
@0x65f2: sleep 1 s, delete placeholder, send) or on a drop into the transparent drag window
(`OSXDragView`, `SendDraggedPasteFileCmd` @0xab5e). Not sent if a job is running. Handler: start
sending files (8.11). OBSERVED.

0x43: 0x800 bytes, flags 0x01, no payload. Sender has no callers; handler sets the abort flag.
OBSERVED. Cancel in practice uses 0x85 code 2.

### 8.11 File job: 0x44, 0x87, 0x86, 0x88, 0x07

Sent by the PC that owns the files, all in one stream S (the id assigned to the 0x44):
`0x44 → (0x87 | 0x86 + 0x88…)* → 0x07`. OBSERVED `SendfilesProcess` @0x13367..0x135a4.

0x44 SendFiles (`MAC_sendFilesPacket` @0x15853):

| Off | Size | Field |
|---|---|---|
| 0x04 | u32 | 0x800 (next packet) |
| 0x0E | u8 | flags 0x02 |
| 0x10 | u64 | total bytes of all files |
| 0x18 | u32 | number of files (folders not counted; files-re 2.1) |
| 0x1C | u16 | name prefix to skip, UTF-16 units (1 = the leading `\`) |

0x87 FolderInfo / 0x86 FileInfo:

| Off | Size | 0x87 FolderInfo | 0x86 FileInfo |
|---|---|---|---|
| 0x04 | u32 | 0x800 | min(Max − 0x18, size) + 0x18 |
| 0x0E | u8 | 0x02 (+0x01 if canceled) | same |
| 0x10 | u64 | 0 | file size |
| 0x18 | u64 | 0 | FILETIME of creation time |
| 0x20 | u64 | 0 | FILETIME of access time |
| 0x28 | u64 | 0 | FILETIME of st_ctime (status change; INFERRED bug, should be mtime) |
| 0x30 | u32 | 0 | attributes 0x20 (ARCHIVE) |
| 0x34 | u32 | name length, UTF-16 units | same |
| 0x38 | n | `\relpath\` in UTF-16LE (leading and trailing `\`, files-re 2.2), no terminator | `\relpath` in UTF-16LE (leading `\`) |

FILETIME = seconds × 10⁷ + 116444736000000000 (seconds only). OBSERVED @0x15c64..0x15cad.

0x88 file data: as in 8.9; after the last chunk [0x04] = 0x800 (the 0x07 follows). Zero-size files send
0x86 only. OBSERVED.

0x07 FileEnd: flags 0x03, [0x10] u8 status (0 OK, 2 read error). The receiver answers with 0x85 code 4.
OBSERVED @0x15978..0x15995.

Receiver (`PasteFilesProcess` @0x12bcc), OBSERVED unless noted:
- free-space check against the total; not enough → type 5 + 0x85 code 2, "Not enough space on disk to copy";
- names: UTF-16LE → UTF-8, `\` → `/`, joined under the target directory;
- duplicate policy is **local** (`s_cfg+8`, never on the wire): 0 Ignore = skip existing files,
  1 Overwrite = truncate (INFERRED, not traced past @0x13fc0), 2 Rename = `name(0001)` … `name(9999)`;
- a file ≥ 4 GiB on a target flagged by `GetFileSystemInfo` is refused (INFERRED FAT32 from the handler
  name `MAC_fat32SizeErrorHandle`);
- the bridge device id must not change during the job.

### 8.12 0x89 and flow control

0x89 (sent only by another build): the receiver issues type 5, waits 1 s, sends 0x85 code 0.
OBSERVED @0x12de2..0x12e0e. Receiver throttling: see 7.5 and 12c. ugreen-link does not act on a
received 0x89 (dropped).

## 9. HID injection and mouse crossing

### 9.1 Report formats (8 bytes, byte 0 = report ID)

Mouse (report ID 1, relative): `[01, buttons, wheel, dX, dY, 0, 0, 0]`. Buttons: 0x01 left, 0x02 right,
0x04 other, as a single value (not ORed). dX/dY/wheel are int8, truncated without clamping by the Mac app
(ugreen-link must clamp to ±127 and split larger moves). OBSERVED `MyCGEventCallback` @0xf926..0xf9df,
`SlaveMouseButtonCommand` @0x10760; arm64 @0xdfd8 same layout.

Keyboard (report ID 2, boot layout, one key slot): `[02, modifiers, usage, 0, 0, 0, 0, 0]`; key-up =
`[02, modifiers, 00, …]`. Modifier bits: 01 LCtrl, 02 LShift, 04 LAlt, 08 LGUI, 10 RCtrl, 20 RShift,
40 RAlt, 80 RGUI. OBSERVED `SendKeyboardCommand` @0x10b57. macOS keycode → HID usage table
`KeyCodeTable` @0x1b6e0 (108 × 8 bytes); it maps Right Ctrl to 0x10 and Right Option to 0x40, which are
modifier bits, not usages (INFERRED bug: the peer sees Ctrl+M and Alt+F7). The bridge descriptor has 6 key
slots with logical max 0x65, so E0..E7 in a slot are ignored by the receiving OS: send modifiers in the
modifier byte only. OBSERVED values; descriptor OBSERVED.

Other: `00 01 00 00 00 00 00 00` after DpConnect (report ID 0, purpose UNKNOWN).

### 9.2 Delivery

Reports go into an 8-slot ring with 7 usable slots; when it is full the newest report is dropped
(`AddHidCmd` @0x17f2d). After each report the sender sleeps 1 ms; the poll loop skips its wait while
reports are pending (@0x18501); `HidCmdProc` @0x17d34 sends them only while the
cursor is on the other PC (`s_mousePos == 3`) and flushes the ring otherwise. `IssueHidCmd` @0x8e07
offers each report to the next type 0/1/4 command for 10 ms (piggyback, 3.4), else sends it alone as
type 2. OBSERVED. INFERRED: the firmware presents type-2 / piggybacked reports on the **other** PC's
HID interface (that is how the peer's input reaches this PC's interface 1). Hardware (phase 2 test d and the 20:43
re-test): it needs no session, and it works from either role (H and S).

### 9.3 Crossing state machine (macOS reference)

1. Both PCs start as cursor owner (`bIsMaster = 1`, data @0x260e8). A CGEventTap sees every event
   (`MyCGEventCallback` @0xf7ef). OBSERVED.
2. Edge detection (`checkMouseState` @0xfd98), owner only, while linked: the cursor must sit on the exit
   edge for 20 consecutive move events (the crossing happens on the 21st; edge resistance; skipped in pipe debug mode or while dragging),
   ≥ 1 s after the last crossing attempt and ≥ 0.3 s after becoming owner (@0xff17, @0xfe31). While
   linked, `ReleaseALLKey` (117 local key-ups) runs on every edge event. Exit edge by arrangement (`s_cfg[0]`): 0 Left → right edge, 1 Right →
   left edge, 2 Top → bottom edge, 3 Down → top edge. OBSERVED @0xe6fb. INFERRED: the value says where
   *this* PC sits relative to the other.
3. Cross: release local keys, send 0x50 with the entry point normalized to 0..4095 (crossing axis 3 or
   0xFFC), then hide and park the local cursor, `s_mousePos = 3`. OBSERVED @0x10500..0x105cd.
4. While `s_mousePos == 3`, local input is swallowed and forwarded as HID reports (9.1). The peer's OS
   sees a normal USB mouse and keyboard. Mouse: CGEvent integer deltas (already accelerated), one
   button value (button number ≥ 2 → 4), any button-up sends `01 00…`, vertical wheel only. Keyboard: one key
   slot, key-up always sends usage 0. `SlaveMouseMoveCommand` @0xe626 is dead code (its only caller
   `SendMousePosition` @0xc4f1 has no callers). OBSERVED.
5. Return: the peer's own edge detection sends 0x50 back; this PC becomes owner, warps the cursor to the
   entry point, stops forwarding. Escapes: the hard-coded hotkey **Left Shift + Left Option** (hotkey
   index 0 of the table @0x10d0c: 0 LShift+LOption, 1 RShift+ROption, 2 both Shifts, 3 both Cmds, 4 both
   Options; `GlSetHotKey` never called; the cursor goes to the center of the main display and no packet is
   sent), peer 0xC2, 13 s alive timeout, transmit/receive failures, device removal, sleep, quit. Only the
   hotkey and a received 0x50 send the release reports (`01 00…` if a button was held, `02 00…`); 0xC2,
   timeouts and device loss send none. OBSERVED.
6. ForceConnected (no peer app, role 'H', `s_cfg+0xC = 1`): at the edge `GlCursorJumpToOtherPC` @0x16d47
   starts forwarding **without any packet**; only the hotkey, device removal, sleep or quit return. OBSERVED. This is a pure
   "KVM over the bridge" mode and needs no software on the other PC (OBSERVED on hardware: injection works
   without a daemon on the other PC, from either role).

Boundary strip: a 5-pixel window at the exit edge (`GetBoundaryRect` @0xe824, `BoundaryWindowController`),
shown only if `s_cfg+0x99` is set; the macOS app sets it to 0, so it is never shown. OBSERVED.

### 9.4 Keyboard LED sync

GetState bits 0..2 → `LedChanged` @0xb1b1 → if bit3 or the cursor is on the peer: Caps Lock state of this
Mac follows bit1 (debounced, 500 ms re-apply for 1 s). OBSERVED.

## 10. KM switching hotkey (type 8)

Chain: `app:SetKmkey(key, enable)` app:0x100003c20 → `GlSetKmKey(index)` @0x16b2c → `GlSwitchKmKey(mod, 0,
key)` → type 8, payload `[mod, 0, key, 0×8]`. Gate `s_cfg+0xF` (data value 1; only writer
`GlSetHbExtConfig`, never called on macOS, so always open). OBSERVED.

| Index | UI name | Payload | Tag |
|---|---|---|---|
| 0 | L_CTRL | `01 00 00 …` | OBSERVED |
| 1 | L_SHIFT (default) | `02 00 00 …` | OBSERVED; cap:363 |
| 2 | L_ALT | `04 00 00 …` | OBSERVED |
| 4 | R_CTRL | `10 00 00 …` | OBSERVED |
| 5 | R_SHIFT | `20 00 00 …` | OBSERVED |
| 6 | R_ALT | `40 00 00 …` | OBSERVED |
| 3, 7 | L_GUI, R_GUI (not in UI) | `08…`, `80…` | OBSERVED, not offered |
| 8 | none | nothing sent | OBSERVED |
| 9..27 | CapsLock 0x39, Insert 0x49, F1..F12 0x3A..0x45, Home 0x4A, PgUp 0x4B, Delete 0x4C, End 0x4D, PgDn 0x4E (not in UI) | `00 00 <usage> …` | OBSERVED, not offered |

When the app sends it: on every link-status change (`checkStatus` app:0x1000042d5, enable = status 3),
when the settings window opens (`HwSwitchingKey:` app:0x10000541e), and on combo-box change
(`ChangeKmkey:` app:0x100003a9a). `SetKmkey` skips the send if neither key nor enable changed; the enable
flag is not part of the payload. OBSERVED. Firmware persistence and tap style (single / double press):
UNKNOWN.

## 11. Configuration and local IPC (reference)

`HB_CONFIG_STRU` (16 bytes, by value) → `SetHbConfigOnDefaultValue` @0x166f8. OBSERVED.

| HB off | Meaning | Framework field | macOS app value |
|---|---|---|---|
| 0x0 u32 | arrangement 0 Left, 1 Right, 2 Top, 3 Down | `s_cfg+0x0` | ini `BoundaryMode` |
| 0x4 u8 | clipboard sharing | `s_cfg+0x4` | ini `ClipboardMode` |
| 0x8 u32 | duplicate policy 0 Ignore, 1 Overwrite, 2 Rename | `s_cfg+0x8` | ini `FileMode` |
| 0xC u8 | ForceConnected enable | `s_cfg+0xC` | 1 |
| 0xD u8 | file transfer enable | `s_cfg+0x98` | 1 |
| 0xE u8 | boundary strip enable | `s_cfg+0x99` | 0 |
| 0xF u8 | ignored | — | 0 |

A change of arrangement or clipboard flag sends 0x53 (8.6).

Local FIFO control (not a USB protocol; ugreen-link replaces it with its unix socket): requests on
`/tmp/PIPE_HOSTBRIDGE_CTOS`, replies on `/tmp/PIPE_HOSTBRIDGE_STOC`, ASCII `Cmd` or `Cmd=Value`, replies
without terminator. Commands: `GetConnectState`, `GetRole`, `GetDirection`, `GetMouseInScreen`,
`GetClipboardShare`, `GetFileCopyConfig`, `GetFileTransferState`, `SwitchUFP`, `ExitApp`,
`SetDirection=Left|Right|Top|Down`, `SetClipboardShare=True|False`,
`SetFileCopyConfig=FileCopyIgnore|FileCopyOverwrite|FileCopyRename`, `SetButtonKeyUpOnMouseCross=…`.
A connected client turns on debug mode (no edge resistance). OBSERVED `MacPipeListener::ReceiveData`
@0x7ea8, `MacPipeComm::InitialServer` @0xcfc2.

## 12. Corrections to earlier notes

1. GetState low 3 bits are keyboard LED state, not connection state.
2. "Ownership granted" is a local lock, not a device grant.
3. KmKey index 8 sends nothing.
4. GetState is always read with length 1.
5. The startup also sends the vendor INQUIRY and FlushCmdReq; the first KmKey goes out before
   `SwitchUFP(1)` (cap:363) because the status changes to ForceConnected as soon as the device is found.
6. The packet header has more fields than first noted: NextPacketSize (0x04), RespCode (0x0D), TxSeq (0x0F),
   flags bit1. Stream-level types 0x07 and 0x84..0x89 exist.
7. 0x50 and 0xC3 are handled inside `ReceiveData`; their dispatch-table entries are unreachable.
8. While no peer answers, DpConnect is attempted once per ~4.1 s (4 s grant timeout + Flush + 100 ms),
   not every 100 ms.
9. Type 9 is never sent by the macOS build.

## 12a. Phase 3a (implemented)

- 0x53 ChgOrien is sent on a local arrangement or clipboard change while linked and applied when
  received (8.6), in the exact shape of `SendDpChgOrien` @0x16f63.
- Every received packet with flags bits 0 and 1 set is answered with a 0x85 code 4 for its
  StreamId (7.3 step 6, @0x19154..0x191d3).
- The retry wrapper `GlTransmitPacketWithRetryAndSleep` @0x17007 retries only while connected;
  a transmit without a grant disconnects (7.2), so a failed 0x50 / 0x53 is not retried (the app
  behaves the same after its first failure). The data-stream resend path (`GlTransmitPacketEnd`,
  0x85 codes 0..3) comes with the clipboard and file streams.

## 12b. Streams after the filetest-1 wedge (implemented)

A 200 MB job between two Linux PCs wedged the bridge firmware (replug needed). Evidence and
ranking: jobpace-findings (`/var/tmp/jobpace-findings.md`, section 6). What changed:

- **Receiving a stream (7.3).** Every new read starts at 0x800 (@0x18fd0). Inside a stream the
  next read is exactly [0x04] until the last packet, [0x04] == 0, or a failed read (@0x1906e); a
  failed read ends the stream (the next read is 0x800 again, no announced length carried over).
  `receive` may leave the loop after `rx_rounds` (64) packets, but the very next session step
  reads on at the announced length without a GetState in between (INFERRED: GetState bit 4 did
  not show the stream's next packet for 5.5 s in filetest-1). While a peer stream is mid-way the
  session issues no SendCmd and no type 0 of its own (0xC3, 0x50, acks, clipboard, 0x42, job
  packets): INFERRED from filetest-1, the receiver's 0xC3 SendCmd made the bridge fail the
  sender's pending type 0 25 ms earlier. HID reports (type 2) still go. The end of the stream
  stamps the alive time with the clock, not with the loop's start time. Cancelling or refusing
  a job mid-stream sends the type 5 first (`GlAbortTransfer` sets TransferAbort; `ReceiveData`
  leaves the stream, @0x18fea), the 0x85 code 2 after the stream ended.
- **RxSeq (7.3 step 4).** Per received job stream: expected starts at 1; (int8)(TxSeq − expected)
  < 0 is a duplicate, dropped, its [0x04] still followed (@0x1922f..0x1924c); delivered:
  expected = TxSeq + 1 (255 → 1). A gap cancels the job (ours; the app accepts gaps).
- **Sending (7.2 step 6).** No resend without an 0x85 (`GlTransmitPacketEnd` @0x18ca8..0x18d61):
  a failed type 0 (or its 0x84) makes the stream inactive and waits up to 40 × 1 s. On code 0 (or
  code 1 when the backup is not a 0x88, @0x18d87): the backup (the last packet that went out,
  `BackupPacketAndIncreaseTxSeqByStreamId` @0x573e) goes again as it was (TxSeq kept, a new
  grant, an 0x84 first when longer than 0x800), up to 3 tries; 1 ms later the failed packet on
  the stream the backup opened (`TransmitDataWithResp` @0x16e48); a packet not taken 3 times ends
  the job. A code 0 while nothing failed resends the backup only (@0x195b6). Code 1 on a 0x88 and
  codes 2..4 are unchanged.
- **Bulk-Only Reset Recovery** (transport): at most one per 10 s per device, none after a reset
  that failed until a command passes again; skipped ones return the command's own error and are
  counted (`resets_skipped`). filetest-1 had two resets per 8.5 s cycle on both PCs after the
  wedge; the app never resets the bridge itself (jobpace-findings 5).
- Receiver pacing: 12c.

## 12c. Receiver pacing (implemented; user decision R5 (a))

The app receiver's pacing, app-exact
(`GlReceiveAndWriteFile` @0x536b..0x54b3; jobpace-findings 1). On by default,
`[ugreen-link] ReceiverPacing=0` turns it off (`Timing.pace_ms` = 400, 0 = off).

- **CommandStartTime** (`s_tvCommandStart` @0x11108): set to now by every command packet received
  (type & 0x40, @0x19405; not 0x50 and 0xC3, handled before at @0x190c8..0x1912c, and not a
  duplicate, dropped at @0x1922f) and, while unset, by the first 0x86..0x88 taken
  (@0x193c9 -> @0x19582..0x195ac). Unset at each pause (`ClearCmmandStartTime` @0x54ae).
- **The check** runs before each read whose packet is the job's next **0x88** (the app runs it
  before every `ReceiveFileData`; here: the last 0x86 announced data and not all of it came yet):
  more than 400 ms since CommandStartTime (`setg` on whole seconds, `cmpl $0x61a81` on the
  microseconds). Or the writer thread's ring has fewer than 3 of its 8 slots free (the app: no free
  chunk in its ring after one 10 ms retry, @0x53e8; docs/files.md "Throttling"). A writer error
  ends the job instead.
- **The pause:** type 5 (it ends the stream: the only thing of ours sent while a peer stream is
  mid-way); the wait until the writer's ring is half free (the app waits for 15 free chunks; the
  10 ms on StreamPausedEvent is empty here); then the
  0x85 code 0 (target = the job's StreamId, no TxSeq; 8.4) with a SendCmd and grant once the
  stream has ended. Other packets of ours waiting (0x50, acks, clipboard, 0x53) go first in the
  pause. A failed type 5 is a job error with no 0x85 (@0x5539). A cancel during a pause sends only
  the 0x85 code 2 (`GlAbortTransfer` returns without sending while TransferStop is set, @0x196d9).
  A cancel or refusal of **another** stream during a pause holds its code 2 until the pause's code
  0 has gone out. If that stream is mid-way, its type 5 goes out at once and ends it: this differs
  from the app (INFERRED: its `GlAbortTransfer` returns early at TransferStop and its receive
  thread reads the stream on), but we transmit nothing while a peer stream is mid-way, so following
  it would hold the code 0 for as long as it streams, and leaving it unread would leave a long
  packet in the bridge for an 0x800 read (the filetest-1 wedge). Gate P3 r9 G9-P1. When the paused
  job is then canceled too, both code 2 go out, the older first (G9-P2).
- **The gate** allows the 0x85 code 0 only in that shape and only right after our own type 5 that
  passed, one per type 5 (docs/safety.md "Receiver pacing: 0x85 code 0").
- **The sender** (ours or the app's) resends its backup (dropped by TxSeq if it was taken, taken if
  the type 5 dropped it in the bridge) and then the failed packet (12b, S2).
- Simulator (src/bridge_sim.zig, tests "R5 ..."): a 300-packet job of 3.3 s pauses 7 times, 440 to
  450 ms apart, and arrives byte-exact; each pause: type 5, 10 ms later the 0x85 code 0, then the
  sender's backup (a duplicate) and the failed packet.

## 12d. The bridge simulator's firmware model (`bridge_sim`)

The tests run two sessions against `bridge_sim.Bridge`, a model of the bridge. The firmware is a
black box; the model's assumptions and where each one comes from:

| Assumption (code name) | Evidence |
|---|---|
| INQUIRY returns the captured 55 bytes with role 'H' on the KM owner, 'S' on the other side; the bulk-in endpoint stalls after them (`Side.in_stall`) | OBSERVED on hardware (journey step 12), cap:351 |
| GetState bit 7 (grant) comes once SendCmd(0x10) is pending and the other side polled GetState within `peer_active_ms` (`grant_needs_peer`) | INFERRED from the one-sided capture, where no grant ever came |
| A type 0 with a grant moves the packet into the other side's inbox; bit 4 is set while the inbox is not empty; a type 0 without a grant fails (CSW 1); FlushCmdReq drops request and grant | INFERRED (section 7) |
| The bridge holds a type 0 until it is read, so a full inbox makes the sender's type 0 fail (`full_fails`, `inbox_limit`). `inbox_depth` (32) is deep enough that a sender running ahead of a reader that polls every 20 ms before a stream starts does not fill it: with no resends of our own a full inbox would end a job | INFERRED |
| A granted stream packet with [0x04] != 0 and no last flag keeps the stream open; its next packets go without SendCmd and grant (`Side.stream_open`) | `GlTransmitPacket` @0x189cb |
| A type 1 mid-way through the peer's open stream waits for the next packet (`Bridge.pump`, `read_wait_ms`): the real bridge holds the read, and the app reads a stream back to back without GetState (`ReceiveData` runs inside `ReceiveCmdProc`, @0x18fd0..0x1921a; `Side.mid_chain_polls`) | INFERRED (filetest-1 wedge; jobpace-findings 0 and 6) |
| A type 1 of another length than the waiting packet fails (CSW 1) and the packet stays (`Side.wrong_len_reads`) | filetest-1 at 48.657 s: the wedge's 0x80000 read against an 0x800 0x84 |
| A type 0 that is not taken (the peer's type 5 or SendCmd cut it, the peer's inbox is full, or a test asked for it with `fail_type0`) ends the stream and uses up the grant (`Bridge.execute`: `stream_open` and `granted` cleared) | INFERRED from the app's sender: a failed type 0 makes its stream inactive, and a resend asks for a new grant (`GlTransmitPacketEnd` @0x18ca8..0x18d61, section 7) |
| A SendCmd from a side mid-way through the peer's stream fails the peer's next type 0 (`Side.mid_chain_send_cmds`, `cut_next`) | filetest-1: the receiver's 0xC3 SendCmd, the sender's packet 65 failed |
| A type 5 makes the peer's next type 0 fail and drops the stream's packets still waiting (`Side.abort_next`); a type 5 is the one thing a receiver sends mid-way through a stream, and it ends the stream (`Side.aborts`) | `GlAbortTransfer` @0x19689, @0x1977c..0x1979b; how the bridge does it is not known (files-re UNKNOWN a) |
| Optionally GetState bit 4 does not show a stream's next packet (`hide_chain_bit4`, off by default) | INFERRED from filetest-1: nothing was read for 5.5 s after the receiver left the stream (jobpace-findings 6 #1) |
| SendCmd can fail with CSW 1 while the peer transmits (`fail_send_cmd_csw`) | filetest-1 (CommandFailed) |
| SwitchUFP(0x80) moves the KM only once packets went both ways since the last enumeration (`switch_needs_link`); then both sides disappear and come back after `reenum_ms` with swapped roles | the open question of phase 2 (section 13, question 3) |
| A piggybacked report is presented on the other PC like a type-2 one, at the CBW, whatever the command's result (`Cmd.piggyback`); the model records reports on the sending side only | INFERRED (9.2) |

**Wire time.** With `link_bytes_per_ms` set, the data stage of a type 0 takes its length x
`wire_scale` / `link_bytes_per_ms` ms: the sender's packet crossing the link. A read of a packet
already in the bridge is free: both hosts run on one clock, one after the other, so charging the
bytes on both ends would count the same transfer twice. A read whose packet is not there yet waits
for the sender (`pump`), and so for its wire time. The model's packets are smaller than the real
0x80000 (`big_max`), and `wire_scale` stands for the difference.

**Harness.** `Harness.restep_mid_chain` steps a host that left its read loop mid-way through a
peer stream again at once, before the other host, as a daemon's loop does: in reality the other
PC runs at the same time, and its packet is what the read waits for. `restep_max` bounds those
steps against a loop. Long runs keep the latest 128 packet types (`Side.sent_types`).

**Memory.** `Side.in_data` is sized for the reads the tests make, not for 0x80000, so a `Bridge`
stays small enough to live on a test stack; packets up to `big_max` go to a heap `BigStore`. The
`Harness` keeps its `Bridge` on the heap, and `Bridge` code takes a side through a pointer:
`self.sides[side].x` with a runtime index, or `h.bridge.x` on an embedded bridge, copies the whole
structure (hundreds of KiB) to the stack in a Debug build, once per use.

## 13. Open questions

For phase 2 (session):
1. Real DpConnect bytes: capture both PCs running the app (or ugreen-link on one side) to confirm 8.1,
   including what the device does with a granted type-0 transfer.
2. What makes the device grant a transmit (GetState bit7)? INFERRED: a pending SendCmd on the other side
   of the bridge, or the other host's software being present. With only one side running, it never came.
3. Does `SwitchUFP(0x80)` work once both sides are linked? (The reason ugreen-link exists.)
4. Meaning of `SwitchUFP(0x01)` and of GetState bytes 1..7; firmware persistence of the KM hotkey.
5. INQUIRY bytes 0x2C, 0x30, 0x33..0x46 and the bytes the device does not send (0x37..0x47).

For mouse crossing (phase 3b):
6. Answered: type-2 reports reach the other PC without a session, from either role.
7. Answered by the interface-1 report descriptor: mouse = 5 button bits, wheel, X, Y (no horizontal wheel);
   keyboard = modifiers + 6 key slots, logical max 0x65, no reserved byte. Open: the rate limit (round trip).
8. GetState bit 3.
9. Whether a Windows peer sends 0x52, 0x89, 0x51 or clipboard format 5, and with what payloads.
