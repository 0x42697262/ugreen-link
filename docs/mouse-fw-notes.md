# Mouse / keyboard crossing: reverse-engineering findings (macOS Host_bridge_Framework, x86_64)

Source: `~/ugreen-re/artifacts/fw.asm` (llvm-objdump of the x86_64 slice of `Host_bridge_Framework`).
Constants and data were read from the binary with a small Mach-O reader during the RE pass for
`docs/mouse-crossing.md`.

Tags: **OBSERVED** = read in code. **INFERRED** = deduced, with the reason given. **UNKNOWN** = not determined.

Key globals (OBSERVED from the symbol table):

| Address | Name | Meaning |
|---|---|---|
| 0x260e8 | `bIsMaster` | 1 = this PC owns its cursor (data init 1) |
| `s_mousePos` | | 0 = home; 1 = returning by hotkey or resume; 2 = arrived by 0x50; 3 = forwarding to the peer |
| 0x260f0 | `s_cfg` | +0 arrangement; +4 clipboard; +0xC ForceConnected; +0xE ext bit (data default 1); +0x10 hotkey index; +0x18/+0x20 minX/maxX; +0x28/+0x30 minY/maxY; +0x48/+0x50 width/height (union of all displays, `MonitorInfo` @0xd854); +0x98 file transfer; +0x99 boundary strip |
| 0x26190 | `s_bButtonKeyUpOnMosueCross` | data init **1** |
| `monitorStruct` | 0x105 bytes | +0 u32 current forwarded button value (0/1/2/4); +4 u8 HID modifier byte; +5+usage = per-usage "down" flags (write-only) |
| `s_extModule` | function table | +0x10 `OutOfMonitorForDefault` @0xe6fb; +0x18 `SetPositonForOutOfMonitorForDefault` @0xe778; +0x20 `CursorGoToSideForDefault` @0xde1d; +0x40 `GetBoundaryRect` @0xe824 (`InitExtModule` @0x12a20) |

---

## 1. Pacing and delivery

### Ring (`AddHidCmd` @0x17f2d, `RunHidCmd` @0x17eae)
- **8 slots × 8 bytes** (`mHidBuf`), indexes `mHidCmdFirst` / `mHidCmdEnd` wrap at 7 (`cmp $7; cmovl`). Full
  when `(End+1)%8 == First`, so the **usable capacity is 7**. OBSERVED @0x17f46..0x17f65.
- **Full ring: the new report is dropped** (newest lost). The function logs "AddHidCmd Failed" and returns false.
  It does not block or overwrite. OBSERVED @0x17f67..0x17f86.
- **No coalescing.** Each tap event that produces a report is one ring entry, and moves are never merged.
  OBSERVED: `AddHidCmd` copies 8 bytes blindly; the callers have no merge logic.
- `RunHidCmd` pops **one** entry and calls `IssueHidCmd(buf, 8)`. OBSERVED @0x17ee5..0x17f17.

### Consumer thread (`HidCmdProc` @0x17d34)
Loop, OBSERVED:
1. If `bIsReleaseAllMouseButton`: flush the ring (First=End=0), `ReleaseSlaveMouseButton` (adds
   `01 00 00 00 00 00 00 00` **only if** `monitorStruct[0] != 0`, then sets it to 0, @0xe590), `RunHidCmd`, clear the
   flag, then **usleep(10000) + usleep(1000)**. @0x17d82..0x17e03
2. Else if `bIsReleaseAllKeyboardButton`: flush the ring, `ReleaseOtherSideKey` (always adds
   `02 00 00 00 00 00 00 00`, @0xe5e5), `RunHidCmd`, clear the flag, then sleep 10 ms + 1 ms. @0x17dbc..0x17e03
3. Else if `s_mousePos == 3`: `RunHidCmd` (one report), then **usleep(1000)**. @0x17e16..0x17e25
4. Else: **flush the ring**, usleep(1000). @0x17e27..0x17e45

