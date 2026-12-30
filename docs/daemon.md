# The daemon

`ugreen-link daemon` (`src/daemon.zig`, started by `src/main.zig`) owns the bridge, runs the link
session and serves the control socket. This file explains how it is built and why. The commands and
their output are in [cli-spec.md](cli-spec.md); reverse-engineering facts the daemon depends on are
in [facts/daemon.md](facts/daemon.md).

## Poll loop

- One thread, one poll loop (`Daemon.run`): `Daemon.work` does the device management, the session
  step, the events and the pending requests and returns the next wake time; `pollIo` then waits at
  most `timing.poll_max_ms` for I/O.
- The polled descriptors (`PollSource`): the listening socket, a signalfd, a kernel uevent socket,
  the file writer's and the file reader's eventfds (`fixed_poll_fds` = 5), plus the clients
  (`limits.max_clients`), the capture backend (`max_mouse_fds`: D-Bus and EIS, with room to spare)
  and the Wayland clipboard client (`max_clip_fds` = 6: its socket and up to
  `wayland_clip.max_pipes` (4) pipes, with one to spare).
- The signalfd carries SIGTERM, SIGINT, SIGHUP and SIGQUIT: each starts a clean stop.
- The uevent socket (`openUevents`: NETLINK_KOBJECT_UEVENT, group 1, best effort) wakes the reopen
  after a re-enumeration. `readUevents` looks for the bridge's `PRODUCT=` key
  (`uevent_bridge_product`: vendor and product in hex without leading zeros, then the bcdDevice,
  for example `PRODUCT=5e3/627/7802`): the bridge appeared or went away. A rescan every
  `rescan_ms` is the fallback when there are no uevents. When the socket cannot be opened (at
  start, once) the daemon logs the warning `device: no kernel uevents (ERROR); a bridge that comes
  back is found by the rescan every 1 s` (since 0.2.1; before, nothing was logged).
- The daemon is generic over the device provider (`Daemon(Provider)`): `UsbProvider` is the real
  device, and the tests run the same code against the bridge simulator. `Daemon.iterate` is one
  loop step for the tests: `work` at a given time, then I/O without blocking.
- `work` hands the session fresh clock stamps at every step (`sess.clock`): a long read loop would
  otherwise leave old ones, and the tests swap the clock after `create`.
- `pollIo` clears the writer's eventfd and leaves its news (progress, the session's pause, the job's
  end) to the next `work` (`fileWork`). The reader's eventfd means it has read more: a job packet
  that was not ready goes out at the next `work`.

## Device lifecycle

- `openFirst` opens the device at start. Without `--wait`, a missing device is an error for the
  caller (exit 4).
- A lost device is closed and reopened after `reopen_delay_ms` (300 ms): udev applies the access
  ACL on the new node first (FD-014).
- A bridge that fails the INQUIRY check (`sess.release`) is released at once through
  `UsbProvider.reject`: interface 0 goes back to usb-storage unless `--no-reattach`, and the bus
  address goes into `UsbProvider.rejected`. That device instance is not opened again until it
  re-enumerates (a new address) or disappears.
- Stop (`beginStop`): local input first. The capture ends forwarding (the session sends the
  releases), then the session sends its DpDisconnect. The daemon is done once the session is, but
  never with HID releases still queued (`hid_req` pending or a Ctrl-Alt-Del in progress), unless
  the device is gone or `stop_timeout_ms` (5 s) passed.

## Re-attaching usb-storage on every exit

Interface 0 stays detached from usb-storage for the daemon's whole life (`docs/safety.md`). Every
way out must give it back.

- `runDaemon` blocks every blockable signal (`main.blockSignals`) while the interface is detached,
  so no signal (Ctrl-C, Ctrl-\, Ctrl-Z, SIGTERM, SIGHUP, ...) can end or stop the process with the
  driver unbound. TERM, INT, HUP and QUIT arrive through the signalfd for a clean stop. Pending
  signals are delivered after cleanup.
