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
| `src/protocol.zig` | vendor CDB encoder (checksum), command allowlist, KM key table, INQUIRY/GetState decoding |
| `src/bot.zig` | Bulk-Only CBW/CSW encode/decode |
| `src/usbfs.zig` | usbfs ioctl bindings; bulk transfers as URBs (a STALL keeps the received byte count) |
| `src/device.zig` | sysfs lookup by 05e3:0627, descriptor parsing (endpoints are read, not hard-coded) |
| `src/transport.zig` | Bulk-Only state machine (stall, reset recovery), `Device` open/close |
| `src/main.zig` | `ugreen-link debug ...` CLI |
| `tests/golden_test.zig` | golden-vector tests over `tests/fixtures/*.hex` |
| `tests/fixtures/` | hex text extracted from the real-app capture, protocol.md and the device descriptors |

## Tests

`zig build test` runs three test binaries: the library unit tests (`src/`), the CLI tests
(`src/main.zig`) and the golden-vector tests (`tests/`). None of them touches hardware; the
Bulk-Only error paths run against a scripted fake bus in `src/transport.zig`.

The fixtures are plain text, one vector per line: `<kind> <name> <hex bytes...>`. The capture
fixture lists every distinct F2 CDB the real app sent, the matching CBW/CSW bytes and payloads.
The pcapng itself stays outside the repository.
