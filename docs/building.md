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

Package (static x86_64-linux-musl binary, tests run during the build, udev rule included):

```sh
nix build                   # result/bin/ugreen-link, result/lib/udev/rules.d/70-ugreen-link.rules
```

## Release binary for another machine (CachyOS)

The release build is a static x86_64-linux-musl executable with no runtime dependencies,
so it runs on any x86_64 Linux:

```sh
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl -Dcpu=baseline
scp zig-out/bin/ugreen-link packaging/udev/70-ugreen-link.rules cachyos-laptop:
```

or copy `result/bin/ugreen-link` from `nix build`. On CachyOS, install the binary to
`~/.local/bin` (or `/usr/local/bin`) and the udev rule as described in [udev.md](udev.md).

Without Nix, download Zig 0.15.2 from <https://ziglang.org/download/> and run the same
`zig build` commands.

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
| `packaging/hwtest/phase2-hwtest.sh` | the phase 2 hardware test, one command per laptop ([hardware-test-phase2.md](hardware-test-phase2.md)) |
| `tests/golden_test.zig` | golden-vector tests over `tests/fixtures/*.hex` |
| `tests/fixtures/` | hex text extracted from the real-app capture, protocol.md and the device descriptors |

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
