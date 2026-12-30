# Documentation index

Start with the project [README](../README.md). Tags used in these docs: **OBSERVED**,
**INFERRED**, **UNKNOWN** and **UNVERIFIED**, with a source for each fact.

## Using ugreen-link

| File | What it is |
|---|---|
| [building.md](building.md) | Build with Nix or Zig, what the Nix package installs, the CachyOS install with `packaging/install.sh`, the test suite |
| [udev.md](udev.md) | The udev rule for access without root (NixOS and CachyOS), the optional group rule and what write access means |
| [setup-mouse.md](setup-mouse.md) | Mouse crossing setup guide: app id, flat acceleration, escape keys, arrangement, settings, troubleshooting |
| [cli-spec.md](cli-spec.md) | Command-line specification: every command, exit codes, the socket protocol, the config file (section 4) |
| [files.md](files.md) | File copy between the PCs: use, how it works, throttling, safety, differences from the app, limits |
| [clipboard.md](clipboard.md) | Clipboard sharing: text and images, privacy rules, limits |
| [flags.md](flags.md) | Every config key and risk flag, with defaults, owners and review dates |
| [known-issues.md](known-issues.md) | Known issues with causes, recoveries and what logs to keep |
| [roadmap.md](roadmap.md) | What comes after this release: the 0.2.x plan and later items |

## Design and safety

| File | What it is |
|---|---|
| [safety.md](safety.md) | Transport safety rules: the command allowlist, the gate, usb-storage re-attach, the trace, HID report rules |
| [mouse-crossing.md](mouse-crossing.md) | Mouse and keyboard crossing design: InputCapture portal, EIS, crossing protocol, KDE and Hyprland notes, implementation status |
| [protocol.md](protocol.md) | The Data Link protocol reference: vendor commands, packets, startup sequence, HID reports |

## How the code works

The *why* behind the code lives here (guidelines 4.1: the code carries no explanatory comments).
The docs name the code (`session.jobNotReady`); the code does not point to them.

| File | What it is |
|---|---|
| [daemon.md](daemon.md) | The daemon: poll loop, device lifecycle, usb-storage re-attach, control socket, auto-paste budget, logging and trace |
| [session.md](session.md) | The device session: state machine, polling, transmits and grants, link, peer streams, file jobs, pacing, HID, resets |
| [input-capture.md](input-capture.md) | The capture backend contract, the InputCapture portal backend and the libei client |
| [hover-guard.md](hover-guard.md) | The KWin hover guard: overlay, pointer lock, Release ordering, Wayland tables |
| [codecs.md](codecs.md) | The external formats: local time (TZif), PNG/DIB/BMP, the D-Bus client, the Wayland clipboard client |
| [lints.md](lints.md) | What each rule test enforces (comparisons, test sections, log events, texts, comments, env, bus) and why |

Fact tables (reverse-engineering facts and observed behavior, each with its source, its tag
(OBSERVED or INFERRED) and the code it affects): [facts/session.md](facts/session.md), [facts/files.md](facts/files.md),
[facts/daemon.md](facts/daemon.md), [facts/mouse.md](facts/mouse.md), [facts/wire.md](facts/wire.md).

## Hardware tests

| File | What it is |
|---|---|
| [hardware-test-phase2.md](hardware-test-phase2.md) | Phase 2 test: link, switch and HID injection, one script per laptop |
| [hardware-test-mouse.md](hardware-test-mouse.md) | Mouse crossing tests M3 to M7, with the results recorded so far |

## Design history and reverse engineering

These record how the protocol and the designs were worked out. They are not needed to use
ugreen-link.

| File | What it is |
|---|---|
| [reverse-engineering.md](reverse-engineering.md) | RE: how the protocol was recovered, step by step, so it can be redone and checked |
| [ui-inventory.md](ui-inventory.md) | RE: the macOS app's user-facing features, mapped to its code |
| [mouse-fw-notes.md](mouse-fw-notes.md) | RE: the app framework's mouse and keyboard crossing code |
| [clip-img-re.md](clip-img-re.md) | RE: the app's clipboard image formats |
| [files-re.md](files-re.md) | RE: the exact shapes of the app's file transfer packets |
| [kwin-hover-re.md](kwin-hover-re.md) | Design history: why KWin's hidden pointer hovers local windows during a capture (led to the hover guard) |
| [file-drag.md](file-drag.md) | Design history: file drag-and-drop across the edge (not planned) |
| [drag-re.md](drag-re.md) | Design history and RE: the app's drag-and-drop code (not planned) |
| [drag-wayland.md](drag-wayland.md) | Design history: drag-and-drop on KWin and Hyprland, research notes (not planned) |

## What is not in the repository

No UGREEN binaries, disassembly or USB captures are in this repository. They stay outside it
(reverse-engineering.md). The files in `tests/fixtures/*.hex` are small golden test vectors: the
protocol bytes (commands, packets, USB descriptors) extracted from one capture of the app, from
the protocol notes and from the bridge's descriptors. Each file's header names its source.
