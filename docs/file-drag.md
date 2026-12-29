# File drag-and-drop across the screen edge (phase 3e): design

Status: **not planned** (user decision after p3-throttle): no drag-and-drop across the edge and no
file-manager "send" (right-click) integration. The CLI (`files send`, `files paste`, `files auto`)
is the file UI. This document and the RE notes stay as design history. The probe
(`ugreen-link debug dragprobe`, `src/dragprobe.zig`) is kept on branch `dragprobe`; it is not in
the release. The decisions were in
reports/p3e-drag-design.md. The
evidence is in `docs/drag-re.md` (the app, fw.asm) and `docs/drag-wayland.md` (KWin 6.8.2 and
Hyprland 0.57.2 sources).

## 1. What the app does (drag-re.md)

| Step | PC | What happens | Wire |
|---|---|---|---|
| 1 | A (has the files) | A Finder left-drag reaches the exit edge. A reads the file list from the drag pasteboard, cancels the local drag (posts Esc + mouse-up) and crosses at once (no edge resistance). | **0x50 with [0x14] Drag = 1** (only if file transfer and the drag switch are on, @0x173ed) |
| 2 | A | Waits 500 ms, then forwards input. Mouse reports carry **button 0** while the user still holds the button. | HID moves |
| 3 | B (receives the cursor) | On its first mouse event, B moves a 3×3 transparent window under the cursor, posts a synthetic mouse-down, and starts a **file-promise drag** (no file names yet). | none |
| 4 | A | The user releases the physical button. A sends **left down, then left up**. | HID `01 01..`, `01 00..` |
| 5 | B | The drop on Finder calls back with the **destination folder**. B sends 0x42 drag=1 and opens the Copy Files window. | **0x42 [0x10] = 1** |
| 6 | A | Sends the dragged list as the usual file job. | 0x44 / 0x87 / 0x86 / 0x88 / 0x07 |

There are no timeouts. A drop on something that is not Finder does nothing, and A keeps the list.

Because our daemon and the app look the same on the wire, we follow this shape exactly. Two
consequences:

- On the receiver, the only press we get is the one at the very end (step 4). It arrives at the
  drop position.
- On the sender, a drag never shows as a held button in the reports.

## 2. Wayland constraints (drag-wayland.md)

- **The sender can't see a drag directly.** A client sees a drag's data only when one of its
  surfaces is under the pointer (`wl_data_device.enter`/`offer`), and `ext_data_control` covers
  only the clipboard. So the daemon needs **its own surfaces**: `zwlr_layer_shell_v1` overlay
  surfaces with `wl_shm` buffers, plus `wl_seat` and `wl_data_device`. KWin and Hyprland both have
  them.
- **The barrier still fires during a drag** on both compositors. What happens next differs:
  - **KWin:**
    - The drag freezes on whatever surface is at the edge pixel.
    - The button release is eaten by the capture.
    - A surface mapped after activation never becomes the drag target.
    - So a **permanent 1 px transparent strip** at the exit edge must be the target. It reads
      `text/uri-list` mid-drag, which the protocol allows.
    - The local drag is still alive after the cursor returns. It ends with Esc, or probably with
      the next click (not verified).
  - **Hyprland:**
    - Mapping an overlay on `Activated` makes Hyprland send it the drag (`refocusPointer`).
    - The release during capture drops onto our overlay; we `finish`, and the local drag ends
      cleanly.
- **A receiver can only start a drag with a press on its own surface.** KWin enforces the
  implicit-grab serial; Hyprland does not check. The app's press comes only at the drop point
  (step 4).
- **The drop folder** can't be learned through `XdndDirectSave` on Wayland. Two mechanisms work:
  - **Move-only placeholders:** empty placeholder files in a staging folder on the home
    filesystem, offered as `text/uri-list` with only the MOVE action. We keep an fd on each. When
    the file manager moves one, `readlink(/proc/self/fd/N)` gives its exact new path. This works
    for Dolphin, Nautilus and Thunar on the same filesystem. Across filesystems the move becomes a
    copy, and we fall back.
  - **KDE's Ark D-Bus extract protocol** (`application/x-kde-ark-dndextract-*`): Dolphin and the
    Plasma desktop call us with the destination folder. Dolphin only; from memory, to verify.

## 3. Design

### 3.1 Sender (this PC has the files)

1. **Watching for drags.**
   - With `FileDrag=1` and crossing armed:
     - **KDE:** keep a 1 px transparent overlay strip on each barrier segment.
     - **Hyprland:** map a full-output transparent overlay on `Activated` and unmap it before
       `Release`.
   - The strip takes the pointer on that 1 px column. A click there does nothing, and the cursor
     shape is set to the default.
2. **A drag reaches it.** We get `enter` + `offer` with `text/uri-list`:
   - read the list (local `file://` paths only);
   - `accept` it with action COPY only, never MOVE;
   - keep the list as the **drag offer**, separate from `files send`.
3. **Crossing.** When the capture activates while a drag offer is fresh (entered within the last
   2 s, and the pointer is still on our surface), cross at once with **0x50 Drag = 1**. There is
   no edge resistance, as in the app.
