# Building

Toolchain: **Zig 0.15.2**, pinned through `flake.nix` (nixpkgs `zig_0_15`). No libc, no libusb:
the binary uses Linux syscalls and usbfs ioctls directly.

## With Nix (NixOS)

```sh
nix develop                 # shell with zig 0.15.2
zig build                   # debug build: zig-out/bin/ugreen-link
zig build test --summary all
zig build run -- debug find
```

Package (static x86_64-linux-musl binary, ReleaseSafe, tests run during the build):

```sh
nix build
```

`result/` then holds what `flake.nix` installs:

| Path in `result/` | What |
|---|---|
| `bin/ugreen-link` | the static binary |
| `lib/udev/rules.d/70-ugreen-link.rules` | the uaccess rule; picked up by `services.udev.packages` ([udev.md](udev.md)) |
| `share/applications/io.github.ugreen_link.UgreenLink.desktop` | the portal app id ([setup-mouse.md](setup-mouse.md) step 2; mouse-crossing.md D6) |
| `share/ugreen-link/udev/71-ugreen-link-group.rules` | the optional group rule, not installed as a rule |
| `share/ugreen-link/phase2-hwtest.sh` | the phase 2 hardware test |

On NixOS, install the rule through your system configuration (udev.md, "NixOS": option A or
B), then copy the desktop file to `~/.local/share/applications/` (setup-mouse.md step 2).

## Install on CachyOS (and other distributions)

The binary is a static x86_64-linux-musl executable with no runtime dependencies, so the one
built on NixOS runs on any x86_64 Linux. `packaging/install.sh` installs it with the same files
the Nix package ships.

