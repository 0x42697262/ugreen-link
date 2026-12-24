# UGREEN Data Link app: user-facing feature inventory

Every user-visible feature of the macOS "UGREEN Data Link App" v1.0.001 (code string "1.0.005",
framework `Host_bridge_Framework` 1.03), with the exact UI label, the code it runs, what goes over USB,
and the evidence level. This is the source list for `docs/cli-spec.md`. Wire formats: `docs/protocol.md`.

Conventions (same as protocol.md):
- `app:0x1000…` = main app binary, `@0x…` = framework, both x86_64. `cap:N` = frame N of the reference
  capture (real app, no app on the other PC).
- **OBSERVED** = read in code / nib / data, or seen in the capture. **INFERRED** = reasoned, reason
  given. **UNKNOWN** = not decidable statically.
- USB effect uses the vendor command types from protocol.md section 3.2 (type 3 = SendCmd, type 7 =
  SwitchUFP, …) and Data Link packet types from section 8 (0x41 Clipboard, 0xC1 DpConnect, …).
- Labels are the Base (English) strings from the nibs and `Ui.strings`. Localizations exist for
  ja, zh-Hans, zh-Hant (app) and de, es, fr, it, ja, nl, pt-BR, pt-PT, zh-Hans, zh-Hant (framework).

## 1. App lifetime (no UI element)

| Feature | What the user sees | Code | USB effect | Tag |
|---|---|---|---|---|
| Menu-bar-only app | no Dock icon, no main window (`LSUIElement = true`, main nib `HostBridge`) | Info.plist | none | OBSERVED |
| Accessibility check | macOS "grant Accessibility" prompt; without it the app exits silently (log "Accessibility Disabled") | `checkAccessibility` app:0x100003df4 (`AXIsProcessTrustedWithOptions` with prompt) | none | OBSERVED |
| OS version check | app exits below macOS 10.12 (log "MAC OS version is not supported") | `checkMacOsVersion` app:0x100003f96 (`isOperatingSystemAtLeastVersion:` {10,12,0} at app:0x100007e00) | none | OBSERVED |
| Single instance | a second copy exits silently (log "APP has opened") | `appHasOpened` app:0x100003ed1: `CFSocketCreate` (UDP) + `CFSocketSetAddress` 127.0.0.1:49001; exits if the bind fails. The socket object is released right after the bind, so whether the lock holds depends on CFSocket close semantics (UNKNOWN) | none | OBSERVED code |
| Start the bridge | none | `applicationDidFinishLaunching` app:0x100003cb0 → `initGUI` → `GlInitHostBridgeAp` @0x168c7 → `GlExecuteHostBridgeAp` @0xeccc → device detection | when the device is found: INQUIRY, KmKey, type 7 (0x01), type 6, then type 4 polling and (role 'H') type 3 DpConnect attempts | OBSERVED cap:351..383 |
| Status poll loop | icon and menu follow the link state within 100 ms | thread `checkStatus` app:0x1000042d5 (`usleep(100000)` loop) | none itself; triggers KmKey (type 8) on status change | OBSERVED; cap:363 |
| Version log | none (NSLog only, "veriosn:%d.%04x.%04x.%d…") | `showFullVersion:` app:0x100004096 → `GlGetHbVersion` @0x1696b | none | OBSERVED |
| Sleep / wake | link drops on sleep and comes back after wake | `PowerCallback` @0x10d3b → `SleepProcess` @0x9bce / `PowerOnProcess` @0x9d1e | sleep: 0xC2 DpDisconnect (if linked), release device; wake: INQUIRY + type 6 | OBSERVED |
| Device unplug / re-enumerate | icon goes to disconnected, then back | `DeviceDisappeared` @0x999a / `DeviceAppeared` @0x98f3; re-init `DelaySendSwitchUFP` @0x9cd3 | after re-appearance: INQUIRY, then type 7 arg 0x01 after 10 s | OBSERVED |

## 2. Status-bar item

| Element | Detail | Code | Tag |
|---|---|---|---|
| Icon | `disconnect.png` at start; `connect.png` for status 1 or 3 (Connected); `error.png` for 0x10 / 0x20 (MisMatch); `disconnect.png` for 0; unchanged for 4 (ForceConnected) and 2 | `initGUI` app:0x100004601, `setConnectIcon:` app:0x100004155 | OBSERVED |
| Unused icon | `android.png` loaded into `m_menuAndroid` but never shown (no status maps to it) | `initGUI` | OBSERVED |
| Menu | the `HostBridge.nib` menu below; highlight mode on; no keyboard shortcuts on any item | `initGUI`; nib | OBSERVED |

