# Lints

The repository rules that a test can check are checked by ordinary tests, so `zig build test`
fails when a rule is broken. The rules themselves are in `AGENTS.md`; this file says what each lint
enforces, how it reads the code, why, and what it skips.

## What build.zig hands the tests

- `lint_files` (`build.zig` `lintFiles`): the names of all `.zig` files in `src/`, sorted, as
  `@import("lint_files").src_files`. The lints embed each file with `@embedFile`, so a new file is
  covered without a change to any list. The same options carry the shipped udev rules
  (`udev_rule`, `udev_group_rule`), so a test in `device.zig` can pin what they grant.
- `flags_md` and `cli_spec_md`: `docs/flags.md` and `docs/cli-spec.md`, for the docs tests below.
- `-Dtest-filter=TEXT` runs only the unit tests whose names contain TEXT (for mutation checks).
  The golden-vector tests that read `tests/fixtures` and the executable's tests always run.

## Which files are linted

- `keys.linted_files`: every file of `src/` except `keys.lint_exclusions`. Each exclusion carries
  its reason; today only `bridge_sim.zig` (the bridge simulator: test-only code, not part of the
  program). A name in `lint_exclusions` that is not a file of `src/` does not compile.
- Production code is everything above a file's `const testing = std.testing;` line
  (`keys.test_section_start`) and outside the top-level `test` blocks (`keys.ProductionLines`). The
  comparison lint and the log-event lint read only production code: tests may compare literals and
  print freely.

## How the lints read code (`keys.Code`)

A lint does not match raw text: `keys.Code.init` turns a file's production lines into one string in
which comments are dropped, the text of every string literal is dropped (`""`; an `@import` path is
kept), a character literal reads as `0`, a multiline string line reads as `""`, and whitespace is
dropped except one space between two words. So a call reads the same however it is spaced or split
across lines, and a word inside a string or a comment is never a hit. `Code` also knows the function
around each line (`fnAt`), for the log-event lint's helper list.

## No string-literal comparisons (`keys.zig`)

Rule (guidelines 4.2): the code compares no string literals. A text that comes in is parsed into an
enum once, where it comes in (`keys.zig` for the command line, `config.Key` for the config file), or
the value it is compared with gets a name.

The test "no string-literal comparisons in any linted file" fails on:

- a call of a std comparison (`compare_calls`: `std.mem.eql`, `startsWith`, `endsWith`, the
  `indexOf` family, `order`, `count`, the `std.ascii` case-insensitive ones, ...) with a string
  literal among its direct arguments;
- such a comparison named without a call: an alias (`const eql = std.mem.eql;`) or a function
  pointer, which would hide the literal from the check;
- `std.mem` or `std.ascii` under another name (`const m = std.mem;`), for the same reason
  (`compare_modules`).

Exceptions go into `allowed_comparisons`, matched by file and whole trimmed line, each with a
reason that a name would not make clearer. The list is empty today. An entry whose line is gone
fails the test: a stale entry would hide nothing and mislead.

The test "the literal-comparison lint: what it catches and what it lets through" pins the lint's
own behavior with small samples.

## Test sections hold no production code (`keys.zig`)

Both lints skip test sections, so production code there would escape them. The test "no production
code uses a declaration of a test section" fails when production code of any file uses a top-level
declaration from below some file's `test_section_start` line, by any way of naming it: through the
file's import name, through the library root (`ugreen.file`), through an alias of either, or through
an inline `@import`.

## Every log line is an event (`events.zig`)

Rule (guidelines 4.2): every log line is an event of the catalog `events.Catalog`, with its level
and its text, so the levels and the wording of all lines are reviewed in one place. A call site
names the event; a level it picks (`logAt`) must be one of the event's levels, checked at compile
time (`events.Choice`), in every build.

The test "every log call of a linted file names an event, and every event is logged somewhere"
fails on:

- a log call (`event_calls`: `.log(`, `.logAt(`, `.logFail(`) whose first argument is not an event
  of the catalog, or with a string literal among its arguments (tuples included);
- a raw writer (`raw_writers`: `logLine`, `componentLog`, `logEvent`, the `log_fn` and `logger`
  callbacks) used outside the functions in `log_helpers` (each listed with its file and why);
- `std.log`: its lines are no events;
- an event that is never logged;
- a `log_helpers` entry that names no function of its file (a stale entry would allow nothing and
  mislead).

The catalog's own tests: every event has its own text, its levels are different from each other,
and every level a call site may pick maps back to one of the event's levels.

## No explanatory comments (`keys.zig`, guidelines 4.1)

- `keys.explanatoryComment` reads the production lines of **every** file of `src/` (the bridge
  simulator included) and fails on:
  - a plain `//` comment, full-line or trailing (outside string and character literals and
    multiline strings);
  - a `///` doc comment on a declaration without `pub` (`fn`, `const`, `var`, …), also when blank
    lines separate the two (Zig accepts that);
  - in any `///` block (on a `pub` declaration or a field):
    - a gate or review ID as a whole word (`reviewIdLen`): one or two capitals, digits, `-`, an
      optional capital and digits (`F-7`, `C2-5`, `G3-C1`, `FS-025`), or a gate round (`P3 r2`).
      Three capitals (`UTF-8`) and key names (`F12`) are no ID;
    - a vendor address (`address_marks`: `@0x`, `app:0x`);
    - a link to the docs (`docs/`, or `.md` as a whole word);
    - more than `max_doc_lines` (4) `///` lines on one declaration or field, blank lines not
      counted. No declaration needs more today, so there is no allowlist.