- The fault signals (`fault_signals`: SEGV, BUS, ILL, FPE, TRAP, SYS and ABRT) end the process
  without passing through `panic`: Zig's own segfault handler dumps and aborts and never calls
  `panic`, and TRAP, SYS and ABRT can also be sent by another process with kill. `main` installs
  `faultHandler` for them (`installFaultHandlers`) after Zig installed its own handlers.
  `previous_fault_actions` keeps the handlers that were there before ours (Zig's segfault handler
  for SEGV, BUS, ILL and FPE in safe builds, SIG_DFL otherwise), which run after the re-attach.
- A blocked synchronous SEGV, BUS, ILL or FPE is force-delivered by the kernel with the default
  action, and no handler runs. So `blockSignals` leaves the fault signals out of the mask and
  actively unblocks `unblocked_while_detached` (all of them but ABRT): the mask is inherited across
  fork and exec, and a parent that started us with fault signals blocked would otherwise make a
  real fault skip the re-attach. ABRT stays as inherited: `panic` re-attaches before it aborts.
  The caller's SETMASK restores the original mask afterward.
- `faultHandler` is async-signal-safe: `transport.panicReattach` uses only ioctl, open and close.
  It is installed with SA_SIGINFO and SA_RESETHAND, all other signals blocked while it runs. After
  the re-attach it hands the signal to the previous handler (Zig's dump, which aborts) or re-raises
  it: SA_RESETHAND restored SIG_DFL, and the signal is blocked while the handler runs, so the
  default action (core dump or termination) happens as soon as it returns.
- TRAP, SYS and ABRT inherited as SIG_IGN keep SIG_IGN (`keep_inherited_ign`): a `kill` must stay a
  no-op. SEGV, BUS, ILL and FPE are always installed: their kernel-generated form cannot be
  ignored anyway. If a signal the process ignored before arrives from kill, tkill or sigqueue
  (si_code <= 0), it is ignored again: no re-attach, the command keeps running, and the handler is
  re-armed (`previous_fault_actions` stays IGN, so later kills are ignored again and a later real
  fault still re-attaches). A kernel-generated fault restores IGN; the faulting instruction runs
  again and the kernel force-delivers it with the default action.
- `main.panic` re-attaches usb-storage before the default panic output and abort.

## Control socket server

The wire format, the path rules and the access policy are in cli-spec.md section 1. How the
server keeps them:

- `ipc.listen` opens the socket's directory without following a symlink and creates it 0700 when
  missing. Missing parents get default permissions; only the last component is ours. A symlink
  (ELOOP) or a non-directory there is `DirectoryInsecure`. Only a directory this call created may
  have its mode fixed up (mkdir is subject to the umask); an existing one is never chmod-ed.
- Everything after the directory check goes through the directory fd (`/proc/self/fd/N/name` for
  bind and connect), so a swapped symlink cannot redirect it. An existing entry must be a socket
  (stale or live), never a file or a symlink. Single instance: a live daemon answers `connect`,
  and the new one exits 7. The socket is bound under umask 077 (`paths.socket_umask`), so the node
  is 0600 from the first instant.
- Deny by default (guidelines 4.6): the socket's permissions keep other users out, and
  `acceptClients` checks every client with SO_PEERCRED anyway (`own_uid`, set by `listen`), in
  case they do not: a client of another uid, or one whose uid is unknown, is closed without a
  reply. The first refusal is logged, once per daemon run (`refused_logged`).
- Every command declares its gate in `commandPolicy`; a closed gate refuses the command before it
  runs (`handleLine`).
- `files`, `clipboard` and `mouse` take their subcommand from `args.action` (`actionArg`): no
  `action` (or no `args`) means `status`; an action that is not a string or not known is a usage
  error.
- The client side checks the daemon the same way: `ipc.connect` refuses a socket served by another
  user (`NotOurDaemon`). With XDG_RUNTIME_DIR unset the path is in /tmp, where another user could
  listen first and fake replies.
- Requests that arrived together with the client's EOF still run: a `hid` sequence then completes
  even though nobody waits for the reply.
- A client whose queued output passes `limits.client_out_max_bytes` is closed once the output is
  flushed (`Client.closing`): a watcher that does not read.
- Numbers std.json cannot hold (`1e999`) arrive as text (`.number_string`); `argNum` parses them
  and the infinity is refused later.
- `watch` sends the current state first (`device`, then `link`), like the app's first status
  check pass.
- The `status` and `mouse` replies nest the crossing counters in a `counters` object: a counter
  named like a field (`locked`) made the reply invalid JSON once (a duplicate key, so `status` and
  `mouse` failed in the CLI; fixed in 509216d). The CLI parses replies with duplicate keys
  leniently for the same reason (`cli.parseReply`: the last one wins): a newer daemon must not
  make every command fail.
- `status` lists under `hid_held` the keys and buttons this PC may still hold down on the other PC
  (a release that was given up).
- `cmdReload` is fail-fast: on any problem the running settings stay and the reply lists every
  problem.

## Desktops and the hover guard

- `isKdeSession`: `XDG_CURRENT_DESKTOP` lists KDE, or `KDE_FULL_SESSION=true`.
- `isHyprlandSession`: a named desktop wins over a `HYPRLAND_INSTANCE_SIGNATURE` inherited by a
  shell (gate P3 r8 G8-R7); the signature counts only when `XDG_CURRENT_DESKTOP` is unset or
  empty. The capture reads Hyprland's Disabled more precisely (`capture.DisabledWhy`).
- `applyHoverGuard`: only KWin needs the hover guard (its hidden pointer hovers windows during a
  capture). Hyprland freezes the pointer during a capture itself, and an overlay there would only
  take the focus. The guard is connected once and the wrapper maps it on activation.
- `hoverGuardWork` runs the guard's deferred Release and checks, as belt and braces, that the
  overlay is never up unless the capture is pending, crossing or forwarding. A press on the overlay
  means the compositor stopped capturing without a signal: forwarding ends (gate finding G6-H1).

## Session settings and the key rollover

- `settingsNow` builds the session settings from the config, with the gate's key rollover
  following the report builder's (gate P3 r5 G5-K4): a reload while keys are held changes both
  only after the release. `work` re-applies the settings when the builder took a new rollover at
  its reset.
- `applyMouseOut`: a changed `KeyRollover` applies at once only when no key is held; else at the
  next release.

## File transfer wiring

The transfer itself is in [files.md](files.md). The daemon's part:

- `jobChunk`: data bytes per 0x88 are the smallest of the peer's MaxPacketSize, our cap and the
  build buffer (`job_buf`), and at `FileRateLimit` about 10 ms worth (`throttle.packetForRate`; this
  is ours, the app always uses its max packet size). Taken once at the job's start.
- `startSend`: when the peer pastes (0x42), send what we offer; with nothing offered, send the
  app's empty job (0x44 with no files, then 0x07 "not found"; FD-001). The reader thread
  (`file_reader`) reads the files ahead on its own thread at `FileIoPriority`, so the sender takes
  its chunks without waiting for the disk. `destroy` joins the reader thread (it closes its file)
  before the offer goes. A new `files send` is refused while the reader may still be opening a file
  of the last offer (`offerFree`).
- `xferBegin`: the idle limit counts from the job's start (gate P3 r2 F2-1: a reset to 0 made every
  job look stalled on a real, boot-based clock).
