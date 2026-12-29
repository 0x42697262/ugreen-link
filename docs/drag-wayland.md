# Cross-edge file drag-and-drop on Wayland (KWin 6.8.2, Hyprland 0.57.2): research notes

Design history: phase 3e (drag-and-drop) is **not planned**; see `docs/file-drag.md`. The probe is on
branch `dragprobe`.

Paths are relative to `/tmp/mresearch/`. KW = `kwin-v6.8.2-src-plugins-eis/src/plugins/eis/`, HY = `Hyprland-0.57.2/src/`.
Some KWin core files are **not present** here: `src/input.h` (the filter order enum), `src/wayland/seat.cpp`, `layershellv1window.cpp`, and `window.cpp` (hitTest). KIO, Dolphin, Nautilus, and Thunar sources are also missing. Claims that depend on those files are marked **UNKNOWN** or "from memory", each with a way to verify it.

---

## 1. SENDER: a drag reaches the barrier while InputCapture is enabled

### KWin 6.8.2
- **The barrier does trigger during a DnD drag.** The barrier is an `InputEventSpy` (KW/eisinputcapturemanager.cpp:39-67), and spies run before filters for every motion event (kw-pointer_input.cpp:287-288). The spy has no drag check. It activates when **both the previous and the current position lie exactly on the barrier line** and there is an orthogonal delta (eisinputcapturemanager.cpp:55, exact `==` test at :87-93). The KDE portal moves right and bottom barriers onto the last pixel column or row, so on a 1920 px screen the barrier is at x=1919 (xdg-desktop-portal-kde/src/inputcapturebarrier.cpp:56-61). As a result, at least one motion event at the edge pixel is processed normally before activation. That makes a 1 px strip at the edge reliable.
- **On activation** (eisinputcapturemanager.cpp:203-213), KWin installs `EisInputCaptureFilter`. That filter swallows all motion, button, and key events (eisinputcapturefilter.cpp:40-60, :104-118). Filters are sorted by weight (kw-input.cpp:2951-2959). From memory, `InputFilterOrder::EisInput` sits ahead of `DragAndDrop` in `src/input.h`. **UNKNOWN: confirm `enum Order` in KWin `src/input.h`.**
- **If EisInput comes first (expected): the drag freezes.** `DragAndDropInputFilter` (kw-input.cpp:2646-2679) gets no motion and no button events, so the drag target stays whatever surface was under the edge pixel. The physical button release is eaten, so no local drop happens. The drag survives the capture. On `Release`, KWin warps the pointer (eisinputcapturemanager.cpp:215-224) and the drag resumes with no button held.
- **Cleaning up the frozen drag is a problem.** Esc cancels a drag (kw-input.cpp:2745-2758), but only after capture ends, because keys are eaten while it is active.
  - From memory, `SeatInterface` only ends a drag on the release of the button whose press serial started it. A new click may therefore not drop: **UNKNOWN, check `seat.cpp` `notifyPointerButton`**.
  - Practical options: (a) after capture ends, inject Esc through the RemoteDesktop portal and EIS, which needs a separate consent dialog that can be persisted; or (b) tell the user to press Esc.
  - Either way, the source app (Dolphin) receives `cancelled`, which is harmless because the files were copied, not moved.
  - If EisInput turns out to come *after* DragAndDrop, the drag would instead swallow all events: nothing would reach EIS, and the release would drop locally. **Test this first.**
- **Seeing the drag data requires being the drag target.** `wl_data_device.enter` and `offer` only go to the client whose surface is under the pointer. `ext_data_control` only covers the regular and primary selections (ext-data-control-v1.xml:57,73-105). Neither KWin nor the portal (InputCapture XML, libei protocol) exposes any DnD state.
- **What decides the KWin drag target:** `pickDragTarget` walks the stacking order and requires `isClient()`, `readyForPainting()`, and `hitTest(pos)`, which respects the input region (kw-input.cpp:2821-2849). The target is applied through `setDragTarget` (kw-input.cpp:2875-2915).
  - Plasma 6's desktop and panels are layer-shell surfaces and accept file drops on Wayland, so layer-shell windows qualify as targets (empirical). **Verify `LayerShellV1Window::isClient()`.**
  - Focus does not follow newly mapped windows during a drag (`focusUpdatesBlocked`, kw-pointer_input.cpp:568-572). The target only changes on motion (kw-input.cpp:2646-2657). **So on KWin, a surface mapped after activation will NOT get the drag.** The strip has to be there permanently.
