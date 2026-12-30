# ugreen-link command-line specification

`ugreen-link` is a Linux replacement for the UGREEN Data Link app (macOS v1.0.001, framework 1.03) for
the UGREEN CM691 USB-C Sharing Switch (Genesys host bridge 05e3:0627). It mirrors the app's
user-facing features (see `docs/ui-inventory.md`) as commands. Protocol details: `docs/protocol.md`.

Status: phases 1 and 2 are implemented (see "Phase 2 implementation notes" at the end for
where the phase-2 code differs from this text). Each command names the build phase that
delivers it:

| Phase | Delivers |
|---|---|
| 1 transport | usbfs Bulk-Only transport, command allowlist, `debug …` commands (direct device access) |
| 2 session / link | `daemon`, unix socket, startup sequence, GetState polling, DpConnect / alive / disconnect, `status`, `switch`, `hotkey`, `config`, `watch`, `version`, `stop` |
| 3 clipboard / file / CAD | `clipboard …`, `files …`, `cad` |
| 3b mouse crossing | `arrangement` effect, `mouse …`, keyboard/mouse forwarding, boundary |

## 1. Architecture (decided)

- One process, `ugreen-link daemon`, owns the USB device (interface 0 only) and runs the session:
  GetState polling, DpConnect / alive, packet receive, clipboard and file transfer, mouse crossing.
- Every other command is a thin client that sends one request over a unix socket and prints the reply.
- Config: `~/.config/ugreen-link/config.ini` (`$XDG_CONFIG_HOME` honored). Keys use the app's ini key
  names and numeric values where the app has them, so the values mean the same as in
  `~/Library/Application Support/USB-C Sharing Switch.ini` on macOS.
- Mouse crossing is in scope but built last (phase 3b).
- Environment: read once at start into a typed `Env` (`src/env.zig`) and passed down; the paths
  derived from it (config file, socket, restore token, caches) are computed in `src/paths.zig`.
  The variables and their meaning are the ones listed in this spec.

### Socket

- Path: `$XDG_RUNTIME_DIR/ugreen-link/control.sock`; fallback `/tmp/ugreen-link-$UID/control.sock`.
  Directory mode 0700, socket mode 0600. Override with `--socket PATH` or `UGREEN_LINK_SOCKET`.
  The directory is opened without following a symlink. A missing directory is created 0700; an
  existing one must already be owned by the user and private (it is never chmod-ed, so
  `--socket ~/x.sock` is refused when $HOME is not 0700). Binding goes through the directory fd
  under umask 077; an existing non-socket at the path is never removed.
  Clients check the peer with `SO_PEERCRED` and refuse a socket served by another user (with
  `XDG_RUNTIME_DIR` unset the path is in /tmp, where someone else could listen first).
  The daemon checks every client the same way on accept and closes a connection from another user
  (or of unknown uid) without a reply, logging the first one.
- Access policy (`daemon.commandPolicy`; deny by default, guidelines 4.6): every command needs a
  client running as the daemon's user. Gated: `hid` needs `AllowSocketHid=1` (refused before it
  runs). Read-only: `status`, `version`, `hotkey_get`, `watch`. Changing state: `switch`,
  `hotkey_set`, `mouse`, `clipboard`, `files`, `config_reload`, `stop`, `hid`. A new command is
  added to that table and to its test, or it does not build.
- Wire format: one JSON object per line (UTF-8, `\n`-terminated), request then reply:
  `{"id":1,"cmd":"switch","args":{}}` → `{"id":1,"ok":true,"result":{…}}` or
  `{"id":1,"ok":false,"error":{"code":"not_linked","message":"…"}}`.
  `watch` keeps the connection open and streams events, one JSON object per line.
  A reply or an event the daemon cannot build or queue for lack of memory is not dropped
  silently (since 0.2.1): the daemon logs `control socket: out of memory; a reply or an event for
  a client was dropped and that client is closed` (error) and closes that connection, so the
  client sees the end of the connection instead of waiting.
- A connection the daemon closes without a reply, a reply that is not valid JSON, or a failed
  send or read is an error line on stderr and exit 1 (since 0.2.1; before, exit 1 without a
  line): `error: the daemon closed the connection without a reply (its log may say why)`,
  `error: the daemon's reply is not valid (ERROR)`, `error: cannot send the request to the
  daemon (ERROR)`, `error: cannot read the daemon's reply (ERROR)`.
- Versioned (guidelines 4.4): every reply ends with `"socket_protocol":1`
  (`constants.socket_protocol`). Only replies carry it: `watch`'s first line (its reply) does, the
  event lines that follow on that connection do not. Within one number, changes are additive only (new fields, new
  commands). The CLI checks the number on every reply; another number, or none (a daemon from
  before versioning), is an error: "run `ugreen-link stop`, then start the daemon again" (exit 1).
- The `--json` output of every client command is the `result` object (or the `error` object) of
  that reply, so scripts see the same shape either way.
- Reply timeout (since 0.2.1): a client command waits at most `timing.cli_reply_ms` (30 s) for
  the daemon to take its connection, to take its request, and to send each read of its reply.
  Then it prints `error: the daemon did not answer within 30 s; it may be stuck: see
  docs/known-issues.md "The daemon does not answer"` and exits 13 (`no_reply`; with `--json`:
  `{"ok":false,"error":{"code":"no_reply","message":"the daemon did not answer in time"}}`).
  30 s leaves a margin over the slowest normal reply: the daemon answers between two bridge
  commands, and a failing vendor command can hold it for its 6 s bulk timeout plus a 5 s
  Bulk-Only reset; a pending `switch` or `hotkey set` waits up to 4 s for its grant. Commands that
  wait on purpose keep their own limits: `switch --wait N` waits 30 s plus N; `files send` waits
  `timing.cli_files_send_reply_ms` (10 min), because the daemon walks its paths (a statx per
  entry, up to 1,000,000 entries) before it replies, and a large tree on a slow disk or a network
  mount can take minutes; `files ... --wait` asks every 0.5 s and each ask has the 30 s limit;
  `watch` waits 30 s for its first line (the reply) only and then streams without a limit.
  `config set`, `version` and `hotkey` (without arguments) check for a daemon with the same
  limit. Before 0.2.1 a stuck daemon kept the command waiting forever.