- `xferEnd` logs what the disk did for the job against the bytes moved (`ProcIo`, from
  /proc/self/io at the start and the end: what this process, all threads, made the block layer read
  and write, read-ahead included). A cap of 50 MB/s that reads 100 MB/s is read amplification
  (read-ahead thrashing, re-reads); the measurement was added after the sender's disk read more
  than the cap in a 2 GB hardware run (FD-016).
- `startPaste` (`files paste DIR`): the job is accepted for `paste_timeout_ms` (10 s) after our
  0x42. Not while we send either, as the app (FD-002; gate P3 r2 W2-8). `files cancel` of a 0x42
  that is not out yet keeps it home (`cancelPaste`).
- `sinkPacket` never waits for the disk on the daemon thread (gate P3 r9 G9-W1): a packet the
  writer's queues cannot take ends the job (`WriterFail.overflow`, or `overflow_unpaced` with
  `ReceiverPacing=0`).
- `sinkBacklog` is the session's pause (R5) for the writer's ring: `.full` holds the next 0x88,
  `.draining` holds the 0x85 code 0.
- `pollWriter` takes the writer's news: progress, a refused packet (the job is canceled unless the
  refusal came with the 0x07, when the job is over anyway), a failed I/O priority call (logged once
  by `logPrioNote`; the job goes on as it is), and the job's end. Until the writer has finished
  what is queued (aborted on an error) and reported the end, no new job is taken (`onJobEnd`).
