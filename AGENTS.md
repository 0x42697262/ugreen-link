# AGENTS.md: ugreen-link

Repository rules for humans and agents. They override the owner's engineering guidelines (kept outside the repo) where
they differ; everything not covered here follows those guidelines.

## What this is

A Linux CLI and daemon for the UGREEN CM691 USB-C sharing switch (Genesys 05e3:0627 host bridge). It
reimplements the UGREEN "Data Link" app.

- Zig 0.15.2, no libc, no libusb, a static musl binary.
- License GPL-3.0. Name: ugreen-link.
- Distribution: the owner's two machines only (NixOS and CachyOS).

## Build and test

- Run `nix develop` in a git checkout only. Then use `zig build` and `zig build test --summary all`.
- `nix build` runs the full test suite (doCheck) and installs the udev rules.
- Before "done", `zig build test` and `nix build` must be green.
- `zig build test` first checks the formatting (`zig fmt --check` over `build.zig`,
  `build.zig.zon`, `src` and `tests`). `zig build fmt` formats them. Tables aligned by hand sit
  between `// zig fmt: off` and `// zig fmt: on`.
- Scratch copies and mutation runs:
  - Never run nix in a directory that is not a git checkout. Get `$ZIG` from the worktree once.
  - Wrap every test run in `timeout -k 10 600`, and kill leftover zig and test processes afterward.
  - Use `/var/tmp` for scratch, not `/tmp`.

## Hardware safety

- Only `transport.zig` drives the bus (enforced by a lint test). Every CDB passes `gate.zig`.
- No new wire shapes: every outbound shape goes through `packet.checkOutbound`,
  `protocol.checkAllowed` and `isAllowedHidReport`, and is documented in `docs/safety.md`.
- Device tests run only when the owner asks, on the named machine. Restore usb-storage afterward.
- Read `docs/safety.md` before touching transport, usbfs, gate or HID output.

## Layering

From the entry down:

1. Entry: `main.zig`, `cli.zig`, the daemon's socket handlers.
2. Services: `daemon`, `session`, `capture`, `files` jobs.
3. Pure rules: `protocol`, `packet`, `gate`, `keymap`, `config` parsing, `throttle`.
4. Adapters: `usbfs`, `transport`, `dbus`, `portal`, `eis`, `wayland_clip`, `hoverguard`, file I/O.

Pure modules take `now`, the settings and the environment as arguments. They never read the clock
or the environment themselves.

- The environment is read once, in `main`, into `env.Env`. Only `env.zig` calls getenv (enforced by
  a test).
- The config is loaded once per start or reload into `config.Config`. It is validated fail-fast:
  any problem stops the start or the reload (`docs/cli-spec.md` section 4).

## Code rules (from the guidelines, as applied here)

**In force now (v0.1):**

- **4.3 Config:** validated at start, fail fast. Every problem names the line, the key, the value
  and what is allowed (exit 12). Derived settings are resolved once.
- **4.4 Versions:** everything persisted or spoken to another process carries a version and is
  migrated on read (`src/constants.zig`):
  - `ConfigVersion` in `[ugreen-link]`;
  - the `ugreen-link-token N` header of the restore token file;
  - the `# ugreen-link trace N` header of the trace file;
  - `"socket_protocol"` in every socket reply.

  A newer version is refused, with the fix. The restore token file is the one exception: a newer or
  broken one is deleted and the deletion is logged, which is its fix (the portal asks for the
  permission again and saves a new token; `docs/mouse-crossing.md` section 3.1).
- **4.5 Flags:** risky or unfinished behavior sits behind a config flag, off by default unless the
  owner decided otherwise. Every config key is listed in `docs/flags.md` (enforced by a test). Each
  flag there has an owner and a review date.
- **4.6 Security:**
  - The control socket is owner-only, and both ends check `SO_PEERCRED`.
  - Every socket command has an access policy (`daemon.commandPolicy`, enforced by a test).
  - Peer file names are validated and written beneath the paste root only.
  - Clipboard contents, file contents, typed keys and the portal token are never logged. The trace
    redacts them unless `--trace-payloads` is given.
  - Only synthetic data in the repo (no real user names, hosts or paths).
- **Style:** no nested conditional expressions (enforced by a test in `keys.zig`); American
  English ("canceled").
- **4.2 numbers:** no inline magic numbers in logic: limits in `limits.zig`, durations in
  `timing.zig`, file modes in `paths.zig`, exit codes in `exit.zig`, input codes in `evdev.zig`,
  config defaults and ranges in `config.spec`; wire values as named tables in their codec or
  vendor module (D-1, E2). `limits.zig` and `timing.zig` hold only the application's own numbers:
  wire-format sizes stay in their protocol modules (`packet`, `protocol`) and config file sizes in
  `config`; tunable timings stay named fields of their settings (`session.Timing`,
  `capture.Config`), and unit conversions use `std.time` (`ms_per_s`, `ns_per_ms`, ...).