## 2. Global syntax

```
ugreen-link [GLOBAL OPTIONS] <command> [ARGS]
```

| Option | Meaning |
|---|---|
| `--json` | Machine-readable output: one JSON object on stdout (streams: one per line) |
| `--socket PATH` | Control socket path (see above) |
| `--config PATH` | Config file (daemon and `config` command) |
| `-q, --quiet` | Print nothing on success; errors still go to stderr |
| `-v, --verbose` | More detail (repeatable) |
| `-h, --help`, `--version` | Help / program version |

Human output goes to stdout; diagnostics and errors to stderr. With `--json`, errors are also printed
as `{"ok":false,"error":{…}}` on stdout so scripts need one parser.

### Exit codes (all commands)

| Code | Name | Meaning |
|---|---|---|
| 0 | ok | Success |
| 1 | error | Unspecified failure (message on stderr) |
| 2 | usage | Bad command line or bad value (for example an unknown key name) |
| 3 | no_daemon | Socket missing or connection refused: the daemon is not running |
| 4 | no_device | 05e3:0627 not present (unplugged, or this PC is between re-enumerations) |
| 5 | permission | Cannot open the device (udev rule missing; see `docs/udev.md`) |
| 6 | not_linked | Command needs a Data Link session with the peer and there is none |
| 7 | busy | Device owned by another process, or a transfer is already running |
| 8 | timeout | Device or peer did not answer in time |
| 9 | refused | The transport allowlist rejected a command (should never happen from normal commands) |
| 10 | canceled | A transfer was canceled (by this side or the peer) |
| 11 | mismatch | Device reports MisMatch (INQUIRY check or peer version check failed) |
| 12 | config | The config file cannot be used (written by a newer ugreen-link, or invalid); every problem is on stderr |
| 13 | no_reply | The daemon took no connection or request, or sent no reply, within 30 s (`files send`: 10 min; section 1, "Reply timeout"); it may be stuck |

### Value names (from the app's UI strings)

| Setting | Ini key | Values (CLI name = ini number) | App label |
|---|---|---|---|
| Monitor arrangement | `BoundaryMode` | `left`=0, `right`=1, `top`=2, `down`=3 | Monitor Arrangement: Left Side / Right Side / Top Side / Down Side |
| Clipboard sharing | `ClipboardMode` | `off`=0, `on`=1 | Share Clipboard (checkmark) |
| Duplicate file names | `FileMode` | `ignore`=0, `overwrite`=1, `rename`=2 | Duplicate Filename Policy: Always Ignore / Always Overwrite / Always Rename |
| KM switching hotkey | `KmKey` | `L_CTRL`=0, `L_SHIFT`=1, `L_ALT`=2, `R_CTRL`=4, `R_SHIFT`=5, `R_ALT`=6 | Advanced Setting → HW Switching Key → "KM Function Keys:" |

Names are case-insensitive on input (`l_shift`, `L_SHIFT`, `left`, `Left`). Output always uses the
spelling in this table. Defaults are the app's: `BoundaryMode=0`, `ClipboardMode=1`, `FileMode=1`,
`KmKey=1` (L_SHIFT).

## 3. Commands

### 3.1 `daemon` (phase 2; phase 1 has `debug` instead)

```
ugreen-link daemon [--foreground] [--device BUS:DEV|auto] [--no-reattach] [--wait]
                   [--trace FILE [--trace-payloads]] [--log-level error|warn|info|debug]
```

Owns the device and runs the session. Maps to the whole app lifetime:
`applicationDidFinishLaunching` → `GlInitHostBridgeAp` / `GlExecuteHostBridgeAp`.

Behavior:
1. Refuses to start if another daemon holds the socket (the app's single-instance check is a UDP bind
   to 127.0.0.1:49001, `appHasOpened` app:0x100003ed1; we use the socket instead). Exit 7.
2. Reads the config, finds 05e3:0627 by VID:PID in sysfs, detaches usb-storage from interface 0 only,
   claims it.
3. Runs the app's startup sequence (protocol.md section 5): vendor INQUIRY, KmKey when the status
   changes, SwitchUFP(0x01), FlushCmdReq, GetState polling, DpConnect while the role is Master.
4. When the device disappears (every hardware switch re-enumerates it), keeps running, waits for it to
   come back, reopens it and runs the re-init path (SwitchUFP(0x01) after 10 s, like
   `DelaySendSwitchUFP` @0x9cd3).
5. On SIGTERM / `stop`: sends DpDisconnect if linked, releases interface 0, re-attaches usb-storage
   (unless `--no-reattach`), removes the socket.

| Option | Meaning |
|---|---|
| `--foreground` | Default. Logs to stderr. (Run it under systemd `--user` for background use.) |
| `--device auto\|BUS:DEV` | Pick a specific device; default first 05e3:0627 found |
| `--no-reattach` | Do not re-bind usb-storage to interface 0 on exit |
| `--log-level LEVEL` | `error`, `warn`, `info` or `debug` (any case): overrides `LogLevel` (section 4) for this run, also after a `config_reload`. Any other value, or none, is a usage error (exit 2) |

