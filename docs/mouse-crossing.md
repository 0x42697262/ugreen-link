# Mouse and keyboard crossing (phase 3b): design

Status: **approved (D1..D10), implementation in progress (M1..M3).**
Goal: one keyboard and mouse for two laptops (NixOS with KDE Plasma 6, CachyOS with Hyprland 0.57 or
KDE) on Wayland, through the CM691 bridge.
The hardware switch command (SwitchUFP 0x80) does not move the KM, even with both laptops linked
(phase 2 test b). Crossing is how one KM drives both laptops.

Read with: `protocol.md` (sections 8.7, 9, 10), `safety.md` ("HID reports"), `cli-spec.md` (3.12),
`ui-inventory.md` (section 7). The firmware evidence below comes from `fw.asm` (x86_64
`Host_bridge_Framework`). Tags are the same as in protocol.md: **OBSERVED**, **INFERRED**, **UNKNOWN**.
KWin and portal facts come from the sources of the installed versions (KWin 6.8.2,
xdg-desktop-portal-kde 6.8.2, xdg-desktop-portal 1.22.1 and 1.22.2, libei 1.6.0, Hyprland 0.57.2,
xdg-desktop-portal-hyprland 1.5.0). They are tagged **SOURCE**, with a
file name.

## 1. Facts this design rests on

### 1.1 Hardware (runtime tests by the user)

| Fact | Tag |
|---|---|
| A type-2 report from host A shows up as input on host B. This works from **either role**: from NixOS as H, the CachyOS cursor moved; from CachyOS as S, the NixOS cursor moved (re-test 20:43). | OBSERVED |
| Injection works with no daemon on the other side (ForceConnected). | OBSERVED |
| Injection never re-enumerates the bridge or moves the KM. A hardware button press swaps the roles and re-enumerates. | OBSERVED |
| Bridge HID interface 1 (sysfs `report_descriptor`). Report 1: 5 button bits, 3 padding bits, then int8 wheel, int8 X and int8 Y (5 bytes with the ID). Report 2: 8 modifier bits, then **6 key slots**, logical max 0x65 (8 bytes with the ID, no reserved byte). Output report 2: 5 LEDs. | OBSERVED (descriptor read on NixOS) |

What the descriptor means for us:
- The app's 8-byte mouse report has 3 trailing zero bytes that the HID parser ignores.
- The keyboard usage goes into key slot 1.
- Usages above 0x65 (0x66.., and E0..E7 in a slot) are out of the logical range, so the receiving OS
  ignores them. Modifiers therefore only work through the modifier byte. INFERRED from the HID spec.

### 1.2 What the macOS app does (fw.asm)

Details and addresses are in section 13. The behaviors that shape this design:

| Behavior | Evidence |
|---|---|
| Crossing model: there is one cursor. The PC whose cursor crosses its exit edge sends **0x50 MouseCross** and becomes the *forwarder*: its own input devices now drive the peer. The receiver of 0x50 becomes the owner and warps to the entry point. The return is the same thing in the other direction: the controlled PC's event tap sees the bridge's HID mouse as local input, hits its own (mirrored) exit edge, and sends 0x50 back. There is no other "take it back" packet; 0x51 is unused. | OBSERVED `checkMouseState` @0xfd98, `ReceiveDpMouseCross` @0x174ef, `s_mousePos` writers |
| ForceConnected (no link): at the edge, `GlCursorJumpToOtherPC` @0x16d47 starts forwarding and sends no packet. Only the hotkey, device removal, sleep or quit bring the cursor back. | OBSERVED |
| Return hotkey LShift + LOption (index 0 of the table @0x10d0c; `GlSetHotKey` has no callers). After it, the app sends `01 00…` (if a button was held) and `02 00…`, then warps the cursor to the center of the main display. | OBSERVED @0x10cad |
| The receiver of 0x50 sends `01 00…` / `02 00…` through **its own** bridge, into the PC that just lost control. This only makes sense because injection works from both roles. | OBSERVED @0x175fb |
| Mouse: CGEvent integer deltas (already accelerated), truncated to int8. One button value at a time (1, 2, 4). Button 3 and higher all become 4. Any button-up sends `01 00…`. Vertical wheel only. | OBSERVED `MyCGEventCallback` @0xf926, `SlaveMouseButtonCommand` @0x10760 |
| Keyboard: one key slot. A key-up always sends usage 0. Modifier-only press: `02 <bit> <E0..E7>`. RCtrl / ROption are mapped to wrong usages (they become Ctrl+M and Alt+F7 on the peer). | OBSERVED `SendKeyboardCommand` @0x10b57 |
| Pacing: 7-report ring; the newest report is dropped when the ring is full; a 1 ms sleep after each report. Each report is offered for 10 ms to piggyback on the next GetState, otherwise it is sent alone as type 2. While reports are pending, the poll loop skips its wait. | OBSERVED `AddHidCmd` @0x17f2d, `HidCmdProc` @0x17d34, `IssueHidCmd` @0x8e07, `ReceiveCmdProc` @0x18501 |
| Edge resistance: the PC crosses on the 21st consecutive event at the edge. 1 s cooldown; 0.3 s with no edge logic after becoming owner. | OBSERVED |
| Entry point in 0x50: 0..4095 along the edge, 3 or 0xFFC on the crossing axis. The receiver maps it to its edge ±5 px. | OBSERVED `SetPositonForOutOfMonitorForDefault` @0xe778, `CursorGoToSideForDefault` @0xde1d |

### 1.3 KWin 6.8.2 InputCapture (what we rely on for local-input safety)

| Fact | Tag |
|---|---|
| The portal is present: `org.freedesktop.portal.InputCapture` **version 2** (CreateSession2, Start, GetZones, SetPointerBarriers, Enable, Disable, Release, ConnectToEIS; signals Activated, Deactivated, Disabled, ZonesChanged). SupportedCapabilities = 7 (keyboard, pointer, touch). The KDE backend lists `org.freedesktop.impl.portal.InputCapture`. | OBSERVED (`busctl --user introspect`, `kde.portal`) |
| **The capture ends by itself when the daemon dies** (crash, kill, exit), by two independent paths: (1) the daemon's EIS socket closes → KWin `EIS_EVENT_CLIENT_DISCONNECT` → `removeInputCapture` → deactivate; (2) the portal frontend closes the sessions of a peer that left the bus (`xdp-session.c` `on_peer_disconnect`) → xdp-kde `Session::closed` → KWin `removeInputCapture`. (KWin's own `serviceUnregistered` watch covers a crash of xdp-kde itself.) | SOURCE `eisinputcapture.cpp`, `eisinputcapturemanager.cpp`, xdp-kde `inputcapture.cpp` :89, xdg-desktop-portal `xdp-session.c` |
| **Meta+Shift+Esc always ends an active capture.** It is a global shortcut (`disableInputCapture`). If the user removes the binding, the hard-coded default still works. It calls `disable()`, which deactivates and clears the barriers, and the portal emits **Disabled**. | SOURCE `eisinputcapturemanager.cpp` `BarrierSpy::keyboardKey`; user's `kglobalshortcutsrc` has `disableInputCapture=Meta+Shift+Esc` |
| On every activation the portal shows a persistent notification ("Input Capture Started … Press Meta+Shift+Esc to stop this."). It closes on deactivate. | SOURCE `inputcapture.cpp` (kde) |
| A barrier activates when the previous and current pointer positions are both on the barrier line and the motion has a component across it. The `cursor_position` reported is position + delta. While active, the cursor is hidden. Release with `cursor_position` warps the cursor there. | SOURCE `BarrierSpy::pointerMotion`, `barrierHit`, `deactivate` |
| A barrier must cover the **whole** edge of one screen, on the outer boundary of the screen union. Right and bottom edges use `x + width` / `y + height`; the portal subtracts 1. | SOURCE `inputcapturebarrier.cpp` |
| The EIS side offers one aggregated "capture pointer" (relative motion, buttons, scroll) and one "capture keyboard" (keymap fd, modifiers) for **all** local devices. This includes the bridge's own HID interface on that host. Pointer motion is KWin's **accelerated** delta, as a float. Keys are evdev keycodes (`nativeScanCode`). Wheels arrive as `scroll_discrete` (v120), touchpads as `scroll` (float) plus `scroll_stop`. Gestures are swallowed and not sent. | SOURCE `eisinputcapture.cpp`, `eisinputcapturefilter.cpp` |
| There is **no way to activate capture immediately** (only barriers). | SOURCE portal XML ("There is currently no way for an application to activate immediate input capture") |
| Start supports `persist_mode` / `restore_token` (KDE stores `restore_data`; the dialog has an "allow restore" option). | SOURCE `inputcapture.cpp` (kde) |
| Host apps get their app id from their cgroup, or from `org.freedesktop.host.portal.Registry.Register` (v1, present). Register checks for a matching `.desktop` file. | OBSERVED (busctl), strings in xdg-desktop-portal 1.22.1 ("Desktop file %s does not exist") |

## 2. Model: one cursor, two symmetric hosts

Injection works in both directions, and each laptop has its own built-in keyboard and touchpad, so the
design copies the app's model and does not tie anything to the KM role:

- At any moment, at most one host is the **forwarder**. Its compositor has captured all of its local input
  (the USB KM if it is attached here, the built-in keyboard and touchpad, and the bridge HID interface),
  and the daemon sends that input as HID reports through its own bridge side into the other host.
- The other host is the **owner**: its cursor is visible and moves. Every device on either laptop moves
  this one cursor.
- When neither host forwards (startup, after a return), both are owners with their own cursors. That is
  the same as the app's start state (`bIsMaster = 1` on both).
- The role ('H'/'S') only decides where the USB KM is physically attached. It does not decide who sends.

What the user sees:
- **After a return to A, B stays the forwarder.** B's built-in keyboard and touchpad drive A's cursor, B's
  cursor is hidden, and KDE shows its "Input Capture Started" notification on B for as long as that lasts.
  It ends when the cursor goes back to B, or with the hotkey (or Meta+Shift+Esc) on B, which makes both
  hosts owners again.
- The benefit: the receiver of every 0x50 is normally the host that holds the active capture, so it can
  place the cursor exactly at the entry point (Release with `cursor_position`). Wayland offers no other warp.

Rejected alternative: "each laptop keeps its own devices", where only the host that started a crossing
forwards and both are owners after a return. With only 0x50 on the wire, a host cannot tell "the peer
stopped forwarding into me" (hotkey return) from "the peer is still forwarding". Its next barrier hit
would then be ambiguous: is it a return, or its own crossing? That model needs a new packet type with no
evidence in the app, so the gate would refuse it (decision D2).

