# KWin 6.8.2: the hidden pointer still hovers local windows during an InputCapture

(Design history. `src/dragprobe.zig`, named below, is kept on branch `dragprobe`; it is not in the
release.)

Report: NixOS, KDE Plasma 6.8.2. While Edge is forwarding to the other PC, the hidden NixOS pointer
still interacts with NixOS windows. Hover effects appear (tooltips, task manager previews,
highlights), but clicks do nothing.

Sources read: KWin v6.8.2 (download.kde.org tarball, `src/` paths below), KWin master
(invent.kde.org raw, fetched today), Qt 6.10.1 (qtbase wayland client, qtwidgets,
qtdeclarative), Hyprland 0.57.2 (/tmp/mresearch), and our `src/portal.zig`,
`src/capture.zig` and `src/dragprobe.zig`.

**Upstream status:** KDE bug 490729 ("mouse "shake cursor" activates during inputcapture portal",
CONFIRMED, filed against 6.1.3) already has two recent comments describing this exact symptom
with Deskflow on Plasma 6.8.2 and 6.8.3: taskbar previews and browser tab previews appear on hover,
and clicks are not delivered. So this is not specific to our client. KWin master is still
unchanged here: `processMotionInternal` is identical, and the only change in
`eisinputcapturemanager.cpp` is a floor() in `EisInputCaptureBarrier::hitTest`.

---

## 1. Cause (verified in source)

### 1.1 Focus is updated from the new position before any filter runs

`src/pointer_input.cpp:260-289`, `PointerInputRedirection::processMotionInternal`:

```
271    PositionUpdateBlocker blocker(this);
272    updatePosition(pos, delta, time);          // m_pos moves
...
286    update();                                  // hover/focus recomputed at the new m_pos
287    input()->processSpies(&InputEventSpy::pointerMotion, &event);
288    input()->processFilters(&InputEventFilter::pointerMotion, &event);   // EIS filter is in here
```

- `updatePosition` (`pointer_input.cpp:878-905`) only does the following:
  - it returns early if `m_locked` (881-884);
  - it clamps to the outputs (`confineToBoundingBox`, `screenContainsPos`) and applies the
    edge barrier and confinement;
  - it sets `m_pos`, `setActiveOutput` and `Cursors::mouse()->setPos`, then emits
    `globalPointerChanged`.

  Nothing in it checks for an active input capture.
- `update()` is `InputDeviceHandler::update` (`src/input.cpp:3697-3717`):
  - `findToplevel(position())` then `setHover(window)`;
  - unless `focusUpdatesBlocked()`, it runs `updateDecoration()` and `updateFocus()`, which
    calls `setFocus(...)` (`input.cpp:3635-3652`), which calls `focusUpdate(old, new)`.

  `focusUpdatesBlocked()` (`pointer_input.cpp:568-585`) only covers drag and drop, touch,
  window selection and pressed buttons. It does not cover input capture.
- `PointerInputRedirection::focusUpdate` (`pointer_input.cpp:634-662`) does three things:
  - it calls `focusOld->pointerLeaveEvent()` and `focusNow->pointerEnterEvent(m_pos)`;
  - it calls `seat->notifyPointerEnter(focusNow->surface(), m_pos, ...)` (654), or
    `seat->notifyPointerLeave()` (650);
  - it runs `updatePointerConstraints()`.
- `SeatInterface::notifyPointerEnter` (`src/wayland/seat.cpp:564-595`) calls
  `PointerInterface::sendEnter` (`src/wayland/pointer.cpp:169-197`). That sends
  `wl_pointer.leave` + `wl_pointer.frame` to the old client, then `wl_pointer.enter(surface-local
  x, y)` + `wl_pointer.frame` (192-193) to the new one. So the client gets a complete enter
  frame with real coordinates.

### 1.2 What the capture filter blocks, and what it does not

- Filter order (`src/input.h:366-393`): `... DwellClicker, EisInput, VirtualTerminal, LockScreen,
  ScreenEdge, ..., Decoration, ..., InternalWindow, InputMethod, Forward`. EisInput comes before
  ScreenEdge, Decoration, InternalWindow and Forward.
- `EisInputCaptureFilter::pointerMotion` (`src/plugins/eis/eisinputcapturefilter.cpp:40-49`)
  sends `event->delta` to EIS and returns `true`. That stops the `ForwardInputFilter`
  (`input.cpp:2100-2117`), which is where `seat->notifyPointerMotion` (`wl_pointer.motion`) and
  relative motion are sent. Result: no `wl_pointer.motion`, no hot corners (ScreenEdge filter),
  no decoration HoverMove (Decoration filter), and no internal-window hover.
