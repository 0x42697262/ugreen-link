# ugreen-link

ugreen-link is a Linux command-line tool and daemon for the UGREEN CM691 USB-C sharing switch
(the Genesys 05e3:0627 host bridge). It reimplements the UGREEN "Data Link" app, which exists
only for macOS and Windows, so two Linux PCs on the switch can share one keyboard and mouse, the
clipboard and files.

It is a static Zig binary (Zig 0.15.2, musl, no libc or libusb). It talks to the bridge through
usbfs and to the desktop through Wayland and xdg-desktop-portal. It is tested on the owner's two
laptops: NixOS with KDE Plasma 6 and CachyOS with Hyprland 0.57.

**ugreen-link is not affiliated with, endorsed by, or supported by UGREEN. UGREEN is a trademark
of its owner.** ugreen-link is an independent reimplementation, written for interoperability with
the switch. No UGREEN software is included in this repository or in the binary.

Version 0.1.0. Changes: [CHANGELOG.md](CHANGELOG.md).

## What works

- **Link and status:** the daemon owns the bridge, links up with the daemon on the other PC
  (`Connected`), and follows the bridge when it re-enumerates after every switch press.
  `ugreen-link status` and `ugreen-link watch` show the role, link, LEDs and transfers.
- **Mouse and keyboard crossing:** push the cursor past the screen edge and your mouse, keyboard
  and touchpad drive the other PC. Uses the xdg-desktop-portal InputCapture portal on KDE Plasma
  and Hyprland. Works both ways while linked. Comes back at the edge or with Right Shift + Right
  Alt. 6-key rollover. A hover guard on KDE. Crossing turns itself back on 60 s after the
  compositor's escape.
- **Clipboard sync:** text and images, both ways, through the Wayland clipboard
  (`ext_data_control_v1`). Items marked secret (`x-kde-passwordManagerHint`, set by KeePassXC
  and KDE apps) are never sent.
- **File copy:** `ugreen-link files send` on one PC and `ugreen-link files paste` on the other,
  or automatic paste into a folder (`files auto on`). Duplicate names follow the app's policy
  (ignore, overwrite, rename). Rate limit (50 MB/s by default) and idle disk priority, so the
  desktops stay smooth.
- **KM hotkey:** `ugreen-link hotkey set` sets the switch's keyboard hotkey (the app's six keys).
- **Ctrl+Alt+Delete from a Windows peer:** the request from the app's Windows build is typed into
  this PC. Off by default (`AllowPeerCtrlAltDel`).
- **Config:** the macOS app's config keys, plus a `[ugreen-link]` section, checked at start.

## What does not work, or is not planned

- **`ugreen-link switch` does not move the keyboard and mouse.** It sends the app's "Invoke
  Port-Switching" command, but on the tested CM691 the firmware ignores it, even with both PCs
  linked. The macOS app's own command did not switch either (captured in a VM). Use the button on
  the switch, or mouse crossing.
- **Not planned:** drag-and-drop of files across the screen edge, and a "send" entry in the file
  manager. The CLI is the file UI ([docs/file-drag.md](docs/file-drag.md)).