Status codes come from `GlGetHbConnectionStatus` @0x16664 (protocol.md 6.2). Because the app sets
"ForceConnected" enable = 1, an unlinked Master ('H') reports 4, which leaves the icon unchanged.

## 3. Status-bar menu (`HostBridge.nib`, menu has `NSNoAutoenable`)

Index = position in the menu (separators count). Menu actions target `AppDelegate`.

| # | Label (exact) | Action → call chain | Config / ini | USB effect | Enabled / state logic | Tag |
|---|---|---|---|---|---|---|
| 0 | USB-C Sharing Switch | none (title row) | — | none | always shown enabled, does nothing | OBSERVED nib |
| 2 | Monitor Arrangement | none (section header) | — | none | — | OBSERVED nib |
| 4 | Left Side | `leftSide:` app:0x100004f62 → `setBounadryMenuItem:0` app:0x100004e5b → `GlSetHbConfig` @0x1684f → `SetHbConfigOnDefaultValue` @0x166f8 | `BoundaryMode=0` (`updateSetupIni`) | if linked: packet **0x53 ChgOrien** [0x10]=1 (type 3 + type 0); otherwise none | checkmark on the selected side (items 4..7, `IndexOfMonitorBoundary:` app:0x100004e46) | OBSERVED code; 0x53 not in cap |
| 5 | Right Side | `rightSide:` app:0x100004f76 → same with 1 | `BoundaryMode=1` | 0x53 [0x10]=2 | same | OBSERVED |
| 6 | Top Side | `topSide:` app:0x100004f8d → same with 2 | `BoundaryMode=2` | 0x53 [0x10]=3 | same | OBSERVED |
| 7 | Down Side | `downSide:` app:0x100004fa4 → same with 3 | `BoundaryMode=3` | 0x53 [0x10]=4 | same | OBSERVED |
| 9 | Duplicate Filename Policy | none (section header) | — | none | — | OBSERVED nib |
| 11 | Always Ignore | `alwaysIgnore:` app:0x10000521e → `setFileCopyMenuItem:0` app:0x100005122 → `GlSetHbConfig` | `FileMode=0` | none (policy is local, never on the wire) | checkmark on the selected policy (items 11..13) | OBSERVED |
| 12 | Always Overwrite | `alwaysOverwrite:` app:0x100005232 → same with 1 | `FileMode=1` (default) | none | same | OBSERVED |
| 13 | Always Rename | `alwaysRename:` app:0x100005249 → same with 2 | `FileMode=2` | none | same | OBSERVED |
| 15 | Share Clipboard | `shareClipboard:` app:0x100004fbb: toggles the flag → `GlSetHbConfig` | `ClipboardMode=0/1` (default 1) | if linked: **0x53** with [0x11] bit0 = flag; turning it off also clears the local pasteboard (@0x166f8) | checkmark = flag; also updated by `checkStatus` when the peer changes it (0xC1 / 0x53) | OBSERVED |
| 17 | Invoke Port-Switching | `SwitchUFP:` app:0x100005552 → `GlSwitchUfp` @0x16b17 → `GlSwitchUFP(0x80)` @0x197aa | — | **type 7** `F2 87 07 80 00…`, no data; sent even when not linked | always enabled: `checkStatus` tries to enable `item 17 → submenu → item 0`, but item 17 has no submenu, so the call goes to nil | OBSERVED cap:1443 (CSW GOOD, KM did not move) |
| 19 | Advanced Setting ▸ | submenu | — | — | **disabled at the end of `initGUI`** (app:0x100004d4c) and never re-enabled | OBSERVED |
| 19.0 | HW Switching Key | `HwSwitchingKey:` app:0x10000541e: opens "UGREEN Setup" (section 4), then `SetKmkey(mKmkey, status==3)` | — | **type 8** KmKey if key or enable changed | unreachable in the shipped app because item 19 is disabled. INFERRED: an older menu layout had this submenu at index 17 (which `checkStatus` enables when Connected) | OBSERVED code; INFERRED history |
| 21 | Help | `Help:` app:0x10000555c: opens `/Applications/USB-C Sharing Switch/` + localized "UserGuide.pdf" with `NSWorkspace openFile:` | — | none | **hidden and disabled** in the nib; the PDF is not in the bundle | OBSERVED |
| 23 | About | `About:` app:0x100005260: shows the About window (section 5), floating level | — | none | always | OBSERVED |
| 25 | Quit | `quit:` app:0x100005311: `CFRelease` of the single-instance address data, thread `closeApplicationThread` → `GlDestroyHostBridgeAp` @0xf225, sleep 2 s, remove the status item, terminate | — | if linked: **0xC2 DpDisconnect** | `checkStatus` disables it while a file transfer runs (`setEnabled: !fileTransferStatus`, app:0x10000448e) | OBSERVED |

