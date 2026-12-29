# File drag-and-drop across the screen edge — macOS Host_bridge_Framework (fw.asm)

Design history: phase 3e (drag-and-drop) is **not planned**; see `docs/file-drag.md`. The probe is on
branch `dragprobe`.

Source: `~/ugreen-re/artifacts/fw.asm` (x86_64). Data values were read (read-only, perl/xxd) from the shipped Mach-O
`UGREEN Data Link App.app/.../Host_bridge_Framework` (x86_64 slice at file offset 0x4000, VA→file = VA+0x4000).
Tags: **O** OBSERVED, **I** INFERRED (reason given), **U** UNKNOWN. `app.asm` has no drag/drop references (grep): everything lives in
the framework (`OsxDragView.mm`, `OsxDragSimulator.mm`, `checkMouseState`).

Globals (symbol table): `s_cfg` 0x260f0 (`__data`), `dragWindow` 0x264e0, `s_dragView` 0x264e8, `enableDrag` 0x264f0,
`sbDragStart` 0x264f1, `gbDragTag` 0x26984, `fileCopy` 0x26ab8, `filePaste` 0x26b38; ivars `OSXDragView.mDropTarget` 0x25d40,
`OSXDragView.mDragFile` 0x25d48.

---

## 0. End-to-end flow (A = PC whose Finder starts the drag, B = PC that receives the cursor)