1. Get the source over anonymous HTTPS and build with Zig 0.15.2 (from
   <https://ziglang.org/download/>):
   ```sh
   git clone https://github.com/0x42697262/ugreen-link && cd ugreen-link
   zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl -Dcpu=baseline
   ```
   Or use a binary built on NixOS (`nix build github:0x42697262/ugreen-link`, then copy
   `result/bin/ugreen-link` over), and pass its path to the script in step 2. If a release binary is
   published on the GitHub releases page later, download it and pass its path the same way.
2. In the clone, look at what the script would do, then run it:
   ```sh
   bash packaging/install.sh --dry-run      # prints the commands only
   bash packaging/install.sh                # default: ./zig-out/bin/ugreen-link
   bash packaging/install.sh /path/to/ugreen-link   # a binary built elsewhere
   ```

What it does (sudo only for the paths you cannot write; `PREFIX` defaults to `/usr/local`):

| File | Installed to |
|---|---|
| the binary | `$PREFIX/bin/ugreen-link` |
| `packaging/udev/70-ugreen-link.rules` | `/etc/udev/rules.d/70-ugreen-link.rules`, then `udevadm control --reload` and a trigger for 05e3:0627 |
| `packaging/desktop/io.github.ugreen_link.UgreenLink.desktop` | `$PREFIX/share/applications/` |
| `packaging/udev/71-ugreen-link-group.rules` | `$PREFIX/share/ugreen-link/udev/` (reference only; not activated) |

- Running it again replaces only what changed (`unchanged: ...` for the rest).
- `bash packaging/install.sh --uninstall` removes these files and reloads udev. Your config in
  `~/.config/ugreen-link` stays.
- `PREFIX=~/.local bash packaging/install.sh` installs the binary and the desktop file without
  sudo. The udev rule still needs sudo.
- The portal looks for the desktop file in `XDG_DATA_DIRS`. If that variable does not list
  `$PREFIX/share`, copy the file to `~/.local/share/applications/`.
- Then check access with `ugreen-link debug find` and start the daemon from a terminal in your
  desktop session, not from a TTY or SSH (known-issues.md, "Permission denied outside the active
  desktop session").

## Layout

| Path | Contents |
|---|---|
| `src/protocol.zig` | vendor CDB encoder (checksum), command allowlist and opt-in `Policy`, KM key table, INQUIRY/GetState decoding |
| `src/packet.zig` | Data Link packets: header, DpConnect / DpDisconnect / DpAlive builders, `checkOutbound` (the type-0 payload rule of the allowlist) |
| `src/gate.zig` | final gate on the exact CBW bytes and data-out slice before the wire |
| `src/config.zig` | `~/.config/ugreen-link/config.ini`: the app keys (BoundaryMode, ClipboardMode, FileMode, KmKey) and `[ugreen-link]` keys; line-preserving edits |
| `src/bot.zig` | Bulk-Only CBW/CSW encode/decode |
| `src/usbfs.zig` | usbfs ioctls behind a narrow interface-0-only `Port`; URB bulk transfers (never returned while in flight); `FakeSys` for tests |
| `src/device.zig` | sysfs lookup by 05e3:0627, descriptor parsing (endpoints are read, not hard-coded) |
| `src/transport.zig` | Bulk-Only state machine (stall, reset recovery), `Device` open/attach/close, panic re-attach, trace hook |
| `src/session.zig` | Data Link session: startup sequence, GetState polling, transmit request / grant / transmit, receive, DpConnect / DpAlive / DpDisconnect, link status, KmKey re-send (virtual-clock state machine) |
| `src/bridge_sim.zig` | bridge simulator (two host sides, firmware model) and the two-session test harness |
| `src/ipc.zig` | control socket path, listen / connect, error codes |
| `src/daemon.zig` | `ugreen-link daemon`: poll loop, device reopen after re-enumeration, JSON-lines requests, watch events, `--trace` |
| `src/cli.zig` | client commands: status, switch, hotkey, config, arrangement, watch, stop, version |
| `src/main.zig` | entry point, global options, `daemon` and `debug ...` commands, signals |
| `src/test_support.zig` | test builds only: the own-time clock (`ownNs`) and RAM folders of the real-time tests |
| `packaging/hwtest/phase2-hwtest.sh` | the phase 2 hardware test, one command per laptop ([hardware-test-phase2.md](hardware-test-phase2.md)) |
| `tests/golden_test.zig` | golden-vector tests over `tests/fixtures/*.hex` |
| `tests/fixtures/` | hex text extracted from the real-app capture, protocol.md and the device descriptors |

## The version

`.version` in `build.zig.zon` is the one place to set it. `build.zig` hands it to the code
(`@import("build_info").version`, as `daemon.version`), and `flake.nix` reads it from the same file
for the package version. The DpConnect pair that `version` prints comes from `packet.version_a`
and `version_b` (`daemon.protocol_version`).

## License

GPL-3.0-or-later: `LICENSE`, the SPDX line at the top of each source file, `.license` in
`build.zig.zon` (Zig 0.15 has no license field in its package schema; 0.15.2 accepts
the field (OBSERVED: `zig build` runs with it), so it is there for readers) and `meta.license` (`gpl3Plus`) in `flake.nix`.

## Tests

`zig build test` runs three test binaries: the library unit tests (`src/`), the CLI tests
(`src/main.zig`, `src/cli.zig`) and the golden-vector tests (`tests/`). None of them touches
hardware; the Bulk-Only error paths run against a scripted fake bus in `src/transport.zig`, and
the usbfs layer, driver detach/re-attach and the CLI run against a scripted kernel
(`usbfs.FakeSys`). The session and the daemon run against the bridge simulator
(`src/bridge_sim.zig`): two hosts link up, keep alive, time out, switch and re-enumerate under
a virtual clock, and the daemon tests talk to it over real unix sockets.
Safety rules and the non-app traffic are described in [safety.md](safety.md).

The fixtures are plain text, one vector per line: `<kind> <name> <hex bytes...>`. The capture
fixture lists every distinct F2 CDB the real app sent, the matching CBW/CSW bytes and payloads.
The pcapng itself stays outside the repository.

### Running the tests on a slow or busy machine

The suite must pass on an older, weaker CPU and while other work runs. It takes about 25 s here
(the slowest tests: the image fuzz and 4096 x 4096 PNG tests, 3 to 5 s of CPU each in a Debug
build; they check results, not time).

- Almost every test runs on a virtual clock (the bridge simulator, `TestRig`, an injected `now`):
  its timeouts, HID gaps and transfer rates are exact and do not depend on the machine.
- The tests with real threads (the file writer and reader threads, the forked daemons, a CLI call
  on a thread) keep the virtual clock to real time while a thread works (`RealRig`, `SendRig`: 1
  ms of virtual time per step and at least 1 ms of real time), so a thread that waits for a CPU
  does not look stuck to the virtual timers.
- Where such a test bounds a duration ("no daemon step takes 400 ms", "push never waits"), it
  measures the thread's own time (`test_support.ownNs`: wall time minus the time spent waiting
  for a CPU, from `/proc/thread-self/schedstat`), with its files in RAM (`/dev/shm`). The bounds
  are 25 to 1000 times what they measure on an idle machine.
- Every wait for a thread or a child is a hang guard of 3 to 30 s of real time, ten times or more
  what it takes idle; it only decides how soon a broken test fails.

Run it with low priority and two jobs, as the build machine's other work comes first:

```sh
nice -n 19 ionice -c3 zig build test -j2 --summary all
```