- `EisInputCaptureManager::barrierHit` (`src/plugins/eis/eisinputcapturemanager.cpp:203-213`)
  installs the filter and calls `Cursors::self()->hideCursor()`. Its own comment says it all:
  "Even though the input events are filtered out the cursor is updated on screen which looks
  weird". Nothing freezes `m_pos` or the focus.
- `BarrierSpy::pointerMotion` (same file, 46-50) returns at once while a capture is active.
  Barriers are only an activation trigger. They never clamp the pointer.
- `deactivate` (215-225) uninstalls the filter, then `warp(releasePosition)`, then `showCursor()`.

**So, while captured:** every hardware motion moves `m_pos` (clamped only to the outputs). When
the hidden pointer crosses into another toplevel or layer surface, KWin sends that window
`wl_pointer.leave/enter/frame` with the real position. Motion inside one surface is not
delivered.

### 1.3 Why that produces visible hover (Qt clients, verified in Qt 6.10.1 source)

- qtbase `src/plugins/platforms/wayland/qwaylandinputdevice.cpp:660-698`: `pointer_enter` stores
  the surface position and queues `EnterEvent(window, mSurfacePos, mGlobalPos)`, which is
  flushed on `wl_pointer.frame`. `qwaylandwindow.cpp:1264-1265` then calls
  `QWindowSystemInterface::handleEnterEvent(window(), e.local, e.global)`.
- Qt Quick, which covers plasmashell: the panel, task manager tooltips and previews.
  `qtdeclarative src/quick/util/qquickdeliveryagent.cpp:858-874`. On `QEvent::Enter`, it calls
  `deliverHoverEvent(scenePos, ...)` and records `lastMousePosition`. Items under the enter point
  become hovered (`containsMouse`), so the tooltip and window preview timers start. The frame
  hover re-delivery (`flushFrameSynchronousEvents`, 1833/1858) keeps that hover alive.
- Qt Widgets: `qwidgetwindow.cpp:451-461` dispatches Enter to `childAt(position)`. With
  `WA_Hover` this gives hover highlights. Widget tooltips need a MouseMove
  (`qapplication.cpp:2756-2763`), so a plain enter probably does not start them (inferred, not
  tested).
- GTK, Chromium and Firefox: not checked. They very likely treat enter as hover the same way
  (unverified).
- The symptom matches this. Hover appears when the hidden pointer enters a window (for example
  the panel, at the enter point), and it does not follow motion inside that window. Clicks are
  eaten by the same filter (`pointerButton`, `eisinputcapturefilter.cpp:51-60`).

### 1.4 Other KWin-side effects of the moving hidden pointer (same root cause)

- **Decoration hover:** `cleanupDecoration` (`pointer_input.cpp:587-632`) sends `HoverEnter` and
  `processDecorationMove` (609-611) when the hidden pointer enters a titlebar. Titlebar buttons can
  light up.
- **Focus follows mouse:** `Window::pointerEnterEvent` (`src/window.cpp:2917-2936`) calls
  `requestDelayFocus` and auto-raise unless the policy is ClickToFocus. With FFM policies the
  hidden pointer would activate and raise local windows. The default ClickToFocus is not affected.
- **Effects and spies:** shake cursor (bug 490729, `plugins/shakecursor/shakecursor.cpp:110-124`,
  which uses positions), zoom, trackmouse and mousemark follow `mouseChanged` / `posChanged`.
- **Active output:** `workspace()->setActiveOutput(m_pos)` (`updatePosition`) follows the hidden
  pointer, so new windows and OSDs can open on another monitor (inferred).
- **Clicks on the other PC:** `processButton` (`pointer_input.cpp:318-326`) still calls
  `setLastInteractionSerial` / `setLastUsageSerial` on the hidden-hovered window after the
  filters. This has a minor effect on focus-stealing decisions (inferred).
- **Not affected:** hot corners and screen edges (the ScreenEdge filter comes after EisInput;
  `Edge::activatesForPointer` is not reached).

### 1.5 Our side (src/portal.zig, src/capture.zig)

Our side is correct. We make these calls:
- `SetPointerBarriers` on the outer edges (`portal.PortalBackend.setBarriers`, `capture_backend.barriersFor`);
- `Enable` (`portal.PortalBackend.simpleCall(.enable, "Enable")`);
- `Release` with `cursor_position` (`portal.PortalBackend.release`);
- on deactivation, the release point goes back to the activation point or the peer entry point
  (`capture.Capture.releasePoint`, `entryFromPeer`, `endForwarding`).

