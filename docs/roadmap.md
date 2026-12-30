# Roadmap

What comes after 0.2.0. The order inside each list is the planned order.

## 0.2.x: finish the guidelines work (no behavior change)

| Item | What | Effort |
|---|---|---|
| X-3 | Text catalog (`text.zig`): CLI output, usage, user-facing errors, the transfer end texts and the portal detail reasons move into one module, byte for byte. This is the last open hard rule (4.2). | about 10 h |
| V-9 | A `zig fmt --check` step in the build. Hand-aligned tables get `// zig fmt: off` / `on`, and the rule against whole-file `zig fmt` in AGENTS.md is replaced. | about 2 h |
| V-10 | No nested conditional expressions (about 10, plus 8 `switch` arms with `if … else`). | about 2 h |
| V-12, X-4 | One spelling ("canceled") and about 40 renames of names that are unclear without their old comments. | about 3 h |
| X-1 | Timing tests that hold under heavy machine load (some daemon file tests fail at load average 55 and above). | about 2.5 h |
| X-2 | Waits with a time limit in the long-loop tests, so a failing test stops at once instead of at the 600 s limit. | about 1.5 h |
| V-1 | The version in one place: `build.zig.zon`, read by the build; `flake.nix`, `daemon.version` and the version test derive from it. | about 1 h |
| V-16 | `meta.license` in `flake.nix` and the license in `build.zig.zon`. | about 0.25 h |
| Small | Name the JSON escape bytes in `ipc.jsonStringLen` and the KiB divisor in `cli.zig` and `daemon.zig`. | about 0.25 h |

## 0.2.x: bug fixes (visible)

| Item | What | Effort |
|---|---|---|
| V-5 | Errors that are swallowed today: a stdin read error in `clipboard send` sends a partial text; a failed config reload after `config set` is not reported; some replies and peer requests are dropped silently when memory runs out. | about 3 h |
| V-6 | A reply timeout in the CLI, so a stuck daemon cannot hang a command (`switch --wait` gets a longer one). | about 2 h |
| V-14 | `dbus.waitReady` measures its deadline on the wall clock; use the monotonic clock. | about 0.5 h |

## Later (a feature release)

- **Structured JSON logs:** the event name in each JSON log line (a visible change).
- **`mouse forget-permission`:** a command that deletes the InputCapture restore token.
- **Split `daemon.zig`, `main.zig` and `cli.zig`** into smaller modules.
- **Optional:** an import-direction lint, time-unit names on `session.Timing`, fuzz tests for the
  parsers of peer and compositor input, `docs/architecture.md`, performance targets.