So the only pacing is a 1 ms sleep after each report, plus the latency of `IssueHidCmd`. There is no other rate
limit. OBSERVED. The release reports are sent no matter what `s_mousePos` is. OBSERVED.

### `IssueHidCmd` @0x8e07 (the 10 ms piggyback offer)
- Bails out (report lost) if `!IsHbDevAlive()`. OBSERVED @0x8e37.
- Appends a request {len, buf, event} to `RequestList+0x18`, then **signals `HidRequestEvent`** (wakes the poll
  loop) and waits **10 ms** on the request's event. OBSERVED @0x8e87..0x8eb8.
- Signaled (wait returns 1) means it was piggybacked and the call is done. On timeout: `ReqListRem`. If the
  removal succeeds, the report is sent **alone as type 2** (`F2 cs 02 00 00 00 00 08` + 8 bytes data-out).
  OBSERVED @0x8ec2..0x8f01. If the removal fails (a CDB already took it), it waits up to **1000 ms** for that CDB.
  OBSERVED @0x8f0b..0x8f1f.
- Piggyback (`GlIssueScsiCommand` @0x8d09..0x8d74): for types 0, 1 and 4 it takes **`ReqListLast`** (the newest
  pending request), sets CDB byte3 = 8 and bytes 8..15 = the report. For **type 4 (GetState) the request is
  completed before the CDB is even issued** (@0x8d64..0x8d6f); for types 0/1 it is completed after the command
  (@0x8dd4..0x8dfd). OBSERVED.
- No transmit lock or grant is involved. OBSERVED.

### Poll loop while forwarding (`ReceiveCmdProc` @0x182d5)
- After each GetState: if HID requests are pending (`RequestList+0x18 != 0`), it **loops immediately**.
  Otherwise it waits on `HidRequestEvent` for `RcvCmdInterval` ms. OBSERVED @0x18501..0x1852b.
  → Every queued HID report wakes the loop at once, and the next GetState carries it. While forwarding, the
  GetState rate therefore follows the report rate (roughly one report per GetState round trip plus the 1 ms
  consumer sleep). INFERRED from the code paths; the actual USB round-trip time is UNKNOWN.
- `RcvCmdInterval` itself is **not** changed by HID traffic. It is set to 10 only on GetState bit7 (grant) or
  bit4 (data) (@0x1845a, @0x18470), decays back to 20 after 10 polls without either (@0x1842b..0x18449), and is
  20 at start (@0xecff). OBSERVED.
- Other paths: `SendDpConnect` @0x16f2d sends `00 01 00 00 00 00 00 00`, and `ReceiveCtrlAltDel` @0x17c1b..0x17cac
  sends 6 reports through `IssueHidCmd` directly (bypassing the ring and the `s_mousePos` gate). OBSERVED.
- Dead code: `SlaveMouseMoveCommand` @0xe626 is called **only** from `SendMousePosition` @0xc4f1, which has no
  callers (an unused IOHIDDevice-based path: `Find_mouse_device` @0xc81d has no callers either). OBSERVED.
  The live mouse path is `MyCGEventCallback` @0xf926..0xf9df.

## 2. Mouse (`MyCGEventCallback` @0xf7ef)

Tap: `CGEventTapCreate(kCGHIDEventTap=0, head=0, default/active=0, mask=-1 (all), …)` @0xf070. OBSERVED.

General gates, OBSERVED:
- Type −2 (disabled by timeout) → re-enable the tap. Type −1 (disabled by user input) → log only. @0xf812..0xf85d
- `IsDragging()` (fake-drag window active) → **return NULL (swallow everything)**. @0xf887..0xf893
- No bridge device (`GetHostBridgeDevice()==0`) → pass the event through unchanged. @0xf895..0xf89c

**Move / drag / scroll** (types 5, 6, 7, 22, 27; mask 0x084000E0 @0xf8a8):
- If master: `SetMouseButtonState` (local drag tracking). Always spawns a **new thread `checkMouseState`** per event
  (@0xf8fa). If master → pass through. OBSERVED.
