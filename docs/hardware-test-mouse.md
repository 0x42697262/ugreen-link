# Mouse crossing hardware test (M3)

Question this answers: does one keyboard and mouse drive both laptops through the CM691, with the
crossing built so far (edge → forward as HID reports → hotkey or escape back), and does local input
always come back?

Sections 1–4 (M3): **enable crossing on one laptop at a time** (the other one may run the daemon
with `MouseCrossing=0`). Section 5 (M4) enables it on both.
- The way back is **Right Shift + Right Alt** (`ReturnHotkey`; the app's Left Shift + Left Alt only
  with `AppReturnHotkey=1`), the compositor's escape, or
  `ugreen-link mouse disable` from another terminal or ssh.

Setup in the examples: the external KM is on NixOS (KDE), and CachyOS sits **to the right** of
NixOS. Adapt the arrangement if yours differs (`left` = this PC is left of the other one).

## 0. Build and copy (NixOS)

```sh
cd ugreen-link && nix build      # in your clone (git clone https://github.com/0x42697262/ugreen-link)
./result/bin/ugreen-link debug find            # expect "access: read/write (ok)"
mkdir -p ~/.local/share/applications
cp result/share/applications/io.github.ugreen_link.UgreenLink.desktop ~/.local/share/applications/
ssh cachyos mkdir -p ugreen-link-m3
scp result/bin/ugreen-link result/share/applications/io.github.ugreen_link.UgreenLink.desktop cachyos:ugreen-link-m3/
```

The desktop file gives the portal our app id (the KDE dialog then says "ugreen-link", and the
permission can be remembered). Without it, crossing still works; the dialog names the terminal.

## Ways back (read before T1)

While crossed, the compositor captures **every** input device of the PC you crossed from,
including its built-in keyboard and touchpad. A terminal on that PC is therefore not a way back.
In this order:
1. **Right Shift + Right Alt** (the return hotkey; needs a working daemon).
2. The compositor's escape: **Meta+Shift+Esc** on KDE (built in). On Hyprland only the bind from
   section 3 (check that it loaded).
3. From the **other** laptop's own keyboard (it is not captured):
   `ssh nixos pkill -TERM -f 'ugreen-link daemon'`, and if that does not help within 5 s,
   `ssh nixos pkill -KILL -f 'ugreen-link daemon'`. The capture ends when the daemon ends.
4. A key or button stuck on the other PC: press it again there, or restart the daemon you crossed
   from (it sends all keys and buttons up when it opens the bridge).

Before T1, check from CachyOS that `ssh nixos true` works without a password prompt.

If `ugreen-link mouse` stays `starting` for more than 30 s (no dialog, no answer from the portal),
run `ugreen-link mouse disable` and send the daemon log.

## 0b. Flat acceleration for the bridge mouse (once, on each receiving PC)

The compositors send accelerated motion, and the receiving PC accelerates the bridge mouse again
(docs/mouse-crossing.md 15.3). Set a flat profile for the device **590A01 USB Storage Mouse**:
- CachyOS (Hyprland 0.57, Lua config), then reload:
  ```lua
  hl.device({ name = "590a01-usb-storage-mouse", accel_profile = "flat", sensitivity = 0 })
  ```
- NixOS (KDE): System Settings → Mouse & Touchpad → Mouse → "590A01 USB Storage Mouse" →
  acceleration profile Flat, speed 0.

Then set `PointerScale` back to 1.0 (`ugreen-link config set PointerScale 1`) and judge the speed
again; fine-tune with `PointerScale` only if needed.

## 1. Start (NixOS, KDE)

The steps below read info and debug log lines (`mouse:` lines, `0x50`, `re-arming crossing`), so
every daemon in this test runs with `--log-level debug` (the default, warn, logs only problems).

Terminal 1 (built-in keyboard is fine):
```sh
./result/bin/ugreen-link arrangement left       # NixOS is left of CachyOS: exit edge = right
./result/bin/ugreen-link daemon --log-level debug --trace ~/m3.trace --trace-payloads 2>&1 | tee ~/m3-daemon.log| tee /tmp/m3-daemon.log
```
CachyOS: run its daemon as in phase 2 (`./ugreen-link daemon --log-level debug`), crossing off (default). Wait for
`link: Connected` in `ugreen-link status` on NixOS.

Terminal 2 on NixOS:
```sh
./result/bin/ugreen-link mouse enable
```
Expected: KDE shows **"Input Capture Requested"**. Allow it (tick "remember" if offered). Then
`./result/bin/ugreen-link mouse` shows `mouse crossing: armed (edge: right, backend: portal, ...)`.
If it shows `off (reason: ...)`, record the reason and the daemon log lines starting with `mouse:`.

## 2. Tests