- **KWin recipe:** a permanent `zwlr_layer_shell_v1` surface on the overlay layer, anchored to the barrier edge, 1 px wide, spanning the barrier segment.
  - Settings: `exclusive_zone=0`, `keyboard_interactivity=none`, transparent ARGB `wl_shm` buffer, full input region.
  - It receives `wl_data_device.enter` with a `wl_data_offer`, plus `offer` events listing MIME types (Dolphin offers `text/uri-list` and KDE URL-list types).
  - Call `wl_data_offer.receive("text/uri-list", pipe)` right away. Reading before or without a drop is explicitly allowed (wayland.xml:613-631).
  - Also send `accept(serial,"text/uri-list")` and `set_actions(COPY,COPY)`. Never pick MOVE.
  - Cost: the strip takes pointer enter and clicks on that 1 px column. Set a cursor using `wp_cursor_shape`. Edge-slam then click already triggers the barrier anyway.

### Hyprland 0.57.2
- **The barrier does trigger during a DnD drag.** `CPointerManager::move` calls `inputCapture->motion(newPos, delta)` unless the session is locked, and returns without warping when captured (HY/pointer/PointerManager.cpp:919-928). `motion` does a segment-intersection test from (pos − delta) to the unclamped newPos (hypr-InputCapture.cpp:308-332, :376-394). Barriers sit just outside the screen, at x = right+1 (:108-139).
  - **Caveat:** a fast motion (for example from x=1900 to x=1950) activates capture without the pointer ever reaching the last pixel. A thin strip would therefore be missed, and the drag focus stays on the window at 1900.
- **During capture, motion freezes but release still drops.**
  - `onMouseMoved` returns before `mouseMoveUnified` (HY/managers/input/InputManager.cpp:157-160). That function is what emits the bus `mouse.move` used for DnD motion (:292), so drag motion stops.
  - `onMouseButton` emits the bus `mouse.button` event **before** its capture check (:720-741). The DnD listener drops on any release (HY/protocols/core/DataDevice.cpp:596-601).
  - **So releasing the button while captured drops the drag onto the last DnD-focused surface.** `dropDrag` (:738-768) aborts unless an offer was accepted or received (`wasDragSuccessful` :770-788).
  - **Danger:** without our surface, files can be dropped into the window that happened to be under the pointer.
- **Hyprland recipe: map a surface on activation.** `CLayerSurface::onMap` always calls `refocusPointer()` (HY/desktop/view/LayerSurface.cpp:229-230). That calls `mouseMoveUnified(..., pointerOnly=true)` (InputManager.cpp:1846-1851), which has no capture check and calls `setPointerFocus(foundSurface)` (:602-603).
  - During DnD, `setPointerFocus` sets `dndPointerFocus` and emits `dndPointerFocusChange` (HY/managers/SeatManager.cpp:346-359). That triggers `updateDrag`, which sends offer, MIME list, and enter to our client (DataDevice.cpp:546-554, :667-714).
  - Overlay-layer surfaces are hit-tested first (InputManager.cpp:441), and the input region is respected (HY/desktop/state/ViewHitTester.cpp:341-361).
  - **Flow:** on `Activated`, map a full-output transparent overlay surface (the cursor is hidden while captured; HY/render/Renderer.cpp:3218). If `enter` arrives within about 50 ms, a drag is active: read `text/uri-list`.
  - When the user releases (the release is also forwarded through EIS), Hyprland sends `drop` to our surface. Reply with `accept` + `finish`, which calls `completeDrag` (:790-800): the source gets `dnd_drop_performed` and `dnd_finished`, and the drag ends cleanly. Unmap the surface before `Release`.
  - Without a drag, the surface just gets a harmless `wl_pointer.enter` and `leave`.
  - Optional pre-check that a drag is active: `hyprctl -j monitors` lists `"DND"` in `solitaryBlockedBy` whenever `dndActive()` (HY/output/Monitor.cpp:1736-1740, HY/ipc/s1/Commands.cpp:127-129,254). This is an unofficial signal.
