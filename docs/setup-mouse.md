# Mouse crossing: setup guide

One keyboard and mouse for two PCs through the UGREEN CM691: push the cursor past the screen edge
toward the other PC and your mouse, keyboard and touchpad drive that PC. Design and internals:
`docs/mouse-crossing.md`. Test steps: `docs/hardware-test-mouse.md`.

## 1. Per PC, once

1. **Binary and udev rule** as for the daemon (`docs/udev.md`).
2. **App id for the portal** (KDE names the app in its dialog and can remember the permission):
   ```sh
   mkdir -p ~/.local/share/applications
   cp share/applications/io.github.ugreen_link.UgreenLink.desktop ~/.local/share/applications/
   ```
   (the Nix package installs it in `share/applications/`).
3. **Flat acceleration for the bridge mouse.** Both compositors send already accelerated motion,
   and the receiving PC would accelerate the bridge mouse a second time. The device is called
   **590A01 USB Storage Mouse** (USB 05e3:0627).
   - KDE: System Settings → Mouse & Touchpad → Mouse → "590A01 USB Storage Mouse" → acceleration
     profile **Flat**, pointer speed 0. In a file: `~/.config/kcminputrc`, group
     `[Libinput][1507][1575][590A01 USB Storage Mouse]`, `PointerAccelerationProfile=1`,
     `PointerAcceleration=0`.
   - Hyprland 0.57 (Lua config, `~/.config/hypr/hyprland.lua`):
     ```lua
     hl.device({ name = "590a01-usb-storage-mouse", accel_profile = "flat", sensitivity = 0 })
     ```
   - Then keep `PointerScale=1.0`; change it only to fine-tune.
   - Needed on **both** PCs (each one receives the other's forwarded motion). Without it on
     NixOS, crossing from CachyOS makes the NixOS cursor too fast (M4 hardware test): every
     10 ms report carries the motion of 10 ms, and KDE's adaptive profile reads that as a fast
     hand movement and speeds it up again. System Settings applies the change at once.
   - The remote cursor updates 100 times a second (`MouseReportMs=10`, the app's pace), which
     looks less smooth than a local 1000 Hz mouse. `MouseReportMs=5` doubles it.
4. **An escape key that does not depend on ugreen-link.**
   - KDE: **Meta+Shift+Esc** is built in.
   - Hyprland has none by default. Add it, then check that `hyprctl binds | grep -B8
     release_input_capture` shows a `flags:` line with `allow_input_capture`:
     ```lua
     hl.bind("SUPER + SHIFT + Escape", hl.dsp.release_input_capture(), { allow_input_capture = true })
     ```
   - Other desktops: see the support table in `docs/mouse-crossing.md` 3a.2.
5. **KDE only, optional:** turn off "Shake Cursor" (Accessibility); KWin moves its hidden cursor
   while captured and the effect shows it (`docs/mouse-crossing.md` 15.2).

## 2. Arrangement

Say which side **this** PC is on (the app's "Monitor Arrangement", `BoundaryMode`), consistently on
both PCs: the cursor leaves at the opposite edge. Example:
NixOS on the left, CachyOS on the right:
```sh
ugreen-link arrangement left      # on NixOS  (exit edge: right)
ugreen-link arrangement right     # on CachyOS (exit edge: left)
```
While linked, the PC holding the KM imposes its arrangement (mirrored) on the other one.

## 3. Turn it on

```sh
ugreen-link mouse enable          # on each PC that should be able to send its input
ugreen-link mouse                 # armed (edge: right, backend: portal, ...)
```
KDE asks with "Input Capture Requested": press **Allow** and tick **"Allow the application to do
this without asking next time"**. Without the tick KDE asks again at every daemon start (and if
nobody answers, or the dialog is closed with Escape, crossing ends up `off (denied)`).
`ugreen-link mouse` shows `permission: this run only` in that case. Hyprland asks nothing (unless
`ecosystem:enforce_permissions` is on).

- **Linked** (both daemons Connected): enable on both PCs. The cursor goes over in both directions
  at the edges. While your cursor is on the other PC, that PC's own keyboard and touchpad also move
  it; it is one cursor.
- **Not linked** (the other PC runs no ugreen-link): set `MouseCrossingUnlinked=1` on this PC only.
  Coming back: the return hotkey, or, with `PeerScreen` set, pushing back over the other PC's edge.

## 4. Getting back

In this order:
1. **Right Shift + Right Alt** (`ReturnHotkey`; the app's Left Shift + Left Alt only with
   `AppReturnHotkey=1`, because Left Shift is the switch's KM hotkey).
2. Move the cursor back over the edge (linked; or unlinked with `PeerScreen`).
3. The compositor's escape (section 1.4). Crossing is then off for `RearmAfterEscapeS` (60 s
   after the escape, or 5 s after the bridge is reopened or relinked), then comes back by
   itself; `ugreen-link mouse enable` brings it back at once, `ugreen-link mouse disable` keeps it off.
4. From the other PC's own keyboard: `ssh <this-pc> pkill -TERM -f 'ugreen-link daemon'`. Whenever
   the daemon ends, the compositor gives the input back.
5. A key or button stuck on the other PC: press it again there, or restart this PC's daemon (it
   sends all keys and buttons up when it opens the bridge).

## 5. Settings (`[ugreen-link]` in the config, `ugreen-link config set KEY VALUE`)

| Key | Default | Meaning |
|---|---|---|
| `MouseCrossing` | 0 | crossing on (`mouse enable`) |
| `MouseCrossingUnlinked` | 0 | also cross into a PC without ugreen-link |
| `ReturnHotkey` | RSHIFT+RALT | return chord; `none` for none |
| `AppReturnHotkey` | 0 | also accept LSHIFT+LALT |
| `EdgeResistance` | 40 | pixels to push past the edge before crossing |
| `PointerScale` | 1.0 | multiplier on forwarded motion |
| `ScrollStep` | 15 | touchpad scroll pixels per wheel click |
| `IdleReleaseS` | 0 | return after this many idle seconds (0 = never) |
| `RearmAfterEscapeS` | 60 | after the compositor's escape, crossing comes back on by itself after this many seconds. 0 = never; 0 also turns off the automatic re-arm after `no_barrier` (a usable screen edge coming back) |
| `MouseReportMs` | 10 | one report to the other PC per this many ms while crossed (4..20); 10 is the app's pace (its poll interval); 5 gives a smoother remote cursor |
| `PeerScreen` | off | unlinked: the other PC's screen, e.g. `1920x1080` (edge return) |
| `PeerPointerGain` | 1.0 | unlinked: the other PC's pixels per forwarded pixel (1.0 with a flat profile) |

## 6. Troubleshooting

| `ugreen-link mouse` says | Meaning | Do |
|---|---|---|
| `off (reason: unavailable)` | no InputCapture portal on this desktop | see the support table |
| `off (reason: denied)` | Deny was pressed, or the dialog was closed (Escape, or it went unnoticed at a daemon start) | `ugreen-link mouse enable`, then Allow with "without asking next time" ticked |
| `permission: this run only` | allowed without "without asking next time" | allow once more with the box ticked (`ugreen-link mouse disable`, then `enable`) |
| `off (reason: escaped)` | the compositor's escape was used (the log line `capturing disabled (escape)` says why it was read as one) | wait for the re-arm (`RearmAfterEscapeS`, 60 s), or `ugreen-link mouse enable` |
| `off (reason: no_barrier)` | no screen edge on the configured side can take a barrier, or the compositor refused them (often right after a monitor was added, removed or rearranged) | nothing, if the layout comes back: crossing comes back by itself about 5 s after the screens change to a layout with an edge on that side (log: `re-arming crossing: it was off (no_barrier) ...; a usable edge came back`). Otherwise check `arrangement`; a changed arrangement re-arms too |
| `off (reason: capture_stuck)` | input kept arriving after a release | reopens by itself after 5 s; send the log |
| `last return: capture_lost` | a press reached the hover-guard overlay: the compositor had stopped capturing without telling us | nothing; the cursor is back; send the log if it repeats |
| `idle` | no device, or not linked and `MouseCrossingUnlinked=0` | check `ugreen-link status` |
| `starting` for more than 30 s | the portal does not answer | `ugreen-link mouse disable`, send the log |

"Send the log": the daemon logs only problems by default; the `mouse:` lines that explain a crossing
are info and debug. Run `ugreen-link config set LogLevel debug` (a running daemon applies it at once)
or start the daemon with `--log-level debug`, reproduce, and send that log.

The bridge missing on both PCs after a switch press (`device: 05e3:0627 not present`): press the
switch button twice more, or replug the switch; see docs/known-issues.md.
| last return `cross_failed` | the 0x50 could not be sent (link trouble) | check `ugreen-link status` |