None of these can freeze the pointer. `Release(cursor_position)` only warps on deactivation
(`deactivate` → `warp`), after the hover has already happened.

---

## 2. Mitigations we control

### (a) Release / re-capture / cursor_position

Not a mitigation. `cursor_position` only applies at deactivation (`eisinputcapture.cpp:220-226` →
`manager.cpp:221-223`). Re-activation needs real motion across a barrier: `BarrierSpy` needs
both the previous and the current position on the barrier plus an orthogonal delta
(manager.cpp:51-56). Periodic release + re-capture is not possible, and it would also break the
state machine. **Reject.**

### (b) Warping the pointer ourselves while captured

- **EIS sender role on the capture context:** refused. `eisinputcapture.cpp:241-244` disconnects
  any client that is a sender.
- **RemoteDesktop portal (absolute motion through a second EIS context):** technically possible,
  but it needs a second portal session and consent dialog. KDE also shows a remote-control
  indicator (unverified). It also does not help. Each hardware motion still runs
  `updatePosition` + `update()` (enter/leave to windows under the hidden pointer) before our warp
  arrives. Our warp only limits drift. Injected absolute motion passes through the same capture
  filter, which sends a zero delta back to us (harmless).

  **Reject:** heavy, a privacy and UX cost, and it does not stop the hover.

### (c) Clamping through zones or barriers

Not possible. `updatePosition` only clamps to the union of outputs (`confineToBoundingBox` /
`screenContainsPos`). Barriers are an activation spy, not a clamp (`BarrierSpy`, and
`EisInputCapture::enable` 198-209 only stores them). A full-edge barrier changes nothing.
**Reject.**

### (d) Overlay + `zwp_locked_pointer_v1` (freezes the pointer; fullest fix)

(Built as `src/hoverguard.zig`; how it works now: hover-guard.md.)

**Evidence that it works in KWin 6.8.2 (source-level; not runtime-tested):**

1. **A lock freezes the position but not capture forwarding.**
   - `updatePosition` returns at 881-884 when `m_locked`. `m_pos` does not change, so
     `update()` finds the same window: no enter/leave, no decoration hover, no active-output
     change. `processMotionInternal` still builds the event with the raw `delta` (274-284) and
     runs the filters. `EisInputCaptureFilter::pointerMotion` sends `event->delta` to EIS. So
     forwarding to the other PC keeps working.
   - Bonus: `ShakeCursorEffect::pointerMotion` returns when `isConstrained()`
     (`shakecursor.cpp:119`). This also fixes bug 490729 for us.
2. **When a lock applies** (`updatePointerConstraints`, `pointer_input.cpp:706-764`):
   `canConstrain = m_enableConstraints && focus() && focus()->surface() && focus() ==
   workspace()->activeWindow() && focus()->surface() == seat->focusedPointerSurface()`
   (711-715), and the lock region contains the pointer (750-752). A null region in
   `lock_pointer` becomes an empty Region (`wayland/pointerconstraints_v1.cpp:26-30, 67`), and
   `mapConfinementRegion` turns that into the whole input region (`wayland/surface.cpp:845-853`).
   **So the surface needs pointer focus AND must be the active (keyboard-focused) window.**
3. **A layer-shell surface can be both:**
   - Pointer focus: `findToplevel` (`input.cpp:3459-3499`) walks the stacking order from the top.
     `OverlayLayer` is the topmost layer (`effect/globals.h:164-178`). A layer window with a
     different layer is raised, not restacked under the active window (`layers.cpp:531-536`).
   - Activation: `keyboard_interactivity != none` sets `acceptsFocus`
     (`wayland/layershell_v1.cpp:246`), and `wantsInput()` is `acceptsFocus() &&
     readyForPainting()` (`layershellv1window.cpp:133-136`).
   - On map, `Workspace::addWaylandWindow` (`workspace.cpp:957-977`) activates any
     `wantsInput()` window when the focus stealing prevention level is <= Low. The default is
     Low (`kwin.kcfg:112-113`, default 1).
   - At higher levels, `mayActivate` still allows a top/overlay layer surface anchored to all
     four edges if the active window is on the same output (`activation.cpp:620-633`; the comment
     cites the logout greeter).
   - `handleAcceptsFocusChanged` also activates top/overlay layers (`layershellv1window.cpp:314-327`).