- If slave (forwarding): reads **integer fields 4 = kCGMouseEventDeltaX, 5 = kCGMouseEventDeltaY,
  11 = kCGScrollWheelEventDeltaAxis1**. It builds `[01, monitorStruct[0] (button), (int8)axis1, (int8)dX, (int8)dY,
  00, 00, 00]` and calls `AddHidCmd`. **Swallows** the event (returns NULL). OBSERVED @0xf926..0xf9e4.
  - **No scaling, clamping or splitting**: plain low-byte truncation (`movb %r14b`). The "is there anything to send"
    test ORs the **truncated bytes**, so dX=256, dY=0 sends nothing, and dX=200 becomes −56 (the move reverses).
    OBSERVED code; INFERRED effect.
  - Acceleration: no app-side acceleration. INFERRED: CGEvent integer deltas are already macOS-accelerated pointer
    deltas, so the peer applies its own acceleration on top of that (double acceleration).
  - Wheel: **vertical Axis1 integer line delta only**. Sign as macOS delivers it: + = up. INFERRED: the natural
    scrolling inversion is already applied by macOS. No pixel or continuous (fixed-point) fields. Trackpad
    micro-scrolls with Axis1 = 0 send nothing. **Horizontal (Axis2, field 12) is dropped.** OBSERVED: fields read
    in the whole callback are only 4, 5, 0xB, 9, 0x2B.
  - No 200 ms grace and no uid filter on moves. OBSERVED.

**Buttons, slave side** (`SlaveMouseButtonCommand` @0x10760; reached for types 1..4, 25, 26 @0xfa8a..0xfb38):
- A 200 ms grace applies first: if less than 200 ms have passed since this PC's last successful `SendDpMouseCross`
  (`mouseCrossTime`), **non-move events pass through locally** (not forwarded). OBSERVED @0xfa36..0xfa81.
- LeftDown → `monitorStruct=1`, send `01 01 00…`. RightDown → 2, `01 02 00…`. OtherDown (type 25, **any button
  number ≥ 2: middle, 4, 5…**) → 4, `01 04 00…`. Any Up → 0, `01 00 00…`. OBSERVED (jump table @0x1089c; field 3
  ButtonNumber is never read).
- LeftUp while `gbDragTag` (a Finder file drag crossed with the cursor) → first `01 01 00…` ("Send Drag Down"),
  then `01 00 00…`. OBSERVED @0x107d6..0x1080a.
- Drag motion: move reports carry `monitorStruct[0]`, the **last pressed button value**. OBSERVED.
- Two buttons held: a single value that is overwritten, not ORed. L down `01 01`, R down `01 02` (L appears
  released on the peer), R up `01 00` (L released too, though it is still physically held). Later LeftDragged moves
  carry button 0. OBSERVED code; INFERRED effect.
- `SetOtherMouseButtonState` @0x106ab keeps a bitmask `u8SlaveMouseButtonState`. It is write-only:
  `GetSlaveMouseButtonState` has no callers. OBSERVED.
- Other event types while slave (8, 9, 13, tablet, gestures…) are swallowed. OBSERVED @0xfa87, @0xfb24..0xfb32.

## 3. Keyboard

Dispatch while slave: types 10, 11 and 14 (NX_SYSDEFINED) → `SlaveKeyBoardSeedCommand` @0x108ac. Type 12
(FlagsChanged) → the same, and then the event is **passed through locally** if the keycode is one of the 8 modifiers
(0x36..0x38, 0x3A..0x3E); Caps Lock 0x39 and Fn 0x3F are swallowed. OBSERVED @0xfb3d..0xfb9e.

`SlaveKeyBoardSeedCommand`, OBSERVED:
- **Drops events whose field 43 (kCGEventSourceUserID) == 501** unless debug mode is on (@0x108c9..0x108e5).
  INFERRED purpose: ignore synthetic events posted by the user's own processes, such as this app's `ReleaseALLKey`
  key-ups and `SendKeyEvent`. The value is hard-coded to the first macOS user's uid.