4. **Forwarding.** As in the app, the reports carry **button 0** while the user holds the button.
   When the captured release comes, send left down, hold **150 ms** (to give the receiver's drop
   target time to accept; the app sends them back to back), then left up.
5. **The local drag.**
   - **Hyprland:** the release drops onto our overlay; we `finish` with COPY (the files are only
     read, never moved).
   - **KWin:** the drag stays frozen on our strip until the cursor returns. Then it ends on the
     next click (dropped on the strip, which we finish) or on Esc. We log a hint.
6. **The request.** A 0x42 drag=1 from the peer sends the drag offer as a file job. The list stays
   until the next drag, as in the app, but expires after 10 minutes (the app keeps it forever).

### 3.2 Receiver (the cursor comes here)

1. **0x50 Drag = 1** (with `FileDrag=1`): prepare the drop.
   - Map a transparent **full-output overlay** layer surface that takes the pointer.
   - Create the move-only **placeholders**: one per top-level item, named like it. The real names
     arrive later in the job, but the 0x50 carries none, so each placeholder starts with a generic
     name (`Incoming files`) and is renamed when the 0x44 arrives. See decision E3.
2. **The cursor moves** over the overlay with no button held (the sender's reports).
3. **The press** (the sender's "left down" at the release point) lands on our overlay:
   - `start_drag` with a source offering `text/uri-list` (the placeholder URI) and action MOVE;
   - at once, set an empty input region on the overlay, so the target underneath gets the drag;
   - the sender's "left up" (150 ms later) drops it.
4. **The drop.** The file manager moves the placeholder. Its fd shows the destination folder.
   - We send **0x42 drag=1**; the job writes into that folder (`files.Receiver`, all the usual
     safety rules), replacing the placeholder.
   - A cancelled drop (on nothing, Esc, a target that refuses), or a move across filesystems,
     falls back (3.3).
5. **Cleanup.** Unmap the overlay after the drop, on Esc, on a 0x50 from the peer, or after 30 s.
   Remove leftover placeholders.
   - Also unmap it on any local input (this PC's own mouse or keyboard) and on every way back; the
     overlay must never hold the local pointer (gate P3 r3 E-3).
   - At most one Drag=1 overlay per 2 s; more are ignored (E-3).

### 3.3 Fallback (a real drop whose folder can't be resolved)

Only after a real drop (dnd_drop_performed) whose destination can't be resolved (a move across
filesystems, a target that copies). A cancelled drag (Esc, a drop on nothing, a refusing target)
asks for nothing (gate P3 r3 E-2). Then ask for the files (0x42 drag=1) and save them into a new
0700 folder `<PasteDir>/<YYYYmmdd-HHMMSS>/` (the same base as `files paste` without DIR: default
`$XDG_DOWNLOAD_DIR/ugreen-link`, user decision G3-F4) under the automatic-paste caps and reserve (50 pastes, 20 GiB,
100 000 entries, 1 GiB and 5 % of the inodes free). This is the same safe path as AutoPasteDir: a
new folder, never an overwrite. Then show a desktop notification ("12 files from the other PC: Open folder").

### 3.4 Wire and gate

- **New shapes:**
  - 0x50 with [0x14] = 1 (`SendDpMouseCross` @0x173e9, gated as in the app by our `FileDrag`
    switch);
  - 0x42 with [0x10] = 1 (`SendDraggedPasteFileCmd` @0xab62).
- Both bytes are evidenced. Everything else is the existing file job.
- A received 0x42 drag=1 is answered only from the drag offer (never from `files send`), and only
  while one exists. The offer is answered **once**, only after we sent 0x50 Drag=1 for it, within
  60 s; it is cleared on our Release and on every way back. A drag that only touched the edge strip
  without crossing is never offered (gate P3 r3 E-1).

### 3.5 New code

- **`wayland_surface`:** `wl_compositor`, `wl_shm` (memfd), `zwlr_layer_shell_v1`, `wl_seat`
  pointer, `wl_data_device` drag source and target, `wp_cursor_shape`. It extends the existing
  pure-Zig client.
- **`dragdrop.zig`:** the sender and receiver state machines, as a pure module tested with fakes.
- **Placeholders:** created and watched in the staging folder
  (`$XDG_CACHE_HOME/ugreen-link/drop/<id>/`).
- **Session:** the 0x50 drag flag in and out, and the down → hold → up press at the release.

### 3.6 Unknowns to check on hardware first (a probe command before the full build)

1. KWin: EIS-capture versus DnD filter order. Does the drag freeze, or does it swallow the
   capture?
2. KWin: how the frozen drag ends after the cursor returns (click or Esc).
3. Hyprland: does the overlay mapped on `Activated` get `enter`/`offer`?
4. Both: does a press on our overlay plus `start_drag`, followed by the up 150 ms later, drop
   onto Dolphin or Nautilus underneath?
5. Do Dolphin and Nautilus **move** a MOVE-only placeholder, or copy it?