Output: log lines on stderr (`--json`: one JSON event per line, same events as `watch`). Each log
line has a level: `error` (a failure: a job failed, the device cannot be opened, a write error, a
config problem at reload, a gate refusal), `warn` (a recoverable problem or something to know: a
timeout, a Bulk-Only reset recovery, a canceled job, a refused paste, the watchdog), `info` (a
lifecycle or state change: start and stop, the device opened or gone, the link state, crossing on
or off, a file job's summary) or `debug` (per-event detail: each crossing, each packet sent such as
the `sent 0xc3` keep-alives, each clipboard item, file progress). The daemon writes the lines at the
effective level and below: `--log-level`, else `LogLevel` (default `warn`: only problems), read
again at every `config_reload`. A human line is `TIME LEVEL: MESSAGE`
(`2026-12-21T10:35:39.021Z warn: link: no traffic for 3000 ms, disconnected`); with `--json` a log
event is `{"t":TIME,"event":"log","level":"warn","message":"..."}`. The other `--json` events are
not log lines and are not filtered. The trace file (`--trace`) gets every log line at every level.
For a bug report, run the daemon with `--log-level debug`. Exit codes: 0 clean stop, 4 no device
at start (unless `--wait`, see below), 5 permission, 7 busy, 2 a bad option.

`--wait` makes the daemon start even without a device and wait for it (useful at login, when the KM
is on the other PC and the bridge is in the inactive state).

### 3.2 `status` (phase 2)

```
ugreen-link status
```

Maps to: the status-bar icon (`connect.png` / `disconnect.png` / `error.png`, `setConnectIcon:`
app:0x100004155), `GlGetHbConnectionStatus` @0x16664, the FIFO commands `GetConnectState`,
`GetRole`, `GetFileTransferState`.

Human output:

```
device      : 05e3:0627 at 4-2.1 (bus 4, dev 31), firmware bcd 7802
role        : Master (H)            # this PC has the keyboard and mouse
link        : Disconnected          # Connected | ForceConnected | MisMatch | Disconnected
peer        : -                     # when linked: clipboard on/off, arrangement, connect type
keyboard LED: num off, caps off, scroll off
transfer    : idle
config      : arrangement=left clipboard=on files=overwrite hotkey=L_SHIFT
```

`--json`:

```json
{"device":{"present":true,"port":"4-2.1","busnum":4,"devnum":31,"bcd_device":"7802",
           "inquiry":{"vendor_check":true,"role_byte":"H","version_byte":2}},
 "role":"Master","link":{"status":"Disconnected","code":0,"connect_error":0},
 "peer":null,"leds":{"num":false,"caps":false,"scroll":false},
 "transfer":{"active":false},
 "config":{"BoundaryMode":0,"ClipboardMode":1,"FileMode":1,"KmKey":1}}
```

`link.code` is the app's numeric status: 0 Disconnected, 1 Connected (Slave), 3 Connected (Master),
4 ForceConnected, 0x10 / 0x20 MisMatch. Exit codes: 0 (status printed, whatever the link state),
3, 4 (daemon running, no device; JSON still printed with `"present":false`).

### 3.3 `switch` (phase 2; phase 1: `debug switch`)

```
ugreen-link switch [--require-link] [--wait SECONDS]
```

Maps to: menu item **"Invoke Port-Switching"** → `-[AppDelegate SwitchUFP:]` app:0x100005552 →
`GlSwitchUfp` @0x16b17 → `GlSwitchUFP(0x80)`: CDB `F2 87 07 80 00…`. Same as FIFO command `SwitchUFP`.

- The app sends this whether or not a peer is linked. We do the same by default, but print a warning
  when not linked, because captures show the firmware ignores it without a session (UNKNOWN why).
- `--require-link`: refuse with exit 6 unless the link status is Connected.
- `--wait N`: after sending, wait up to N seconds for the device to disappear (the KM moved and the
  bridge re-enumerated) and report whether that happened. Default 0 (do not wait).

Output: `switch sent (link: Connected)`, then with `--wait`: `the bridge re-enumerated on this
side (the KM probably moved; check the keyboard and mouse)` or `no re-enumeration on this side
within N s`. JSON: `{"sent":true,"link":"Connected","moved":true|false|null}`. `moved` only
means "this side lost its device within the wait" (an unplug reads as true; a KM move that does
not re-enumerate this side reads as false): a hint, not proof.
Exit codes: 0 sent (and moved, when `--wait`), 6, 8 (with `--wait`: sent but no move observed), 3, 4,
13 (no reply within 30 s plus the `--wait`).

### 3.4 `hotkey` (phase 2; phase 1: `debug kmkey`)

```
ugreen-link hotkey                 # show
ugreen-link hotkey set <KEY> [--extended]   # KEY: L_CTRL | L_SHIFT | L_ALT | R_CTRL | R_SHIFT | R_ALT
```

Maps to: **Advanced Setting → HW Switching Key** (window "UGREEN Setup", label "KM Function Keys:",
combo box with exactly these six items) → `ChangeKmkey:` app:0x100003a9a → `GlSetKmKey(index)`
@0x16b2c → command type 8, 11-byte payload `[modifier, 0, 0, 0…]`. Writes `KmKey=` to the config.

- `set` sends the command immediately (the app sends it on combo change; `Session.requestKmKey`)
  and saves the config.
- The daemon re-sends it whenever the link status changes, like `checkStatus` app:0x1000042d5.
- The app only enables the combo box when the status is 3 (Connected, Master). We allow `set` in any
  state but print the link state; `--require-link` refuses unless Connected/Master (exit 6).
- The framework's index table knows 21 more keys (L_GUI, R_GUI, CAPS_LOCK, INSERT, F1..F12, HOME,
  PAGE_UP, DELETE, END, PAGE_DOWN) that the app never offers. The allowlist refuses them by default
  (exit 9). They are accepted only after an explicit opt-in: `[ugreen-link] AllowExtendedKmKeys=1`
  in the config file (section 4), or `--extended` on the command (`hotkey set F1 --extended`).

Output: `hotkey: L_SHIFT (sent)`. JSON: `{"KmKey":1,"name":"L_SHIFT","sent":true}`.
Exit codes: 0, 2 (unknown key), 9 (extended key without opt-in), 6, 3, 4.

`hotkey` without arguments asks the daemon; with no daemon it reads the config file and prints
`hotkey: KEY (config file; daemon not running)`. A daemon that does not take the connection within
the reply timeout is exit 13, not "not running" (since 0.2.1).

### 3.5 `config` (phase 2)