- `checkStall`: a job that stops coming is canceled after `job_idle_ms` (15 s; gate P3 F-6). The
  app gives up after 3 s, and a paused Mac sender resumes within about a second (FD-007). While we
  hold the sender (our pause) or the writer still has packets to take, the other PC is not the one
  that is slow (gate P3 r9 G9-F1): its time starts again after that, and the writer has
  `job_idle_ms` to take its next packet (`WriterFail.stuck`: "the disk did not take the data for
  15 s").

## Automatic paste and its budget

`AutoPasteDir` (gate P3 F-1: any peer can make an offer) is ours; the app has none. `autoPaste`
takes an offer only after `files auto on` for this link (`auto_armed`, cleared when the link goes
down), at most one per `auto_paste_gap_ms`, and always into a new, empty folder made here with
mkdir: nothing there can be overwritten or merged, and the rename policy applies.

- Busy (a job running or closing, a send, a paste waiting): no folder is made (gate P3 r2 F2-4).
- A running total per armed link (gate P3 r2 F2-3): `limits.auto_max_pastes` pastes and
  `limits.auto_max_bytes` bytes, then automatic paste is off until `files auto on`. The declared
  total of a job counts against the budget at its start (gate P3 r3 G3-F2).
- `autoLimits`: automatic pastes keep a larger free-space reserve (`limits.auto_min_free`; gate P3
  r2 F2-3), fewer entries (`limits.auto_max_entries`) and `limits.auto_inode_reserve_pct` of the
  inodes free (gate P3 r3 G3-F3). A fresh paste under PasteDir gets the same limits.
- `freshFolder` makes `base/YYYYMMDD-HHMMSS[-n]` (mkdir fails if it exists, so it is never an old
  one), 0700 (`paths.dir_private`): other local users cannot read automatic pastes (gate P3 r2
  F2-8). The stamp is local time, as the user reads it (exception E1; a hardware re-test showed a
  09:30 paste named 0030 in UTC, FD-017).
- `pasteFresh` (`files paste` without DIR, user decision G3-F4): a new private folder per paste
  under PasteDir, `rename` forced, the reserve applies. `pasteBase` creates the PasteDir base when
  missing (0700 for the last level) and refuses a volatile place unless `AllowVolatilePasteDir=1`
  (then a warning is logged).

## Mouse crossing wiring

- `exitEdgeFor` maps `BoundaryMode` to the edge where the cursor leaves this PC, as the app
  (FD-005).
- The capture learns the compositor at its first `work` (`isHyprlandSession`), and its link state
  and edge at every step. `crossResult` tells it whether the 0x50 we asked for went out.

## Logging

- Every log line is an event of `events.zig` (see [lints.md](lints.md)). `Daemon.log` writes an
  event at its one level, `logAt` at a level the event allows, `logEvent` formats it, and
  `logLine` writes the finished line: always into the trace, to stderr only at the effective level
  or below (`logLevel`: `--log-level`, else the config's `LogLevel`, read again at every
  `config_reload`).
- `componentLog` is the log callback of the session, the capture and the hover guard: their lines are
  events already, cut to `limits.log_line_bytes`.
- The catalog (`events.Catalog`) is grouped by the module that logs: the daemon (device, control
  socket, config, files, clipboard; `daemon.zig` and `main.zig`), the session (HID, device, link,
  the peer's packets, transmit requests, file jobs, Bulk-Only reset recovery, bridge commands), mouse
  crossing (`capture.zig`), and the hover guard (a failure that turns it off through `logFail`;
  the overlay and the pointer lock).
- Privacy (guidelines 4.6): a received clipboard text is logged without its length
  (`Daemon.clipData`: the event `clipboard_text_received` takes no arguments), since an unmarked
  password's length is private too (gate P3 r2 C2-5).

## Trace file

`daemon --trace FILE` (`Tracer`; format in [safety.md](safety.md) "Trace"):

- `openTraceFile`: the trace holds every HID report, so it can hold keystrokes while crossing. It is
  created 0600, an existing one is made 0600, and it is never opened through a symlink (it may sit
  in /tmp).
- `Tracer.init` writes the format line first (guidelines 4.4).
- Without `--trace-payloads`, user data is redacted (`Tracer.userData`: clipboard contents, file
  and folder names, file data, the offered file list): a link packet keeps its first
  `packet.data_offset` bytes (header, offsets, sizes); a keyboard report keeps its report id and
  modifiers and shows how many keys are held (`report_keys_offset`). A keyboard report piggybacked
  in CDB bytes 8..15 (types 0, 1 and 4; protocol.md 3.4) is redacted the same way.
- Redacted bytes are replaced by their size and a salted hash. The salt (`Tracer.salt`) is random
  per trace file and never written, so a short secret cannot be confirmed offline by hashing
  guesses (gate P3 r9 HR-16).
- `hex` elides trailing zero bytes ("+N zero") but keeps at least the 16-byte packet header
  visible, with a space after every `hex_group_bytes` bytes.
- `Tracer.note` writes every log line at every level: the trace is not filtered.

## The command line entry (main.zig)

- `runAll` resolves the config path once: `--config`, else the default (null when neither
  XDG_CONFIG_HOME nor HOME is set: the defaults are used, and `config` asks for `--config`). The
  environment is read once there (`env.Env.fromProcess`). `--json` and `-q` are also accepted after
  a client command.
- `runDaemon` is fail-fast (guidelines 4.3, user decision D-2): every config problem, then no
  start. The mouse crossing backend (the InputCapture portal) connects only when crossing is
  enabled (`MouseCrossing=1` or `ugreen-link mouse enable`). The KDE hover guard sits between the
  capture and the portal and maps a locked overlay while the cursor is on the other PC, dropping it
  before every Release.
- `debug` commands parse everything before they touch the device, and close it on every path out,
  output errors included (a closed stdout, a full disk): `main.withDevice` defers
  `main.closeDevice`, which gives usb-storage back (`Device.close`) and only warns if it cannot.
- Like the daemon, `debug` gives a bridge nothing after the INQUIRY unless it passes the app's
  INQUIRY check (FD-006).
- `debug hid`: with a daemon running, the request goes over its socket (the daemon owns the
  device), and the reply is checked for `socket_protocol` as the CLI does. It never falls back to
  the device when something else answers on our socket path. The reply may take up to
  `hid_reply_timeout_ms` (15 s; its reports wait for grants); the connect has the same limit
  (since 0.2.1; a daemon that takes no connection is "no reply from the daemon within 15000 ms",
  exit 1). Several keys in one report only with
  `--multi-key` (a hardware probe; the gate needs it too).
- A press must always be followed by its release: after a failed `debug hid` report the report
  counts as possibly delivered, `releaseHeld` sends the releases for what may be held (each tried
  twice; the transport has run BOT recovery after the error), then the error is reported.
- `debug find` reports the usbfs node's owning group (`groupName` reads /etc/group), whether the
  process has it, and whether the node has a POSIX ACL (uaccess grants one). `udev_group` is the
  group of the optional rule `packaging/udev/71-ugreen-link-group.rules`.