- **Hyprland quirks:**
  - `receive` automatically accepts the offer (DataDevice.cpp:57-63).
  - The `wl_data_offer` request `set_actions` is not implemented. The offer always advertises MOVE if the source allows it (:91-112), and Wayland sources never get `wl_data_source.action` (only XWayland does).
  - Dolphin and Nautilus as sources do not delete files on a MOVE result (the target performs the move). From memory, medium confidence.

---

## 2. RECEIVER: starting a "files to come" drag

### Getting a valid serial
- **KWin enforces the implicit-grab rule.** The origin's main surface must be a KWin window (`findWindow`), and `hasImplicitPointerGrab(serial)` must hold; otherwise the source gets `dndCancelled` (kw-input.cpp:2582-2608). Layer-shell windows are found by `findWindow`; verify. The spec rule is in wayland.xml:933-968.
- **Hyprland does no serial or grab check at all** (DataDevice.cpp:264-279). The drop happens on the next release of any mouse button (:596-601).
- **Portable protocol (works on both), driven by the sender through the bridge:**
  1. The sender sees capture activate while a drag is detected, so it knows the button is physically held. The EIS stream only shows the later release.
  2. It sends HID reports to the bridge with motion only and the **button bit clear**, plus a network message "incoming drag: N files, names/sizes, entry edge".
  3. The receiver maps an overlay layer surface covering the entry edge, or the whole output, with full input region and `keyboard_interactivity=none`.
     - On KWin, a new window under the pointer gets `wl_pointer.enter` while no buttons are held; focus is only blocked during a drag.
     - It acks once `wl_pointer.enter` arrives.
  4. The sender sets the HID button bit. This is a real press on the receiver, so our surface gets `wl_pointer.button(serial)`.
  5. The receiver calls `start_drag(source, overlay, icon, serial)`. Then it immediately sets an **empty input region** on the overlay and commits, so the targets underneath are hit (KWin `hitTest` input region and Hyprland ViewHitTester.cpp:350).
     - Keep the overlay alive: destroying the origin may cancel the drag (UNKNOWN on KWin).
  6. The release, forwarded from the sender, causes the drop. Esc (forwarded keyboard) cancels (kw-input.cpp:2745-2758).
- The button must never be set before step 4. Otherwise the press lands in whatever app is under the cursor, which starts a selection or window drag.

### What to offer, and learning the drop directory (the crux)
Files that don't exist yet can't be promised through `text/uri-list`. On drop the target reads the URI list and copies the files synchronously. From memory, QtWayland reads the pipe with a per-poll timeout of about 1 s.

| Mechanism | Dolphin / Plasma desktop (KIO) | Nautilus (GTK4) | Thunar (GTK3) | Pros / cons |
|---|---|---|---|---|
| **A. Ark D-Bus extract protocol**: offer `application/x-kde-ark-dndextract-service` (our bus name) and `application/x-kde-ark-dndextract-path` (object path); implement `org.kde.ark.DndExtract.extractSelectedFilesTo(s destPath)`. `KIO::DropJob` calls it with the destination directory. | **Yes** (Ark→Dolphin drops work on Wayland). From memory; verify with `grep -n x-kde-ark-dndextract kio/src/widgets/dropjob.cpp` | No | No | Exact target directory, no placeholders, plain D-Bus (works on Wayland). KDE only; destination may be a non-local KIO URL (then fall back). |
| **B. Move-only placeholders + held fd**: create empty or sparse placeholders (`ftruncate` to final size) in a staging dir on the same filesystem as `$HOME` (for example `~/.cache/<app>/in/<id>/name`). Keep an fd open on each (`O_PATH` for directories). Offer `text/uri-list` with `set_actions(MOVE)` only. The target renames the file, the inode is preserved, `readlink(/proc/self/fd/N)` gives the **exact landing path** (also after a rename-on-conflict), and inotify `IN_MOVE_SELF` reports it. Then write the real data (to `name.part`, then rename over the placeholder). | Yes | Yes | Yes | Works with every file manager, needs no root. Cross-filesystem targets (USB drive) turn the move into copy+delete: `st_nlink==0` means the fd shows `(deleted)`, so fall back to C. Dolphin may show a move/copy menu. Flatpak targets may not see `~/.cache`. |
| C. Copy placeholders containing a unique token, then search for the copy: inotify on likely folders (Desktop, Downloads, `$HOME`, XDG dirs, Nautilus `org.freedesktop.FileManager1` `OpenWindowsWithLocations`, from memory), then a depth-limited `find -newer`. | Yes | Yes | Yes | Heuristic and racy; inotify is not recursive. **fanotify** filesystem/mount marks need `CAP_SYS_ADMIN`; unprivileged fanotify (5.13+) only allows inode marks, so it's no better than inotify. |
| D. XDS (`XdndDirectSave0`) | No (X11 window-property protocol; no Wayland equivalent in KIO) | No (GTK4 port has no XDS) | X11 only (property on the source window) | Not usable on native Wayland. |
| E. Raw data + `application/x-kde-suggestedfilename` (Dolphin "paste data" asks for a filename) | Partial | No | No | The data is streamed through the pipe synchronously in Dolphin's GUI thread and held in memory. Small files only. |