```
ugreen-link config                         # list all
ugreen-link config get <KEY>
ugreen-link config set <KEY> <VALUE>
ugreen-link config path
```

KEY is an ini key name (`BoundaryMode`, `ClipboardMode`, `FileMode`, `KmKey`, or a `[ugreen-link]`
key from section 4). VALUE is the CLI name or the ini number from the value table. `set` writes the file
and, when the daemon runs, applies it live (`GlSetHbConfig`, like the menu actions do). Works without
a daemon (edits the file only).

Maps to: `getSetupIni` app:0x10000576e / `updateSetupIni` app:0x100005ac0 and every menu action that
calls `updateSetupIni`.

Output: `KEY=VALUE (name)` lines. JSON: `{"BoundaryMode":{"value":0,"name":"left"},…}`.
Exit codes: 0, 2 (unknown key or value), 1 (file not writable).

The live apply is a `config_reload` request. No daemon: nothing is said (the file is the change).
A daemon that refuses the reload (for example code `config` for a file with problems), answers
nothing within the reply timeout, or answers something that is not a valid reply: stderr gets
`warning: the config file was written, but the running daemon did not reload it (REASON); it
reads the file at its next start or reload`, after the CLI's own error line for a timeout or a
protocol mismatch, and the exit code stays 0. The command's job, writing the file, succeeded, and
a file with problems already exits 0 (section 4) so that it can be fixed one key at a time; the
shortcut commands below, `mouse enable` and `mouse disable` behave the same. Before 0.2.1 a
failed reload was not reported.

Shortcut commands with the app's menu names (each is `config set` + live apply):

| Command | Same as | App menu |
|---|---|---|
| `ugreen-link arrangement left\|right\|top\|down` | `config set BoundaryMode …` | Monitor Arrangement (phase 2 setting, phase 3b effect) |
| `ugreen-link clipboard share on\|off` | `config set ClipboardMode …` | Share Clipboard (phase 3) |
| `ugreen-link files policy ignore\|overwrite\|rename` | `config set FileMode …` | Duplicate Filename Policy (phase 3) |
| `ugreen-link files limit [MBps\|off]` | `config set FileRateLimit …` (no value: `config get FileRateLimit`) | none (ours: transfer bandwidth cap) |

### 3.6 `watch` (phase 2)

```
ugreen-link watch [--events link,device,leds,transfer,clipboard,config]
```

Streams state changes until Ctrl-C, like the app's 100 ms `checkStatus` loop that updates the icon
and menu. Human: one line per event with a timestamp. JSON: one object per line, for example
`{"t":"2026-12-21T10:35:39.021Z","event":"link","status":"Connected","code":3}`.

Events: `device` (appeared / disappeared / reopened), `link` (status change), `leds` (GetState bits
0..2), `transfer` (start / progress / end / error, see `files`), `clipboard` (sent / received, size
and kind only, never contents), `config` (changed by this or another client).

On the socket, the first line is the reply to `watch` and carries `socket_protocol` (section 1);
the event lines after it carry no `socket_protocol`. The first line has the 30 s reply timeout
(exit 13); the events after it have no time limit.

### 3.7 `version` (phase 2; `--version` works in every phase)

```
ugreen-link version
```

Maps to: **About** window, title "About(Version:" + "1.0.005" + ")" (`AboutWindowController`).
Prints the ugreen-link version, the protocol version we announce in DpConnect (0x0300 / 0x0102, the
values `GlGetHbVersion` @0x1696b reports for framework 1.03), the app version we mirror (1.0.001 /
"1.0.005"), and the device's INQUIRY identity (vendor "GENE", VID/PID, bcd) if the daemon has it.
Without a daemon, or when the daemon does not answer within the reply timeout (section 1), it
prints the same lines without the device identity, after that wait, and exits 0.

### 3.8 `stop` (phase 2)

```
ugreen-link stop
```

Maps to: **Quit** (`quit:` app:0x100005311 → `GlDestroyHostBridgeAp`). Asks the daemon to shut down
cleanly (see `daemon` step 5). The app disables Quit while a file transfer runs; `stop` refuses with
exit 7 during a transfer unless `--force`.

### 3.9 `clipboard` (phase 3)

```
ugreen-link clipboard share on|off       # = config set ClipboardMode
ugreen-link clipboard [status]
ugreen-link clipboard send [--text TEXT | --stdin] [--force]
ugreen-link clipboard recv
```

Maps to: **Share Clipboard** and the framework's pasteboard polling (`PollPasteboard` @0xeb3b) →
`SendDpClipboard` @0x17631 (packet 0x41); receive: `ReceiveDpClipboard` @0x17844 → `SetClipboard`
@0x70de.

- With `ClipboardMode=1` the daemon syncs automatically through the Wayland `ext_data_control_v1`
  clipboard (docs/clipboard.md): it sends new text and images while linked and while this PC owns
  the cursor, never secret-marked items, and sets the local clipboard when a text or an image
  arrives. `ClipboardBackend=none`
  turns that off. X11 is not built.
- `send` / `recv` are for headless use and tests: push one item now, or print / save the last item
  received from the peer.
- Text, image and file-list items follow the app's formats (protocol.md, packet 0x41). File-list
  items are announcements only; use `files` to copy the files.

Output: `sent 42 bytes (text)` / the text itself for `recv`. JSON: `{"kind":"text","bytes":42}`.
Exit codes: 0, 6 (not linked), 2, 9 (clipboard sharing off: `send` refused unless `--force`), 7 (a
send in progress), 1 (`send --stdin` could not read standard input: `clipboard send: cannot read
standard input (ERRNO); nothing sent`, and nothing is sent; before 0.2.1 the text read so far was
sent). `send` and `recv` carry text only (`--image` comes later); automatic sharing
also carries images.

### 3.10 `files` (phase 3)

```
ugreen-link files send <PATH>...
ugreen-link files paste [DIR] [--policy ignore|overwrite|rename] [--no-wait]
ugreen-link files cancel
ugreen-link files status
ugreen-link files auto on|off                       # AutoPasteDir takes offers (this link only)
ugreen-link files policy ignore|overwrite|rename     # = config set FileMode
ugreen-link files limit [MBps|off]                   # = config set FileRateLimit (off = 0 = unlimited)
```