- Type 10 KeyDown → `SendKeyboardCommand(ev, 1)`. **Auto-repeat is not filtered**: field 8
  (kCGKeyboardEventAutorepeat) is never read, so every repeat re-sends the same `02 m u` report. OBSERVED (field
  list above). INFERRED harmless: identical HID reports, and the peer generates its own repeat.
- Type 11 KeyUp → `SendKeyboardCommand(ev, 0)`, except within 100 ms after a Caps Lock press: then a thread sends the
  key-up 100 ms later (`SendHidKeyUpThread` @0x10d20). @0x10979..0x109db
- Type 14 with keycode 0 → the same key-up path (sends `02 m 00`). Keycode ≠ 0 → ignored. Media keys are not
  forwarded. @0x10963
- Type 12 FlagsChanged → keycode − 0x36 (table @0x10ae0):

| Keycode | Key | Modifier bit | Flag checked in `CGEventSourceFlagsState(HIDSystemState)` |
|---|---|---|---|
| 0x36 | RCmd | 0x80 | Command (bit 20) |
| 0x37 | LCmd | 0x08 | Command |
| 0x38 | LShift | 0x02 | Shift (bit 17) |
| 0x3A | LOption | 0x04 | Alternate (bit 19) |
| 0x3B | LCtrl | 0x01 | Control (bit 18) |
| 0x3C | RShift | 0x20 | Shift |
| 0x3D | ROption | 0x40 | Alternate |
| 0x3E | RCtrl | 0x10 | Control |
| 0x39 | Caps Lock | — | `SendKeyboardCommand(ev,1)` (down, usage 0x39), stamps `mCapsLockStartTime` |
| 0x3F etc. | | — | ignored |

  Rule: if the family flag is **clear**, the bit is set in `monitorStruct+4` and a **key-down is sent**; otherwise
  the bit is cleared and a **key-up is sent**. OBSERVED @0x10a65..0x10ab7. Left and right are distinguished by
  keycode. The system flag is family-wide: if LCmd is held and RCmd is then pressed, the RCmd bit gets
  *cleared*. OBSERVED logic; INFERRED bug. INFERRED: the code only works if the HID system flags read inside the
  tap are the state **before** this event. Otherwise Shift would be forwarded inverted. Exact macOS semantics
  UNKNOWN. ugreen-link should track key-down and key-up itself.
- The same modifier tracking runs while **master** (`MyCGEventCallback` @0xfab4..0xfc56), so `monitorStruct+4` is
  current when crossing. However, `ReleaseALLKey` (below) clears it on every edge event. OBSERVED.

`SendKeyboardCommand(ev, down)` @0x10b57, OBSERVED:
- usage = `KeyCodeTable` @0x1b6e0 lookup of field 9 (108 entries), 0 if not found.
- down: `02, monitorStruct+4, usage, 0, 0, 0, 0, 0`. up: `02, monitorStruct+4, 00, 0…` (usage always 0). There is
  **one key slot**.
  - Modifier-only press example: LShift → `02 02 E1 00…`, release → `02 00 00 00…`.
  - Table bugs: RCtrl 0x3E → usage 0x10 ('M'), so it sends `02 10 10`, which is RCtrl+M on the peer. ROption 0x3D →
    0x40 (F7), so it sends `02 40 40`, which is RAlt+F7.
  - Two non-modifier keys: A down `02 m 04`, B down `02 m 05` (the peer sees A released). B up → `02 m 00`
    (everything released though A is still held). A's auto-repeat then re-sends `02 m 04`. OBSERVED code;
    INFERRED effect.
