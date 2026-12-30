# Roadmap

What comes after 0.2.3. The order inside each list is the planned order. Done in 0.2.1: V-5, V-6,
X-1, X-2. Done in 0.2.2: V-9, V-10, V-12, X-4, V-1, V-16. Done in 0.2.3: X-3
(CHANGELOG.md).

## 0.2.x: small upkeep (no behavior change)

| Item | What | Effort |
|---|---|---|
| Small | Name the JSON escape bytes in `ipc.jsonStringLen` and the KiB divisor in `cli.zig` and `daemon.zig`. | about 0.25 h |
| Test gap | The D03 daemon test does not pin the writer's `close_abort` flag (the partial file goes away without it). | about 0.5 h |

## 0.2.x: bug fixes

| Item | What | Effort |
|---|---|---|
| V-14 | `dbus.waitReady` measures its deadline on the wall clock; use the monotonic clock. | about 0.5 h |

## Later (a feature release)

- **Text wording pass:** small differences that showed up while cataloguing ("05e3:0627 is not
  open" with and without its reason, "no Data Link session" vs "the link is not Connected", a few
  app-copied texts in capitals); a visible change, so not in a 0.2.x upkeep release.
- **Structured JSON logs:** the event name in each JSON log line (a visible change).
- **`mouse forget-permission`:** a command that deletes the InputCapture restore token.
- **Split `daemon.zig`, `main.zig` and `cli.zig`** into smaller modules.
- **Optional:** an import-direction lint, time-unit names on `session.Timing`, fuzz tests for the
  parsers of peer and compositor input, `docs/architecture.md`, performance targets.