**Recommendation:** offer A (ark MIME types) **and** B (`text/uri-list` placeholders, MOVE-only) in the same `wl_data_source`. From memory, KIO checks the ark MIME types before URLs, so Dolphin uses A and GTK file managers use B. Use C only as a rescue path. On `cancelled` (dropped on nothing), use the §3 fallback.

---

## 3. Fallbacks that don't depend on DnD
- **Receiver:** if the drag is cancelled, the target is unknown, or detection failed, save to the auto-paste directory (default the XDG `DOWNLOAD` dir). Show an `org.freedesktop.Notifications` notification with "Open folder" and "Move to…" actions.
- **Clipboard paste:** after the transfer to staging, set the receiver clipboard through our existing `ext_data_control` with `text/uri-list` and `x-special/gnome-copied-files` (`copy\nfile://…`), plus `application/x-kde-cutselection=0`. Ctrl+V in Dolphin, Nautilus, or Thunar then copies the files into the current folder. This is a robust "drop anywhere, then paste" option.
- **Sender:** if no DnD offer was seen, copied files on the clipboard (`text/uri-list` through `ext_data_control`, which we already have) can drive "copy, cross the edge, paste".
- **Current folder of the file manager:** Nautilus exposes `OpenWindowsWithLocations` (from memory). Dolphin has no API that lists open locations (UNKNOWN). Window titles are ambiguous. **Not reliably knowable.**

---

## 4. Feasibility matrix

| Capability | KDE Plasma 6.8 / KWin 6.8.2 | Hyprland 0.57.2 |
|---|---|---|
| Barrier fires during an active DnD | Yes (spy has no drag check). **High** | Yes (`move()` has no drag check). **High** |
| Sender: get the dragged file list | Permanent 1 px overlay strip at the barrier receives enter+offer; read `text/uri-list` during the drag. **Medium-high** (depends on layer-shell being a DnD target; filter order is UNKNOWN) | Map an overlay on `Activated`; `onMap` refocus sends enter+offer even while captured. **Medium-high** (from source, untested) |
| Sender: clean end of the local drag | Drag freezes, release is eaten, stays active after release. Needs Esc (user or RemoteDesktop/EIS injection). **Medium** (seat end-condition UNKNOWN) | Release during capture drops on our surface, then `finish` → clean. **High** |
| Receiver: start the drag | Fresh press through the bridge onto our overlay, valid serial, `start_drag`. **Medium-high** | `start_drag` without serial check; use the same flow anyway. **High** |
| Receiver: exact target dir, Dolphin / Plasma desktop | Ark D-Bus (A). **Medium** (verify KIO); B as backup. **Medium-high** | Dolphin on Hyprland: same KIO path (A). **Medium**; B. **Medium-high** |
| Receiver: exact target dir, Nautilus / Thunar | B (move-only placeholder + fd readlink). **Medium-high** same filesystem, **Low** cross-filesystem (falls back to C) | B. **Medium-high**; XDS: **No** |
| Fallback (Downloads + notification, clipboard paste) | **High** | **High** |

**Test first, in order:**
1. KWin `src/input.h` filter order (EisInput vs DragAndDrop).
2. KWin `seat.cpp` drag-end condition after an eaten release.
3. Hyprland map-on-activate enter, using `WAYLAND_DEBUG=1` on the daemon.
4. KIO `dropjob.cpp` ark MIME handling.
5. Whether Dolphin and Nautilus actually rename (move) placeholders from `~/.cache`.