- **4.2 comparisons:** the code compares no string literals. Parse the text into an enum once
  (`keys.zig` for the command line) or name the value. A test in `keys.zig` enforces it for every
  file in `src/` except those in `keys.lint_exclusions`, each with its reason (today only
  `bridge_sim.zig`, the test-only simulator). The test also catches calls split across lines,
  aliases such as `const eql = std.mem.eql;`, and `std.mem` or `std.ascii` under another name.
  Its allowlist gives the reason for each exception.
- **Test sections:** production code sits above a file's `const testing = std.testing;` line.
  Tests and test helpers sit below it, and the lints skip them. A test in `keys.zig` fails when
  production code uses a declaration from below that line.
- **4.2 log lines:** every log line is an event in `events.zig`, with its level and its text. This
  covers every linted file, the hover guard included. A call site names the event
  (`self.log(.device_gone, .{})`), and a level it picks must be one of that event's levels,
  checked at compile time (`events.Choice`). A test in `events.zig` fails on:
  - a log call without an event, or with a string literal on any of its lines;
  - `logLine`, `logEvent` or a log callback used outside the helpers in `events.log_helpers`;
  - `std.log`;
  - an event that is never logged.

  The texts passed as `{s}` arguments of an event (the transfer end texts, the portal's detail
  reasons, `DisabledWhy.describe()`, the config problem texts) are in `text.zig` (4.2 texts).

- **4.2 texts:** every text of the program is in a catalog: log lines in `events.zig`, all
  others in `text.zig` (command-line output and usage, user-facing errors, socket reply
  messages, the texts handed to log events), one namespace per module (`text.cli`,
  `text.daemon`, ...). `text.zig` imports no other module. A test in `keys.zig` fails on a text
  literal (a letter and a space, placeholders aside) in the production code of any linted file
  outside the two catalogs. Its exceptions (wire and file-format words, the test doubles above a
  test section) each carry a reason (`docs/lints.md`).

- **4.1 comments:** production code carries no explanatory comments: no plain `//` (full-line or
  trailing) and no `///` on private declarations. `///` on `pub` declarations and fields says
  *what* (the contract, at most about 3 lines); `//!` says what the module is. The *why*, vendor
  addresses, observed behavior and gate or review IDs go to `docs/` (topic docs and
  `docs/facts/*.md`, indexed in `docs/README.md`). A test in `keys.zig` enforces, in the
  production code of every file of `src/`: no plain `//`, no `///` on a private declaration (also
  across blank lines), and in every `///` block no gate or review ID (`F-7`, `G3-C1`, `P3 r2`), no
  vendor address (`@0x`, `app:0x`), no link to the docs (`docs/`, `.md`) and at most 4 lines.
  Whether a doc says *what* rather than *why* is left to review (`docs/lints.md`).

**Still open:** none of the hard rules (4.1 and 4.2 are done, v0.2.0 to 0.2.3).

## Repo-specific exceptions to the guidelines

- **E1 Time:** user-facing timestamps, such as paste folder names, use LOCAL time (the owner's
  decision; `localtime.zig`). Log timestamps stay UTC.
- **E2 Wire-format tables:** named tables may stay as named tables in their modules, for:
  - the vendor protocol (CDB layouts, packet types, HID usages; in `protocol`, `packet`, `bot`,
    `gate`, `hidout`, `keymap`, `device`, `usbfs`);
  - standard external formats in their codec modules (user decision D-1): D-Bus (`dbus`), libei
    (`eis`), Wayland (`wayland_clip`, `hoverguard`), PNG/BMP (`image`), TZif (`localtime`) and
    Linux evdev codes.

  Golden test vectors (`tests/fixtures`, golden tests) may be literal. Inline literals in logic are
  still not allowed.
- **E3 Distribution:** the owner's two machines only. No CI or gradual rollout is required. License
  GPL-3.0, name ugreen-link.
- **macOS compatibility:**
  - The four top-level config keys keep the app's names and numeric values.
  - Unknown top-level keys are tolerated and kept.
  - Unknown keys inside `[ugreen-link]` are refused.

## Working rules

- One logical change per commit, with a plain imperative message and no trailers or attribution
  lines.
- Never rebase, amend, reset or force-push.
- Every new test is shown to fail without its code (a mutation or a temporary break).
- Bug fixes start with a failing test (bridge_sim or fakes). For a bug seen only on hardware, state
  the scenarios tried.
- Reverse-engineering artifacts (UGREEN binaries, disassembly, captures) stay outside the repo in
  `$RE` (`docs/reverse-engineering.md`).
- Mark unverified claims UNVERIFIED. Facts in the docs are tagged OBSERVED or INFERRED, with a
  source.

## Verification checklist

- **Behavior change on the device path:** the step in `docs/hardware-test-phase2.md` or
  `docs/hardware-test-mouse.md` that covers it, with the expected `status` and `watch` output.
- **Config key added:**
  - code: `config.Key`, `normalize`, `allowed`, `Key.default`;
  - docs: a row in `docs/flags.md` (enforced by a test) and `docs/cli-spec.md` section 4;
  - a `config.migrate` step if a default changes.
- **Socket command added:**
  - code: the `daemon.Command` enum and its `commandPolicy` entry, plus the policy test list;
  - docs: `docs/cli-spec.md`.
- **Persisted format changed:** bump its number in `src/constants.zig`, read the old version, and
  refuse a newer one with the fix.