Separators: items 1, 3, 8, 10, 14, 16, 18, 20, 22, 24. OBSERVED nib.

Menu-state sync (OBSERVED, `checkStatus`): on a status change it updates the icon and re-sends the KM
hotkey (`SetKmkey(mKmkey, status == 3)`); when `GlGetHbConfig` reports a different arrangement it calls
`setBounadryMenuItem:` (which also writes the ini); when the clipboard flag differs it updates the
checkmark of item 15 (the ini is not rewritten in that case).

## 4. Settings window "UGREEN Setup" (`SettingsWindowController.nib`)

Opened only by "HW Switching Key" (unreachable, see item 19.0). Window 288 × 114, floating level.

| Element | Label / items (exact) | Action → call chain | Ini | USB effect | Tag |
|---|---|---|---|---|---|
| Label | "KM Function Keys:" | — | — | — | OBSERVED nib |
| Combo box `kmKeycombox` | items in this order: **L_CTRL, L_SHIFT, L_ALT, R_CTRL, R_SHIFT, R_ALT** (refilled from `mKmKeyGroup` app:0x1000081c0 on the "SetInit" notification) | `ChangeKmkey:` app:0x100003a9a → `GlSetKmKey(value)` @0x16b2c directly, then `setKmKeyConfig:` + `updateSetupIni` | `KmKey=` 0, 1, 2, 4, 5, 6 | **type 8** `F2 FB 08 … 0B` + `[mod, 0, 0×9]`: mod 0x01, 0x02, 0x04, 0x10, 0x20, 0x40 | OBSERVED; L_SHIFT bytes in cap:363 |
| Combo enabled | only when the status is 3 (Connected, Master) (`mEnableCombox`, set by `SetKmkey`) | `kmKeyHandler:` app:0x1000038c4 on "SetKMKEY" | — | — | OBSERVED |
| Default | L_SHIFT (index 1, `mKmkey` initial value in `__data` app:0x100009d48) | — | `KmKey=1` | — | OBSERVED |

Firmware behavior of the hotkey (which press pattern switches the KM; whether it persists): UNKNOWN.

## 5. About window (`AboutWindowController.nib`)

| Element | Detail | Code | Tag |
|---|---|---|---|
| Title | "About(Version:" + "1.0.005" + ")" → "About(Version:1.0.005)" | `initGUI` → `setVersion:` app:0x100005d40; `windowDidLoad` app:0x100005e1f appends version and ")" | OBSERVED |
| Content | one image view 465 × 225 (resource `AboutPage.png`) | nib | OBSERVED (INFERRED that the resource is AboutPage.png: the only matching image in the bundle) |
| USB | none | — | OBSERVED |

`CFBundleVersion` "1.0.001" is read and only logged.

## 6. Framework windows and dialogs