Phase 3c implements this; details and differences from the app: docs/files.md. `send` offers
the paths (the policy is the receiving side's, so `send` has no `--policy`); there is no file
manager integration (the app's placeholder-file paste, drag-and-drop or a right-click "send": not
planned, docs/file-drag.md): `paste` or `AutoPasteDir` instead.

Maps to the app's file copy between PCs: copy files in Finder on one PC and paste them on the other
(clipboard file list + a dummy file the receiver watches with FSEvents, `fileCreateCallback`
@0x7bf8), or drag them across the screen edge (`OSXDragView`, `SendDraggedPasteFileCmd` @0xab5e).
Packets 0x42 PasteFiles, 0x43 AbortFiles, 0x44 SendFiles (protocol.md).

- `send` offers the paths to the peer and streams them when the peer pastes (or immediately, if the
  peer daemon runs `files paste` with auto-accept; see `[ugreen-link] AutoPasteDir`). The daemon
  walks the paths before it replies, so `send` waits up to 10 min for the reply, not 30 s
  (section 1, "Reply timeout").
- `paste` asks the peer to send its currently copied files into DIR. Without DIR: a new private
  folder per paste, `<PasteDir>/<YYYYmmdd-HHMMSS>/` (0700, rename forced, 1 GiB reserve; printed;
  PasteDir default `$XDG_DOWNLOAD_DIR/ugreen-link`, fallback `~/Downloads/ugreen-link`).
- `cancel` = the **Cancel** button of the "Copy Files" window (`cancel:` → `SetPasteCancelStatus`),
  sends AbortFiles.
- `--policy` overrides `FileMode` for this transfer only.
- Limits copied from the app: a single file larger than 4 GB is refused when the target is FAT32
  ("File size is larger than 4GB"); file names longer than the target filesystem allows are refused
  ("Filename is too long").

Progress output mirrors the "Copy Files" window labels: file name, `N / M files copied`,
`X MB of Y MB size copied`, percent, `MB/sec` or `About N Sec|Min|Hour|Day` remaining.
JSON with `--json`: one progress object per line
`{"event":"progress","file":"a.bin","files_done":1,"files_total":10,"bytes_done":…,"bytes_total":…,"percent":10.0,"rate_mb_s":38.2}`
and a final `{"event":"done"|"error"|"canceled",…}`.

Error messages reuse the app's strings (`Ui.strings`): "Not enough space on disk to copy",
"File(s) not found", "Error opening file", "Error reading file", "Error writing file",
"write file time out", "Filename is too long", "File size is larger than 4GB".

Exit codes: 0, 6, 7 (transfer already running), 8 (peer timeout), 10 (canceled), 1 (I/O error).
`files status` reports the peer timeout in the transfer object as `"timed_out":true` (false
otherwise; an additive field of socket protocol 1). `files paste` exits 8 on that field, not on the
message text.

`files limit` (ours; the app has no cap) shows or sets `[ugreen-link] FileRateLimit`, the most a
file job moves per second in MB (10^6 bytes), both directions: `files limit 20`, `files limit off`
(= 0, unlimited), `files limit` alone prints the current value (`FileRateLimit=50`). Allowed
10..10000 (lower would hold up the receiving PC's mouse forwarding); anything else is a usage error (exit 2). Like `config set`, it works without a daemon and
a running daemon applies it at once, also to a job in progress. `files status` shows it with the
disk I/O priority: `limit: 50 MB/s, disk I/O priority: idle` (JSON: `"rate_limit_mbps":50,
"io_priority":"idle"`). The receiving side's limit needs `ReceiverPacing=1`. Details:
docs/files.md "Throttling".

### 3.11 `cad` (phase 3)

Phase 3d implements the **receiving** side only (the macOS app has no sender), behind
`[ugreen-link] AllowPeerCtrlAltDel=1` (default 0; the app always does it): when the
peer sends 0x52 (the Windows build, INFERRED), the daemon types Ctrl+Alt+Delete to the peer through
the bridge keyboard (`ReceiveCtrlAltDel` @0x17bde, protocol.md 8.8). No command: the daemon log says
"peer asked for Ctrl+Alt+Delete (0x52)", `status --json` counts `cad_in`, and `events --filter cad`
reports it.

A `ugreen-link cad` sender stays out: no build we have sends 0x52, so its exact shape is not
evidenced (the gate refuses type 0x52).

### 3.12 `mouse` (phase 3b)

```
ugreen-link mouse [status]               # state, edge, backend, last return
ugreen-link mouse enable | on            # MouseCrossing=1 in the config, applied by a running daemon
ugreen-link mouse disable | off          # MouseCrossing=0, ends any crossing (releases first)
ugreen-link mouse hotkey [CHORD|none]    # show / set ReturnHotkey (default RSHIFT+RALT)
```

Maps to: the event-tap crossing (`MyCGEventCallback` @0xf7ef), `GlCursorJumpToOtherPC` @0x16d47
(ForceConnected), the fixed return hotkey (table @0x10d0c, index 0), Monitor Arrangement
(`BoundaryMode`) which picks the exit edge. Return chord: `ReturnHotkey` (default RSHIFT+RALT); the
app's LSHIFT+LALT is opt-in (`AppReturnHotkey=1`). Design: `docs/mouse-crossing.md`. On Linux the input
comes from the xdg-desktop-portal InputCapture portal (KDE asks for permission the first time; on
Hyprland bind `release_input_capture` as an escape). `mouse jump` is not offered: InputCapture can
only start at a screen-edge barrier (decision D7).

Output: `mouse crossing: armed (edge: right, backend: portal, crossings: 3)`; when off, the reason
(`disabled`, `escaped`, `denied`, `unavailable`, `no_barrier`, `session_closed`, `io_error`).
JSON: the daemon's `mouse` object (`state`, `reason`, `last_return`, `backend`, `edge`,
`unlinked_allowed`, `barriers`, `activation_id`, `counters`). `status` shows the same line.
Exit codes: 0; 3 no daemon (`enable`/`disable` still save the config); 5 refused (no capture
backend in this daemon); 2 usage.

Socket command: `{"cmd":"mouse","args":{"action":"status"|"enable"|"disable"}}`.

### 3.13 `debug` (phase 1)

Direct device access without a daemon, for hardware tests. Refuses to run while the daemon owns the
device (exit 7). Every command goes through the same allowlist as the daemon.

```
ugreen-link debug find                   # locate 05e3:0627 in sysfs, check write access (no I/O)
ugreen-link debug keys [--extended]      # list KmKey names, payloads and which are allowed now (no I/O)
ugreen-link debug probe                  # vendor INQUIRY + GetState; prints role H/S and raw bytes
ugreen-link debug state                  # GetState (1 byte, as the app reads it)
ugreen-link debug flush                  # FlushCmdReq
ugreen-link debug switch [--arg 0x80|0x01]
ugreen-link debug kmkey <KEY> [--extended]
ugreen-link debug hid mouse <dx> <dy> [--buttons 0|1|2|4] [--wheel N]
ugreen-link debug hid key <usage> [--mod MASK]   # press + release
ugreen-link debug hid key <u1> <u2>.. --multi-key  # 2..6 keys held in one report, then all up (6KRO probe)
```

`debug kmkey` follows the same KmKey policy as `hotkey set`: by default only the six macOS menu
names (L_CTRL, L_SHIFT, L_ALT, R_CTRL, R_SHIFT, R_ALT). The other 21 names of the framework's
index table (L_GUI, R_GUI, CAPS_LOCK, INSERT, F1..F12, HOME, PAGE_UP, DELETE, END, PAGE_DOWN) need
`--extended` or `[ugreen-link] AllowExtendedKmKeys=1`; without it the command exits 9 before the
device is opened. The policy is enforced by the transport allowlist, not only by the CLI.
`debug keys` shows which keys are allowed with the current config and flags.

Output: the CDB sent, the CSW status, data bytes as hex. Phase 1 has no `--json` for `debug`.
Exit codes: 0, 2, 4, 5, 7, 8, 9, 1.

## 4. Config file

`~/.config/ugreen-link/config.ini`. The four app keys sit at the top level, exactly as the app writes
them (`BoundaryMode=%d\nClipboardMode=%d\nFileMode=%d\nKmKey=%d`), so a file copied from macOS
works. Unlike the app, we accept the keys in any order and ignore unknown top-level keys (the app
owns that part). ugreen-link-only settings live in a `[ugreen-link]` section.

Validated at start, fail fast (guidelines 4.3, user decision D-2): every problem is collected (an
invalid value with its line, key, value and what is allowed; an unknown or misplaced key inside
`[ugreen-link]`; a line without `=` inside `[ugreen-link]`; any section other than `[ugreen-link]`,
for example a misspelled `[ugreen_link]`, whose keys are then not read (the macOS app writes no
sections); an unterminated section header; a file that cannot be read, such as a directory or one
without read permission; a file larger than 65535 bytes, which is never cut off), and then:
- `daemon` does not start: it prints every problem (`daemon: config problem: line 4:
  EdgeResistance=5000: allowed 0..2000 (pixels)`) and exits 12; so does every `debug` command
  (`config problem: ...`);
- `config_reload` keeps the running settings and answers code `config` with the list;
- `config get` and the offline `hotkey` read the file as the daemon does, show the values and the
  problems (`config problem: ...`), and exit 12;
- `config set` validates its own value (exit 2) and writes it; the file's other problems follow
  (`config problem: ...`, then a line saying that the daemon will not start or reload until they are
  fixed; it still exits 0), so a file can be fixed one key at a time. It refuses a file it cannot read whole (too
  large, or unreadable with its errno such as `IsDir` or `AccessDenied`: exit 12, nothing written),
  and a change that would make the file larger than 65535 bytes ("the file would be too large with
  this change": exit 12, nothing written).

Lines outside any section (the top level) belong to the macOS app: unknown keys and other lines
there are kept and not reported.

Warnings (not problems; the file is used): a value migrated on read (below). The daemon prints them at start
(`daemon: config warning: ...`), `config get`, `config set`, the offline `hotkey` and the `debug`
commands print them as `config warning: ...`. Only `config problem` lines stop the daemon.

Versioned (guidelines 4.4; `src/constants.zig`): `ConfigVersion=1` in `[ugreen-link]`, added by the
first `config set` (it is not a `config set` key). A file without it is version 0 and means the same
as version 1. A newer `ConfigVersion` (or a broken one) stops the daemon start with exit 12, is
refused by `config_reload` (code `config`, the running settings stay) and by `config set` (exit 12,
the file is not touched); the message names the line and the fix (upgrade, or remove the line).

Values migrated on read (guidelines 4.4, in any `ConfigVersion`; `config.migrateValue`): a value an
older build accepted and this one no longer allows is read as its replacement, with a warning that
names the line, the old value and the new one. It is not a problem: the daemon starts (`daemon:
config warning: line 4: FileRateLimit=5: below the minimum of 10 MB/s: read as 10 (...)`), and
`config get` shows the new value, prints the warning and exits 0. The file is not rewritten; `config
set` of that key replaces the line. `config set` itself still refuses the old values (exit 2).

| Key | Old values | Read as | Why |
|---|---|---|---|
| `FileRateLimit` | 1..9 | 10 | the 10 MB/s minimum (gate P3 r8 G8-P3); G9-C1 |

```ini
BoundaryMode=0
ClipboardMode=1
FileMode=1
KmKey=1

[ugreen-link]
# the file format version (managed by ugreen-link)
ConfigVersion=1
# 0 | 1: allow all 27 KM hotkeys of the firmware table, not only the 6 macOS menu keys
AllowExtendedKmKeys=0
# 0 | 1: allow the daemon's `hid` socket command (keyboard/mouse input into the other PC)
AllowSocketHid=0
# 0 | 1: type Ctrl+Alt+Delete here when the other PC sends its 0x52 packet (the app's Windows build does)
AllowPeerCtrlAltDel=0
# auto | wayland | none (no X11 backend is built: x11 is refused with that hint)
ClipboardBackend=auto
# directory for incoming files when the peer pushes without an explicit paste
AutoPasteDir=
# base folder for `files paste` without DIR (absolute; empty =
# $XDG_DOWNLOAD_DIR/ugreen-link, fallback ~/Downloads/ugreen-link)
PasteDir=
# 0 | 1: allow a PasteDir under /tmp, /run or /dev/shm (RAM: lost at reboot)
AllowVolatilePasteDir=0
# 0 | 1: mouse crossing (phase 3b, docs/mouse-crossing.md); `ugreen-link mouse enable` sets it
MouseCrossing=0
# 0 | 1: also cross into a peer that does not run ugreen-link (ForceConnected)
MouseCrossingUnlinked=0
# the chord that brings input back while on the other PC; none = no chord (names: L/R CTRL SHIFT ALT META, ESC, F1..F12, SCROLLLOCK, PAUSE)
ReturnHotkey=RSHIFT+RALT
# 0 | 1: also accept the app's LSHIFT+LALT (off: Left Shift is the switch's KM hotkey)
AppReturnHotkey=0
# pixels pushed past the screen edge before the cursor crosses (0..2000)
EdgeResistance=40
# multiplier on captured pointer motion (0.10..10.00)
PointerScale=1.0
# touchpad scroll pixels per wheel click (1..1000)
ScrollStep=15
# return after this many seconds without input while on the other PC (0 = never)
IdleReleaseS=0
# after the compositor's escape (or an activation loop), crossing comes back on by itself this
# many seconds after the off, or 5 s after a device reopen or relink; after no barrier, 5 s after
# the screens change to a layout with a usable edge
# (0..86400; 0 = never: off until `mouse enable`; mouse-crossing.md "Disabled and the re-arm")
RearmAfterEscapeS=60
# while crossed, one mouse/keyboard report per this many milliseconds (4..20; the app's pace is its
# 10 ms poll); lower = a smoother remote cursor and more USB commands
MouseReportMs=10
# keys held per keyboard report while crossed: 6 (default; hardware-proven, not app-evidenced) or 1 (the app)
KeyRollover=6
# KDE only: lock the hidden pointer under a transparent overlay while on the other PC (mouse-crossing.md
# 15.2b); 1 by default (hardware-proven), 0 = off; ignored on Hyprland and other desktops
HoverGuard=1
# 0 | 1: while crossed, each mouse/keyboard report rides in the CDB of the next transmit, receive or
# GetState command, as the app does (keeps the cursor moving during a file transfer); 0 = type 2 only
HidPiggyback=1
# 0 | 1: receiver pacing for file jobs (type 5 + 0x85 code 0 about every 0.4 s, as the app; docs/files.md)
ReceiverPacing=1
# idle | low | normal: disk I/O priority of the threads that write received and read sent files (idle = IOPRIO_CLASS_IDLE,
# low = best effort level 7, normal = unchanged); the daemon thread's is never lowered (docs/files.md "Throttling")
FileIoPriority=idle
# file jobs at most this many MB (10^6 bytes) per second, sending and receiving (0 = unlimited; 10..10000);
# `ugreen-link files limit`; the receiving side needs ReceiverPacing=1
FileRateLimit=50
# unlinked edge return: the other PC's screen, e.g. 1920x1080 (off = no tracking)
PeerScreen=
# unlinked edge return: the other PC's pixels per forwarded pixel (1.0 with a flat profile)
PeerPointerGain=1.0
# error | warn | info | debug: the daemon writes log lines at this level and below to stderr
# (default warn: only problems; debug for a bug report); `daemon --log-level` overrides it; the
# trace file gets every line
LogLevel=warn
```

The macOS app falls back to the defaults (0, 1, 1, and KmKey unchanged = 1) and rewrites the file when
any line is missing or out of order; ugreen-link only fills in missing keys.

### Notes on the config code (`config.zig`)

- `config.spec` is the one place for a key's default and range: `Config{}`, `Key.default`,
  `normalize`, `allowed` and `parse` derive from it.
- The file is read into a buffer of `max_file_bytes + 1` bytes, and a file that fills it is a
  problem: Zig 0.15's `readFile` returns the first bytes of a larger file without an error, and a
  cut-off file written back by `config set` would lose keys (gate P3 r9 HR-1).
- `AutoPasteDir` and `PasteDir` are absolute and whole, or refused with a warning (gate P3 F-9): a
  value cut to the buffer could name another folder.
- `FileRateLimit` is at least 10 MB/s (`config.min_rate_limit`; gate P3 r8 G8-P3): below that the
  sender's wait between two 512 KiB packets of one stream (52 ms at 10 MB/s) holds up the
  receiver's chained read, and with it the HID reports the receiver forwards.
- `ReceiverPacing=0` exists to turn the app-exact pacing off if it misbehaves.
- `config set` rewrites the file with `config.withKey`: existing lines of the key are replaced in
  place (all of them, if the key repeats); a missing top-level key goes after the last top-level
  key line (or at the top); a missing `[ugreen-link]` key goes at the end of that section, which is
  created at the end of the file when needed. Everything else is kept.
- `config.migrate` takes a config from an older file version to `constants.config_version`; a
  later default change adds its step there.

### Notes on the client code (`cli.zig`)

- `printStatus` shows the config default for a field a daemon leaves out (`config.Config`).
- `mouse enable` and `mouse disable` write `MouseCrossing` first (quietly, like `config set`);
  the running daemon then reloads and applies it.
- `files send` above `cli.large_job_warn_bytes` (64 MiB) prints a note while large transfers are
  re-tested after a bridge hang (docs/known-issues.md).

## 5. Feature map (app → CLI)

| App feature (exact label) | CLI | Phase |
|---|---|---|
| Status-bar icon (connected / disconnected / error / android) | `status`, `watch` | 2 |
| Invoke Port-Switching | `switch` | 2 (1: `debug switch`) |
| Monitor Arrangement: Left Side / Right Side / Top Side / Down Side | `arrangement …` | 2 setting, 3b effect |
| Duplicate Filename Policy: Always Ignore / Always Overwrite / Always Rename | `files policy …` | 3 |
| Share Clipboard | `clipboard share on\|off` | 3 |
| Advanced Setting → HW Switching Key → KM Function Keys: L_CTRL … R_ALT | `hotkey set …` | 2 (1: `debug kmkey`) |
| Help (hidden in the shipped app) | `--help` | 1 |
| About ("About(Version: 1.0.005)") | `version` | 2 |
| Quit | `stop` | 2 |
| Copy Files window (progress, Cancel) | `files status`, progress output, `files cancel` | 3 |
| Copy / paste files between PCs | `files send`, `files paste`, `files auto` | 3 |
| Drag-and-drop across the edge | none: not planned (docs/file-drag.md) | – |
| Clipboard sync | daemon + `clipboard send/recv` | 3 |
| Ctrl-Alt-Del forwarding | `cad` | 3 |
| Mouse crossing at the screen edge, boundary window | daemon + `mouse …` | 3b |
| Local FIFO control (`/tmp/PIPE_HOSTBRIDGE_CTOS`) | unix socket | 2 |

## 6. Phase 2 implementation notes

What the phase-2 code does where this spec left room or differs:

- `daemon --device` accepts only `auto` (one bridge per PC, found by 05e3:0627; a fixed
  BUS:DEV would be wrong after the first switch anyway). `--foreground` is the only mode.
- `daemon --trace FILE`: every CDB, data phase and CSW in hex with a monotonic timestamp, plus
  every log line at every level as `# [LEVEL] MESSAGE` (safety.md "Trace"). Clipboard and file payloads and typed keys are redacted;
  `--trace-payloads` keeps them.
- `status --json` has three more objects for diagnostics: `session` (`phase`, `last_state` =
  the last GetState byte, `poll_interval_ms`, `tx` = the transmit request waiting for a grant,
  `alive_age_ms`, effective `arrangement` / `clipboard`), `counters` (`get_state`, `send_cmds`,
  `grants`, `timeouts`, `packets_out`, `packets_in`, `dropped`, `flushes`, `errors`, `refused`,
  `km_keys`, `switches`, `device_opens`, and for file jobs among others `pauses`, `rate_pauses`,
  `backlog_pauses`, `deferred_mid_chain` (something waited because our job stream was mid-chain),
  `job_data_waits` (a job packet not read from the disk yet), `gate_waits` / `gate_timeouts`
  (the resume gate), `job_stalls` (a job ended because the disk did not deliver mid-chain),
  `hid_stream` (mouse-crossing reports sent as type 2), `hid_piggyback` / `hid_piggyback_failed`
  (reports that rode in a type 0, 1 or 4 CDB, `HidPiggyback`; failed = its command failed)) and
  `trace` (path or null) and `log_level` (the effective level: `--log-level`, else `LogLevel`).
  `device.unresponsive` is true when the bridge has not answered INQUIRY
  for 30 s since the open (it needs a replug; docs/known-issues.md "Bridge does not answer"). `peer` carries the peer's
  DpConnect fields (`clipboard`, `arrangement_byte`, `connect_type`, `max_transfer`).
- `switch` waits, like the app, until no transmit request holds the device (`GlSwitchUFP` waits
  on the same lock): while the Master retries DpConnect without a peer, that can take up to 4 s.
  While our file job's stream is mid-chain, a switch or `hotkey set` also waits for the stream to
  stop: about 0.4 s (0.1 s when the other PC forwards the mouse with `HidPiggyback=0`), or until the job ends when the other PC
  has `ReceiverPacing=0` (docs/files.md "Throttling" item 4).
- `hotkey` (show) reads the daemon's key, or the config file when no daemon runs.
  `hotkey set` needs the daemon (exit 3 without it) and writes `KmKey=` after the send.
- `watch` event kinds: `device`, `link`, `leds`, `config`, plus `switch` (SwitchUFP 0x80 sent)
  and `hotkey` (SwitchKmKey sent). `transfer` and `clipboard` are accepted and stay silent until
  phase 3. A new watcher first gets the current `device` and `link` state.
- `stop` has no `--force` yet (there are no transfers in phase 2).
- `config set BoundaryMode|ClipboardMode` (and `arrangement`) while linked sends 0x53 ChgOrien
  (phase 3a); the peer mirrors the arrangement and takes the clipboard flag. Unlinked, the peer
  learns them at the next DpConnect. A peer's 0x53 shows up in `watch` as a `config` event with
  `"source":"peer"`. Received sequenced streams are acknowledged with 0x85 code 4.
- The link state is reset when the device disappears; after a switch both sides handshake
  again (the macOS app keeps `s_bConnected` across a re-enumeration).
- A bridge that fails the INQUIRY check is released at once and only re-checked after it
  re-enumerates. `status` shows `link: MisMatch (code 16)` and `device.rejected: true` (safety.md).
- `debug hid mouse|key` sends mouse or keyboard reports through IssueHidCmd (type 2). They
  appear on the **other** PC as bridge input. Allowed shapes: safety.md "HID reports". When a
  daemon runs, the command goes through its socket (`{"cmd":"hid","args":{"kind":"mouse","dx":100,
  "dy":0,"buttons":0,"wheel":0}}` or `{"kind":"key","usage":4,"mod":2}`). The daemon refuses that
  socket command (exit 9) unless `[ugreen-link] AllowSocketHid=1` is set; it is off by default
  (safety.md "Write access to the bridge"). Otherwise it opens the
  device directly. Exit 9 for a usage outside the app's KeyCodeTable.