4. **Unlock:** unmapping or destroying the overlay calls `focusUpdate`, which calls
   `breakPointerConstraints` (`pointer_input.cpp:636-640, 664-681`). Destroying the lock object
   also unlocks (`pointerconstraints_v1.cpp:202-226`). When the window is removed,
   `removeWaylandWindow` calls `activateNextWindow(window)` (`workspace.cpp:983-985`),
   which should give focus back to the previous window. Which window that is was not traced
   (unverified).

**Recipe** (extends `dragprobe.zig`'s overlay, which already maps a full-output transparent overlay
with the default whole-surface input region, `exclusive_zone -1`, null output = KWin's active
output, which follows the pointer):
- On `Activated` (state pending, crossing or forwarding):
  - map the overlay on the overlay layer, anchored to all four edges, with
    `set_keyboard_interactivity(1)` (exclusive) instead of 0;
  - bind `zwp_pointer_constraints_v1` and call `lock_pointer(surface, wl_pointer, null region,
    persistent)` before or right after the first buffer commit.
- **Before any `Release`:**
  - destroy the lock and the overlay, then do a `wl_display.sync` round trip, and only then
    call `Release(cursor_position)`.
  - Reason: if KWin handles the Release while the pointer is still locked, the `warp` in
    `deactivate` hits the `m_locked` early return and is dropped. That matters for linked
    crossing back, where `release_override` puts the cursor at the peer's entry point
    (capture.zig:812-823).
- On `Deactivated`, `Disabled`, Session.Closed, or Meta+Shift+Esc (Disabled), unmap at once.

**Limits and risks:**
- **Keyboard focus change.** While forwarding, the user's window is deactivated: inactive
  titlebar, `wl_keyboard.leave`. Some apps close popups or menus, or pause, on focus loss. Focus
  returns on unmap through `activateNextWindow` (expected; not verified at runtime). Keys go to
  EIS either way, so no typing is lost.
- **Activation latency.** The lock starts only after the D-Bus round trip from KWin through
  xdp-kde and xdp to us, plus the map and configure round trip (estimated tens of ms). Before
  that, the hidden pointer can still move. At an outer edge, outward motion is clamped, so the
  wander is small (estimate).
- **Stuck overlay.**
  - If the daemon hangs (not crashes) with the overlay mapped after the capture ends: the
    overlay eats clicks, holds keyboard focus, and keeps the pointer locked. Meta+Shift+Esc only
    ends the capture, not our overlay. Alt+Tab disables constraints (`tabbox.cpp:808-825`), but
    the overlay still covers the screen.
  - A crash is safe: when the Wayland connection closes, the surfaces are destroyed.
  - Needs a guard: never map without a known active capture (dragprobe already has this rule,
    dragprobe.zig:858), and unmap on any state other than pending, crossing or forwarding.
- If the user raised focus stealing prevention and the active window is on another output, the
  activation can be refused. Then there is no lock, but it still works as (e).
- `m_enableConstraints` can be false (tabbox). That is irrelevant while the keyboard is captured.

### (e) Overlay without a lock (`keyboard_interactivity` none): hover target is always ours

- **Evidence:** same `findToplevel` / layer ordering as in (d). The topmost overlay under the
  hidden pointer becomes `hover()` and `focus()`. Every enter goes to our surface. When it maps,
  `stackingOrderChanged` → `InputDeviceHandler::update` (`input.cpp:3617`) sends `leave` to
  whatever was under the activation point, so a panel tooltip there also closes.
  `wantsInput()` is false, so the overlay is not activated and keyboard focus does not change
  (`workspace.cpp:957-966`).
- **Limits:** the pointer still moves.
  - Needs one overlay per output: the hidden pointer can cross to another monitor, and the
    null-output overlay only covers one. We would need `wl_output` binding and an output
    argument per surface.
  - Shake cursor, zoom/trackmouse, and the active output still follow the hidden pointer.
  - Same activation latency as (d).
- **Risk:** the same stuck-overlay click-eating risk, but no keyboard focus steal and no lock.
  This is the lowest-risk change, and dragprobe's `overlay --on-capture` already does nearly
  this. It has only been used on Hyprland so far, so on KWin it is unverified at runtime.

### Ranking

| Option | Stops hover | Stops shake / zoom / active output | Side effects | Risk |
|---|---|---|---|---|
| (e) overlay, no keyboard, one per output | yes | no | none visible | stuck overlay eats clicks if the daemon hangs |
| (d) overlay + keyboard + lock | yes | yes | user window deactivated while forwarding | as (e), plus keyboard focus and lock held if stuck; must unlock before Release |
| (b) RemoteDesktop warp | no (limits drift only) | partly | second consent, indicator | high complexity |
| (a), (c) | no | no | none | none |