- `monitorStruct[5+usage] = down` (@0x10c19..0x10c26). This table is never read. OBSERVED.
- Caps Lock: each toggle (macOS emits FlagsChanged 0x39 on each press) sends `02 m 39`. Nothing sends a dedicated
  release: the next KeyUp of any key sends `02 m 00` (delayed 100 ms if it arrives within 100 ms). OBSERVED
  @0x109f1..0x10a0f, @0x10979..0x109db.

## 4. Return hotkey

- `s_cfg+0x10` is set to 0 by `GlExecuteHostBridgeAp` (`movq $0x100000000, s_cfg+0x10` @0xece7, which also sets
  `s_cfg+0x14 = 1`). `GlSetHotKey` @0x16d20 has **no callers** in the framework or the app. So the hotkey index is
  0 = LShift + LOption. OBSERVED.
- The check happens only in `SendKeyboardCommand` with down=1, so only while forwarding (slave, including
  ForceConnected), on the key-down of the second key. Table @0x10d0c, OBSERVED:

| Index | Trigger keycodes | Required modifier bits | Meaning |
|---|---|---|---|
| 0 | 0x38 LShift / 0x3A LOption | 0x02 \| 0x04 | **LShift + LOption** (active) |
| 1 | 0x3C RShift / 0x3D ROption | 0x20 \| 0x40 | RShift + ROption |
| 2 | 0x38 LShift / 0x3C RShift | 0x02 \| 0x20 | both Shifts |
| 3 | 0x37 LCmd / 0x36 RCmd | 0x08 \| 0x80 | both Cmds |
| 4 | 0x3A LOption / 0x3D ROption | 0x04 \| 0x40 | both Options |
| > 4 | — | — | no hotkey |

- **The first hotkey key is forwarded before detection.** Example: LShift down → `02 02 E1 00 00 00 00 00` is
  queued. The second key (LOption) is not sent as a key-down, because the hotkey path skips `AddHidCmd`
  (@0x10bf7 → 0x10cad). OBSERVED.
- On detection (@0x10cad..0x10cf9): `s_mousePos = 1`, `bIsMaster = 1`, recursive `SendKeyboardCommand(ev, 0)`
  queues `02 06 00 00 00 00 00 00`, then `bIsReleaseAllMouseButton = bIsReleaseAllKeyboardButton = 1`.
  `HidCmdProc` then **flushes the ring**, so the queued `02 06 00` may be dropped (race). It sends
  `01 00 00 00 00 00 00 00` only if a button was held, and then (~11 ms later) `02 00 00 00 00 00 00 00`.
  OBSERVED; INFERRED race.
- The local modifier key events had already been passed through to the Mac (§3), so the Mac sees Shift and Option
  normally. OBSERVED.
- Cursor: on the next local mouse event, `checkMouseState` → `ShowMouse` @0xf3a8 case 1 → `SetCenterMouse`
  @0x10e8c warps to the **center of the main display** (`nCenterX/Y` = pixels wide/high ÷ 2), shows the cursor,
  and sets `s_mousePos = 0`. OBSERVED @0xf455..0xf47b. No packet is sent to the peer on the hotkey return. OBSERVED.
  INFERRED: in linked mode the peer still thinks it owns the cursor, and its next edge crossing sends a 0x50.

## 5. Crossing

### `checkMouseState` @0xfd98 (one thread per move, drag or scroll event, serialized by `mHidMutex`)
Location = `CGEventGetLocation(CGEventCreate(NULL))`. OBSERVED.

Master branch:
1. **0.3 s suppression** after returning from slave to master (`UpdateMouseStatus::lastMasterTime`): no edge logic
   until `now − t > 0.3`. OBSERVED @0xfe31..0xfed8.
2. **1 s cooldown** since this PC's last crossing attempt (`OnMaster::lastMasterTime`, set at @0x105c5 after every
   attempt, successful or not). OBSERVED @0xff17..0xff2b.
3. Not linked: if `GetConnectedStatus[3]` (ForceConnected = role 'H' and `s_cfg+0xC`) and
   `OutOfMonitorForDefault` → `GlCursorJumpToOtherPC()` **at once**: no edge resistance, no `ReleaseALLKey`, no
   packet. OBSERVED @0x1049c..0x104c3.