- **Not built:** an X11 clipboard backend (`ClipboardBackend=x11` is refused).
- **Not supported:** macOS and Windows. Use UGREEN's app there.
- **Other desktops:** mouse crossing needs the InputCapture portal. Only KDE Plasma and Hyprland
  are tested ([support table](docs/mouse-crossing.md#3a2-who-implements-the-inputcapture-portal-today)).
- A `ugreen-link cad` sender: no app build sends that packet, so its shape is not known.

## What's tested on hardware

From the test reports (outside the repository) and the docs they point to. Builds are git
commits. "Not yet tested" means the code passes its simulator tests only.

| Feature | Result | Build | Source |
|---|---|---|---|
| Link between the two PCs (`status`: `Connected` on both) | passed | 76a8a3f | phase 2 test (b), docs/hardware-test-phase2.md |
| `switch` while linked | command accepted, the KM does **not** move | 76a8a3f | phase 2 test (b), docs/mouse-crossing.md (intro) |
| Mouse and keyboard reports into the other PC, from either role, also without a daemon there | passed | 8b8f858 | phase2-fix1-report.md test (d), docs/mouse-crossing.md 1.1 |
| Crossing from NixOS (KDE) | works; findings fixed (return chord, flat acceleration) | 0120e7e | mouse-m3-fix1.md |
| Linked crossing both ways, NixOS (KDE) and CachyOS (Hyprland), edge and hotkey return | passed; the switch-press activation storm fixed | 7b4e6a2, d515856 | mouse-hyprland-fix.md, mouse-m4-hwfix.md |
| 6-key rollover (`KeyRollover=6`) | passed (game diagonals held) | 6f5106d or later | p3-6kro.md |
| KDE hover guard (`HoverGuard=1`) | passed on KWin 6.8.2 | 509216d | p3-hoverguard.md, docs/mouse-crossing.md 15.2b |
| Clipboard text and images, both ways | seen working in daemon logs during other tests; no formal test report | f6efa22 | p3b-clipboard.md, p3b-images.md (test steps) |
| File copy CachyOS to NixOS, 200 MB | passed, 36.8 MB/s | 509216d | p3-filetest-fix.md (re-test) |
| File copy CachyOS to NixOS, 2 GB at the 50 MB/s cap | passed, 47.4 MB/s, sha256 OK; a second run under memory pressure failed at 759 MB (fixed) | f6efa22 | p3-throttle.md, p3-fix10.md |
| 2 GB CachyOS to NixOS while NixOS forwards the mouse (reports ride on the reads) | passed, about 50 MB/s, cursor smooth | NixOS e9c4bf4, CachyOS 60b5523 | p3-hidstutter.md, p3-fix12.md, docs/hardware-test-mouse.md (M7) |
| File copy NixOS to CachyOS (also while crossed) | not yet tested on hardware | | docs/hardware-test-mouse.md (M7) |
| Crossing into a PC without ugreen-link, edge return (`PeerScreen`), several screens | not yet tested on hardware | | mouse-m5.md |
| Re-arm after the compositor's escape (KDE and Hyprland) | not yet tested on hardware | | p3-rearm.md |
| KM hotkey change, Ctrl+Alt+Delete from a Windows peer | not yet tested on hardware | | p3d-cad.md |

## Quick start

You need the switch connected to both PCs, and ugreen-link running on both.

The source is public at <https://github.com/0x42697262/ugreen-link> (anonymous HTTPS, no account
needed). Release binaries may be added to the GitHub releases later; until then, build it.

### NixOS

1. Build it (the build runs the tests), either straight from GitHub or in a clone:
   ```sh
   nix build github:0x42697262/ugreen-link          # no clone needed; result/ in the current folder
   # or
   git clone https://github.com/0x42697262/ugreen-link && cd ugreen-link && nix build
   ```
2. Install the udev rule through your system configuration with `services.udev.packages`, not
   `extraRules` ([docs/udev.md](docs/udev.md), "NixOS"). Then `sudo nixos-rebuild switch`.
3. Copy the portal app id file (needed for mouse crossing):
   ```sh
   mkdir -p ~/.local/share/applications
   cp result/share/applications/io.github.ugreen_link.UgreenLink.desktop ~/.local/share/applications/
   ```
4. Check access, then start the daemon from a terminal in your desktop session:
   ```sh
   ./result/bin/ugreen-link debug find     # access: read/write (ok)
   ./result/bin/ugreen-link daemon --wait  # stays in the foreground; logs to stderr
   ```
   It logs only problems (warn and error) by default. For a bug report, run it with
   `--log-level debug` (or `ugreen-link config set LogLevel debug`) to get every line.
5. In another terminal: `./result/bin/ugreen-link status`.

With the flake as a system input, `inputs.ugreen-link.url = "github:0x42697262/ugreen-link";`
(docs/udev.md, option B), `ugreen-link` is on your PATH and the udev rule is installed.

### CachyOS and other distributions

Clone over HTTPS, build with Zig 0.15.2 (<https://ziglang.org/download/>), and run the install
script. It installs the binary, the udev rule and the desktop file, and reloads udev:

```sh
git clone https://github.com/0x42697262/ugreen-link && cd ugreen-link
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl -Dcpu=baseline
bash packaging/install.sh --dry-run      # prints the commands only
bash packaging/install.sh                # installs ./zig-out/bin/ugreen-link
ugreen-link debug find && ugreen-link daemon --wait
```

The binary is static (musl), so one built on NixOS (`nix build`) also runs here: pass its path to
the script (`bash packaging/install.sh /path/to/ugreen-link`), from a clone for the packaging files.

`--dry-run` shows the commands first, `--uninstall` removes everything. Details, and building with
zig on CachyOS: [docs/building.md](docs/building.md), "Install on CachyOS".

### First commands

```sh
ugreen-link status                      # role, link (Connected), transfer, mouse
ugreen-link arrangement left            # this PC is on the left: cross at its right edge
ugreen-link mouse enable                # on each PC; KDE asks once (tick "without asking next time")
ugreen-link files send ~/notes.txt      # on one PC
ugreen-link files paste                 # on the other: into a new folder under Downloads/ugreen-link
ugreen-link clipboard                   # clipboard sync state
ugreen-link stop                        # stop the daemon cleanly
```

Before the first crossing, read [docs/setup-mouse.md](docs/setup-mouse.md): flat acceleration
for the bridge mouse on both PCs, the escape key, and the arrangement.

## Configuration

The config file is `~/.config/ugreen-link/config.ini`. The macOS app's four keys sit at the top
level with the app's numeric values, so a file from macOS works. Everything else is in a
`[ugreen-link]` section.

- `ugreen-link config` lists all values, `config get KEY` shows one, and `config set KEY VALUE`
  writes it. A running daemon applies a change at once.
- The file is checked at start, fail fast. Any problem (a bad value, an unknown key inside
  `[ugreen-link]`, an unknown section) stops the daemon with exit code 12. Every problem is
  printed with its line, key, value and what is allowed.
- `ConfigVersion=1` is written by the first `config set`. A newer version is refused, with the
  fix.

Full reference: [docs/cli-spec.md](docs/cli-spec.md) section 4, flags and review dates:
[docs/flags.md](docs/flags.md).

| Key | Default | Meaning |
|---|---|---|
| `BoundaryMode` | 0 (left) | top level: this PC's side: left, right, top, down (left = cross at the right edge) |
| `ClipboardMode` | 1 (on) | top level: share the clipboard |
| `FileMode` | 1 (overwrite) | top level: existing files on paste: ignore, overwrite, rename |
| `KmKey` | 1 (L_SHIFT) | top level: the switch's KM hotkey |
| `ConfigVersion` | 1 | file format version (managed by ugreen-link) |
| `AllowExtendedKmKeys` | 0 | allow all 27 firmware KM hotkeys, not only the app's 6 |
| `AllowSocketHid` | 0 | allow the socket's `hid` command (types on the other PC) |
| `AllowPeerCtrlAltDel` | 0 | type Ctrl+Alt+Delete here when the other PC asks for it |
| `ClipboardBackend` | auto | auto, wayland or none (no X11 backend) |
| `AutoPasteDir` | empty | folder for automatic pastes (`files auto on`) |
| `PasteDir` | empty | base folder for `files paste` without a folder; empty = `$XDG_DOWNLOAD_DIR/ugreen-link` |
| `AllowVolatilePasteDir` | 0 | allow a PasteDir in RAM (/tmp, /run, /dev/shm) |
| `MouseCrossing` | 0 | mouse crossing on (`mouse enable` sets it) |
| `MouseCrossingUnlinked` | 0 | also cross into a PC without ugreen-link |
| `ReturnHotkey` | RSHIFT+RALT | the chord that brings input back; none = no chord |
| `AppReturnHotkey` | 0 | also accept the app's LSHIFT+LALT |
| `EdgeResistance` | 40 | pixels to push past the edge before crossing (0..2000) |
| `PointerScale` | 1.0 | multiplier on forwarded motion (0.10..10.00) |
| `ScrollStep` | 15 | touchpad scroll pixels per wheel click (1..1000) |
| `IdleReleaseS` | 0 | return after this many idle seconds (0 = never) |
| `RearmAfterEscapeS` | 60 | crossing comes back this many seconds after the compositor's escape (0 = never) |
| `MouseReportMs` | 10 | one report to the other PC per this many ms while crossed (4..20) |
| `KeyRollover` | 6 | keys held per keyboard report: 6, or 1 (the app) |
| `HoverGuard` | 1 | KDE only: lock the hidden pointer while on the other PC |
| `HidPiggyback` | 1 | while crossed, reports ride in the next transfer or poll command, as the app does |
| `ReceiverPacing` | 1 | pace received file jobs as the app does (needed by the rate limit) |
| `FileIoPriority` | idle | disk priority of file jobs: idle, low, normal |
| `FileRateLimit` | 50 | file jobs at most this many MB/s (0 = unlimited; 10..10000) |
| `PeerScreen` | off | unlinked edge return: the other PC's screen, for example 1920x1080 |
| `PeerPointerGain` | 1.0 | unlinked edge return: the other PC's pixels per forwarded pixel |
| `LogLevel` | warn | daemon log lines on stderr: error, warn, info, debug (`daemon --log-level` overrides it) |

## Known issues

All of them, with causes and logs: [docs/known-issues.md](docs/known-issues.md).

1. **The bridge can vanish after a fast double press of the switch button**, on both PCs. Press
   the button twice more, or unplug and replug the switch. The daemons reconnect by themselves.
2. **Restarting the CachyOS-side daemon can wedge the bridge** until it is replugged. Restart one
   PC at a time, never during a file transfer, and wait until `ugreen-link status` on the first
   PC shows the link settled (give the stopped side 10 s). If `status` says the bridge does not
   answer, unplug its cable for 5 s. See "Bridge does not answer" in known-issues.md.
3. **KDE asks for input capture again at every start** unless you tick "Allow the application to
   do this without asking next time" in the "Input Capture Requested" dialog
   ([docs/setup-mouse.md](docs/setup-mouse.md) section 3).
4. **Hyprland has no escape key for input capture by default.** Add the `release_input_capture`
   bind from [docs/setup-mouse.md](docs/setup-mouse.md) section 1, step 4.
5. **Permission denied from a TTY or SSH (seen on CachyOS).** The udev `uaccess` rule gives access
   only to the user of the active desktop session on the seat. Start the daemon from a terminal in
   that session, or install the optional group rule ([docs/udev.md](docs/udev.md); read its
   warning).
6. **A second compositor on another TTY can take over your portal services**, and mouse crossing
   and the clipboard break in the first session. Log out of the second session, then log in again
   or restart the portal services and the daemon (known-issues.md; the cause is not confirmed).

## Safety notes

Details: [docs/safety.md](docs/safety.md).

- **Only the app's commands reach the bridge.** Every command passes an allowlist and a final
  gate on the exact bytes before it goes out. Only the command shapes the UGREEN app sends are
  allowed, and every one is documented.
- **usb-storage is given back.** The daemon detaches usb-storage from interface 0 only (the
  bridge's control interface) and re-attaches it on exit, also on errors and signals. Interface 1,
  the keyboard and mouse that reach this PC, is never touched.
- **Ways back while crossed:** Right Shift + Right Alt, moving back over the edge, the
  compositor's escape (KDE Meta+Shift+Esc, Hyprland your bind), or stopping the daemon (over SSH
  from the other PC). Whenever the daemon ends, the compositor gives the input back.
- **File transfers are confined.** Received files go only beneath the folder you paste into.
  Unsafe names cancel the job, symlinks are never followed, and a file appears only when complete.
  The other PC cannot push files without your paste. Automatic pastes have budgets (count, size,
  free space).
- **No user data in logs or traces.** Clipboard contents, file contents and typed keys are never
  logged. `daemon --trace FILE` redacts them unless you add `--trace-payloads`.
- **Write access to the bridge is a keyboard on the other PC.** Keep the default udev rule
  (active session only) unless you need the group rule.

## Building and testing

```sh
nix develop                     # in a git checkout: Zig 0.15.2
zig build test --summary all    # unit, CLI and golden tests; no hardware needed
nix build                       # the static package; runs the tests
```

More: [docs/building.md](docs/building.md). The hardware tests are in
[docs/hardware-test-phase2.md](docs/hardware-test-phase2.md) and
[docs/hardware-test-mouse.md](docs/hardware-test-mouse.md).

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).

## Documentation

The index of everything in `docs/`: [docs/README.md](docs/README.md). Start with
[docs/cli-spec.md](docs/cli-spec.md) (commands), [docs/setup-mouse.md](docs/setup-mouse.md)
(mouse crossing), [docs/files.md](docs/files.md) (file copy) and
[docs/clipboard.md](docs/clipboard.md).