| Window | Elements (exact labels / placeholders) | Shown when | Code | USB effect | Tag |
|---|---|---|---|---|---|
| **Copy Files** (`PasteWindowController.nib`, 373 × 163) | title "Copy Files"; file name label ("/1234567890" placeholder); "FILE NAME"; progress bar 0..100; "%.2lf%% " percent ("100.00%"); "%llu / %llu files copied"; "%.2lf MB / %.2lf MB size copied" (or GB); "%.2lf MB/sec" or "About %d Sec/Min/Hour/Day"; status "Waiting…"; button **Cancel** (Esc key, starts disabled, enabled by `UiEnableBTN`) | this PC receives files (paste or drop) | `PasteFilesProcess` @0x12bcc via `MAC_showUi` @0x143f2, `MAC_showTitle` @0x145fa, `MAC_setProcessBarValue` @0x14806, `MAC_setRemainingTimeValue` @0x153f4; `UiShow/UiSet/UiClose/UiEnableBTN` @0x12216.. | receive side of the file job (type 1 reads of 0x44/0x86/0x87/0x88/0x07; 0x85 acks) | OBSERVED |
| Cancel button | "Cancel" | user click | `-[PasteWindowController cancel:]` @0x1200d → `SetPasteCancelStatus` @0x1201a → job cancel handler | **type 5** abort + **0x85 code 2** (cancel) to the sender | OBSERVED (protocol.md 8.11) |
| **Error alert** (`NSAlert`, `AlertWindow`) | message "Error copying files"; informative text from the error; button "Close" | file job errors | `-[AlertWindow showWinodw:]` @0xb9fe via `ShowAlertWindow` @0xbf40, posted by the `MAC_*ErrorHandle` functions | the job ends with 0x85 code 2/3 or 0x07 status | OBSERVED |
| Error texts | "Not enough space on disk to copy" (`MAC_diskIsNotEnoughErrorHandle` @0x14ee6); "Error opening file \"%@\"" (@0x14b3c); "File size is larger than 4GB \"%@\"" (@0x14c1e); "Filename is too long \"%@\"" (@0x14fbf); "Error copying files \"%@\"" (@0x14a5a); "Error copying files" (@0x150a1); "File(s) not found" (@0x160e2); "Error reading file" + "Error Code" (@0x161bb, @0x163c0); "Error writing file\n Error Code = %d\n \"%@\"" (@0x14d00); "write file time out, file name = %@" (@0x14df3) | as named | as above | as above | OBSERVED (strings in `Ui.strings` and handlers) |
| **Boundary strip** (`BoundaryWindowController.nib`, borderless) | a 5-pixel colored strip at the crossing edge | cursor pushing against the edge, or entering from the peer | `ShowBoundary` @0xe8fc, `GetBoundaryRect` @0xe824, `-[BoundaryWindowController SetRect:]` @0xa62b / `Hide` @0xa7c7 | none | OBSERVED code; **never shown by the macOS app** because it sets the enable byte (HB 0xE → `s_cfg+0x99`) to 0 |
| **Drag window** (transparent `NSWindow` + `OSXDragView`) | invisible; lets a file drag continue from the peer onto this desktop | a 0x50 MouseCross with Drag = 1 arrives | `InitDropAndDragFunc` @0xb3e2, `FakeDragging` @0xb5d5 (posts synthetic mouse events), `-[OSXDragView mouseDown:]` @0xa96e, `namesOfPromisedFilesDroppedAtDestination:` @0xab70 | on drop: **0x42 PasteFiles** with drag = 1 | OBSERVED; drag handshake details INFERRED. ugreen-link: not planned (docs/file-drag.md) |

## 7. Keyboard behaviors and hotkeys

| Hotkey / key | Where it works | Effect | Code | USB effect | Tag |
|---|---|---|---|---|---|
| **KM Function Key** (L_SHIFT by default; L_CTRL, L_ALT, R_CTRL, R_SHIFT, R_ALT) | in the switch firmware, on the physical keyboard | switches the KM between PCs (press pattern UNKNOWN) | configured by type 8 (section 4) | type 8 sets it | OBSERVED payload; firmware behavior UNKNOWN |
| **Left Shift + Left Option** | while this Mac forwards input to the peer (cursor on the other PC) | take the cursor back to this Mac without crossing the edge | `SendKeyboardCommand` @0x10b57, hotkey index 0 in `s_cfg+0x10` (set by `GlExecuteHostBridgeAp` @0xecdd; `GlSetHotKey` never called) | stops HID forwarding; sends key-up and all-up reports | OBSERVED |
| Esc | while a file drag window is open | closes the drag window | `MyCGEventCallback` @0xf7ef (KeyUp 0x35) → `CloseDraggingWindow` @0xb583 | none | OBSERVED |
| Caps Lock | while the cursor is on the peer | the Mac's Caps Lock state follows the peer's keyboard LED | `LedChanged` @0xb1b1 → `SetCapsLockStatus` @0x1105f | reads GetState bits 0..2 | OBSERVED code; INFERRED meaning |
| Any key / mouse | while the cursor is on the peer | forwarded as HID reports to the peer | `MyCGEventCallback`, `SendKeyboardCommand`, `SlaveMouseButtonCommand` | type 4 piggyback or **type 2** reports `[01 …]` mouse, `[02 …]` keyboard | OBSERVED code; not in cap |
| Ctrl-Alt-Del | **no sender in the macOS app** | on receiving packet 0x52 the Mac types Ctrl+Alt+Delete into the other PC through the bridge keyboard | `ReceiveCtrlAltDel` @0x17bde | 6 × type 2 / piggyback keyboard reports | OBSERVED handler; INFERRED the Windows app sends 0x52 |