4. Linked and on the exit edge (`OutOfMonitorForDefault` @0xe6fb), OBSERVED:
   - arrangement 0 → x ≥ maxX−1; 1 → x ≤ minX; 2 → y ≥ maxY−1; 3 → y ≤ minY. Bounds are the union of all displays.
   - If not left-dragging: **`ReleaseALLKey()` on every edge event**. When `s_bButtonKeyUpOnMosueCross` (default 1)
     is set, it posts **117 local key-up events** (keycodes 0..0x7E except 0x36..0x3F) and clears the modifier
     byte. @0x10b04
   - If left-dragging (Finder file drag): record the drag, close the drag window, post a local Escape and LeftUp.
     Right/other drags post local up events. @0x1016d..0x103df
   - Entry point = `SetPositonForOutOfMonitorForDefault` @0xe778, `MouseCrossStruct` {u16 X, u16 Y, u32 clip, u32 drag}:
     - arr 0 → X=3, Y=(y−minY)·4096/height
     - arr 1 → X=0xFFC, Y=same
     - arr 2 → X=(x−minX)·4096/width, Y=3
     - arr 3 → X=same, Y=0xFFC

     The values are truncated (`cvttsd2si`). OBSERVED.
   - **Edge resistance**: `s_nBoundaryCount` increments per edge event, and the PC crosses when the count is
     already > 19, i.e. on the **21st consecutive edge event**. Skipped if debug mode is on or a drag is active. An
     off-edge event (linked) resets it to 0. Events during the cooldown neither count nor reset it. OBSERVED
     @0x10415..0x10443, @0x104d0.
   - Cross (@0x10500): `SendDpMouseCross`. On success: drag → `gbDragTag=1`, sleep 500 ms; `bIsMaster=0`; count=0;
     `HideMouseCursorPlus(1)` (posts a move to the main display's center and hides the cursor); `s_mousePos=3`;
     hide the strip. On failure nothing changes, except that the cooldown timestamp is set. OBSERVED.

Slave branch / `s_mousePos==3`: keeps warping the hidden cursor back to the main display center on every event
(@0xff7b..0xffd6), and hides it the first time (@0xffe5..0x100dd). **No edge detection runs on the controlling
side.** OBSERVED.

### `GlCursorJumpToOtherPC` @0x16d47 (ForceConnected)
Requires a device. Then `HideMouseCursorPlus(1)`, usleep(30000), `s_mousePos=3`, `bIsMaster=0`,
`u8SlaveMouseButtonState=0`. **Sends nothing** and does not set `mouseCrossTime`. OBSERVED.

### `SendDpMouseCross` @0x17372
A static re-entrancy flag returns 0 if a send is already running. The 0x800-byte packet has type 0x50, flags 0x01,
[0x10]=X, [0x12]=Y, [0x14]=drag (forced 0 unless `s_cfg+0xE` and `s_cfg+0x98`). It goes through
`GlTransmitPacketWithRetryAndSleep`. On success, `mouseCrossTime = now`. On failure, `DoDisConnectDevice()`, which
is a **no-op**: @0x9738 only calls `IsConnected()`. OBSERVED.

### `ReceiveDpMouseCross` @0x174ef (own thread `RcvMouseCrossThread` @0x17cd2; only accepted while linked, `ReceiveData` @0x190c8)
1. `CursorGoToSideForDefault` is computed **before** the new X/Y is stored. It is used only for `ShowBoundary` (strip
   enabled and no drag), so the strip uses the previous entry point (INFERRED bug; the strip is off on macOS).
   OBSERVED @0x17507..0x17541.
2. Ping-pong guard: if this PC sent a 0x50 less than 300 ms ago, **usleep(300 / 200 / 100) — microseconds, not
   milliseconds** (0x12C / 0xC8 / 0x64). In practice there is no guard. OBSERVED @0x17546..0x175ab. (protocol.md §8.7
   says ms; that is wrong.)
3. `s_mousePos = 2`, `bIsMaster = 1`, `u32ProtocolMousePosX/Y = [0x10]/[0x12]`; the drag flag goes to
   `FilePasteEventStru+0x10`. OBSERVED.
4. Sets **both release flags**, so its `HidCmdProc` sends `01 00 00 00 00 00 00 00` (only if `monitorStruct[0] != 0`)
   and `02 00 00 00 00 00 00 00` through **its own bridge**. INFERRED: they appear on the other PC (the one that
   just sent the 0x50) and clear anything this PC had pressed there when it was last controlling it. OBSERVED
   @0x175fb..0x1760a.
5. Warp: on its next local mouse event, `ShowMouse` case 2 (@0xf408..0xf48f) sets the release flags **again**, then
   `CursorGoToSideForDefault` @0xde1d:
   - arr 0 → (maxX−5, Y·height/4096 + minY)
   - arr 1 → (minX+5, same)
   - arr 2 → (X·width/4096 + minX, maxY−5)
   - arr 3 → (same, minY+5)

   With 2 or more displays, `CursorGoToSideForMultiDisplay` @0xdfe9 moves the point onto a display that touches
   that edge (details not fully traced: UNKNOWN). Then `CGWarpMouseCursorPosition`, or `FakeDragging` if the drag
   flag is set; show the cursor. `s_mousePos` stays 2. OBSERVED.
6. Nothing else is started: no clipboard push and no reply. 0x51 is never sent. OBSERVED.

### Who sends the return 0x50?
**The PC being controlled.** After receiving 0x50 it is `bIsMaster=1`, and its own event tap sees the bridge's HID
mouse as ordinary local input. Its own `checkMouseState` hits **its** exit edge (the mirrored arrangement), with the
same 21-event resistance, 1 s cooldown and 0.3 s rule. It then sends 0x50 and becomes the forwarding side.
OBSERVED: the controlling side has no edge logic while `s_mousePos==3`. INFERRED: the controlled side's events come
from the bridge's HID interface. There is **no other "take it back" packet**: 0x51 is unused (`ReceiveDpMouseCrossRsp`
→ no-op `SetMouseCrossState` @0xf7cf). OBSERVED.