| # | Where | What | Tag |
|---|---|---|---|
| 1 | A tap `MyCGEventCallback` @0xf7ef | A LeftMouseDragged sets `mMouseState.0 = 1` (`SetMouseButtonState` @0xfd39). Every move or drag event spawns a `checkMouseState` thread (@0xf8e2) | O |
| 2 | A `checkMouseState` @0x10118.. | Cursor on the exit edge (`ExtModule+0x10` = `OutOfMonitorForDefault`), linked, owner, timing guards OK, and `mMouseState.0 == 1` ⇒ read `NSDragPboard` / `NSFilenamesPboardType`. If count > 0: `fileCopy+0x10` = path array, `fileCopy+0 = 1`, then `clearContents` on the drag pasteboard | O |
| 3 | A | `CloseDraggingWindow`, post **Esc** key down+up (keycode 0x35), `ReleaseALLKey`, post **LeftMouseUp** at the cursor ⇒ the local Finder drag is cancelled | O (code); the cancel effect is I |
| 4 | A | No edge resistance: send **0x50 with [0x14] = 1** right away, set `gbDragTag = 1`, sleep 500 ms, then hand over the cursor (`bIsMaster = 0`, hide, `s_mousePos = 3`), `fileCopy+0 = 0` | O |
| 5 | B `ReceiveDpMouseCross` @0x174ef | `filePaste+0x10 = [0x14]` (only if B's `s_cfg+0xE && s_cfg+0x98`), `s_mousePos = 2`, owner = B | O |
| 6 | B, first mouse event ⇒ `checkMouseState` ⇒ `ShowMouse` @0xf3a8 | `filePaste+0x10 != 0` ⇒ `FakeDragging(entry point)` instead of `CGWarpMouseCursorPosition` | O |
| 7 | B `FakeDragging` @0xb5d5 | Post LeftMouseUp at P. Main queue: move the 3×3 drag window onto P at the maximum level, activate. After 50 ms, main queue: post LeftMouseDown at P | O |
| 8 | B `-[OSXDragView mouseDown:]` @0xa96e | `dragPromisedFilesOfTypes:@[mDragFile] fromRect: source:self slideBack:NO event:` (a file-promise drag) | O |
| 9 | A, while forwarding | HID moves carry button byte `monitorStruct` (normally 0). When the user releases the physical button, A's LeftMouseUp ⇒ `SlaveMouseButtonCommand` ⇒ HID `01 01 …` ("Send Drag Down"), then `01 00 …` | O; why it works on B's side is I |
| 10 | B, drop on Finder | `namesOfPromisedFilesDroppedAtDestination:` @0xab70 ⇒ `filePaste+0x28` = destination path ⇒ thread `SendDraggedPasteFileCmd` @0xab5e ⇒ `SendDpPasteFiles(1)` ⇒ **0x42 [0x10] = 1** + Copy Files window on B + `CloseDraggingWindow` | O |
| 11 | A `ReceiveDpPasteFiles` ⇒ `SendfilesProcess` @0x132d7 | [0x10] == 1 ⇒ walks `fileCopy+0x10` ⇒ 0x44/0x87/0x86/0x88/0x07 job; B writes into `filePaste+0x28` | O |

---

## 1. Sender side (A)

### 1.1 Detection in `checkMouseState` @0xfd98 (runs with `mHidMutex` held, one thread per move/drag event)

| Item | Detail | Evidence | Tag |
|---|---|---|---|
| Event types that start the thread | mask 0x84000e0: 5 MouseMoved, 6 LeftDragged, 7 RightDragged, 27 OtherDragged | @0xf8a8..0xf8fa | O |
| "Button held" signal | `mMouseState.0/.1/.2` (left/right/other): Down = 2, Dragged = **1**, Up = 0. Set only while this PC is owner (`SetMouseButtonState` @0xfcbc, jump table @0xfd7c). The drag test is `mMouseState.0 == 1`, meaning the last left event was LeftMouseDragged | @0xfce0/0xfd07/0xfd39, @0x1016d | O |
| Preconditions | owner (`bIsMaster`), ≥ 1 s since `OnMaster::lastMasterTime` (@0xff17, constant 1.0 @0x1b6c0), linked (`GetConnectedStatus` ≠ 0 @0x10118), cursor on the exit edge (`ExtModule+0x10` @0x10135) | | O |
| Drag source data | `+[NSPasteboard pasteboardWithName:NSDragPboard]` → `propertyListForType:NSFilenamesPboardType` → NSArray of POSIX path NSStrings | @0x1017a..0x101d1 | O |
| No "drag in progress" API check | Only the button state plus the drag pasteboard contents. No drag-session or changeCount check | @0x1016d..0x101da | O |
| Stale-list risk | The app clears the drag pasteboard only after it captures. A left-drag of anything (window, text) that reaches the edge after an earlier local Finder drag can pick up the old file list | @0x102fc only | I (macOS usually keeps the drag pasteboard contents after a local drop) |
| Where the list is stored | `objc_storeStrong(fileCopy+0x10, array)`; `fileCopy+0 = 1` (drag-captured flag); each path goes to `NSLog("%@")` | @0x101e0..0x102a2 | O |
| List lifetime | No code clears `fileCopy+0x10`. It is replaced only by the next capture | grep of `GetFileCopyEventStru` users | O |

### 1.2 Local drag termination (always runs when `mMouseState.0 == 1` at the edge, even if the file list is empty)

| Step | Call | Evidence | Tag |
|---|---|---|---|
| 1 | `CloseDraggingWindow()` (no-op unless `enableDrag`) | @0x10309 | O |
| 2 | `SendKeyEvent(0x35)`: `CGEventCreateKeyboardEvent(NULL, 0x35, down)` then up, both `CGEventPost(kCGHIDEventTap)` = **Esc** | @0x1030e, @0xf4ac | O |
| 3 | `ReleaseALLKey()` (117 local key-ups) | @0x10318 | O |
| 4 | `CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp=2, current location, button 0)` + post | @0x1031d..0x1034b | O |
| 5 | If `mMouseState.1 == 1`: post type 2 (**LeftMouseUp**) with button 1; if `mMouseState.2 == 1`: type 2 with button 2. Probably meant to be RightMouseUp/OtherMouseUp | @0x10361..0x103da | O (code), I (bug) |
| Effect | Finder's drag is cancelled by Esc, so the mouse-up at the edge does not drop. If Esc did not cancel it, the files would drop at the edge point | — | I |
| Non-file left-drags | Same Esc + mouse-up, but `fileCopy+0` stays 0 ⇒ normal 20-event resistance | @0x101da → 0x10309 | O |

### 1.3 0x50 MouseCross with Drag — `SendDpMouseCross` @0x17372

| Off | Value | Evidence |
|---|---|---|
| 0x00 | 0x800 (8-byte store ⇒ [0x04] = 0) | @0x173d4 |
| 0x08 | 0 → new StreamId | @0x173cd |
| 0x0C | 0x50 | @0x173c9 |
| 0x0E | 0x01 | @0x173db |
| 0x10 u16 | X (MouseCrossStruct bytes 0..1, from `ExtModule+0x18` `SetPositonForOutOfMonitorForDefault`) | @0x173df |
| 0x12 u16 | Y (bytes 2..3) | @0x173e4 |
| 0x14 u8 | Drag = `fileCopy+0` (passed in `esi`, @0x10410 → @0x10507) | @0x173e9 |
| gate | `[0x14]` forced to 0 unless `s_cfg+0xE != 0 && s_cfg+0x98 != 0` | @0x173ed..0x17406 |

All O. MouseCrossStruct+4 = `s_cfg+4` (clipboard share, @0x10401) and +8 = drag. The +4 byte goes into `rdi[32..39]` and is **not** sent. Clipboard sharing does not gate the drag (O). Retry 3 × 200 ms; failure ⇒ `DoDisConnectDevice`; success ⇒ `gettimeofday(MouseCrossTime)` (@0x1741f). A static `flag` blocks re-entry (@0x17394). No 0x51 reply is expected (O).

### 1.4 Edge resistance and post-send behavior

| Item | Detail | Evidence | Tag |
|---|---|---|---|
| Resistance skipped | `s_nBoundaryCount > 0x13 \|\| s_bDebugMode \|\| fileCopy+0 != 0` ⇒ send now. A captured drag crosses on the **same** edge event that captured it | @0x1041b..0x10433 | O |
| After a successful send with drag | `DbgPrint "Drag Tag is true"`, `gbDragTag = 1`, `usleep(500000)` (still owner, `mHidMutex` held, so other checkMouseState threads block) | @0x10514..0x1053d | O |
| Purpose of 500 ms | Lets B finish `FakeDragging` (≥ 50 ms + main-queue work) before HID moves arrive | — | I |
| Handover | `bIsMaster = 0`, `s_nBoundaryCount = 0`, `HideMouseCursorPlus(1)`, `s_mousePos = 3`, `u8SlaveMouseButtonState = 0`, boundary Hide | @0x10542..0x105af | O |
| Always (also when the send fails) | `fileCopy+0 = 0`, `OnMaster::lastMasterTime = now` | @0x105b5..0x105c5 | O |

### 1.5 While forwarding (A not owner)

| Item | Detail | Evidence | Tag |
|---|---|---|---|
| 200 ms guard | Events within 0.2 s of `MouseCrossTime` pass through locally, not forwarded | @0xfa36..0xfa81 | O |
| Moves / drags | HID `[1]=monitorStruct`, dx, dy, wheel. `monitorStruct` changes only in `SlaveMouseButtonCommand`, so the button held since before the crossing is **not** in the reports (byte usually 0) | @0xf9c1..0xf9df | O |
| Release ("Send Drag Down") | LeftMouseUp (type 2) and `gbDragTag == 1` ⇒ `AddHidCmd {01 01 00…}` (left down), `gbDragTag = 0`, then `{01 00 …}` (left up) | @0x107d6..0x10833 | O |
| Why | Gives B's HID device a real press→release edge, so the AppKit drag session on B ends with a mouse-up (drop) | — | I |
| Stale `gbDragTag` | If the user does not release while forwarding (for example, returns to A first), `gbDragTag` stays 1. The next left-up while forwarding sends an extra down+up (a click) on B | no other writer | I (code O) |

### 1.6 Afterwards: waiting for 0x42 drag=1

| Question | Answer | Tag |
|---|---|---|
| Does A wait or time out? | No. There is no timer or state machine. A just keeps `fileCopy+0x10`. Any later 0x42 with [0x10] = 1, at any time, sends that list | O (no drag code in timers; `SendfilesProcess` checks only `mIsSendfileStatus`) |
| User drops nowhere / on a non-promise target | Nothing reaches A, no packet, no cleanup. The list stays until the next capture | O |
| Drag gated off (`s_cfg+0xE` or `+0x98` = 0) but files captured | The Esc/mouse-up cancel, the resistance skip and `gbDragTag` still run (they use `fileCopy+0`). The packet carries 0, so B just warps the cursor, and the release becomes a down+up click on B | I (each step O) |

---

## 2. Receiver side (B)

### 2.1 `ReceiveDpMouseCross` @0x174ef (thread `RcvMouseCrossThread` @0x17cd2)

| Step | Detail | Evidence |
|---|---|---|
| log | `printf("Receive Drag = %d\n", [0x14])` | @0x1751c |
| boundary strip | only if `HbConfig[0xE]` (= `s_cfg+0x99`) **and** Drag == 0 | @0x1752a..0x17541 |
| ping-pong usleep (µs) | as in protocol.md 8.7 | @0x17587..0x175ab |
| state | `SetMousePosition(2)`, `SetMasterMode(1)`, protocol X/Y = [0x10]/[0x12] | @0x175b0..0x175d1 |
| drag pending | if `s_cfg+0xE && s_cfg+0x98`: `filePaste+0x10 = [0x14]` (u32), otherwise left unchanged | @0x175d6..0x175f8 |
| release | `SetReleaseAllKeyboardButton(1)`, `SetReleaseAllMouseButton(1)` (key-up/button-up HID reports to A by `HidCmdProc` @0x17d34) | @0x175fb..0x1760a |

All O.

### 2.2 Trigger — `ShowMouse` @0xf3a8 (called by every `checkMouseState` @0xffdb while `s_mousePos != 3`)

With `s_mousePos == 2` (first time): P = `ExtModule+0x20` (`CursorGoToSideForDefault`, entry point in CG global coordinates). If `terminateAppStatus == 0`: `filePaste+0x10 != 0` ⇒ `FakeDragging(P)` (@0xf44e), otherwise `CGWarpMouseCursorPosition(P)`. Then `ShowMouseCursor`. It runs once per crossing (static `mMousePos`). So B's drag starts on the first mouse event B sees after the 0x50, normally A's first forwarded HID move. O.

### 2.3 Drag window — `InitDropAndDragFunc` @0xb3e2 (called at startup from `GlExecuteHostBridgeAp` @0xefc8)

| Property | Value | Evidence | Tag |
|---|---|---|---|
| Window | `NSWindow initWithContentRect:{0,0,3,3} styleMask:0 (borderless) backing:2 (buffered) defer:NO`, title "" | @0xb40f..0xb469; rect @0x1b640 = (3.0, 3.0) | O |
| Alpha | 0.1 (@0x1b660) | @0xb46c | O |
| Initial state | `makeKeyAndOrderFront:` at launch ⇒ a 3×3 window at Cocoa (0,0), the bottom-left of the main screen, normal level | @0xb484 | O |
| Content view | `OSXDragView initWithFrame:{0,0,3,3}`; `drawRect:` empty; `acceptsFirstMouse:` YES; ivars `mDropTarget`, `mDragFile` = empty `NSMutableString` | @0xb496..0xb517, @0xa885..0xa93b | O |
| Protocols | OSXDragView conforms to NSDraggingSource and NSDraggingInfo (stubs: `draggingSourceOperationMask` = 1, `draggingSession:sourceOperationMaskForDraggingContext:` = 1 = Copy, `draggingPasteboard` = general pasteboard, the others nil/0) | @0xad61..0xadce | O |
| Teardown | `DestroyDropAndDragFunc` @0xb560 (`[NSApp stop:dragWindow]`) has no callers | grep | O |

### 2.4 `FakeDragging(CGPoint P)` @0xb5d5 (runs on the `checkMouseState` thread, inside `mHidMutex`)

| Order | Action | Evidence |
|---|---|---|
| 1 | `enableDrag = 1`, `sbDragStart = 1` | @0xb61a..0xb622 |
| 2 | `CGGetActiveDisplayList(32)`; bounds of display[0] | @0xb651..0xb671 |
| 3 | `dispatch_async(main)` block 1 (@0xb7a8): `orderFront:`; `setLevel:CGWindowLevelForKey(14 = kCGMaximumWindowLevelKey)`; `setCollectionBehavior:0x101` (CanJoinAllSpaces + FullScreenAuxiliary); `setFrame:{trunc(P.x−1), trunc(H0−P.y−1), 3, 3} display:NO` (H0 = display[0] height, CG→Cocoa flip; −1 constant @0x1b650); `[NSApp activateIgnoringOtherApps:YES]`; `makeKeyAndOrderFront:` | @0xb6d7, @0xb7a8..0xb899 |
| 4 | `CGEventSourceCreate(1 = HIDSystemState)`; `CGEventCreateMouseEvent(src, 2 = LeftMouseUp, P, button 0)`; `CGEventPost(kCGHIDEventTap)` | @0xb6df..0xb723 |
| 5 | `usleep(50000)` (50 ms) | @0xb728 |
| 6 | `dispatch_async(main)` block 2 (@0xb89b): new HIDSystemState source, **LeftMouseDown (1)** at P, button 0, post to the HID tap; then `sbDragStart = 0` | @0xb89b..0xb8e8 |

All O. The window is centered on P, so the synthetic down hits OSXDragView. `acceptsFirstMouse` ⇒ `mouseDown:` (I: standard AppKit hit-testing).

Self-swallow: while `sbDragStart == 1`, `MyCGEventCallback` returns NULL for **every** event (@0xf887..0xf890). The tap is `CGEventTapCreate(kCGHIDEventTap, head, default, all)` on the main run loop in common modes (@0xf059..0xf0cc, hook block dispatched to main). The step-4 mouse-up is posted while the flag is 1, so B's own tap probably swallows it (I; depends on HID-tap-posted events passing HID taps, which is U). The mouse-down is posted from the main thread, and the flag is cleared before the tap callback can run, so it passes (I).

### 2.5 Starting the drag — `-[OSXDragView mouseDown:]` @0xa96e

| Item | Value | Tag |
|---|---|---|
| API | legacy `dragPromisedFilesOfTypes:fromRect:source:slideBack:event:` (not `beginDraggingSessionWithItems:`) | O @0xab0b |
| types | `@[mDragFile]` = `@[@""]` (empty NSMutableString, never written after init) | O @0xaa40..0xaa59; only writers @0xa926 / .cxx_destruct |
| fromRect | location − (w/2, h/2), size w×h. `GetDropImage` @0xb8f4 returns nil ⇒ w = h = 32 | O @0xa9cb..0xaadf |
| source / slideBack / event | self / NO / the synthetic mouseDown | O |
| drag image | none supplied (AppKit default promise image) | I |

### 2.6 Drop — `namesOfPromisedFilesDroppedAtDestination:(NSURL*)dst` @0xab70

| Step | Detail | Evidence |
|---|---|---|
| 1 | `filePaste+0x10 = 0` (drag pending cleared, on every call) | @0xab95 |
| 2 | `mDropTarget = ""` then `appendString:[dst path]` | @0xab9c..0xabeb |
| 3 | `[[NSFileManager defaultManager] fileExistsAtPath:mDropTarget isDirectory:&b]`. If false, nothing more happens | @0xabfa..0xac40 |
| 4 | `filePaste+0x14 = 1` (no reader found in x86) | @0xac47 |
| 5 | `objc_storeStrong(filePaste+0x28, mDropTarget)` ⇒ **paste target dir = drop destination** (the same mutable object as the ivar) | @0xac4e..0xac61 |
| 6 | `pthread_create(SendDraggedPasteFileCmd)` ⇒ `SendDpPasteFiles(1)` | @0xac66..0xac7b, @0xab5e |
| return | **nil** (no file names promised; the files appear later through the file job) | @0xac89 |

All O. `getDropTarget` / `clearDropTarget` have no callers (O).

`SendDpPasteFiles(1)` @0x17992: skipped (returns 0, **no CloseDraggingWindow**) if a paste or send job runs. Otherwise `SetPastefileStatus(1)`, 0x42 [0x10] = 1 (3 × 200 ms), `filePaste.showUi` (+0x98, Copy Files window), `CloseDraggingWindow`; send failure ⇒ `DoDisConnectDevice`. Then B's `PasteFilesProcess` writes into `filePaste+0x28` (statvfs, name joins). O.

### 2.7 `CloseDraggingWindow` @0xb583

If `enableDrag == 1`: `enableDrag = 0`, `dispatch_async(main, [dragWindow orderOut:])`. O.

| Caller | When | Tag |
|---|---|---|
| `MyCGEventCallback` @0xfa27 | owner mode, KeyUp (type 11) with keycode 0x35 (**Esc**) | O |
| `checkMouseState` @0x10309 | this PC owner, left-dragging at the exit edge (step 1.2) | O |
| `SendDpPasteFiles` @0x17a18 | after a 0x42 send attempt | O |
| none | no timeout, no "cursor left", no drag-ended callback (`draggedImage:endedAt:operation:` / `draggingSession:endedAtPoint:` not implemented) | O (method list @0x24e90 has only the stubs listed) |

### 2.8 Release over a non-Finder target / no drop

| Case | Result | Tag |
|---|---|---|
| Target does not accept file promises | No callback. No 0x42. `dragWindow` stays ordered in (3×3, alpha 0.1, max level, all Spaces) at P; `enableDrag` and `filePaste+0x10` stay 1 until Esc keyup, a left-drag to the edge on B, or the next 0x42 | O (code), I (AppKit behavior) |
| Leftover window | `acceptsFirstMouse` YES ⇒ a click on that 3×3 spot starts a new empty promise drag | I |
| Target accepts promises (not Finder) | The callback gets the target's directory (often temporary). The files go there; the target gets nil names | I |
| Esc during the drag | AppKit cancels the session; the keyup hides the window | I / O |
| User drags back to B's exit edge | B's `checkMouseState` sees `mMouseState.0 == 1`: drag pasteboard has no `NSFilenamesPboardType` (promise only) ⇒ count 0 ⇒ Esc + mouse-up cancel it, then normal crossing | I (code O) |

---

## 3. 0x42 drag=1 on the sender (A) vs the clipboard path

| Aspect | Drag (0x42 [0x10] = 1) | Clipboard (0x42 [0x10] = 0) | Evidence / Tag |
|---|---|---|---|
| Selector in `SendfilesProcess` | `cmpb $1, [0x10]` ⇒ `collectCopyFilesURL(info, 1)` | anything else ⇒ list 0 | @0x13351..0x1337b O |
| File list | `fileCopy+0x10` (0x26ac8), from `NSFilenamesPboardType` of the drag pasteboard | `fileCopy+0x08` (0x26ac0) | @0x1571d vs @0x15737 O |
| Conversion / walk | identical: `cStringUsingEncoding:4` (UTF-8) ⇒ `GetAllFolderAndFileOnDirByUrl` | identical | @0x15795..0x157f3 O |
| Sender guards | only `mIsSendfileStatus`; no check that a drag happened, of the owner, or of `s_cfg+0xE/0x98` | same | @0x13304 O |
| Stale / empty list | replays the old list; nil ⇒ 0x44 {0,0} + 0x07 status 1 + "File(s) not found" | same | files-re.md 1, 3 O |
| Who sends 0x42 | B, from the promise callback thread, immediately | B, from FSEvents `fileCreateCallback` ⇒ `SendPasteFileCmd` (sleep 1 s, delete `sharelink.txt`) | O |
| Target dir on B (`filePaste+0x28`) | drop destination path | parent dir of the pasted placeholder | @0xac61 vs @0x7bf8.. O |
| Prior announcement | none (the 0x50 [0x14] = 1 replaces the 0x41 fmt 1 placeholder) | 0x41 fmt 1 + placeholder | O |
| Copy Files window | shown on B (`showUi` in `SendDpPasteFiles`) — same | same | O |
| Window on A | none (the sender has no progress UI or Cancel) | none | O |
| `CloseDraggingWindow` | called (hides B's drag window) | also called (no-op, `enableDrag` = 0) | O |
| Wire | job packets, acks and cancel rules exactly as in files-re.md 2–4 | same | O |

---

## 4. State flags, timing, packets

| Variable | Side | Set | Cleared / read | Meaning | Tag |
|---|---|---|---|---|---|
| `mMouseState.0/.1/.2` | A | tap, owner only (@0xfcbc); slave mode sets 3 (@0x106ab) | read @0x10140, 0x1016d, 0x10361, 0x103a0 | 2 down, 1 dragged, 0 up, 3 = changed while forwarding | O |
| `fileCopy+0x00` u32 | A | 1 @0x10207 | read @0x10410 (0x50 [0x14], resistance skip), @0x10519; 0 @0x105ba | "drag captured, cross now" | O |
| `fileCopy+0x10` NSArray | A | @0x101ef | read @0x1571d; never cleared | dragged paths | O |
| `gbDragTag` | A | 1 @0x10531 after the 0x50 send | read+0 @0x107e0/0x1080a | add a HID press before the next forwarded left-up | O |
| `s_cfg+0x0E` | both | `__data` initial **1** (@0x260fe); only writer `GlSetHbExtConfig` bit 8 @0x1681e, never called on macOS | read @0x173f2 (A), @0x175db (B) | drag-across-edge enable (ext-config bit) | O value; meaning I (name not visible, only use is the drag gate) |
| `s_cfg+0x98` | both | HB byte 0xD (`SetHbConfigOnDefaultValue` @0x167b9, app sets 1); `SetFileTransferEnable` @0x16d90 (no callers) | read @0x173fd, @0x175e6, `CopyFileUrlToPasteboard` @0x79bd, `GlGetFileTransferState` @0x16dbd | file transfer enable | O |
| `filePaste+0x10` u32 | B | = [0x14] @0x175f8 | read @0xf43e; 0 @0xab95 | drag pending ⇒ `FakeDragging` | O |
| `enableDrag` | B | 1 @0xb61c | 0 @0xb590 | drag window shown | O |
| `sbDragStart` (`IsDragging`) | B | 1 @0xb622 | 0 @0xb8e8 | tap swallows all events | O |
| `filePaste+0x14` | B | 1 @0xac47 (also @0x7ddd) | no reader found | paste requested | O / U use |
| `filePaste+0x28` | B | @0xac61 | `getFileSysInfo`, name joins | paste target dir = drop dir | O |

| Timing | Value | Evidence | Tag |
|---|---|---|---|
| owner-age guard before edge logic | ≥ 1.0 s since `OnMaster::lastMasterTime` | @0xff17, 0x1b6c0 | O |
| A: after the drag 0x50 | 500 ms sleep before handover | @0x10538 | O |
| A: forwarding guard | 200 ms after `MouseCrossTime` | @0xfa7c | O |
| B: mouseUp → mouseDown gap | 50 ms (+ main-queue latency) | @0xb728 | O |
| drag window / drop timeout | none | — | O |
| 0x50 / 0x42 retry | 3 × 200 ms | `GlTransmitPacketWithRetryAndSleep` | O |

**Packets involved:** 0x50 (with [0x14]), 0x42 ([0x10] = 1), then the normal file job (0x44, 0x87, 0x86, 0x88, 0x07, 0x85 acks, 0x84 announces, type 5 pauses). Plus HID reports: A→B moves, then `01 01 …` + `01 00 …` at release; B→A release reports after the 0x50. No other packet type: no 0x51, no 0x41, no 0x43 (O: no other senders are referenced in the drag code).

**Open (U):** whether HID moves with button byte 0 continue B's AppKit drag after the CG-posted mouse-down (design suggests yes); whether B's own tap swallows the FakeDragging mouse-up; thread of `InitDropAndDragFunc` (AppKit off-main?); a Windows peer's handling of [0x14] = 1.