## 8. Background features (no dedicated UI)

| Feature | How the user triggers it | Code | USB effect | Tag |
|---|---|---|---|---|
| **Link to the other PC** (Data Link session) | automatic when both PCs run the app | Master: `AliveProc` @0x46a0 → `SendDpConnect` @0x16ea2; Slave answers in `RecieveDpConnect` @0x17134 | type 3 + grant + type 0 **0xC1**; then **0xC3** alive every ≥ 3 s idle; 13 s silence drops the link | OBSERVED; only the type-3 requests appear in cap (no peer) |
| **Clipboard sync** | copy text or an image on the PC that has the cursor | `PollPasteboard` @0xeb3b → `GetClipboardData` @0x6dad → `SendClipboardDataWithString/Image` → `SendDpClipboard` @0x17631; receive `ReceiveDpClipboard` @0x17844 → `SetClipboard` @0x70de | **0x41** header + **0x88** chunks; text UTF-16LE (format 7), image as DIB (format 2) | OBSERVED code |
| **Copy files with the clipboard** | Cmd-C files in Finder on one PC, paste in Finder on the other | sender: format 1 clipboard announcement; receiver: placeholder `sharelink.txt` on its pasteboard (`CopyFileUrlToPasteboard` @0x79b4), FSEvents watcher (`InitClipboardModule` @0x79dc, `fileCreateCallback` @0x7bf8) sees the paste, deletes the placeholder → `SendDpPasteFiles(0)` | **0x41** (format 1) → **0x42** → **0x44 / 0x87 / 0x86 / 0x88 / 0x07** with **0x85** responses; Copy Files window on the receiver | OBSERVED code; INFERRED user flow |
| **Drag files across the edge** | drag files in Finder to the screen edge | `checkMouseState` @0xfd98 records the dragged files, sends 0x50 with Drag = 1; the receiver opens the drag window; drop → `SendDraggedPasteFileCmd` @0xab5e | **0x50** (Drag 1) → **0x42** (drag 1) → file job | OBSERVED code; INFERRED flow. ugreen-link: not planned (docs/file-drag.md) |
| **Mouse crossing** | move the cursor past the edge chosen in Monitor Arrangement (push 20 move events) | `MyCGEventCallback` @0xf7ef, `checkMouseState` @0xfd98, `SendDpMouseCross` @0x17372, `ReceiveDpMouseCross` @0x174ef | **0x50**; then this PC's input goes out as HID reports (type 2 / piggyback) | OBSERVED code |
| **ForceConnected crossing** | role 'H', no app on the other PC, push the edge | `GlCursorJumpToOtherPC` @0x16d47 | no packet; HID reports only | OBSERVED code; behavior on hardware UNKNOWN |
| **Arrangement sync** | change Monitor Arrangement or Share Clipboard on either PC | `SendDpChgOrien` @0x16f63 / `ReceiveDpChgOrien` @0x1709a (mirrors Left↔Right, Top↔Down) | **0x53** | OBSERVED |
| **Hotkey re-send** | none (on every link-status change) | `checkStatus` → `SetKmkey` | **type 8** | OBSERVED cap:363 |

## 9. Configuration storage

### 9.1 Ini file `/USB-C Sharing Switch.ini`