### `s_mousePos` writers (complete list, OBSERVED)
| Address | Writer | Value |
|---|---|---|
| @0xe995 | `InitGLDevice` | 0 |
| @0x1057f | cross | 3 |
| @0x16d6d | `GlCursorJumpToOtherPC` | 3 |
| @0x175b5 | 0x50 receive | 2 |
| @0x172b9 | 0xC2 (`ReceiveDpDisconnect`) | !master |
| @0x9726 | `CursorResume` | !master, only if linked |
| @0x48f6 | `AliveProc` when the poll thread terminates | 1 |
| @0x10cbc | hotkey | 1 |
| @0xf46e | `ShowMouse` | 1→0 |

From received data, only 0x50 and 0xC2 change it.

## 6. SetButtonKeyUpOnMouseCross, GetMouseInScreen, boundary strip, LED

- `SetButtonKeyUpOnMouseCross=<v>` (pipe, `MacPipeListener::SetButtonKeyUP` @0x892c): "False" → 0, anything
  else → 1. Default 1 (data). It only gates the local 117 key-up posts in `ReleaseALLKey` @0x10b04; the modifier
  byte is cleared either way. OBSERVED.
- `GetMouseInScreen` (`GetMonitorInScreen` @0x826a): "In" if `bIsMaster`, else "Out". OBSERVED.
- Boundary strip: `GlGetHbConfig[0xE]` = `s_cfg+0x99`. `GetBoundaryRect` @0xe824 builds a 5-px rect at the exit edge
  spanning the display union. It is shown while the resistance count rises (@0x10441..0x1049a), hidden when leaving
  the edge or crossing, and shown on receive (bug above). Off in the macOS app. OBSERVED.