**Recommendation:**
- Prototype (e) first, then (d), with `dragprobe` on the user's KDE machine. Log `wl_pointer`
  enter/leave and lock or unlock events while crossed, then move the hidden pointer over the
  panel and check that no previews appear.
- If the keyboard focus swap is acceptable, ship (d). It fixes hover, the shake cursor, and
  active-output drift together. Otherwise ship (e).
- Either way, also comment on the upstream bug (section 3).
- **User decision needed:** (d) versus (e), that is, whether deactivating the local window while
  forwarding is acceptable. Also whether to add a Wayland overlay to the daemon at all, which
  brings the hang risk.

---

## 3. Upstream text (draft only: not posted anywhere, by user decision; kept here for reference)

**Title:** InputCapture: pointer position and focus keep updating while captured, so the hidden
pointer hovers windows (enter events, previews, tooltips)

**Version:** KWin 6.8.2 (also reported on 6.8.3 in bug 490729; master unchanged), Wayland
session, xdg-desktop-portal-kde 6.8.2, libei 1.6.0.

**Steps to reproduce:**
1. Start any InputCapture portal client (Deskflow or Input Leap with the portal backend, or any
   libei receiver that calls SetPointerBarriers on a screen edge plus Enable).
2. Push the pointer across the barrier so the capture activates. The cursor is hidden.
3. Keep moving the physical mouse: across the Plasma panel's task manager, across window
   titlebars, and across browser tabs.

**Expected:** while a capture is active, the local pointer stays where the capture activated (as
in Hyprland). No local surface gets pointer enter or leave, no hover state changes, and effects do
not react.

**Actual:**
- The hidden pointer keeps moving. Windows under it get `wl_pointer.enter`/`leave`/`frame` with
  real coordinates.
- Qt Quick delivers hover on enter: task manager previews and tooltips open, and items highlight.
- Decoration buttons get HoverEnter.
- With focus-follows-mouse, windows are activated.
- The shake cursor effect triggers (this bug).
- Clicks are correctly filtered.

**Cause:** `PointerInputRedirection::processMotionInternal` (`src/pointer_input.cpp:272`, `286`)
calls `updatePosition()` and then `update()` (`InputDeviceHandler::update`, `src/input.cpp:3697`,
which calls setHover/setFocus, then `focusUpdate`, then `seat->notifyPointerEnter`,
`pointer_input.cpp:654`) before the filters run (`288`). `EisInputCaptureFilter::pointerMotion`
(`src/plugins/eis/eisinputcapturefilter.cpp:40`) only stops `wl_pointer.motion`.
`EisInputCaptureManager::barrierHit` (`eisinputcapturemanager.cpp:203`) hides the cursor but
does not freeze the position. `focusUpdatesBlocked()` (`pointer_input.cpp:568`) does not know
about input capture.

**Suggested fix:** freeze the pointer while a capture is active, the way a locked pointer is
frozen.
- Example: add `PointerInputRedirection::setPositionFrozen(bool)`, and in `updatePosition` change
  the check to `if (m_locked || m_positionFrozen) return;` (next to the existing `m_locked` check,
  `pointer_input.cpp:881`).
- Set it in `EisInputCaptureManager::barrierHit`. Clear it in `deactivate()` *before* the
  `warp(*releasePosition)` call.
- Event deltas still reach the EIS filter unchanged, so forwarding keeps working. Since `m_pos`
  no longer changes, `update()` keeps the same focus. The shake detector, which works on
  positions, stops triggering as well. Optionally, `isConstrained()` could also return true while
  frozen, so the shake cursor, screen edges and window actions skip it.
- Reference: Hyprland 0.57.2 does this. `CPointerManager::move` (`src/pointer/PointerManager.cpp:919-929`)
  forwards the delta to the capture, then `if (PROTO::inputCapture->isCaptured()) return;`
  before `warpTo`. `CInputManager` (`src/managers/input/InputManager.cpp:152-161`) returns before
  `mouseMoveUnified` while captured.

---

## Verified vs. unverified

- **Verified by reading source:** everything with a file:line above, for KWin 6.8.2, Qt 6.10.1
  and Hyprland 0.57.2.
- **Unverified (no runtime test):**
  - that the overlay lock engages on the user's machine, and how long it takes;
  - which window `activateNextWindow` restores;
  - GTK and browser enter-hover behavior;
  - the RemoteDesktop indicator;
  - whether NixOS ships Qt 6.10 or a later version (the enter path has been stable across Qt 6).
- The KWin source tree used for this work was deleted afterward.