Record for each: what happened, `ugreen-link mouse` afterwards, and anything odd (lag, stuck keys,
double characters, cursor jumps).

| # | Do | Expect |
|---|---|---|
| T1 | Move the cursor to the right edge of the NixOS screen and keep pushing a little (about 40 px). | The NixOS cursor disappears; KDE shows "Input Capture Started ... Press Meta+Shift+Esc to stop this"; the CachyOS cursor moves with your mouse. The daemon logs `mouse: activated N at (x, y)` and `mouse: forwarding to the other PC`. |
| T1b | While crossed, shake the mouse. | With KDE's "shake cursor" effect on, a big cursor may appear on NixOS: KWin moves its hidden pointer while captured (docs/mouse-crossing.md 15.2). Harmless; the cursor is put back on return. Turn the effect off if it bothers you. |
| T2 | On CachyOS (still crossed): open a text editor. Type letters, digits, Shift+letters, Enter, Backspace, arrows; Ctrl+A / Ctrl+C / Ctrl+V; hold a letter for 2 s. | Everything arrives once, in order. The held letter repeats on CachyOS (its own repeat rate). Right Ctrl and Right Alt work as modifiers. |
| T3 | Still crossed: left click, right click, drag-select text, middle click, wheel up/down, the NixOS **built-in touchpad** (move, tap, two-finger scroll). | All work on CachyOS. Back/forward side buttons do nothing (dropped on purpose). Touchpad scroll may feel coarse (15 px per wheel step; `PointerScale` / `ScrollStep` are configurable). |
| T4 | Press **Right Shift + Right Alt**. | The NixOS cursor reappears a pixel inside the right edge; the KDE notification closes; nothing is stuck on CachyOS (type on CachyOS's built-in keyboard to check: no Shift or Alt held). Log: `mouse: back on this PC (hotkey)`. Left Shift is not involved, so the switch's KM hotkey (Left Shift) cannot trigger. |
| T5 | Cross again, then press **Meta+Shift+Esc**. | Local input back at once. `ugreen-link mouse` → `off (... reason: escaped)`. Then `ugreen-link mouse enable` re-arms (no dialog if "remember" was ticked). |
| T6 | Speed: cross and move the mouse fast in circles for 5 s, then return. | Movement smooth enough to use? Note any lag. Afterwards: `grep -c 'cdb=f204020000000008' ~/m3.trace` and the time span of those lines (first and last timestamp) to get reports per second. |
| T7 | Device loss: cross, then press the switch's **hardware button** (the KM moves to CachyOS, the NixOS bridge re-enumerates). | NixOS input (built-in touchpad and keyboard) comes back at once. Log: `the session ended forwarding: DeviceLost`. After the reopen, `ugreen-link mouse` → `armed` again (or `idle` until the link is back). Press the button again to bring the KM back. |
| T8 | Crash: in terminal 2 type `sleep 20; pkill -9 -f 'ugreen-link daemon'` and press Enter. Cross within 20 s and **hold the letter `a`** in a CachyOS text field until the kill happens. | The moment the daemon dies, NixOS input comes back (KDE ends the capture). CachyOS may keep repeating `a` (nothing releases it). Restart the daemon (step 1): the first thing it sends is all keys up, so the repeat stops within about a second of the restart. Record how long it repeated. |
| T9 | Stop: cross, hold a mouse button down (drag), and from the other laptop run `ssh nixos 'ugreen-link stop'` (or `ssh nixos pkill -TERM -f 'ugreen-link daemon'`). | Local input back; the button is released on CachyOS before the daemon exits (the drag ends). |

## 3. Hyprland side (CachyOS), optional in M3

Run this only with crossing **off** on NixOS (`ugreen-link mouse disable` there).

1. Add an escape bind to `~/.config/hypr/hyprland.lua` and reload Hyprland:
   ```lua
   hl.bind("SUPER + SHIFT + Escape", hl.dsp.release_input_capture(), { allow_input_capture = true })
   ```
   **Check that it loaded:** `hyprctl binds | grep -B8 release_input_capture` must list it, and the
   `flags:` line shown must contain `allow_input_capture` (or `hyprctl -j binds | grep -B2
   release_input_capture` shows `"allow_input_capture": true`) and Hyprland must show no config error. If it is not listed,
   **do not cross**: without it Hyprland has no local escape. The way back from NixOS is then
   `ssh cachyos pkill -TERM -f 'ugreen-link daemon'` (then `-KILL`).
2. Copy the desktop file: `mkdir -p ~/.local/share/applications && cp ugreen-link-m3/io.github.ugreen_link.UgreenLink.desktop ~/.local/share/applications/`.
3. NixOS is left of CachyOS: `./ugreen-link arrangement right` (exit edge = left), then
   `./ugreen-link daemon --log-level debug 2>&1 | tee ~/m3-cachy.log` and, in another terminal,
   `./ugreen-link mouse enable`. Hyprland shows **no** dialog (unless `ecosystem:enforce_permissions`
   is on: then a Hyprland permission popup for the portal).
4. Push the CachyOS cursor (built-in touchpad, or the external KM if it is on CachyOS) past the
   **left** edge: the NixOS cursor should move. Type and click as in T2/T3, return with Right Shift +
   Right Alt, then test SUPER+SHIFT+Escape (expect `off (reason: escaped)`).
5. Record the log line `mouse: activated N at (x, y)`: if x and y are about 256 times the screen
   size, xdph reports positions in a raw fixed-point format (docs/mouse-crossing.md 3a.3); the
   daemon falls back to the middle of the edge, but we want to know.

## 4. What to send back

- `~/m3-daemon.log` (and `~/m3-cachy.log` from CachyOS), `~/m3.trace` (mode 0600). The daemon runs with
  `--trace-payloads` so that the keyboard reports in the trace show which keys were sent (needed to
  diagnose doubled, missing or stuck keys in T2 and T8; without the flag only the modifiers and the number
  of held keys are kept). The trace therefore contains your keystrokes as HID reports: delete it after
  review if you typed anything private. The table above filled in.
- `ugreen-link status --json` from NixOS after the tests.

## 5. M4: both ways (linked)

Prerequisites:
- sections 0, 0b and the Hyprland bind check of section 3 (CachyOS) done; both daemons running and
  `link: Connected` on both;
- `ugreen-link config get MouseCrossingUnlinked` prints `0` on **both** PCs (with 1 on a linked pair
  an input loop is possible);
- on NixOS the KDE permission is remembered (Allow with "without asking next time" ticked);
- ssh works **both ways** without a password: `ssh nixos true` from CachyOS and `ssh cachyos true`
  from NixOS;
- during a crossing do not change the arrangement, the clipboard mode or the monitors.

Ways back in this section: on the PC that captures, **Right Shift + Right Alt** or its escape
(KDE Meta+Shift+Esc; Hyprland SUPER+SHIFT+Escape from section 3); from the other PC:
`ssh nixos pkill -TERM -f 'ugreen-link daemon'` or `ssh cachyos pkill -TERM -f 'ugreen-link daemon'`.
After M2, CachyOS captures its **own** keyboard and touchpad: its way back is its hotkey, its escape,
or ssh from NixOS.

1. Arrangement, consistent on both PCs (the Master's wins at link-up, and the role follows the KM):
   NixOS `ugreen-link arrangement left`, CachyOS `./ugreen-link arrangement right`.
2. Enable crossing on **both**: `ugreen-link mouse enable` (NixOS: allow the KDE dialog;
   CachyOS: no dialog). `ugreen-link mouse` shows `armed` on both.

| # | Do | Expect |
|---|---|---|
| M1 | From NixOS, push past the right edge at about one third of the screen height. | The NixOS cursor disappears and your mouse moves the CachyOS cursor. CachyOS's cursor starts **where it was** (a PC that does not capture cannot place it); move it to CachyOS's left edge for M2. NixOS log: `forwarding`; `status --json` on NixOS: `cross_out` 1; on CachyOS: `cross_in` 1. |
| M2 | Move the cursor (now on CachyOS, driven from NixOS) back to CachyOS's left edge and push. | The cursor reappears on NixOS's **right** edge at about the same height; the KDE notification closes. CachyOS log: `forwarding`, NixOS log: `back on this PC (peer_took)`. Now CachyOS's built-in touchpad and keyboard move the NixOS cursor (expected: one cursor). |
| M2b | Hold Shift and drag something (left button down) on CachyOS while crossing back to NixOS, then release. | Check CachyOS: no Shift or button stays down there (if it does, press it once on CachyOS and record it). |
| M3 | With CachyOS's touchpad, move the NixOS cursor to NixOS's right edge and push. | The cursor goes to CachyOS's left edge; CachyOS's capture ends (its cursor visible again at the left edge, at the same height). |
| M4 | Type and click in both directions (as T2/T3); Right Shift + Right Alt on either side brings that side's cursor back. | Same as M3 tests. After a hotkey return both PCs are owners (each uses its own devices) until the next crossing. |
| M5 | While NixOS forwards, stop the CachyOS daemon from CachyOS's **own** keyboard (NixOS captures only its own devices): `./ugreen-link stop`. | The link drops (DpDisconnect); NixOS returns at once (`link_lost`), no stuck keys on CachyOS. |
| M6 | Cross from NixOS, then press the switch's hardware button. | As T7: NixOS input back at once; after the reopen both re-arm once linked again. |
| M7.0 | Crossing with **no** transfer, `HidPiggyback=1` (the default; the reports now ride on the GetState polls, gate P3 r12 G12-P1): cross from NixOS to CachyOS, type a sentence, hold a key for 2 s and release it, click, drag a window, scroll; then cross back. | Everything behaves as in M1–M4 (proven with type 2 only). The held key stops autorepeating at once on release. `status --json` on NixOS: `hid_piggyback` rises, `hid_piggyback_failed` 0 or near 0. Afterwards no key or button stays down on CachyOS. If anything misbehaves: `config set HidPiggyback 0` and repeat, to tell the two apart. |
| M7 | Mouse during a file transfer (`HidPiggyback=1`, the default): cross from NixOS, then from CachyOS's own keyboard start a 2 GB copy to NixOS (`files send` on CachyOS, `files paste` on NixOS), and move the cursor in circles on CachyOS **with NixOS's mouse** (the forwarded one; not CachyOS's own mouse) while it runs. Check during the copy that `ugreen-link mouse --json` on NixOS shows `counters.inputs` rising (input reaches the capture) and that the log has no "without any input from the compositor" line; then the same with the copy going from NixOS to CachyOS. | The cursor moves smoothly throughout, both ways (no ~100 ms steps). `ugreen-link status --json` on NixOS: `hid_piggyback` rises during the copy, `hid_piggyback_failed` stays 0 or small. In the trace, type 1 CDBs with byte 3 = `08` and the report in bytes 8..15 (`cdb=f2..0108...`). Afterwards no button or key stays down on CachyOS. Repeat with `config set HidPiggyback 0` for comparison (record how it feels). |

**Results so far:**
- M7, first run (60b5523): not valid. No input was forwarded during the copy; the cursor was moved
  with CachyOS's own mouse. The 256 reports that rode on GetState in a later crossing without a
  transfer all passed (partial M7.0).
- M7, re-run (NixOS e9c4bf4, CachyOS 60b5523): **PASSED**, CachyOS → NixOS direction. 2 GB at about
  50 MB/s, sha256 OK, cursor smooth. `counters.inputs` 188 → 13617, `hid_piggyback` +1966,
  `hid_piggyback_failed` 0, 1948 type-1 reads with byte 3 = `08`, all with CSW status 0
  (`captures/m7b-e9c4bf4/`).
- Still open: the NixOS → CachyOS direction (the forwarding PC sending, type 0 piggyback), and M7.0
  in full.

Record for each: what happened, `ugreen-link mouse` on both PCs, and the daemon log lines with
`mouse:` and `0x50`.

Known on KDE: if the NixOS cursor vanishes for a moment right after coming back, keep moving the
mouse for about half a second (or press Meta+Shift+Esc) and record any `capture_stuck` in the log.

## 6. M5: unlinked edge return and several screens

Unlinked edge return (CachyOS **without** its daemon; NixOS with the KM):
1. `ugreen-link config set MouseCrossingUnlinked 1` and `ugreen-link config set PeerScreen 1920x1080`
   (CachyOS's logical screen size; `hyprctl monitors` shows it) on NixOS. Keep
   `PeerPointerGain` at 1 for the first run. The flat profile on CachyOS (section 0b) keeps the
   tracking close; it is an estimate, corrected at both screen edges.
2. Cross from NixOS. Expected: the CachyOS cursor jumps to CachyOS's **left** edge first, then
   follows your mouse.
3. Move around on CachyOS, then push left past its left edge by about 40 px: the cursor comes back
   to NixOS (`last return: edge_return`). Record whether it came back at the right moment (too
   early or too late means the tracking drifted: try `PeerPointerGain`).
   If it does not come back: **Right Shift + Right Alt**.
4. Afterwards, back to the linked setup: `ugreen-link config set MouseCrossingUnlinked 0` and
   `ugreen-link config set PeerScreen off`.

Several screens (only if you have an external monitor on the PC you cross from): attach it on the
exit side, cross, come back with the hotkey and from the peer; the cursor must always reappear on a
screen, never in empty space.

Layout change (`no_barrier` re-arm, only if a layout without an edge on the exit side can be made,
e.g. by turning the only screen off and on, or by placing an external monitor so the compositor
refuses the barrier): make that layout. Expected: `ugreen-link mouse` → `off (... reason:
no_barrier)`, log `mouse: crossing comes back on by itself when a screen edge on the right side can
take a barrier again`. Restore the layout. Expected about 5 s later: log `mouse: re-arming crossing:
it was off (no_barrier) for N s; a usable edge came back`, no permission dialog, `ugreen-link mouse`
→ `armed`, and crossing works (T1). UNVERIFIED on hardware: tested only with the fake backend.