- LED sync on the **controlling side**: GetState bits 0..2 change → `LedChanged` @0xb1b1. If bit3 is set **or**
  `s_mousePos==3` → `SetKeyboardFlagStatus` @0xf4fd: Caps = bit1. `DebounceKeyBoardLed` applies it via
  `IOHIDSetModifierLockState` (@0x1105f) at once, then again after 500 ms and 1000 ms, restarting while it keeps
  changing. OBSERVED. INFERRED: the peer OS writes its Caps LED to the bridge keyboard, and the controlling Mac
  mirrors it on its own keyboard. UNKNOWN whether the resulting local Caps FlagsChanged event is forwarded again (a
  possible toggle loop).

## 7. Escape paths (everything that stops forwarding)

| Path | Address | Effect | Release reports? |
|---|---|---|---|
| Hotkey LShift+LOption | @0x10cad | s_mousePos=1, master, center warp | yes (`01 00…` if a button was held; `02 00…`) |
| 0x50 received | @0x175b0 | s_mousePos=2, master, warp to entry | yes, sent by this PC's bridge to the other PC |
| 0xC2 received | @0x193c4 → `ReceiveDpDisconnect` @0x172ab | s_mousePos=1, master | **no** (OBSERVED absence) |
| 13 s alive timeout | @0x47ef `CursorResume` | s_mousePos=1 if linked | no |
| SendCmd grant timeout / "other side disconnected" | @0x18bb5, @0x18817 | `CursorResume`, disconnected | no |
| Receiver timeout | @0x194be | `CursorResume` | no |
| Device removed | @0x99ed `SetHostBridgeDevice(0)` → tap passes events through (@0xf895); `uninitMacScsiDevice` → `GlUninitHostBridge` → `UninitDataTransfer` → `AliveProc` @0x48e4..0x4900 (s_mousePos=1, master) + `CursorResume` @0x9ca6 | input goes local | no. INFERRED: the cursor may stay hidden, because `checkMouseState` (which calls `ShowMouse`) only runs while a device is present |
| System sleep | @0x10d57 → `SleepProcess` @0x9bce | sends 0xC2 if linked, then the same uninit as removal | no |
| App quit | `GlDestroyHostBridgeAp` @0xf225 | 0xC2, uninit, `ShowMouse` | no |
| Display wake | `DisplayPowerNotificationsCallback` @0x10db5 | if slave and not linked: `bIsMaster=1` **without** changing `s_mousePos` (input goes local but the cursor stays parked; INFERRED odd state). If linked: re-hide after 2 s | no |
| Tap disabled by user input | @0xf84a | events flow locally until re-enabled | no |
| 200 ms after own 0x50 | @0xfa7c | keys and buttons go local (moves are still forwarded) | — |

ForceConnected has no link, so `CursorResume` does nothing there. Only the hotkey, device removal, sleep and quit
return the cursor. OBSERVED.

## Corrections to docs/protocol.md

1. §8.7 ping-pong guard: the sleep is 100–300 **µs**, not ms (@0x17587..0x175ab).
2. §9.1: `SlaveMouseMoveCommand` is dead code; the live path is `MyCGEventCallback` @0xf926. Button numbers ≥ 2 all
   map to 0x04. Truncation also drops whole events whose low bytes are all zero.
3. §9.3: the crossing happens on the 21st consecutive edge event. There is also a 0.3 s post-return suppression.
   `ReleaseALLKey` runs (117 local key-ups) on **every** edge event, not only at the crossing.
4. §9.3 step 6: in ForceConnected, device removal, sleep and quit also return the cursor (not just the hotkey).
5. 0xC2, timeouts and device loss send **no** all-up reports. Only the hotkey and 0x50 do.
6. `DoDisConnectDevice` @0x9738 is a no-op (it only calls `IsConnected`).
7. While forwarding, modifier FlagsChanged events also reach the local Mac. Keyboard events with source uid 501 are
   dropped.