Per-host crossing states (the daemon's `capture` module):

```
            mouse enable + portal ok                   barrier Activated
 Off ──────────────────────────────► Armed ─────────────────────────────► Pending
  ▲        mouse disable / Meta+Shift+Esc   ▲   ▲                         │ │
  └──────────────────────────────────────── │   │ Release (moved back,    │ │ pushed ≥ EdgeResistance
                                            │   │ 0x50 send failed)       │ │ and (linked) 0x50 sent ok
                                            │   └─────────────────────────┘ ▼
                                            │                           Forwarding
                                            └─── return: hotkey, 0x50 received, link lost,
                                                 device lost, stop, watchdog, idle timeout
                                                 (always: releases first, then Release)
```

- **Off**: no portal session, or the session is disabled.
- **Armed**: barriers set and capture enabled. The cursor is local.
- **Pending**: KWin has activated the capture (the cursor is hidden), but nothing has gone to the peer yet.
  This is where edge resistance and the 0x50 handshake happen.
- **Forwarding**: input goes to the peer as HID reports.

## 3. Input source: InputCapture portal plus an EIS receiver

### 3.1 Portal flow (D-Bus, session bus)

1. `org.freedesktop.host.portal.Registry.Register(app_id, {})` as the first portal call on the connection.
   If it fails, we go on without it: the dialog then shows the terminal's or service's name. This needs a
   `.desktop` file (decision D6).
2. `CreateSession2({session_handle_token})` → `session_handle`.
3. `Start(session, "", {handle_token, capabilities: 3 (keyboard|pointer), persist_mode: 2, restore_token?})`
   → Request; the `Response` signal brings `capabilities` and `restore_token`. The token is stored in
   `$XDG_STATE_HOME/ugreen-link/inputcapture.token` (0600; the directory is created 0700 the way F3 does it).
   Versioned (guidelines 4.4): first line `ugreen-link-token 1`, then the token. A file with the token
   alone (version 0) is read and rewritten as version 1 at the next save. A file from a newer version
   (`TokenFileFromNewerVersion`) or with a broken first line (`TokenFileBroken`) is deleted: that is
   the fix for this file, because the desktop then asks for the permission once more and a new token
   is saved (a token is single-use, so nothing else is lost). The deletion is logged when the capture
   session starts (`mouse: portal: the restore token file ...; deleted it, ...`), also when the session
   is then denied, and again as `restore token problem (...)` when it becomes ready. A token that
   cannot be saved is logged (`restore token problem`).
   The first time, KDE shows the "Input Capture Requested" dialog. After that the token restores the
   session without a dialog.
   **Impl version 1 (Hyprland, xdph 1.5.0):** the 1.22 frontend leaves `CreateSession2` and `Start`
   unhandled when its impl is older than version 2 (`input-capture.c` `handle_create_session2` and
   `handle_start`: `impl_version < 2` → `G_DBUS_METHOD_INVOCATION_UNHANDLED`, i.e. UnknownMethod),
   although introspection lists them, and its `version` property reads 1. On UnknownMethod for
   `CreateSession2` we call the legacy `CreateSession("", {handle_token, session_handle_token,
   capabilities: 3})` instead; its Request `Response` carries `session_handle` and `capabilities`
   (the session is then STARTED: no `Start`, no restore token, no dialog). Fixed after the CachyOS
   test showed `off (unavailable)` (reports/mouse-hyprland-fix.md).
4. `ConnectToEIS(session, {})` → a unix fd (passed with SCM_RIGHTS; the connection negotiates `NEGOTIATE_UNIX_FD`).
5. `GetZones` → `zones a(uuii)`, `zone_set`.
6. `SetPointerBarriers(session, {}, barriers, zone_set)`: one barrier per screen whose edge lies on the outer
   boundary of the zone union, on the exit edge for `BoundaryMode` (0 Left → right edge, 1 Right → left
   edge, 2 Top → bottom edge, 3 Down → top edge; the same reading as `OutOfMonitorForDefault` @0xe6fb).
   `failed_barriers` is checked. If none is left, the state becomes Off with a reason in `status`.
7. `Enable(session, {})`.

Signals: Activated (`activation_id`, `cursor_position`, `barrier_id`), Deactivated, Disabled,
ZonesChanged (→ steps 5..7 again), `org.freedesktop.portal.Session.Closed` (→ Off). Requests are
asynchronous: the daemon never blocks on a D-Bus reply. Each call has a serial, and replies and
`Response` signals are matched to it. The match rules are added before each call, as the Request
documentation requires.

An arrangement change (`arrangement …`, a peer's DpConnect / 0x53) leads to new barriers (steps 5..7).

### 3.2 EIS receiver (libei wire protocol, done in Zig)

Wire format (SOURCE libei `doc/protocol/doc/overview.md`, `types.md`): a 16-byte header (u64 object id,
u32 length, u32 opcode), native byte order, 4-byte aligned arguments, strings length-prefixed and
NUL-padded, fds through SCM_RIGHTS.

- Handshake: `handshake_version(1)`, `context_type(receiver = 1)`, `name("ugreen-link")`,
  `interface_version` for each interface we use (`eis.client_versions`: ei_connection 1, ei_callback 1,
  ei_pingpong 1, ei_seat 2, ei_device 3, ei_pointer 1, ei_scroll 1, ei_button 1, ei_keyboard 1), then
  `finish`. Then the server's `connection` event. The client's behavior and its deviations from libei
  are in input-capture.md section 3.
- `ei_connection.seat` → `ei_seat.capability` (name → mask) → `done` → `bind(pointer|button|scroll|keyboard)`.
  Absolute pointer and touch are not bound, so KWin does not create its absolute device.
- `ei_seat.device` → `ei_device.interface` (pointer, button, scroll, keyboard objects), `resumed`.
- Events used: `ei_device.start_emulating(serial, sequence)` (the sequence equals the portal's
  `activation_id`), `stop_emulating`, `frame`; `ei_pointer.motion_relative(f32,f32)`;
  `ei_button.button(u32 evdev button, u32 state)`; `ei_scroll.scroll(f32,f32)`, `scroll_discrete(i32,i32)`,
  `scroll_stop`; `ei_keyboard.key(u32 evdev key, u32 state)`, `keymap` (we close the fd at once:
  keycodes are physical positions, and the peer applies its own layout), `modifiers` (ignored; we track
  modifiers from the key events).
- `ei_connection.ping` → `ei_pingpong.done`. `disconnected` / EOF → Off and a release (section 6).
- Events are applied only between a `start_emulating` whose sequence matches the current `activation_id`
  and the matching `stop_emulating`. Anything else is counted and dropped.

### 3.3 Why not EVIOCGRAB or uinput

The compositor-managed capture gives back local input by itself when the daemon dies (1.3). A grab on
evdev devices would need the `input` group, would not include the compositor's escape, and would survive a
hung daemon. Not used.

## 3a. Backends and desktop support

### 3a.1 The `CaptureBackend` interface

The crossing state machine (`capture.zig`) talks only to `src/capture_backend.zig`:
`start`, `stop`, `setBarriers`, `enable`, `disable`, `release(activation_id, cursor)`, `pollFds`,
`dispatch`, `nextEvent`. Events: `ready`, `zones`, `barriers_set`, `activated`, `deactivated`, `disabled`,
`closed(reason)`, and input (`motion`, `button`, `scroll_discrete`, `scroll`, `scroll_stop`, `key`, `frame`,
evdev codes). Input is delivered only while a capture is active. Another backend can be added without
touching `capture.zig`. Only the portal backend (`portal.zig` + `dbus.zig` + `eis.zig`) is built. The
interface contract and the portal backend's rules are in input-capture.md.

When `disable` fails (the portal's Disable call could not be sent), the state machine still goes
idle, and the daemon logs the warning `mouse: disabling capture failed: ERROR` (since 0.2.1;
before, the failure was dropped): the compositor may then still hold the barriers until the
session ends or the next enable (INFERRED from the portal's Enable/Disable contract; UNVERIFIED on
hardware).

### 3a.2 Who implements the InputCapture portal today

| Desktop | Portal backend | InputCapture | Permission flow | Compositor escape | Tag |
|---|---|---|---|---|---|
| KDE Plasma 6.8 (NixOS laptop) | xdg-desktop-portal-kde 6.8.2 | yes, impl **version 2** (`Start`, `persist_mode`, restore data) | dialog "Input Capture Requested" on `Start`; restore token afterwards | **Meta+Shift+Esc**, built in, works even if unbound | SOURCE (1.3), OBSERVED busctl |
| Hyprland 0.57.2 (CachyOS laptop) | xdg-desktop-portal-hyprland 1.5.0 | yes, impl **version 1** (only `CreateSession`; the 1.22 frontend then answers `CreateSession2` and `Start` with UnknownMethod and exposes `version` 1, input-capture.c `impl_version < 2`: we fall back to the legacy `CreateSession`, step 2 of 3.1) | **no dialog** in the portal. Hyprland checks its own permission `input-capture` for the portal's Wayland client, and only when `ecosystem:enforce_permissions` is on (default **off**) | **none by default.** The user must bind the dispatcher `release_input_capture` with `allow_input_capture = true` (section 3a.3) | SOURCE xdph `src/portals/InputCapture.cpp`, Hyprland `src/protocols/InputCapture.cpp`, `src/config/values/ConfigValues.cpp`, `src/keybinds/Manager.cpp` |
| GNOME 45+ | xdg-desktop-portal-gnome + mutter | yes (from memory: added in GNOME 45, the reference implementation by the libei authors) | dialog | UNKNOWN | not checked here |
| wlroots compositors (Sway, ...) | xdg-desktop-portal-wlr | no (from memory) | — | — | not checked here |
| COSMIC, Niri, others | — | UNKNOWN | — | — | not checked here |
| X11 sessions | none | no portal input capture | — | — | sketch 3a.4 |

### 3a.3 Hyprland: what differs from KDE (from the 0.57.2 / xdph 1.5.0 sources)

- **Barrier trigger:** Hyprland tests the segment from the old to the new, unclamped pointer position
  against each barrier (`CPointerManager::move` → `CInputCaptureProtocol::motion`, `isLineIntersect`).
  The first motion across the edge activates; there is no "two events on the line" rule as in KWin.
  Edge resistance (5.3) works the same, since it is counted by us after activation.
- **Barrier validation:** xdph checks that every segment of the barrier has a screen on exactly one
  side (`isBarrierValid`); Hyprland checks again and, with `input-capture:enforce_barriers` (default on),
  answers an invalid barrier with a **Wayland protocol error**, which kills the xdph connection. Our
  barriers are whole outer edges (`barriersFor`), which pass both checks. Right/bottom edges use
  `x + width` / `y + height`, as on KDE.
- **Key repeat:** Hyprland **synthesizes repeats** while a key is held: release + press of the same key
  at the keyboard's repeat rate (`CInputCaptureResource::startKeyRepeat`). KWin sends none. `hidout`
  therefore folds "release K, then press K within the same report slot" into nothing (4.2), so the peer
  sees one held key and repeats it itself.
- **Keybinds while captured:** Hyprland binds do not run while captured unless the bind has
  `allow_input_capture = true` (`keybinds/Manager.cpp` :929). The key events still reach us.
- **Escape (required on Hyprland, documented in the test steps):** add to the Hyprland config (0.57 uses
  Lua):
  `hl.bind("SUPER + SHIFT + Escape", hl.dsp.release_input_capture(), { allow_input_capture = true })`.
  `release_input_capture` calls `forceRelease` (deactivate + disable), like KWin's Meta+Shift+Esc. The
  daemon sees `Disabled` and treats it like D5. Without this bind, the only local escapes are our hotkey
  (needs a working daemon) and the daemon dying.
- **Daemon death:** the xdg-desktop-portal frontend closes the sessions of a peer that leaves the bus
  (`xdp-session.c` `on_peer_disconnect`) → xdph `Session.Close` → `whandle->sendDisable()` and the
  Wayland object is destroyed → Hyprland `destroyResource` → `forceRelease`. INFERRED from the source
  chain; the `kill -9` hardware test checks it. Closing the EIS socket alone does **not** release on
  Hyprland (`Eis.cpp` only drops its devices), unlike KWin.
- **cursor_position in Activated:** xdph passes Hyprland's `wl_fixed_t` values into a `double` parameter
  without `wl_fixed_to_double` (`setActivated` lambda → `activate`). The reported position may be 256 times
  too large. UNKNOWN until the hardware test logs it. The daemon only uses it as a hint: a position outside
  the zones (more than one screen away) is replaced by the barrier's midpoint.
- **Release with cursor_position:** honored (`Pointer::mgr()->warpTo`). Without it xdph sends (-1, -1),
  which means "no warp".
- **Zones:** logical (scaled) output sizes from xdg-output. A monitor layout change clears all barriers,
  disables the session and emits `ZonesChanged`; the daemon re-reads the zones, sets the barriers and
  calls `Enable` again.
- **Seat:** Hyprland's EIS seat offers pointer, button, scroll and keyboard; it creates the pointer device
  only if all three pointer capabilities are bound. We bind exactly pointer, button, scroll, keyboard.
- **Activation ids** grow by 5 per activation (any value is fine for us; only equality is used).
- **Restore token:** xdph does not persist; the frontend may still return a token. There is no dialog to
  skip on Hyprland anyway.

### 3a.4 Fallback sketches (not built)

**(1) evdev grab, hotkey-only.** For a desktop without InputCapture. A small mode where a global hotkey
(read from the keyboard's evdev node) starts forwarding: the daemon `EVIOCGRAB`s the keyboards and
pointers, forwards their evdev events through `hidout`, and ungrabs on the return hotkey. No edge
detection (there is no cursor position). Requirements and safety:
- needs read access to `/dev/input/event*` (the `input` group: every member can keylog; an explicit opt-in);
- a **watchdog**: a second process (or a kernel-side timer via `prctl(PR_SET_PDEATHSIG)` + a supervisor)
  that ungrabs when the daemon stops answering for 2 s; grabs are released by the kernel when the fd
  closes, so a crash releases, but a hang does not;
- a hard escape that does not depend on the main loop: a dedicated thread reading the grabbed keyboard
  for a fixed chord (e.g. both Shifts + Esc) that ungrabs directly;
- a maximum grab time (e.g. 30 min without input → ungrab).

**(2) X11.** XInput2 + XFixes pointer barriers (`XFixesCreatePointerBarrier` on the outer edge, XI2
`XI_BarrierHit` events with the delta) give edge detection; `XIGrabDevice` / `XGrabPointer` +
`XGrabKeyboard` capture input while forwarding, with raw motion from `XI_RawMotion`. X11 releases grabs
when the client disconnects. Needs an X11 client in Zig (the X protocol over the `DISPLAY` socket, with
MIT-MAGIC-COOKIE auth), similar in size to `dbus.zig`. Escape: the grab ends when the daemon's
connection closes; X servers have no built-in escape key.

## 4. From captured events to HID reports (`hidout`, a pure module)

### 4.1 Pointer
- Motion: `dx, dy` (float) × `PointerScale` (default 1.0) go into an accumulator with the fractional
  remainder kept. One report per slot carries `clamp(acc, ±127)`, and the rest carries over to the next
  slot. The app truncates; we never truncate.
- Double acceleration: KWin sends accelerated deltas, and the peer accelerates the bridge mouse again,
  just as with the app. Recommendation in the setup guide: give the bridge mouse device on each laptop a
  flat acceleration profile (System Settings → Mouse, select the bridge device).
- Buttons: the evdev button → the app's single value. BTN_LEFT → 1, BTN_RIGHT → 2, BTN_MIDDLE → 4.
  BTN_SIDE, BTN_EXTRA and others are **dropped**, not sent as 4: the app's "any other button = 4" would
  turn Back into a middle-click paste on Linux. When a second button is pressed, its value replaces the
  first (the peer sees the first released; this is the app's behavior and the only allowed shape). A
  release sends `01 00…` only if the released button is the one currently reported.
- A button change first flushes pending motion in the same report (`01 b w dx dy`), so a click lands
  where the pointer is.
- Wheel: `scroll_discrete` v120 → clicks (accumulated, 120 = one click). `scroll` (touchpad) →
  accumulated, `ScrollStep` units (default 15, which is KWin's delta for one wheel click) = one click.
  `scroll_stop` clears the remainder. The sign is flipped (ei: positive = down; HID: positive = up).
  Horizontal scroll is dropped: the report has no pan field, and bytes 5..7 must stay zero.

### 4.2 Keyboard
- `keymap.zig`: evdev keycode → HID usage (the standard USB HID usage table, as in Linux
  `hid-input.c`), **limited to the 106 usages in `protocol.key_usages`**. Keys outside it are dropped
  and logged once per key: KEY_102ND (0x64, ISO key; the user's laptops are US pc104), KEY_RO /
  KEY_YEN-type keys, F13..F24, KP-equal, Power, and media keys (consumer page, not part of a boot keyboard).
- Modifiers (LCtrl 29, LShift 42, LAlt 56, LMeta 125, RCtrl 97, RShift 54, RAlt 100, RMeta 126) only
  go into the **modifier byte**, always with usage 0 in the slot. This fixes the app's RCtrl / ROption bug,
  and E0..E7 in a slot are out of the descriptor's range anyway.
- **Lazy modifiers**: a modifier press is not sent on its own. It goes out with the next non-modifier key,
  button or wheel report. If it is released with nothing in between, the press and release go out then,
  so a Meta tap still opens the peer's launcher. As a result, the return hotkey (RShift + RAlt by default) and
  KWin's escape (Meta+Shift+Esc) never reach the peer half-pressed. (The app forwards the first hotkey
  key and clears it afterwards, 4.)
- One key slot (the app's shape): a key press sends `02 m u`. If another key was in the slot, the
  peer sees it released (this is how rollover typing works). A release sends `02 m 00` only if the
  released key is the one in the slot; otherwise nothing is sent (it was already released by being
  replaced). We do not re-send an older held key, because the peer would see a new press.
- Repeats: KWin sends no repeat events; Hyprland synthesizes release + press pairs at the repeat rate
  (3a.3). A release of the slot key is held back until the end of its report slot; a press of the same
  key in that slot cancels both, so the peer sees one held key and repeats it itself. Caps Lock is an ordinary key (0x39); LED sync (GetState bits
  0..2) is out of scope for now.
- Keys and buttons that were already held when the capture started never had their press forwarded, so
  their releases are dropped (they are not in the ledger).

### 4.3 Pacing
- One report per slot. The slot is `HidIntervalMs`, default **10** (the current `hid_gap_ms`, about
  100 reports/s, at most 12,700 px/s of motion before carry-over). The app paces at about 1 ms plus the
  USB round trip. The option may go down to 2 ms after the hardware test measures the real round trip
  (decision D8).
- Priority in each slot: releases first, then key and button events in order (each with the motion
  accumulated so far), then motion only. Key and button events go into a bounded FIFO (64). If it
  overflows, the capture is released (section 6): a press must never be lost after it was sent, and a
  release must never be dropped.
- With `HidPiggyback=1` (the default, as the app) the stream's reports ride on the next transmit,
  receive or GetState CDB at their slot, the stream's own key-ups and button-ups included; with 0
  they are type 2. Either way they go between GetState polls and do not wait for a transmit grant
  (`IssueHidCmd` @0x8e07 takes no lock). Release *sequences* (stop, send error, device open),
  `debug hid` batches and Ctrl+Alt+Delete are always type 2. A stream release that rode on a failed
  command counts as maybe held and is sent again as a state (docs/safety.md "HID piggyback on types
  0, 1 and 4").

### 4.4 In the code (`keymap`, `hidout.HidOut`)

`keymap` (facts FM-027..FM-029 in facts/mouse.md):
- `keymap.rows` maps an evdev key to the usage of the same physical key on the HID keyboard page
  0x07 (the mapping of Linux `hid-input.c`), built from the USB HID Usage Tables and
  linux/input-event-codes.h; each row carries the kernel's name without `KEY_`. `usage_by_code`
  covers the codes 0..255 (`table_codes`); 0 means no mapping.
- `keymap.key` returns only usages in `protocol.key_usages` (the app's `KeyCodeTable`, FM-027).
  So `102nd` (0x64, the ISO key) is in the table but dropped; `compose` (0x65) is the Application /
  Menu key.
- The eight modifier keys map to a bit of the modifier byte (`keymap.modifierBit`), never to a
  usage: the descriptor's logical max 0x65 would make E0..E7 in a slot invisible (FM-028).
- `keymap.button` returns the app's single button value (1 left, 2 right, 4 middle); side and
  extra buttons are dropped (FM-029).

`hidout.HidOut`:
- The motion and smooth-scroll accumulators are bounded by `accumulator_max`, so a bogus huge
  delta cannot overflow the conversions. `takeStep` takes up to 127 whole units toward zero; the
  rest stays.
- `flushMotion` queues the accumulated motion (and wheel) ahead of a discrete report. `pushKey`
  flushes first, so with Ctrl+wheel the wheel goes out before Ctrl-up; `syncModifiers` sends the
  held modifiers before a button or wheel report (Ctrl+click, Ctrl+wheel).
- Lazy modifiers: a modifier tapped with nothing in between goes out as a press, then a release.
  A modifier pressed before the capture started has its release dropped.
- Repeat folding: a "release K" still queued and less than `repeat_fold_ms` old, then "press K",
  drops both. Hyprland's synthetic repeats come as such a pair from one timer callback; a human
  double tap ("ll") is tens of ms apart (FM-030, gate K2).
- Rollover (`rollover` > 1; `KeyRollover=6` is the default): in `multiKey` each held key has its
  own slot (up to `rollover`) and a release sends the remaining keys. A press beyond the rollover
  is dropped, and so is its release. Only usages up to 0x65 (the descriptor's logical max) take
  part; the others (Lang keys) go out alone as in the app, after the held keys are released.
  `rollover_next` takes effect at the next `reset` (a reload while keys are held).
- `motionRaw` is the unlinked "slam" to the peer's edge (5.1). It has its own queue, drained
  first, so user motion cannot cancel it (gate E2, 15.6).
- The queue of key and button reports is bounded. On overflow `overflowed` is set and the owner
  must end the capture: a press must never be lost after it was sent (4.3).

## 5. Crossing protocol

### 5.1 Unlinked (peer without ugreen-link: ForceConnected)
- Armed → barrier → Pending → (resistance met) → Forwarding. No packet (`GlCursorJumpToOtherPC`).
- Return: the hotkey, Meta+Shift+Esc, `mouse disable`, device loss or stop.
- **Opt-in only** (`MouseCrossingUnlinked=1`, decision D4). If the peer *does* run a daemon that is not
  linked and also captures, the two forward into each other. Each host's capture swallows the bridge
  device's injected input and sends it back: a feedback loop. It is escapable (the hotkey or
  Meta+Shift+Esc on either side), but it must not happen by default. When both daemons run, they link
  within seconds, so the linked path covers the user's normal setup.
- Edge return, later step (M5): virtual position tracking. At the crossing, the daemon first "slams"
  the peer cursor onto the entry edge with ⌈peer size / 127⌉ reports of ±127 on the crossing axis.
  Clamping makes this exact whatever the peer's acceleration. It is safe here because the peer has no
  capture. Then it tracks `x_virtual` along that axis with `PeerScreen=WxH` and `PeerPointerGain` (default
  1.0; exact only with a flat profile on the peer), clamped to the peer screen. A push past the entry
  edge of more than `EdgeResistance` returns. Drift is bounded: clamping at both edges re-syncs the
  position.

### 5.2 Linked (both daemons Connected): 0x50 both ways, the app's protocol
- Owner A, barrier hit → Pending → resistance met → A sends **0x50** (entry point from `cursor_position`,
  normalized like @0xe778) → only after the transmit succeeds: Forwarding. If the send fails: Release
  (cursor back at the edge) and stay Armed. The app also crosses only after a successful send.
- B receives 0x50 → B becomes owner. If B was Forwarding (the normal case for the return), B ends its
  forwarding (releases first, section 6) and calls **Release with `cursor_position`** = the entry point
  mapped onto its own edge (±5 px, value·size/4096 + min, like `CursorGoToSideForDefault` @0xde1d). That
  warp works because B holds the active capture. If B was only Armed (startup case), its cursor stays
  where it is; Wayland gives us no warp without a capture.
- Like the app, B then sends `01 00…` (if needed) / `02 00…` into A. Our own ledger makes this a
  no-op in the normal case, but it covers an A that crashed.
- Return in practice: the user moves back toward A, B's cursor (driven by A's reports through B's bridge
  HID) hits **B's barrier** → B's capture activates → B sends 0x50 to A → A releases its capture with the
  entry point → A is the owner and B is the forwarder. B's built-in keyboard and touchpad now drive A's
  cursor, which is the "one cursor" model. Nothing reaches B's capture from the bridge, because A no
  longer forwards.
- Grace after a crossing (`capture.Config.cross_grace_ms`, default 50, and `Capture.grace_until`;
  `CrossGraceMs` is a design name, never built as a config key): the new forwarder drops captured
  events for this long after its 0x50 succeeded, before anything is pressed. This covers the time
  until the old forwarder reads the 0x50 (its next GetState, ≤ 20 ms, plus processing). Without the
  grace, the old forwarder's last reports would echo back for a few milliseconds. The app has a
  similar 200 ms window (@0xfa36) and a ping-pong guard that is meant to be 100..300 ms (in fact µs,
  section 13).
- If both send 0x50 at once, each sees "0x50 received while Pending/Forwarding" → each stops forwarding
  and becomes owner. The result is the start state: both owners, no loop.
- Hotkey return while linked: A releases and becomes owner. B was already owner, so both are owners. No
  packet, as in the app.
- Link lost (13 s alive timeout, 0xC2, transmit failure): forwarding ends with releases (the app's
  `CursorResume`, which sends no releases; we do).

**Gate widening this needs (M4 only):** a type-0 transmit of the 0x50 packet, exactly
`SendDpMouseCross` @0x17372..0x17406: Length 0x800, type 0x50, flags 0x01, [0x10] X ≤ 0xFFF,
[0x12] Y ≤ 0xFFF, [0x14] drag = 0 (file drag is not supported), all other bytes zero. It is checked in
`packet.checkOutbound` like 0xC1..0xC3. Receiving it needs no widening (type 1 reads are already
allowed). It will be documented in `safety.md` with the evidence.

### 5.3 Edge resistance
- KWin activates on the first push. The app crosses on the 21st edge event.
- In Pending, the daemon sums the motion across the edge. When it reaches `EdgeResistance` px
  (default 40, decision D10), the host crosses. If the user moves back inward first, the daemon calls
  Release with `cursor_position` = barrier point minus the inward motion, so the cursor reappears and
  nothing was sent to the peer.
- The 1 s cooldown after a crossing attempt and the 0.3 s quiet period after becoming owner are kept
  (@0xff17, @0xfe31): an activation inside them is released at once.

## 6. Every press gets its release

This builds on phase 2's `HidHeld` ledger (5bc052c, `protocol.HidHeld`, `Session.hid_held`). The rule:
**whenever Forwarding ends, for any reason, the queue is replaced by the releases for what is held, and
the releases go out before anything else.** This is the session's existing `abortHid` path, extended
from a single `debug hid` batch to the crossing stream.

| Exit | Order of actions |
|---|---|
| Return hotkey, our `mouse disable`, idle timeout | 1 drop pending motion and FIFO; 2 releases queued (lazy modifiers that were never sent need nothing); 3 portal Release (local input back at once, without waiting for USB) |
| Meta+Shift+Esc / Deactivated / Disabled from KWin | the capture is already gone; 1, 2 as above |
| 0x50 received (linked return) | 1, 2, then Release with the entry point |
| Link lost (alive timeout, 0xC2, tx failure) | 1, 2, 3 |
| HID send error | the session's existing path: releases, one retry after BOT recovery; then 3 |
| Device lost / re-enumeration (button press) | 3 at once (the device is gone; the forwarder must not keep the user's input). `hid_held` survives the loss and the releases go out first after the reopen (existing phase 2 behavior) |
| Role change seen at reopen | same as device lost (the new instance starts Armed) |
| Daemon stop (stop, SIGTERM/INT/HUP/QUIT) | 3 first (local input back), then the session's stop waits for the releases (`stop_deadline`), then 0xC2, close |
| Watchdog: nothing has drained from the HID stream for 1 s while there is input to send | 1, 2, 3; logged |
| FIFO overflow | 1, 2, 3; logged |
| Daemon crash / SIGKILL | KWin ends the capture (1.3). The peer may keep a held key until the next daemon start: **the first thing the daemon sends after every open, when crossing is enabled, is `02 00…` and `01 00…`** ("startup all-up"). These are harmless: an evdev device that is already all-up emits no events. A button press or a replug also clears it (the device re-enumerates). This window remains as a known residual risk. |
| Daemon hang (stuck USB command, up to the 6 s SCSI timeout) | local input: Meta+Shift+Esc, always available. Peer: releases after the command fails |

## 7. Safety summary

- **Local input is never lost permanently:** the compositor owns the capture. Death of the D-Bus name
  ends it on both KDE and Hyprland. On KDE, closing the EIS fd ends it too, and Meta+Shift+Esc ends it
  even if the shortcut was unbound (SOURCE, 1.3). Hyprland has no default escape key: the setup steps add a
  `release_input_capture` bind (3a.3). The design adds the hotkey, the watchdog and the device-loss release. The hardware
  tests in section 10 check each of these, including `kill -9` of the daemon while forwarding.
- No EVIOCGRAB, no uinput, no access to `/dev/input`.
- **No HID shape widening.** The crossing sends only shapes the allowlist already accepts: mouse
  `01 b w dx dy 00 00 00` with b ∈ {0,1,2,4}, keyboard `02 m u 00…` with u = 0 or a `KeyCodeTable` usage.
  The descriptor has 6 key slots and 5 buttons, but the app never uses them, so we do not either
  (decision D9). The gate stays the single choke point.
- The 0x50 transmit (M4) is the only widening, and it has exact evidence (5.2).
- Opt-ins:
  - **Crossing as a whole:** `MouseCrossing` (decision D3).
  - **Unlinked crossing:** `MouseCrossingUnlinked` (D4).
  - **The socket `hid` command:** `AllowSocketHid` stays separate. While crossing is Forwarding, the
    command is refused with `busy`.
- Anyone who can use the daemon or the usbfs node can type on the other PC (phase 2 G2). Crossing does
  not change that boundary.

## 8. Daemon integration

- New modules, all pure Zig with no libc (the `transport.zig` lint stays satisfied, since none of them
  touch usbfs):
  - `dbus.zig`: a minimal client. Unix socket `$DBUS_SESSION_BUS_ADDRESS` (`unix:path=` only, with
    `abstract=` refused or supported as found), SASL EXTERNAL (hex uid), `NEGOTIATE_UNIX_FD`, Hello,
    marshalling for the types we need (y b u i d s o g h v a{sv} aa{sv} a(uuii) au (iiii) (dd)), method
    calls, replies, errors, signals, AddMatch, and fds in and out.
  - `eis.zig`: the receiver protocol of 3.2.
  - `portal.zig`: the InputCapture flow of 3.1 as an event-driven state machine over `dbus.zig`.
  - `keymap.zig`: evdev → usage, modifier bits, button map.
  - `hidout.zig`: accumulators, lazy modifiers, slot policy, FIFO, priorities (4.x). It feeds the session.
  - `capture.zig`: the state machine of sections 2, 5 and 6. It is **pure**: inputs are events and time,
    outputs are actions (portal calls, HID stream ops, 0x50 send). That makes it fully unit-testable.
- Session: a streaming HID source next to the existing batch `requestHid`. Each slot calls
  `hidout.next(now)`, and `hid_held` and `abortHid` cover both. While a crossing stream is active, the
  batch path answers `Busy`.
- Main loop: stays single-threaded. The D-Bus and EIS fds get `who[]` tags -4 / -5 in `pollIo`, and
  `capture.nextWake` is folded into the poll timeout. Every D-Bus call is asynchronous. Trade-off: a
  USB command that hangs for up to 6 s stalls the capture handling too. The compositor escape covers the
  local side, and the error path then releases. If the hardware shows such stalls in practice, the
  capture can move to its own thread later without changing the pure modules.
- Status (`status`, `mouse status`, JSON): state, the reason for Off, the edge, the barrier count,
  the linked/unlinked mode, the activation id, counters (reports sent, motion carried over, keys
  dropped), and whether the permission was restored or prompted.

## 9. Config and CLI

`[ugreen-link]` keys (new or now used):

| Key | Default | Meaning |
|---|---|---|
| `MouseCrossing` | 0 (D3) | enable crossing (portal session at daemon start) |
| `MouseCrossingUnlinked` | 0 (D4) | allow crossing into a peer without ugreen-link |
| `ReturnHotkey` | `RSHIFT+RALT` | the return chord (user decision: no left-hand modifier; Left Shift is the switch's KM hotkey); `none` = no chord |
| `AppReturnHotkey` | 0 | 1 = also accept the app's LSHIFT+LALT (index 0 of the table @0x10d0c) |
| `EdgeResistance` | 40 | px pushed past the edge before crossing (0 = immediate) |
| `HidIntervalMs` | 10 | report slot (2..50) |
| `PointerScale` | 1.0 | multiplier on captured motion |
| `ScrollStep` | 15 | smooth-scroll units per wheel click |
| `IdleReleaseS` | 0 | return after N s without input while forwarding (0 = off) |
| `RearmAfterEscapeS` | 60 | re-arm after an off that is not the user's (section "Disabled and the re-arm"); 0 = never |
| `HoverGuard` | 1 | KDE only (skipped on Hyprland and other desktops): overlay + pointer lock while on the other PC, so the hidden pointer hovers nothing (section 15.2b; OBSERVED working on NixOS/KDE 6.8.2: the lock holds, no shake cursor) |
| `KeyRollover` | 6 | keys held per report: 6 = the bridge descriptor's six slots (default, user decision; not app-evidenced; OBSERVED working on the hardware: the CM691 forwards multi-key reports, game diagonals A+W and S+D held; docs/safety.md "6-key rollover"), 1 = the app (only the newest of overlapping keys is held on the peer) |
| `PeerScreen`, `PeerPointerGain` | empty, 1.0 | unlinked edge return (M5) |

CLI (cli-spec 3.12, updated with the implementation):
- `ugreen-link mouse status` shows `mouse crossing: forwarding (edge: right, link: Connected, peer: owner)`.
- `ugreen-link mouse enable|disable` writes `MouseCrossing` and applies it live. The first `enable` shows
  KDE's permission dialog. Exit codes: 5 = permission denied or portal missing, 6 = linked mode
  required but not linked (when `MouseCrossingUnlinked=0`), 3 = no daemon.
- `ugreen-link mouse hotkey [CHORD|none]` reads or sets `ReturnHotkey`.
- `arrangement left|right|top|down` already exists. It now also re-sets the barriers.
- `mouse jump`: **not possible** with InputCapture (no immediate activation, 1.3). Decision D7.

## 10. Testing

Unit tests (each new test is shown to fail without its code, by mutation, like phase 2):
- `keymap`: the full evdev → usage table against the allowlist (every mapped usage is in `key_usages`;
  the dropped keys are pinned), modifier bits, buttons.
- `hidout`:
  - splitting and carry-over;
  - the fractional remainder;
  - button-change ordering (motion is flushed with the click);
  - one-slot key policy;
  - lazy modifiers (hotkey and escape leave nothing on the peer; a Meta tap sends press and release);
  - wheel sign and v120 and smooth accumulation;
  - pacing per slot;
  - FIFO overflow → release;
  - priorities.
- `dbus`: marshalling round trips (golden byte vectors for each signature we use, including
  alignment), SASL lines, fd passing over a socketpair, error replies.
- `eis`: handshake bytes, event parsing (golden messages), keymap fd closed, ping answered,
  `start_emulating` sequence matching.
- `capture`: every transition and every row of the section 6 table, driven with fake time. Releases always
  come before Release. There is no Forwarding before a successful 0x50 (linked). Grace, cooldown and
  resistance. Collision. The unlinked opt-in.
- Fakes: **FakePortal** (a D-Bus peer on a socketpair that answers the portal calls, emits signals and
  passes an EIS fd) and **FakeEis** (writes ei events). They are pumped in the daemon `TestRig` with the
  bridge simulator: a full crossing on the simulator from activation to reports to release. This
  includes a two-daemon linked test with 0x50 in both directions.

Real desktop (nothing in this phase creates a session): the agent only reads portal properties. The
user runs the steps in `docs/hardware-test-mouse.md` (written with M3):
1. Permission dialog; then the restore token (no dialog on the second start).
2. Cross, type, click, scroll, hotkey return.
3. Meta+Shift+Esc.
4. `kill -9` of the daemon while forwarding: local input comes back at once, and the next start clears
   the peer.
5. Hardware button press while forwarding.
6. Measure the report round trip (decides D8).
7. Linked edge return in both directions (M4).
8. Built-in touchpad of the S laptop driving the other laptop.

## 11. Packaging decision (D1)

| Option | Binary | Work | Risk |
|---|---|---|---|
| **A. Pure Zig D-Bus client + EIS receiver (recommended)** | one static musl binary, unchanged, copied to CachyOS as today | ~1,000 lines `dbus.zig` + ~700 `eis.zig` (plus tests); both protocols are small and fully specified, and we use only a subset | Our own parser on two local sockets: bounded lengths, fuzzed by unit tests. No new runtime dependency. |
| B. Static libei (C, `zig cc` / `pkgsStatic`) + pure Zig D-Bus | static, but links C (libc) for the first time | still needs `dbus.zig`; saves only ~500 lines of `eis.zig`; adds a C toolchain and pkg-config to the flake | breaks "no libc"; little gain |
| C. Dynamic helper `ugreen-link-input` (libei + libportal/GLib), one build per distro | second binary; needs libei, libportal and glib on CachyOS, and a Nix derivation | least protocol code | two builds, version skew; IPC between helper and daemon is new attack surface |

## 12. Plan and order of work (after the go-ahead)

| Milestone | Content | Agent time | User test |
|---|---|---|---|
| M1 | `keymap`, `hidout`, session streaming source, tests | ~3 h | none |
| M2 | `dbus`, `eis`, `portal`, FakePortal / FakeEis | ~5 h | read-only portal check |
| M3 | `capture` (unlinked opt-in + hotkey + all of section 6), CLI, config, docs, hardware-test-mouse.md | ~4 h | ~30 min: tests 1..6, enabled on one laptop only |
| M4 | 0x50 widening, linked crossing both ways, entry warp, grace, collision | ~3 h | ~20 min: tests 7..8 |
| M5 | unlinked edge return (slam + virtual tracking), multi-monitor polish, optional idle timeout | ~2 h | ~15 min |

Until M4 lands, crossing must be enabled on **one** laptop only. Without 0x50, two armed daemons would
each treat the other's injected motion at their barrier as a local crossing (the loop of 5.1). No packet
carries the peer's crossing setting, so M3 cannot check this itself. The M3 test steps enable crossing on
NixOS only and keep `MouseCrossing=0` on CachyOS. M4 removes the restriction.

## 13. Firmware details (fw.asm) used above, and corrections to protocol.md

Summary of the RE pass done for this design; full notes with addresses: `docs/mouse-fw-notes.md`.
1. Ping-pong guard in `ReceiveDpMouseCross`: `usleep(300/200/100)` is **microseconds**
   (@0x17587..0x175ab), so in practice there is no guard. protocol.md 8.7 said ms.
2. `SlaveMouseMoveCommand` @0xe626 is dead code (only caller `SendMousePosition` @0xc4f1 has no
   callers). The live mouse path is `MyCGEventCallback` @0xf926..0xf9df. Button number ≥ 2 → 4. A move whose
   truncated bytes are all zero is not sent.
3. The crossing happens on the 21st consecutive edge event. There is a 0.3 s suppression after becoming
   owner. `ReleaseALLKey` (117 local key-ups) runs on every edge event when linked.
4. ForceConnected: besides the hotkey, device removal, sleep and quit also return the cursor.
5. Only the hotkey and 0x50 send release reports. 0xC2, timeouts and device loss send none.
6. `DoDisConnectDevice` @0x9738 is a no-op.
7. Return hotkey table @0x10d0c: 0 LShift+LOption (active), 1 RShift+ROption, 2 both Shifts, 3 both Cmds,
   4 both Options. On return the cursor goes to the center of the main display, and no packet is sent.
8. HID ring: 7 usable slots, newest dropped when full, 1 ms sleep after each report. The poll loop
   skips its wait while reports are pending.
9. The bridge's keyboard report has 6 key slots and no reserved byte (descriptor), so the app's single
   usage sits in slot 1.

## 14. Decisions for the user

| # | Question | Recommendation |
|---|---|---|
| D1 | Packaging | A: pure Zig D-Bus + EIS, one static binary (section 11) |
| D2 | Crossing model | one cursor, as the app does (section 2); the "own devices" alternative needs a packet with no evidence |
| D3 | `MouseCrossing` default | 0: the user runs `ugreen-link mouse enable` once (it shows KDE's dialog and creates a remote keyboard) |
| D4 | Crossing into a peer without ugreen-link | opt-in `MouseCrossingUnlinked=1`, default off (loop hazard, 5.1) |
| D5 | Meta+Shift+Esc | treat as "off until `mouse enable`"; the hotkey only returns and stays armed. Since p3-rearm: off until `mouse enable` or the automatic re-arm (`RearmAfterEscapeS`, default 60 s; 0 = the old behavior) |
| D6 | App id for the portal | a reverse-DNS id plus a NoDisplay `.desktop` file, e.g. `io.github.ugreen_link.UgreenLink`; enables the restore token (no dialog after the first time) |
| D7 | `mouse jump` in cli-spec | drop it (InputCapture cannot activate on demand); a RemoteDesktop-portal variant would add another dialog |
| D8 | Report slot | 10 ms now; lower (down to 2 ms) only after measuring the round trip |
| D9 | 6 key slots / 5 buttons in the descriptor | do not use them (the app never does; no shape widening) |
| D10 | Edge resistance | 40 px (the app needs 21 edge events) |

## 15. Implementation status (M1..M3)

| Piece | File | Notes |
|---|---|---|
| Backend interface | `src/capture_backend.zig` | `CaptureBackend` vtable, events, `barriersFor` (whole outer edges; both KDE and Hyprland accept them) |
| Keymap | `src/keymap.zig` | evdev → the app's 100 non-modifier usages; 8 modifier bits; buttons 1/2/4; side/extra dropped |
| Report builder | `src/hidout.zig` | section 4; repeat folding for Hyprland; queue of 64 with overflow flag |
| Session stream | `src/session.zig` (`HidSource`, `attachStream`, `detachStream`) | one report per 10 ms slot after any batch; `ended` callback on send error / device loss / stop; releases through the phase-2 `HidHeld` ledger; all-up after every open when `MouseCrossing=1` |
| State machine | `src/capture.zig` | sections 2, 5.1, 5.3, 6 |
| D-Bus client | `src/dbus.zig` | pure Zig, SASL EXTERNAL, fd passing, marshaller, `TestServer` fake bus |
| EIS receiver | `src/eis.zig` | libei 1.6.0 wire protocol, receiver context, `FakeEis` |
| Portal backend | `src/portal.zig` | section 3.1; restore token in `$XDG_STATE_HOME/ugreen-link/inputcapture.token` (0600) |
| Daemon | `src/daemon.zig` | backend fds in the poll loop (tag -4), `mouse` socket command, status `mouse` object, reload, stop order (local input first) |
| CLI | `src/cli.zig` | `mouse [status] \| enable \| disable \| hotkey [CHORD\|none]` |
| Desktop file | `packaging/desktop/io.github.ugreen_link.UgreenLink.desktop` | the portal app id (D6) |

Deviations from the sections above, decided while building:
- **No 0x50 yet (M4).** In M3 crossing works linked and (with the opt-in) unlinked, always the
  ForceConnected way: no packet, the return is the hotkey, the compositor's escape, `mouse disable`,
  the idle timeout, or an error path. Enable crossing on **one** laptop only until M4.
- `HidIntervalMs` is not a config key yet: the slot is the session's fixed 10 ms (D8).
- A key press or button press while pending (cursor parked at the barrier, resistance not yet met)
  gives the cursor back at once; that one event is lost locally (the compositor had captured it).
- Pending without motion for 1 s gives the cursor back.
- The `ready.restored` flag means "a restore token was passed to Start"; the portal does not say
  whether it was honored.
- Two EIS devices emulate per activation on KWin (pointer, keyboard); input is delivered while at
  least one emulates.

### 15.1 Fix round 1 (after the M3 hardware test)

- **Return hotkey:** the default is **Right Shift + Right Alt** (`ReturnHotkey=RSHIFT+RALT`). The
  app's Left Shift + Left Option equivalent (LSHIFT+LALT) is opt-in (`AppReturnHotkey=1`), because
  Left Shift is the switch firmware's default KM hotkey (KmKey L_SHIFT) and should take no part by
  default. With `ReturnHotkey=none` and `AppReturnHotkey=0` only the compositor's escape and
  `ugreen-link mouse disable` bring input back.
- **Local cursor moving while captured (KDE):** KWin behavior, not ours; section 15.2.
- **Remote cursor too fast:** double acceleration; set a flat profile for the bridge mouse on the
  receiving PC (section 15.3). `PointerScale` stays 1.0 by default.

### 15.2 The local cursor moves while captured on KDE (KWin 6.8.2)

Observed: while crossed, shaking the mouse makes KDE's "shake cursor" effect show a big cursor on
NixOS; clicks do nothing locally.

Cause (SOURCE `src/pointer_input.cpp` `processMotionInternal`, `src/plugins/shakecursor/shakecursor.cpp`,
`src/plugins/eis/eisinputcapturemanager.cpp`): KWin updates the pointer position
(`updatePosition`) **before** it runs the input spies and filters. The InputCapture filter
(`EisInputCaptureFilter::pointerMotion`) only consumes the event, so no window gets it, and
`barrierHit` hides the cursor (`Cursors::self()->hideCursor()`), but the hidden pointer still
wanders, and every spy still sees the motion. The shake-cursor effect is a spy: it detects the shake
and draws its own enlarged cursor item (`effects->hideCursor()` + its own item), which makes the
hidden cursor visible. Hyprland behaves differently: `CPointerManager::move` returns before
`warpTo` while captured, so its pointer stays put.

Not ours: we call the portal as specified (barriers on the outer edge, `Enable`, `Release` with
`cursor_position`), and the cursor is hidden by KWin itself. Effects of the KWin behavior on us:
none, because every release passes `cursor_position` (the activation point, 1 px inside the edge),
which warps the wandered pointer back.

Mitigation: turn the shake effect off on the PC you cross from (System Settings → Accessibility →
Shake Cursor, or `kwriteconfig6 --file kwinrc --group Plugins --key shakecursorEnabled false`
then `qdbus6 org.kde.KWin /KWin reconfigure`). Worth an upstream KWin report: the InputCapture
filter could freeze the position (or the shake effect could ignore motion while a capture is
active).

### 15.2b The hidden pointer still hovers local windows on KDE (KWin 6.8.2)

Observed (hardware, NixOS, build 0a5325f): while crossed, the hidden NixOS pointer still makes
hover effects appear on NixOS (task manager previews, tooltips, highlights); clicks do nothing.

Cause (full evidence in docs/kwin-hover-re.md): the same `processMotionInternal` order as 15.2.
After `updatePosition` it runs `update()` (`InputDeviceHandler::update`, `src/input.cpp:3697`),
which recomputes hover and focus and sends `wl_pointer.enter/leave/frame` with real coordinates
(`pointer_input.cpp:654`) before the capture filter runs. The filter only stops `wl_pointer.motion`
and buttons. Qt Quick turns an enter into hover (plasmashell previews, tooltips); titlebar buttons
get HoverEnter. Known upstream: KDE bug 490729 (Deskflow shows the same on 6.8.2 and 6.8.3).

Nothing in the portal API can freeze the pointer (barriers are only a trigger, `cursor_position`
only applies at Release, EIS sender role is refused). Mitigation (user decision H1 = option d; `HoverGuard=1`, **on by default** since it was confirmed
on hardware; used only in a KDE session, see below): `src/hoverguard.zig`. A `GuardedBackend` sits between the capture and the portal:
- on `Activated` it maps a transparent full-output overlay layer surface (overlay layer,
  keyboard_interactivity on_demand, exclusive zone -1, namespace `ugreen-link-hover-guard`) and
  locks the pointer on it (`zwp_locked_pointer_v1`, oneshot). A locked pointer does not move, so
  no window gets enter/leave; the capture filter still forwards the deltas;
- before every `Release` it destroys the lock and the overlay and waits for a `wl_display.sync`
  round trip (at most 150 ms, then the Release goes anyway), so KWin applies the release position;
- `Deactivated`, `Disabled`, a closed session, zone changes, `stop` and `disable` take it down at
  once; the daemon loop also takes it down whenever the capture is not pending, crossing or
  forwarding. A daemon crash removes it with the Wayland connection.
- a capture that ends with no signal (a portal-side drop) is detected by input (gate P3 r6
  G6-H1): during a real capture KWin hands buttons and keys to EIS, never to a surface, so a
  `wl_pointer.button` or `wl_keyboard.key` press on the overlay means the compositor is not
  capturing. The guard removes the overlay in the same dispatch, counts it
  (`hover_guard.counters.uncaptured_input`), logs `a button press reached the overlay`, and the
  daemon ends forwarding with `capture_lost` (the releases go to the other PC, then the portal
  Release). The first click or key after such a drop is used up for this; the next one reaches
  the desktop. Releases alone do not count (a button held from before the overlay).
- Cost: the focused NixOS window is inactive while the cursor is on the other PC (focus returns
  on unmap). Risk: a hung (not crashed) daemon leaves the overlay up; Alt+Tab breaks the lock, then
  `pkill ugreen-link` from a terminal (or another TTY, Ctrl+Alt+F3).
- It was checked first with `ugreen-link debug dragprobe overlay --on-capture --hover-guard --lock`
  (reports/p3-hoverguard.md; the probe is kept on branch `dragprobe`, not in the release). Status: `ugreen-link --json mouse` shows `hover_guard`.
- **OBSERVED on hardware** (NixOS, KDE Plasma 6.8.2, build 509216d, `HoverGuard=1`): while
  crossed into CachyOS, shaking the mouse no longer grows the NixOS cursor: the pointer lock holds
  and the shake-cursor effect stays off; hover previews and tooltips no longer appear. On that
  evidence the user made `HoverGuard=1` the default; `HoverGuard=0` turns it off.
- **KDE only:** the daemon uses the guard only when `XDG_CURRENT_DESKTOP` lists `KDE` (or
  `KDE_FULL_SESSION=true`). Elsewhere it stays off and makes no Wayland connection (one log line:
  `hover guard: not a KDE session (...)`): Hyprland freezes the pointer during a capture itself
  (`CPointerManager::move`), and an overlay there would only take the keyboard focus.

### 15.3 Double acceleration and the bridge mouse

Both compositors send **accelerated** deltas over EIS: KWin `EisInputCaptureFilter::pointerMotion`
sends `event->delta` (the unaccelerated `deltaUnaccelerated` exists in the event but is not used);
Hyprland sends the `deltaLogical` from `CPointerManager::move` (after its acceleration). There is
no portal or EIS option for raw deltas. The receiving PC then accelerates the bridge mouse again
(the app has the same double acceleration).

Fix (recommended): give the bridge's mouse a **flat** acceleration profile with neutral speed on
each receiving PC. The motion then matches the sending PC's own feel, and `PointerScale` stays 1.0.
- The device: `590A01 USB Storage Mouse` (USB 05e3:0627, interface 1; read from
  `/proc/bus/input/devices`).
- KDE: System Settings → Mouse & Touchpad → Mouse → device "590A01 USB Storage Mouse" →
  Acceleration profile: Flat, pointer speed 0. In a file: `~/.config/kcminputrc`, group
  `[Libinput][1507][1575][590A01 USB Storage Mouse]`, `PointerAccelerationProfile=1`,
  `PointerAcceleration=0`.
- Hyprland 0.57 (Lua config), device names are lower case with `-` for spaces:
  ```lua
  hl.device({ name = "590a01-usb-storage-mouse", accel_profile = "flat", sensitivity = 0 })
  ```
- `PointerScale` (default 1.0) is for fine tuning, or for a PC where the profile cannot be set (the
  user's 0.5 works around the double acceleration).

### 15.4 Gate findings (reports/mouse-m3-gate.md) and what changed

| Finding | Change |
|---|---|
| K1 a burst of more than 256 EIS events dropped releases | the portal hands EIS events out one by one from the receiver's own queue, which stops reading the socket when full (nothing is dropped); a test sends 404 events past a stalled dispatch |
| K2 a fast double letter folded into one on KDE | repeat folding only when the release and the press are within 2 ms (Hyprland's synthetic pairs) |
| L1 a refused Release went unnoticed | a Release error closes the session (which releases); and input that keeps arriving for 300 ms while we do not capture closes the session too (`reason: capture_stuck`), then it reopens after 5 s |
| L2 Deactivated / zone change ended forwarding without Release | they also send Release (idempotent) |
| L3 signals not checked by sender or path | the portal's unique name is learned (GetNameOwner) and followed (NameOwnerChanged ends the session); signals from anyone else, InputCapture signals on another path, and malformed signals are dropped and counted; match rules name the sender; zones no screen has are dropped |
| L4 a rejected Activated replaced the activation id | a rejected activation is released by its own id; the current id stays |
| L5 no answer deadlines | zones (after ready) and barriers must answer within 10 s, else the session is closed and reopened; the permission dialog before `ready` has no limit |
| survivors (capture) | tests for closed / zones while forwarding, Activated while idle or forwarding |
| D-Bus / EIS parsing (section 4) | oversized messages skipped, stray fds closed per message, reads capped per call, auto-replies dropped under backlog, pongs flushed between reads, 32-bit length overflow fixed; tests for the surviving checks |
| P1 trace file world-readable | created 0600 (an existing one is made 0600), symlinks refused |
| D1..D5 hardware test doc | "Ways back" section (no local terminal while captured; ssh from the other PC), Hyprland bind check, paths, trace in `~` |

Not changed: EIS `start_emulating.sequence` is not compared with the activation id (gate 4.4).
KWin and Hyprland start emulating before the D-Bus `Activated` arrives, so the id is not known yet
when input starts; input outside pending / forwarding is ignored by the state machine anyway.

## 16. M4: linked crossing with 0x50, both ways

Built as designed in 5.2:
- **Sending** (`capture.beginCross`): when the push is through and the link is Connected, the
  daemon sends **0x50 MouseCross** with the entry point (3 / 0xFFC on the crossing axis, the
  position along the edge as value · 4096 / size, @0xe778) and starts forwarding only when it is
  out (state `crossing`; input in between goes nowhere). If it cannot be sent (no grant within 4 s,
  device loss) the cursor comes back (`cross_failed`). Unlinked crossing (opt-in) sends nothing,
  as before.
- **Receiving** (`capture.onPeerCross`): a 0x50 from the peer ends our forwarding (releases first)
  and releases the capture **at the entry point** on our exit edge, 5 px inside
  (`CursorGoToSideForDefault` @0xde1d). If both sent 0x50 at once, both become owners. When we
  are not capturing, the cursor cannot be placed (Wayland) and stays where it is.
- **Grace:** the first 50 ms after our 0x50 went out are dropped: they are the peer's last
  reports, still arriving on this PC's bridge mouse.
- **Quiet time:** 0.3 s after the peer's 0x50, a new activation is given back at once
  (`too_soon`), so the cursor does not bounce.
- **Wire:** the 0x50 transmit is the one gate widening (safety.md, "Phase 3b widening"); a
  received 0x50 is accepted only while linked.
- **Arrangement:** at DpConnect the Slave takes the Master's arrangement mirrored (Left ↔ Right,
  Top ↔ Down); the role follows the KM. Configure both PCs consistently (for example NixOS
  `left`, CachyOS `right`), so the result is the same whichever PC holds the KM.
- **The one-cursor consequence** (section 2): after the cursor comes back from B to A, B keeps
  its capture and B's own keyboard and touchpad drive A's cursor. B releases when the cursor goes
  back to B (A sends 0x50), on B's return hotkey, or B's compositor escape.

Both PCs need `MouseCrossing=1` for linked crossing; the restriction "one PC at a time" of M3 is
gone while linked. Unlinked, it stays (`MouseCrossingUnlinked` on one PC only).

Status: `ugreen-link mouse --json` counters `peer_crosses`; `status --json` session counters
`cross_out`, `cross_in`; the watch stream has a `mouse` event (`{"event":"mouse","cross_in":{x,y}}`).

## 17. M5: unlinked edge return, several screens, setup guide

- **Unlinked edge return** (5.1, now built): with `PeerScreen=WxH` and unlinked crossing, the
  daemon first moves the peer cursor onto its entry edge with the peer's width (or height) plus
  254 px of motion in 127 steps (the peer clamps it at its edge whatever its acceleration), then
  tracks the cursor along the crossing axis (`PointerScale` × `PeerPointerGain` peer pixels per
  forwarded pixel, clamped to the peer screen). Pushing it back past the entry edge by
  `EdgeResistance` returns (`edge_return`). An estimate: close with a flat profile for the bridge mouse on
  the peer; errors are corrected at both edges by the clamping. Linked crossing does not track
  (the peer's own barrier is exact).
- **Several screens:** barriers go on every screen that has the exit edge; release and entry
  points are moved along the edge into the nearest such screen, so the cursor never lands in a gap
  beside a smaller screen.
- **Setup guide:** `docs/setup-mouse.md` (app id, flat profile per desktop and device, escape key,
  arrangement, settings, troubleshooting).

### 15.5 "off (denied)" after a daemon restart (fix round, item 5)

Observed: after a restart with `MouseCrossing=1`, `mouse: off (denied)` about 3 s after the start;
the user saw no dialog and had allowed it in the previous run.

Findings on the user's NixOS machine (read only):
- `~/.local/state/ugreen-link/inputcapture.token` does not exist, and the portal permission store
  has no `input-capture` entries (`PermissionStore.List("input-capture")` is empty). So the previous
  run got **no restore token**: xdg-desktop-portal-kde returns restore data only when the dialog's
  checkbox "Allow the application to do this without asking next time" is ticked
  (`inputcapture.cpp` :258, `dialog->allowRestore()`). Without it, KDE must ask again at every
  start; that is KDE's design, not something we can skip.
- The journal shows `xdg-desktop-portal-kde: rejecting` at the second the daemon logged
  `off (denied)`. That message comes from `PortalDialog.qml` when the dialog **becomes invisible
  without being accepted** (closed with Escape, the window closed, or dismissed some other way), and
  it answers the request as canceled (Response 1, which we report as `denied`). So the dialog was
  shown and closed about 3 s later; KDE does not auto-deny.
- The same journal has a burst of "Created too many similar notifications in quick succession" from
  xdp-kde 35 s earlier: one "Input Capture Started" notification per activation. The daemon released
  every too-early activation at once (`too_soon`), and KWin activates again on the next motion at the
  edge, so pushing at the edge right after a return produced dozens of activations per second.

Changes:
- A too-early activation now makes capturing **rest** (Disable) until the quiet time is over; then
  the barriers are set again and capturing is re-enabled. A capture that was disabled for any reason
  (link policy, device loss, rest) always gets its barriers set again before Enable: KWin clears the
  barriers on Disable, so a plain Enable would never activate again.
- `ready` reports whether the permission was presented from a stored token and whether a new one
  came back; a used token that was not renewed is deleted. `ugreen-link mouse` shows
  `permission: this run only` and the daemon logs how to make KDE remember it; a denial prints what
  it means and how to ask again (`ugreen-link mouse enable`).

### 15.6 Gate findings for M3 fixes, M4, M5, 3a (reports/mouse-m4-gate.md)

| Finding | Change |
|---|---|
| N1 our Disable does not reach KWin (xdp-kde 6.8.2 `Disable` calls `session->enable()`), and the frontend then drops Activated: a hidden capture we do not know about | a too-early activation is **held** (pending, no crossing before the quiet time / cooldown ends) instead of released and disabled (this replaces the "rest" of 15.5); input that arrives while we do not capture is answered with a Release (at most every 50 ms; the frontend passes Release through), and `capture_stuck` stays as the last resort |
| X1 an edge change while busy left the barriers on the old edge | the barriers remember their edge (`Capture.barrier_edge`); `Capture.tick` sets them again as soon as the state is armed / idle |
| X2, X3, X4 Deactivated, a zone change and the hotkey were not handled during `crossing` | all three end it (with Release); the hotkey works while the 0x50 waits |
| X5 forwarding without a 0x50 while linked (unlinked fallback) could loop | never while linked; a crossing that started linked ends when the link drops, even with unlinked crossing on |
| X6 an abandoned 0x50 went out later | `cancelMouseCross`: dropped before its SendCmd, or closed with FlushCmdReq when its grant arrives |
| E1 the slam ignored `PeerPointerGain` | the slam is divided by min(gain, 1) |
| E2 user motion canceled against the slam | the slam has its own queue, drained first |
| G1 queued acks / 0x53 survived a link loss | cleared whenever the link goes down |
| N3 GetNameOwner does not activate the portal | StartServiceByName first |
| N4 token file kept its mode, followed symlinks | read and written with O_NOFOLLOW, made 0600, directory chmod via an O_NOFOLLOW fd |
| N6 Hyprland disables the session on a monitor change | a Disabled within 2 s of a zone change (before or after) sets capturing up again; otherwise it is the escape, decided 1 s later (forwarding ends at once in both cases) |
| D1–D6, G-F6 docs | hardware test prerequisites, ways back for both PCs, `hyprctl binds -B8`, M1 expectation, M2b, M5 reset; stale comments and citations |

Not changed: K2 folding still uses the daemon's clock (a stall can fold a fast double letter that
was buffered; rare); X7 (keys held while crossing back stay down in the peer's apps; M2b checks
it); G-F5 (we ack in a few more cases than the app); G-F7 (the gate does not know the link state;
the session enforces "linked only"); E-F5/E-F6 (tracking after a link change or a zone change
mid-forwarding).

### 15.7 M4 hardware test findings (reports/mouse-m4-hwfix.md)

- **Hyprland activation storm after the switch button.** Hyprland ends the current capture on any
  Release, whatever its id (`CInputCaptureResource::onRelease`), and the portal frontend drops the
  Deactivated that follows our own Release, and passes an Activated only when the previous capture
  ended (`on_activated_cb`, state ENABLED). Two of our habits fed a loop at every motion at the edge
  (about 1 per ms, 2490 activations in 12 s):
  - a new Activated while we were pending / forwarding was released by its own id: that ended it,
    Hyprland activated again at the next motion. Now the new activation continues ours (the old one
    has ended, or the frontend would not have passed it);
  - stray input (EIS events can arrive before the portal's Activated) was answered with a Release at
    once, which ended the capture that had just begun. Now only after 100 ms of continuous stray
    input, or 3 separate runs of it within 3 s (slow typing; gate P3 X-1, r2 X2-2), counted afresh
    after each Release of ours (r2 X2-1).
  - Guard: more than 20 activations within a second close the session (`off (activation_loop)`),
    reopened after 5 s; three such loops within a minute leave crossing off until `mouse enable`.
  - A stray key or button **press** releases at once (switch-twice-2: after a bridge re-enumeration
    a hidden capture ate typing until the mouse moved; now one key is lost at most). Key-ups,
    motion and scrolls keep the run rules above. Each stray release logs which input came without
    an Activated.
  - Stray input in one millisecond counts as one run (gate P3 r3 G3-X1). Known limit: a key pressed
    every 1.5 s or more slowly into a frozen screen is never released by this rule; use the return
    chord (G3-X6).
- **Remote cursor "faster and lower Hz"** (CachyOS into NixOS): double acceleration on NixOS (no
  flat profile there yet), made worse by 10 ms batching (each report carries 10 ms of motion, which
  an adaptive profile reads as a fast movement), and a 100 Hz report rate (the app's pace).
  Flat profile on both PCs (setup-mouse.md step 3); `MouseReportMs` (default 10, 4..20) for a
  higher rate.

### 15.8 Disabled and the re-arm (p3-rearm)

Hardware (CachyOS/Hyprland, a1733ec): `mouse: off (escaped)`, then off for hours until a manual
`mouse enable`. The portal's `Disabled` carries no reason, so it is read from what comes around it
(`capture.DisabledWhy`, logged as `capturing disabled (<why>): ...`). SOURCE: Hyprland
`src/protocols/InputCapture.cpp`, `src/state/MonitorLayoutController.cpp`,
`src/protocols/XDGOutput.cpp`; xdph `src/portals/InputCapture.cpp`, `src/core/PortalManager.cpp`.

Hyprland sends Disabled in exactly three cases:

| Cause | What we see | Read as |
|---|---|---|
| our own `Disable` (the link or the device went away: `disableBackend`) | Disabled only (Hyprland's `disable()` answers every Disable request with `sendDisabled`) | `own`: nothing changes; the relink or reopen enables capturing again. **Before p3-rearm this was taken for the escape**: a link loss while armed ended in `off (escaped)`, the likely cause of the hardware finding |
| a monitor layout change (`layoutChanged`: a monitor connected or removed, monitor rules, mirroring, a config reload; DPMS, suspend, the lock screen and a VT switch only through a monitor hotplug) | Deactivated (if captured), Disabled, then ZonesChanged at the next `wl_output.done` (xdph emits it for every done, **also when the zones stay the same**) | `screen_change`: set up again. Any zones signal within 2 s before or 1 s after counts, not only one with different zones |
| the escape bind (`release_input_capture` → `forceRelease`: acts only on an active capture) | Deactivated, then Disabled, no zones signal | `escape`: off (escaped) |

So on Hyprland a Disabled while nothing was captured (no Deactivated of ours within 500 ms) and no
zones signal is never the escape bind: `not_capturing`, set up again (more than three times within a
minute: taken as the escape, so no loop). On other compositors (KWin) a Disabled with no screen
change stays the escape. The compositor is detected from `XDG_CURRENT_DESKTOP` /
`HYPRLAND_INSTANCE_SIGNATURE`. Hyprland's lock screen, DPMS and session lock do not disable
capturing by themselves.

**Re-arm** (`RearmAfterEscapeS`, default 60; 0 = never, the old behavior): after an off that is not
the user's, crossing comes back by itself (a new capture session, or for `no_barrier` the same one;
logged as `re-arming crossing: it was off (<reason>) for N s; <trigger>`):
- `escaped`: 60 s after the off, or 5 s after a device reopen or relink (counted from the reopen
  or relink; the backend is stopped while off, so no input can arrive meanwhile);
- `activation_loop` (the third within a minute): only at a device reopen or relink (a timer would
  only repeat it);
- `no_barrier` (no screen edge on the configured side can take a barrier, or the compositor refused
  every barrier; often after a monitor was added, removed or rearranged): the capture session stays
  open (capturing disabled, no new barriers) so its `ZonesChanged` signals keep coming. When the
  zones change (or the edge setting changes) to a layout where `barriersFor` finds at least one
  barrier on the configured side, crossing comes back 5 s later in the same session (logged as
  `re-arming crossing: it was off (no_barrier) for N s; a usable edge came back`). The 5 s let a
  burst of layout signals settle; if the edge goes away again within them, nothing is tried. The
  same zones again (xdph sends a zones signal for every `wl_output.done`) are not a change, so
  refused barriers are not retried until the layout really changes. A device reopen or relink does
  not re-arm it (the open session already has the current zones). Events, not a timer: a timer
  would have to open new sessions to read the zones, and a new session can show a permission
  dialog. Since no new session is opened, this re-arm also works when the permission was not
  remembered. With `RearmAfterEscapeS=0` the session is closed as before (off until
  `mouse enable`). A Disable that could not be sent closes it too, since the compositor may still
  hold the barriers while the session lives; crossing then comes back only as after any other off
  (a new session at the next relink, when the permission was remembered). `mouse enable` closes
  the watching session and opens a new one. A watching session that the compositor closes (or
  whose EIS socket drops, around an output hotplug for example) is replaced by a new session 5 s
  later only when its permission was remembered; otherwise crossing stays off until
  `mouse enable` (logged as "crossing is not re-armed by itself");
- never after `mouse disable`, `MouseCrossing=0`, `denied` or `unavailable`, and never when the last
  session's permission was not remembered (a new session could show KDE's dialog; the log says so);
- a re-armed session that goes off again within `RearmAfterEscapeS` of arming (or before it armed)
  doubles the cooldown and the 5 s early re-arm (at most 64x); a session that stays armed longer
  resets it. For `no_barrier` this bounds a compositor that keeps refusing the barriers on changing
  layouts: tries after 5, 10, 20, ... s, then at most one per 320 s;
- a `mouse disable` while a Disabled is still being decided (the 1 s window) wins: no escape, no
  re-arm (gate P3 r8 G8-R1);
- on KWin and other compositors a zones signal counts as a screen change only when the zones
  differ; Hyprland's `HYPRLAND_INSTANCE_SIGNATURE` counts only when `XDG_CURRENT_DESKTOP` is unset
  (gate P3 r8 G8-R7).

## 18. The crossing state machine in code (`capture.Capture`)

`capture.Capture` is pure: it talks to a `CaptureBackend` (the compositor) and to a `Sink` (the
session's HID stream) and takes the time as an argument. It does no I/O of its own, so every
transition is unit-tested with fakes. The facts it rests on (`FM-…`) are in facts/mouse.md.

### 18.1 States (`capture.State`)

- `off`: crossing is disabled, the backend is denied or unavailable, or the compositor's escape
  switched it off (until `mouse enable`, or the automatic re-arm, 18.8).
- `starting`: waiting for the backend's session, zones and barriers.
- `idle`: barriers are set, but capturing is not enabled (no device, or the link policy forbids it).
- `armed`: capturing is enabled; the cursor is local.
- `pending`: the compositor activated the capture at the barrier (the cursor is hidden); nothing
  went to the peer yet. Edge resistance is counted here.
- `crossing`: linked; the 0x50 MouseCross is on its way, and the cursor stays hidden until it is
  sent.
- `forwarding`: captured input goes to the peer as HID reports.

The release guarantee (section 6): whenever forwarding ends, for any reason, `endForwarding`
detaches the session's stream (the session sends the releases for what the wire holds), forgets
the input state and releases the capture, so local input comes back. Its `release_capture` flag
is false only when the capture is already over (the compositor disabled it, or the session
closed), so nothing is left to release. `returnHome` is that path for a return by the user
(hotkey, overflow, watchdog, idle); `releaseTo` gives a pending activation
back with the cursor `inset` pixels inside the edge. `streamEnded` is the session ending the stream
(send error, device lost, stop): the releases are the session's job, and local input comes back at
once.

### 18.2 Hotkeys and settings

- `capture.app_hotkey` is the app's fixed return hotkey, Left Shift + Left Option, here Left Shift
  + Left Alt (FM-031). It is opt-in (`AppReturnHotkey=1`) because Left Shift is the switch
  firmware's default KM hotkey (FM-032).
- `capture.default_hotkey` is Right Shift + Right Alt: the user's decision, no left-hand modifier.
- `Config.cooldown_ms` (1 s) and `Config.quiet_ms` (0.3 s) are the app's values (FM-033).
- `Config.peer_w` / `peer_h` (unlinked edge return) need a flat acceleration profile for the
  bridge mouse on the peer to be exact.
- `Config.stray_release_ms`: stray input is answered with a Release only after it lasted this
  long, not at once: input can arrive on the EIS socket before the portal's Activated, and on
  Hyprland a Release ends the current capture whatever its id (FM-034).
- `Config.compositor` is used to read a Disabled (18.5): on Hyprland a Disabled while nothing is
  captured is never the escape bind.
- `capture.silent_forwarding_ms`: forwarding this long without any input from the compositor is
  logged once per crossing, so the log tells "not moved here" from a lost capture (FM-035).
- Release points (`release_inset_px`, `release_inset_back_px`): the cursor reappears 1 px inside
  the exit edge, or 2 px after a move back inside, an activation loop or stray input.
- `cross_entry_inset`, `cross_middle`, `cross_span`: the peer's entry point in 0x50 coordinates
  (0..`packet.max_cross_coord`): 3 inside on the crossing axis; the middle when the screen bounds
  are unknown; the span a position along the edge scales to (FM-036).
- `peer_entry_inset_px`: the peer's entry point lands 5 px inside our exit edge (FM-037).
- `slam_margin_px`: unlinked, the peer cursor is pushed 254 px beyond its screen size onto its
  edge.

### 18.3 Events from the backend (`onEvent`)

- `zones`: after `ready`, the zones must follow within `Config.answer_ms` (`waiting_since`). A
  zones signal after the first one of a session is a real screen change. On Hyprland any zones
  signal after the first counts, because xdph sends one at every `wl_output.done`; elsewhere the
  zones must differ (gate P3 r8 G8-R7, FM-038). For a Disabled, any zones signal after the first
  counts as a screen change even with the same zones (`zones_at`): Hyprland's layout change, which
  disables capturing, makes xdph send ZonesChanged at the next `wl_output.done` also when nothing
  moved (a monitor that came back, a DPMS hotplug, a config reload).
- A zones change while pending, crossing or forwarding ends forwarding with a Release: the
  compositor suspends capturing on a zone change, and a Release is harmless if the capture is
  already gone and ends one that is not.
- `deactivated` of our capture ends forwarding with a Release too (idempotent): a Deactivated that
  is not the compositor's own must not leave the capture on.
- `disabled`: forwarding ends at once (releases first), whatever the reason. "Something was
  captured" means captured now, or until the compositor's Deactivated just before (Hyprland sends
  both at once for its escape bind and a layout change; `deactivated_at`). The answer to our own
  Disable (`own_disabled`) changes nothing: the link or device coming back enables capturing again
  (FM-039). Hyprland also disables the session after a monitor layout change, with ZonesChanged:
  then capturing is set up again (gate N6). Otherwise the reason is decided in `tick` when no zones
  signal follows within 1 s (`disabled_at`, `DisabledWhy`, section 15.8). `noteResetup` allows a
  Disabled while nothing was captured to be set up again at most three times a minute on Hyprland.
- A disabled capture lost its barriers (KWin clears them on Disable, FM-040): `needs_barriers`
  makes the next enable set them again first.
- `closed`: a session that broke (`session_closed`, `io_error`) is reopened after
  `timing.capture_retry_ms`; a refusal is final.

### 18.4 Activations (`onActivated`)

- Loop guard: more than `Config.max_activations_per_s` activations within a second (an activate,
  release, activate cycle at every motion at the edge) close the session; three such loops within
  a minute leave crossing off until `mouse enable` (gate P3 X-2).
- A new Activated while we are pending, crossing or forwarding continues ours: the portal passes an
  Activated only when the previous capture ended (FM-041), so our capture ended without a
  Deactivated reaching us (the frontend drops it after any Release of ours, and Hyprland ends the
  capture on a Release of any id). Releasing the new one would end it again, and Hyprland would
  activate again at the next motion at the edge: the M4 hardware activation storm (15.7).
- A rejected activation is released by its own id and does not replace the current one.
- Inside the quiet time or the cooldown the capture is kept, but no crossing happens before it is
  over (`cross_not_before`). Releasing would make the compositor activate again on the next motion
  at the edge, with a notification each time on KDE, and our Disable does not reach KWin (FM-042,
  gate N1). `tick` lets a crossing held back this way go as soon as the push is through.

### 18.5 Input while pending, crossing or forwarding (`onInput`)

- Pending: a move back inside gives the cursor back where it left (`moved_back`). Typing or
  clicking at the edge is not a crossing: the event was captured and is lost locally, and the
  cursor comes back at once.
- Crossing: the return hotkey works while the 0x50 waits for its grant (gate X4); it cancels the
  0x50 too.
- Input while we do not capture is stray input (18.6). A key or button press releases at once: a
  hidden capture eats the user's typing, and after one lost key keyboard-only input resumes with
  no mouse move needed (FM-043). Releases and scrolls count as stray input.

### 18.6 Stray input (`strayInput`, `strayInputWith`, `ownRelease`)

- A few events in flight right after a release, or just before an Activated signal, are normal; a
  continuous stream for `Config.stuck_ms` is not (the session is closed, `capture_stuck`).
- A new run starts only after a gap of `stray_gap_ms`: events in the same millisecond are one run
  (gate P3 r3 G3-X1).
- Sparse input (slow typing) never makes a continuous run, so the runs are counted: the last
  `limits.stray_runs` (3) runs within `stray_sparse_ms` (3 s, a sliding window; gate P3 X-1, r2 X2-2) also
  count as a capture we do not know about. A Release of ours (`ownRelease`) starts the count
  afresh: its in-flight events are one run (r2 X2-1).
- The compositor may capture although we think it does not (KDE: an Activated the portal frontend
  dropped after our Disable, FM-042). The cursor is given back, at most every
  `timing.stray_release_gap_ms`, once the stray input lasts `Config.stray_release_ms` (its
  Activated may just be on its way), or at once for a press (`urgent`). One line per run says
  which input came without an Activated (diagnosis of switch-twice-2).

### 18.7 Crossing (`beginCross`, `crossResult`, `onPeerCross`)

- `beginCross` never crosses when the policy forbids it (gate P3 r3 G3-X2: `applyPolicy` alone
  guarded this before). Linked, it announces the crossing with 0x50 first and forwards only after
  the send succeeded, as the app does (FM-044). Unlinked (opt-in), it forwards at once, the
  ForceConnected way (FM-045).
- The state is set to `crossing` before the 0x50 is asked for, because a sink may answer at once
  (`crossResult`).
- Never forward without the 0x50 while linked: the peer may be capturing too, and both would echo
  each other's input (gate X5).
- `onPeerCross`: the peer's 0x50 ends our forwarding and places the cursor at the entry point on
  our exit edge (`entryFromPeer`, FM-037). If both crossed at once, both become owners (no loop).
  When we are not capturing, Wayland gives us no way to place the cursor.
- `entryPoint` computes our entry point on the peer: 3 or 0xFFC on the crossing axis, the position
  along the edge as value · 4096 / size (FM-036). `entryFromPeer` maps the peer's point to our
  exit edge, 5 px inside, along the edge at value · size / 4096.
- Unlinked with the peer's size known (`cross`, which starts forwarding): the peer cursor is first put exactly on
  its entry edge, since moves beyond the edge are clamped by the peer whatever its acceleration,
  and then tracked (`peer_edge_dist`). The peer moves `peer_gain` px per unit, so the slam is divided by
  min(gain, 1) to cross its whole screen (gate E1). The push beyond the resistance is the first
  motion on the peer.
- `forwardMotion` tracks the peer cursor along the crossing axis (positive = into the peer, away
  from its entry edge) and returns (`edge_return`) when it is pushed back past its entry edge by
  the edge resistance.
- `captureLost`: the hover guard saw a press on its overlay, so the compositor no longer captures
  (FM-026). Forwarding, or a pending crossing, ends as for any other return.

### 18.8 Re-arm (`scheduleRearm`, `rearmDelay`, `rearmDue`)

The rules are in section 15.8. In the code:
- `scheduleRearm` runs for an off that is not the user's. The escape re-arms after the cooldown or
  at a device reopen or relink; an activation loop only at a reopen or relink (a timer would only
  repeat it). It never re-arms when a new session could show a permission dialog
  (`permission_remembered` is false), except for `no_barrier`, which keeps its session.
- `offNoBarrier`: disables capturing if it was enabled, keeps the session (`watching_zones`) unless
  `rearm_after_ms` is 0, and schedules the re-arm. `noteEdge` (from a zones signal while off, and
  from `setEdge`) sets the re-arm's trigger when the zones changed and `usableEdge` holds, and
  clears it when no usable edge is left. `tick` then calls `resumeWatched` (barriers again in the
  same session) instead of `startBackend`. A Disabled while watching is ignored; `goOff`,
  `disable`, `startBackend` and `RearmAfterEscapeS=0` end the watching (`stopWatching` closes the
  session).
- A re-armed session that went off again before it armed (or within `rearm_after_ms` of arming)
  doubles the cooldown (`rearm_backoff`); `rearmDelay` is `rearm_after_ms` shifted by it.
- `disable` clears a Disabled still being decided, so the user's own disable never turns into an
  escape and a re-arm (gate P3 r8 G8-R1).
- `setLink`: the early re-arm counts from the reopen or relink (gate P3 r8 G8-R6).
- `tick` drops a pending re-arm when `RearmAfterEscapeS` was set to 0 meanwhile.
- `logStartNote` logs a note from the start itself (the portal: a restore token file it deleted),
  whether or not the start then succeeded.

### 18.9 Positions (`plausiblePoint`, `releasePoint`, `clampToBarrierScreen`)

- `plausiblePoint` drops an activation position that is missing, not finite, or more than one screen
  away from the zones: xdph may report it scaled (3a.3).
- `releasePoint`: the local cursor reappears at the activation point, or the middle of the first
  barrier, `inset` pixels inside the exit edge.
- `clampToBarrierScreen`: with several screens, the union's edge is only partly covered by screens (the
  ones that got a barrier). The point moves along the edge into the nearest of them, so the cursor
  never lands in a gap between screens.