- Not checked: whether a `pub` doc says *what* (the contract) rather than *why*. That is left to
  review.
- Allowed: `//!` module docs, `///` on `pub` declarations and on fields, the license line
  (`// SPDX-License-Identifier: `) and the formatter switches (`// zig fmt: off` / `on`).
- Tests and the test section are not read: comments there are allowed.
- Where the *why* goes instead: the topic docs listed in [README.md](README.md) and the fact tables
  in [facts/](facts/) (`facts/session.md`, `facts/files.md`, `facts/daemon.md`, `facts/mouse.md`,
  `facts/wire.md`). Docs name the code (`session.jobNotReady`); the code does not point to docs.
- The lint's own tests ("the comment lint: …") pin each check with small samples, and samples that
  only look like a hit (`UTF-16LE`, `F1..F12`, `x86-64`, `.mdx`) must pass.

## No nested conditional expressions (`keys.zig`)

- `keys.nestedConditionals` parses each file of `src/` with `std.zig.Ast` (the simulator
  included) and reports, in production code, every conditional expression nested in another:
  - an `if … else` whose then or else branch is itself an `if … else` (also inside parentheses,
    and with a payload: `if (o) |v| (if (v == 0) a else b) else c`);
  - a `switch` prong whose value is an `if … else`.
- A conditional expression here is an `if` with an `else` whose then branch is not a block. So a
  braceless statement chain (`if (a) f() else if (b) g() else h();`) counts too; with braces it is
  a statement chain and passes. An `if` without `else` (`.x => if (y) g()`) passes.
- The fix: a labeled block with early `break :blk` lines, a `switch`, or a small function.
- Its own test pins what it catches and what it lets through, including test blocks and the test
  section (skipped).

## Text lives in text.zig (`keys.zig`, guidelines 4.2)

- `keys.textLiterals` parses each linted file with `std.zig.Ast` and reports every *text* in its
  production code: a string literal (or a multiline string line) that, with its `{…}`
  placeholders and escapes dropped, has a letter and a space. Such texts belong in `text.zig`
  (output, usage, errors, socket reply messages, texts handed to log events) or `events.zig`
  (log lines); both catalogs are not read.
- Not texts: JSON keys and the JSON shapes of the socket protocol (no space), names, file names,
  format-only strings (`"{s}: {s}\n"`), and the arguments of `@compileError`, `@panic` and
  `@import` (messages for the developer, paths).
- `keys.text_exceptions`: literals that read like text but are wire or file-format words (the
  D-Bus SASL words, the restore token file's header word), each with its reason.
- `keys.text_fakes`: test doubles that sit above their file's test section because other
  modules' tests use them (`FakeEis`, `FakeCompositor`, `TestCompositor`); their protocol-error
  texts are not the program's.
- `keys.text_pending`: files the lint skips while their texts move (empty since 0.2.3).
- Its own test pins what it catches (a plain text, a format text, multiline usage lines) and
  what it lets through (format-only strings, names, JSON shapes, `@import`, `@compileError`, the
  fakes, test blocks and the test section).

## Formatting (`build.zig`)

- `zig build test` depends on a `zig fmt --check` step over `build.zig`, `build.zig.zon`, `src/`
  and `tests/`, so `nix build` (doCheck) fails on an unformatted file too. `zig build fmt` formats
  the same paths.
- Tables aligned by hand (key and keymap tables, the synthetic USB descriptors, long `switch`
  prongs, a trace test table) sit between `// zig fmt: off` and `// zig fmt: on`; the comment lint
  allows these two lines.

## Other rule tests

- **Only `env.zig` reads the environment** (`env.zig`, guidelines 4.3): no other file of `src/`
  contains a way to read it (`env_access`: the getenv family, `environ` through any alias or an
  `@extern`, and the procfs copies `/proc/self/environ` and `/proc/PID/environ`). This lint scans
  the whole file text, comments and tests included. Tests build an `env.Env` literal instead.
- **Only `transport.zig` drives the bus** (`transport.zig`): no file but `transport.zig` and
  `usbfs.zig` contains a bulk transfer, a clear halt, a mass-storage reset, a raw ioctl, a
  `usbfs.Port` or a `.bus.` access. It also scans the whole file text. A list of files known today
  guards against an empty or stale file list.
- **Every socket command has an access policy** (`daemon.zig`, guidelines 4.6): the test lists
  every command with its gate; a new `daemon.Command` must be added there, and a closed gate
  refuses the command before it runs.
- **Every config key is documented** (`config.zig`, guidelines 4.5): every `config.Key` is in
  `docs/flags.md`; every flag row there has an owner and a review date (YYYY-MM-DD) at the start of
  its Review cell; every backticked CamelCase word in flags.md is a config key; and every key has a
  `KEY=` line in the example file of `docs/cli-spec.md` section 4.