| Item | Value | Tag |
|---|---|---|
| Path | `NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES)[0]` + `/USB-C Sharing Switch.ini` → `~/Library/Application Support/USB-C Sharing Switch.ini` | OBSERVED `getConfigFileName` app:0x1000056c0 |
| Writer | `updateSetupIni` app:0x100005ac0: `fopen("w")`, `"BoundaryMode=%d\nClipboardMode=%d\nFileMode=%d\nKmKey=%d"` (no trailing newline) | OBSERVED |
| Reader | `getSetupIni` app:0x10000576e: `fgets` line by line; line 1 must contain `BoundaryMode=`, line 2 `ClipboardMode=`, line 3 `FileMode=`, line 4 `KmKey=`; values parsed with `strtoul(…, 10)` after `=` | OBSERVED |
| Fallback | file missing, or any line missing / out of order → `BoundaryMode=0`, `ClipboardMode=1`, `FileMode=1`, KmKey unchanged (1), then the file is rewritten | OBSERVED app:0x100005a30..0x100005a55 |
| Written by | Left/Right/Top/Down Side, Share Clipboard, Always Ignore/Overwrite/Rename, KM Function Keys combo, and the fallback above | OBSERVED |

| Key | Values | Default | UI | Framework field |
|---|---|---|---|---|
| `BoundaryMode` | 0 Left, 1 Right, 2 Top, 3 Down | 0 | Monitor Arrangement | `s_cfg+0x0` |
| `ClipboardMode` | 0 off, 1 on (any non-zero → 1) | 1 | Share Clipboard | `s_cfg+0x4` |
| `FileMode` | 0 Ignore, 1 Overwrite, 2 Rename | 1 | Duplicate Filename Policy | `s_cfg+0x8` |
| `KmKey` | 0 L_CTRL, 1 L_SHIFT, 2 L_ALT, 4 R_CTRL, 5 R_SHIFT, 6 R_ALT | 1 | KM Function Keys | type 8 payload |

Fixed values the app adds (not in the ini, `getSetupIni` app:0x100005a5b): ForceConnected enable 1,
file transfer enable 1, boundary strip enable 0. OBSERVED.

### 9.2 NSUserDefaults

Not used: no `NSUserDefaults` reference in the app or framework code. The `NSUserDefaultsController` in
`HostBridge.nib` is the Xcode template object and is not connected. OBSERVED.

### 9.3 Local control FIFO (scriptable interface of the macOS app)

Requests on `/tmp/PIPE_HOSTBRIDGE_CTOS`, replies on `/tmp/PIPE_HOSTBRIDGE_STOC` (both created with
`mkfifo` by `MacPipeComm::InitialServer` @0xcfc2). OBSERVED. A connected client switches the framework to
debug mode (no edge resistance). Full command list: protocol.md section 11.

| Command | Reply | Mirrors UI item | USB effect |
|---|---|---|---|
| `GetConnectState` | Connected / ForceConnected / MisMatch / Disconnected | status icon | none |
| `GetRole` | Master / Slave | — | none |
| `GetDirection`, `SetDirection=Left\|Right\|Top\|Down` | Left/Right/Top/Down, OK | Monitor Arrangement | Set: 0x53 if linked |
| `GetClipboardShare`, `SetClipboardShare=True\|False` | True/False, OK | Share Clipboard | Set: 0x53 if linked |
| `GetFileCopyConfig`, `SetFileCopyConfig=FileCopyIgnore\|FileCopyOverwrite\|FileCopyRename` | same names, OK | Duplicate Filename Policy | none |
| `GetFileTransferState` | True/False | Copy Files window | none |
| `GetMouseInScreen` | In / Out | — | none |
| `SwitchUFP` | OK | Invoke Port-Switching | type 7 arg 0x80 |
| `SetButtonKeyUpOnMouseCross=…` | OK | — | none |
| `ExitApp` | none | Quit | 0xC2 if linked |

Note: the FIFO settings do not rewrite the ini; `checkStatus` picks up a changed arrangement and then
rewrites it through `setBounadryMenuItem:`. OBSERVED.

## 10. Features the app does not have (bounded negatives)

- No direct "select port 1 / port 2" command: type 7 only ever carries 0x01 or 0x80. OBSERVED.
- No firmware update UI in this build (no flash / update command type exists, types 0..9 only). OBSERVED.
- No keyboard shortcuts on menu items. OBSERVED nib.
- No UI to change the return hotkey (Left Shift + Left Option is fixed). OBSERVED.
- No UI to send Ctrl-Alt-Del. OBSERVED.
- Help item hidden; `UserGuide.pdf` absent from the bundle. OBSERVED.
