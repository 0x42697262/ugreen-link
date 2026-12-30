# The session (`session.zig`)

`Session` is the Data Link session: the startup sequence, GetState polling, transmit requests and
grants, packet receive, the link (DpConnect, DpAlive, DpDisconnect), link status, the KM hotkey,
HID reports, the clipboard streams and the file jobs. This file explains how the state machine is
built and why. The wire formats are in [protocol.md](protocol.md), the file job's behavior in
[files.md](files.md) and the gate in [safety.md](safety.md). App and hardware evidence for the
session code is in [facts/session.md](facts/session.md) (FS-nnn).

## The state machine

- **One thread, one step at a time.** The macOS framework runs this work on several threads:
  `ReceiveCmdProc` polls, `AliveProc` connects and keeps the link alive, `ReceiveThread`
  dispatches, and `SendCmd` waits for the grant (FS-052). Here `Session.step(now)` does one round
  of the same work and returns the time it wants to run next (`nextWake`). Nothing blocks except
  the USB command itself.
- **Time is passed in** (milliseconds, monotonic), so tests drive the session with a virtual
  clock. `Session.clock` is the wall time for stamps taken after a long synchronous read loop
  (`freshNow`; null: the step's `now`): the reads of a peer stream may take a while, each waiting
  for its packet.
- **Every command goes through `transport.Transport`**, so through the gate.
- **The order of a step (`stepInner`).** The startup phases first. While running: a peer stream
  left mid-way is read on first (`continueChain`); the transmit timeout; then the poll (or not, see
  "Polling"); nothing of ours goes out while a peer stream that started in this poll is still
  going on; then `aliveProc`, which does everything that waits for the device to be free.
- **`nextWake`.** A poll left out while our own stream goes out stays due, and the next job packet
  sets the time. Mid-way through a peer stream the next step runs at once (its next packet is read
  then). `aliveProc` runs every `Timing.connect_gap` (100 ms).

## Device and startup

- **Phases (`Phase`).** `idle` (no device), `inquiry`, then at the first start `init_switch`
  (SwitchUFP(1) at `deadline`) and `init_flush` (FlushCmdReq at `deadline`), then `running`. The
  delays are the app's (`Timing.init_switch_delay`, `init_flush_delay`, `poll_start_delay`; FS-001,
  FS-002). The app goes on whatever SwitchUFP(1) returns, and so does `stepInner`. `aliveProc` runs
  right away after the flush (the first SendCmd about 3 ms after the FlushCmdReq in the capture).
- **Re-appearance.** A later device open (`started_once`) takes the re-appear path: polling and
  `aliveProc` go on, and SwitchUFP(1) follows after `Timing.reinit_switch_delay` (10 s; FS-008). A
  key or button press that went out before the device was lost is released first (`hid_held`).
- **The INQUIRY check (`doInquiry`).** The vendor tag "GENE" at its offset and byte 0x2f == 2, as
  the app's `checkFwContent`, else `connect_error` bit 0 (FS-020). A new INQUIRY starts a new device
  session, so the peer-version bit is cleared too. A device that fails is `inquiry_rejected`: the app closes
  it and never uses it, and so do we: no command after the INQUIRY, no SwitchKmKey
  (`checkStatus`). The status stays MisMatch until another device instance (a re-enumeration) is
  opened and passes; `detach` keeps a rejected device's INQUIRY data visible in `status`. With
  `release` set the owner releases interface 0 (re-attaching usb-storage), calls `detach` and does
  not reopen the same device instance ([safety.md](safety.md), "A bridge that fails the INQUIRY
  check gets nothing else").
- **An INQUIRY that fails** is tried again after `Timing.inquiry_retry`. Failing for
  `Timing.inquiry_stuck_ms` (30 s) after the open, with the owed resets in between, marks the bridge
  `unresponsive` (logged once): only a replug has recovered it (FS-056; [known-issues.md](known-issues.md),
  "Bridge does not answer").
- **`detach`** resets the link state, so both sides handshake again. A file job does not outlive
  its device (gate finding G3-F1): it ends at once, and nothing of it goes out on the next link.
- **All up after an open (`Settings.hid_all_up_on_open`, `queueAllUp`).** With mouse crossing
  enabled, every device open first sends all keys and buttons up to the other PC; this covers a
  daemon that died while a key was held there. Keys and buttons both count as held until the
  releases are out, because the ledger may not know what the peer holds. Nothing is queued when a
  release sequence is queued already.

## Polling

- **Intervals.** GetState every `Timing.poll_idle` (20 ms), `poll_busy` (10 ms) after a grant or
  received data, back to idle after `busy_polls` quiet polls, `poll_after_failure` (50 ms) after a
  failed GetState (FS-003, FS-004).
- **`poll`** is one `ReceiveCmdProc` iteration (FS-051). A grant bit sets the busy interval
  (`SetRcvCmdInterval(10)`), records the grant (`SetGrantSend(1)`) and wakes the waiting transmit.
  If a peer stream is still going on, the woken transmit waits for its end (`chain_data_received`).
- **`wokenByData`.** A transmit woken without a grant fails when the link is down and data came
  in (`!Connected && DataReceived`); otherwise SendCmd is issued again (FS-016).
- **No GetState between our own job packets (S3, `ownStreamBusy`).** While our job stream goes out
  back to back, no GetState goes between its type 0s: the app pauses its polling while its own
  stream is active and resumes when the stream ends or a packet is not taken (FS-011). Polling
  resumes as soon as anything else of ours needs a grant (`tx`), a packet is not taken, a backup is
  resent, or the next packet is more than `poll_busy` away (a long `FileRateLimit` wait). The poll
  left out stays due (`polls_skipped`). `Timing.poll_during_own_stream` turns this off, the
  behavior before S3, so tests and the benchmark can compare both ([files.md](files.md),
  "Throttling" item 5).

## Transmit requests and grants

- **`startTx`** is step 2 of the app's `GlTransmitPacket`: SendCmd(0x10), then wait up to
  `Timing.grant_timeout` (4 s) for GetState bit 7 (FS-005, FS-035). While disconnected only 0xC1 and
  0xC2 may be sent. At most `max_send_cmds` (30) SendCmds per request. A request without a grant in
  time fails as "The other side disconnected." (`timeouts`).
- **A failed CSW is tried again (`retry_cmd_at`, `send_cmd_tries`, `send_cmd_retry_ms`).** A
  SendCmd answered CommandFailed is tried again 100 ms later, up to 3 tries, and the link stays.
  This came from filetest-1 bug 3 and is ours, not app-evidenced: the retry loop of the app's
  `GlIssueScsiCommand` tests `GetLastError() == 2`, which is never set (dead code, gate finding
  G6-W1); the nearest app behavior is SendCmd's re-issue when it is woken without a grant (FS-016).
- **`txFailed`** is the app's SendCmd failure path: disconnected, then FlushCmdReq (FS-035). A
  HID sequence still releasing keeps a stop open (`aliveProc` completes it later). A 0x42 that never
  went out stays queued and goes after the relink.
- **`transmitGranted`.** The grant came: type 0 with the packet. A request that is no longer
  wanted is closed with FlushCmdReq instead of sending: a 0x50 canceled meanwhile (gate finding X6,
  `cancelMouseCross`), a 0x42 the daemon gave up while its SendCmd waited for the grant (gate
  finding I2), a job that ended or was canceled while waiting (then no code 0 goes out either).
  When another stream goes out, our job stream is no longer the active one. A successful 0xC1 or
  0xC3 resets the alive timer; a successful 0xC1 queues the HID report `00 01 00..`
  (`hid_pending`), which rides on the next GetState; a successful 0xC2 sets disconnected (FS-036).
  A clipboard header's data packets follow in the open stream, one per step (`clipStep`).
- **Ownership first.** When the device is free, `aliveProc` runs the user and delayed commands
  first (SwitchUFP, KmKey): they wait on the same lock as the transmits.
- **The 0x42 across a relink (`paste_relink_until`, `paste_relink_ms`).** A failed SendCmd drops
  the link for a moment (filetest-1 bug 3). A queued 0x42 is kept: it goes out once the link is up
  again, else it fails after 6 s.

## The link

- **Connect and alive.** `aliveProc` tries DpConnect every `Timing.connect_gap`; the master sends
  DpAlive after `alive_idle` (3 s) without traffic; `alive_timeout` (13 s) without traffic is a
  disconnect (FS-006, FS-007).
- **`linkCode`.** The app's status codes (FS-013). The app's ForceConnected enable (`s_cfg+0xC`)
  is always 1 in the macOS app, so a master without a link reports ForceConnected.
- **`linkDown`.** Nothing queued for the old link may go out on a new one (gate finding G1).
- **`onDpConnect`.** The peer's MaxPacketSize, then connected (FS-028). The peer's clipboard
  setting wins. The effective arrangement and clipboard setting are kept in memory, as the app
  does; the ini is not rewritten.
- **Received 0x53 ChgOrien.** arrangement = mirror([0x10] - 1), clipboard = bit 0 of [0x11]
  (FS-029).
- **Unlinked receive.** A 0xC3 while disconnected is answered with a 0xC2; everything but 0xC1 is
  dropped, and the read loop leaves, so the rest of that stream is not read (FS-026).
- **Acks.** The end of a sequenced stream is acknowledged with 0x85 code 4 (`acks`, FS-027).
- **`applySettings`.** A new arrangement or clipboard setting applies at once and, while linked,
  goes to the peer as 0x53 ChgOrien (`orien_pending`, FS-047). A new `FileRateLimit` gives running
  jobs full buckets at the new rate at once.
- **`checkStatus`.** On every status change the app calls `SetKmkey(key, status == 3)`, and
  `SetKmkey` does nothing when neither the key nor the flag changed (FS-049). `Settings.km_key`
  null is index 8, "none": nothing is sent (FS-053).
- **`requestSwitch`** waits until no transmit holds the device, as `GlSwitchUFP` waits for the
  ownership (FS-046).

## Receiving a peer stream

The rules come from the filetest-1 wedge ([protocol.md](protocol.md) section 12b, [files.md](files.md)
"How it works" item 6). R1 to R4 are their labels in the jobpace findings of the
reverse-engineering notes; R5 is receiver pacing.

- **`receive`** mirrors the app's `ReceiveData` (FS-024): the first read is 0x800; inside a stream
  it reads exactly the length the previous packet announced ([0x04]) until the last packet, a
  [0x04] of 0, or a failed read. It returns true where the app would set `SetDataReceived(1)`.
- **R1, `rx_rounds` and `rx_chain_next_len`.** After `Timing.rx_rounds` (64) packets the read loop leaves
  on purpose, so the daemon loop breathes; the stream is kept in `rx_chain_next_len` and read on at its
  announced length in the very next step, without a GetState in between (`continueChain`,
  `chain_resumes`). Nothing of ours is transmitted until the stream ends: a SendCmd while the
  peer's next packet was pending made the bridge fail that packet, which started the filetest-1
  wedge (FS-054). HID reports may still go.
- **R2.** A failed read ends the stream: the next read is 0x800 again, never the length announced
  before. The filetest-1 wedge read the old long length against the peer's next 0x84.
- **R3, `chainEnded`.** The end of a peer stream (last packet, [0x04] of 0, a failed read, or our
  abort) counts as traffic until now, so a long read loop does not leave a stale stamp behind and
  set off 0xC3s.
- **`reportDue`.** With `HidPiggyback` while this PC forwards the mouse, the read loop also leaves
  the peer stream when a report slot is due, and the next step reads on (as after `rx_rounds`). The
  daemon reads new input in between, so the next read carries it; without this the reads would
  carry only the input that came before the loop ([files.md](files.md), "HID during transfers").
- **0x84 StreamAnnounce.** A longer packet of the stream follows; `receive` reads its length next.
- **0x50** is dispatched without a sequence check (FS-033).
- **`CommandStartTime` (`command_start_at`).** Every command packet received sets it; 0x50 and 0xC3 are
  handled before that point, and a duplicate is dropped before it (FS-021).

## Our file job (sending)

[files.md](files.md) "How it works" items 3 to 5 and "Throttling" items 4 to 6 describe the
behavior; the code is `jobWork` and the functions it calls. `JobOut` holds the job's state. S1 to
S3 are the labels of the jobpace findings (S3 is "Polling" above).

- **Back to back.** `Timing.job_gap` is 0, as the app's `SendfilesProcess` sends (FS-044); tests
  use 1 ms.
- **A packet not taken (S1, `jobFailed`).** Our stream is no longer active; we wait for the peer's
  0x85 (`resp_wait_since`) and resend nothing of our own, as the app (user decision P1 (a); FS-040).
  Without an 0x85 within `Timing.job_tries` x `job_retry` (40 rounds of about 1 s, FS-009) the
  job ends. After `job_rounds` failed transmits of the same packet the job ends too (FS-015). A
  packet the gate refuses ends the job at once: it never will be taken (gate finding W2-9).
- **The backup (S2, `sendJobPacket`, `job_backup`).** A copy of the last packet that went out,
  with its own TxSeq (FS-037). An 0x85 code 0 resends it first with a new grant (`sendBackup`): an
  0x84 first when it is longer than 0x800, then the backup as it was, nothing advanced; 1 ms later
  the pending packet follows on the stream the backup opened. After the last of `backup_tries` the
  pending packet goes anyway, with a new grant. A code 0 while nothing is pending resends only the
  backup (FS-038). `JobSource.again` is no longer called: a packet not taken stays built in
  `job_buf` until it goes out.
- **`jobResponse`.** A code 1 whose backup is no 0x88 (the file's data has not started) resends
  like code 0 (FS-039). A built data packet of the skipped file is not sent. A packet that is gone
  takes its failed transmits with it: they do not count for the next packet (`failed_transmits`,
  `job_resends`).
- **`cancelJob`.** The failed packet is not sent again; the canceled one replaces it, with the
  TxSeq the dropped one had.
- **Never waiting for the disk (`jobNotReady`, `jobDataReady`).** A packet whose data the reader
  has not read yet is asked for again after `Timing.job_wait_ms`, or at once when the source says
  it has more. HID and everything else go on meanwhile. `job_wait_ms` (20 ms) is longer than
  `poll_busy`, so GetState polling goes on meanwhile, as in a long `FileRateLimit` wait. Mid-chain
  the receiver waits for the packet in its read.
- **The stall limit (`Timing.job_stall_ms`, `stalled_since`, `JobSource.give_up`).** Mid-chain the
  receiver sits in its read for our announced packet, and its read fails after about 5.5 s
  (2gb-run2, FS-055). A packet not read from the disk within 3 s ends the job before that, with
  the 0x07 status 2 (gate finding G11-S2).
- **`FileRateLimit`.** A data packet waits until `tx_bucket` holds its payload. It goes out as
  built, never split or changed, and nothing more is read from the file meanwhile.
- **The resume gate (`jobGate`, `gateReadAheadBytes`; ours, 2gb-run2).** Our job stream is a chain: each
  packet announces the next, and the receiver sits in a blocking read for the next packet, its
  mouse forwarding stalled, until it comes. So the chain (re)starts (the 0x44, the backup resend
  after an 0x85 code 0, the first packet of a stream that stopped) only once the source has the
  packets after the pending one read ahead: `gateReadAheadBytes` of data, the rest of the job, or all it
  can hold. `gateReadAheadBytes` is what goes out in one receiver pause period while it forwards the mouse
  (`Timing.pace_forwarding_ms`, the case where its stall matters) at `FileRateLimit`: 5 MB = 10
  packets of 0x80000 at 50 MB/s; unlimited, as much as the source holds. After
  `Timing.job_gate_start_ms` (4 s) at the job's start, the 0x44 must still reach the receiver
  within the 10 s it accepts a job after its 0x42; after `job_gate_resume_ms` (8 s) at a resume
  it stays below the receiver's 15 s idle limit (`daemon.job_idle_ms`); then the stream starts
  anyway. Mid-chain a packet not read yet still makes the receiver wait, but only for a disk stall
  that begins during a burst.
- **`jobGranted`.** The grant for our job assigns the stream with the 0x44, and announces a long
  packet of an inactive stream with an 0x84 first (FS-035). A job canceled while it waited for the
  grant closes the request with FlushCmdReq. A grant that came while the packet is not read yet is
  given back the same way; the packet asks for a new grant once it is read.
- **Holding everything else while our stream is mid-chain (`ownStreamMidChain`,
  `deferred_mid_chain`).** Once our last packet announced the next one, the receiver sits in its
  read for it, so a SendCmd of ours gets no grant and both sides time out: in 2gb-run2 a 0x50
  mid-stream dropped the link and stalled the receiver's HID for 5.5 s (FS-055). Everything else
  waits until the stream stops: the receiver's pause (about every 0.4 s), a failed type 0, or the
  job's end ([files.md](files.md), "Throttling" item 4).
- **`jobPacketDue`.** With `HidPiggyback`, our job's next packet goes out later in this step
  (`aliveProc` calls `jobWork`) and its type 0 carries the stream's report, so no type 2 goes
  before it. If the packet does not go after all (a rate wait, data not read yet), the report goes
  as type 2 in the next step.

## The job we receive

- **Accepting a job.** A 0x44 is accepted only for our own 0x42 (`JobSink.begin`). The app never
  sends StreamId 0, so such a 0x44 is malformed and dropped (gate finding W2-6). A 0x44 of the job
  we receive, again, is the sender's backup resent and dropped as a duplicate (R4); anything else
  on that stream ends the job. A refused or canceled job's 0x44 resent is still refused
  (`job_refused`, the last two).
- **`requestPaste`** is refused while a job runs: the app's `SendDpPasteFiles` refuses while it
  sends one (FS-032; gate finding W2-8).
- **The TxSeq check (R4, `jobSeqBehind`, `jobSeqOk`, `job_rx_seq`).** A packet with (int8)(TxSeq -
  expected) < 0 is a duplicate (the sender resent its backup after an 0x85 code 0) and is dropped;
  its [0x04] is still followed. A delivered packet sets expected = TxSeq + 1 (255 -> 1). A gap
  means packets are missing: unlike the app, which accepts gaps, `jobSeqOk` cancels the job
  (`error.PacketsMissing`; FS-025). This difference from the app is deliberate.
- **`jobPacket`.** While `command_start_at` is unset, the first 0x86..0x88 sets it (FS-021).
  `job_file_left` tracks whether the job's next packet is a 0x88, the only read the app's pacing
  check runs before. The data bytes count against `rx_bucket` (`dataBytes`).
- **Canceling (`cancelIncoming`, `abortIncoming`).** The app's Cancel button sends a type 5, then
  0x85 code 2 (FS-043). While the job's stream comes in, the type 5 is sent at once: the peer's
  packet on its way fails and we leave the stream (FS-041). The 0x85 code 2 follows once nothing
  is mid-way. When the job is paused already, its stream is stopped, so the app's
  `GlAbortTransfer` returns without sending (TransferStop is set): only the code 2 goes out, no
  code 0. Its code 0 is no longer owed, so it gets no wake (gate finding G8-P1); another stream's
  code 0 still owed keeps its wake (`refuseJob`; gate finding I-P1c).
- **Held cancels (`cancels`, `holdCancel`, `dropCancel`).** Two can wait, the older first: a
  refused stream's, held while a paused job's code 0 is owed, and then the paused job's own (gate
  finding G9-P2). A third would drop the oldest; that cannot happen, since only a paused job holds
  a cancel back. A cancel is done when its code 2 went out, or when its type 5 failed: the app
  sends no 0x85 when its abort fails (FS-042; gate finding W2-7).
- **The cancel's turn in `aliveProc`.** While a paused job waits for its code 0, the code 2 of
  another stream's cancel waits too: it would use up the pause's code 0 (gate finding G8-P2). If
  that stream is still coming in, its type 5 has ended it already (`abortIncoming`). That is
  unlike the app, whose `GlAbortTransfer` returns at TransferStop and whose receive thread reads
  the stream on; nothing of ours goes out while a stream is mid-way, so following it would hold the
  code 0 for as long as it streams (gate finding G9-P1). The cancel itself is the app's: abort the
  packet on its way, then 0x85 code 2 (FS-043).
- **`disarmResume`.** No 0x85 code 0 stays allowed past the pause it belongs to (gate finding I3).

## Receiver pacing

[files.md](files.md) "How it works" item 7 describes the pause; [protocol.md](protocol.md) section
12c the wire.

- **`paceDue`** is the check the app's `GlReceiveAndWriteFile` runs before every `ReceiveFileData`
  (FS-010): the next packet of the stream is a 0x88 of the job we receive, and more than
  `paceMs` passed since `CommandStartTime`, or the writer's ring is too full for it
  (`JobSink.backlog`; the app pauses when its ring has no free chunk, FF-001 in
  [facts/files.md](facts/files.md)). The app's third reason, a writer error, ends the job here
  instead. `FileRateLimit` adds a second reason, ours: the data written ran ahead of the limit
  (the receive bucket is below zero). The pause is the same type 5 and 0x85 code 0, so the sender
  sees nothing the app's receiver would not send. The check is "below zero", not "too few for the
  next packet": a sender that keeps to the same limit itself (ours, at its default) is then never
  paused for it.
- **`Timing.pace_ms`.** The app pauses at whole seconds > 0 (`setg`) or `cmpl $0x61a81`
  (>= 400001 us), so more than 0.4 s (FS-010). `paceMs` returns `pace_forwarding_ms` (100 ms)
  instead while this PC forwards the mouse and keyboard with `HidPiggyback` off: the receive loop
  follows the job's stream to the pause and type-2 reports go only between its reads, so HID waits
  that long (2gb-run2: 412 ms gaps, FS-055). It is the same pause, only sooner, and costs about a
  fifth of the throughput meanwhile. With `HidPiggyback` on every read carries a report, so the
  app's `pace_ms` applies.
- **`pauseIncoming`** (FS-022). The type 5 ends the job's stream (the app's `GlAbortTransfer`: the
  peer's packet on its way fails, so it waits for our 0x85); then the app's `SetPausedStreamId`
  (`paused_stream`) and `ClearCmmandStartTime` (`command_start_at` = null). The 0x85 code 0 goes out with
  the next transmit slot, after the stream ended and the writer's ring is half free. It returns
  true when the type 5 passed. A failed type 5 is a job error and no 0x85 goes out, as in the app;
  nothing ended the stream, so it is followed on and its packets are dropped like a refused job's.
- **The code 0 in `aliveProc`** goes out once the paused job's stream has ended (FS-022). Packets
  queued before it (0x50, acks, clipboard, 0x53) use the pause first; it goes before a cancel of
  another stream, because the code 0 answers the pause's type 5 and the cancel brings its own.
  While the writer's ring is not half free yet the code 0 waits, as the app's waits for its drained
  ring; the writer's eventfd wakes the loop when it is, and `aliveProc` runs every 100 ms anyway.
- **The receive bucket (`newRxBucket`, `pace_resume_at`, `pace_need`).** With `FileRateLimit` the
  code 0 waits until the receive bucket is half full again (100 ms worth) and holds at least the
  next packet. `newRxBucket` holds twice as much as `newBucket` (200 ms worth), and a pause
  resumes at half of it: a sender limited to the same rate bursts at most its own depth (100 ms
  worth) after a pause, which then never runs this bucket dry, and the bucket keeps filling while
  the sender comes back (its grant, the backup), so no time is lost. One full bucket would pause
  such a sender after every burst; resuming at one packet would pause every few packets.
  `newBucket` is a full bucket at the configured limit, 100 ms worth and at least one of our
  largest packets.
- **`rxLimited`.** The received job is rate limited only when a limit is set and pacing is on:
  without pacing there is no app-shaped way to slow the sender, so the receive side is not
  limited.
- **During a peer stream (`continueChain`, `receive`).** The pacing check runs before every read
  of the job's next 0x88; the type 5 is the one thing of ours that goes out mid-stream.

## HID reports

[safety.md](safety.md) "HID reports" and "HID piggyback on types 0, 1 and 4" hold the rules;
[files.md](files.md) "HID during transfers" the measurements.

- **`hid_gap_ms` (10 ms), never faster than the app.** The app's `HidCmdProc` drains its queue
  with `RunHidCmd` then usleep(1000), and `IssueHidCmd` itself waits up to 10 ms for a GetState
  piggyback before it sends a type 2: about 1..11 ms per report. Its usleep(10000) runs only after
  a release-all, and `ReceiveCtrlAltDel` sleeps 10 ms between its reports (FS-017). Only the
  crossing stream's reports ride on other commands (`Settings.hid_piggyback`).
- **`sendHid`.** The app's `IssueHidCmd` does not wait for the transmit lock (FS-050), so HID
  reports go out between polls even while a transmit request waits for its grant.
- **Owed resets.** When the transport owes a Reset Recovery (`error.RecoveryPending`, gate finding
  G6-T1), nothing was sent: the report is kept (a release above all) and tried again after
  `recovery_retry_ms`, once the reset has run. Only a release may run an owed reset early (gate
  findings G7-T2, G8-T1): with something held on the other PC, `release_waiting` lets the owed
  reset run (at most once per 10 s, for this release only), or the other PC auto-repeats the key
  for up to 10 s.
- **Errors.** A report may have reached the other PC before the error, so what it would hold
  counts as held; an error never clears `hid_held`. A gate refusal never reached the wire. When
  the device is gone `hid_held` survives and the releases go out after the reopen. A failed release
  is tried once more (the transport already ran the Bulk-Only reset recovery), then given up (it
  stays marked held), and the next one goes: the app runs its releases independently (FS-050).
- **`abortHid`.** What is left of the sequence is replaced with the releases for what is held, so
  a press is always followed by its release (stop, send error, device loss).
- **`requestHid`** is not bound to the link: the app's ForceConnected crossing sends reports
  without one. It is refused inside a Ctrl+Alt+Delete sequence (gate finding D2-3).
- **Piggyback (`piggybackTake`, `piggybackDone`, `stream_carry`).** The transport's hook asks for the
  stream's next report for a type 0, 1 or 4 command at its slot. Never while a batch, a release
  sequence or Ctrl+Alt+Delete is pending: those go as type 2 only, so a release keeps the type-2
  retry and the early owed reset. A report the gate would refuse stays for the type-2 path, which
  ends the stream. After the command: not sent (the CBW never went out), it is offered again first;
  passed, it is on the wire; failed, it may have reached the other PC (the app completes the
  request whatever the result, FS-050), so it counts as held, and a report that may have changed a
  key or button goes out again first as a state copy with motion and wheel zeroed (`stateResend`;
  idempotent; a lost motion is not worth a resend).
- **`sendStream`.** With `HidPiggyback`, mid-way through a peer stream the next step reads on and
  that read carries the report, so no type 2 goes between the reads of a stream, as in the app.
- **`nextSlot`.** A piggybacked report's next slot stays on the `gap` grid, so a report that waited
  for a command does not push the next one back: reads every 9.8 ms would otherwise carry a report
  only every other read, about 20 ms apart. The average stays one report per gap
  (`MouseReportMs`); the app's own reports go 1..11 ms apart.
- **Ctrl+Alt+Delete (`cad_reports`, `sendCad`).** A 0x52 types Ctrl, + Alt, + Delete, Delete up,
  all up, in the shape our HID rule allows. The app's own reports also put Ctrl and Alt in the key
  slot (`02 01 E0`, `02 05 E2`; the bridge ignores E0..E7 in a slot), and its fifth report types
  Ctrl+Alt+A (`02 05 04`, a slip): both are left out (FS-018). The reports go between the reports
  of a mouse stream, like the app's `IssueHidCmd` calls, which bypass the forwarding gate. A
  failure releases whatever got through. One sequence at a time; another 0x52 meanwhile is dropped
  (the app's 7-slot HID ring would drop most of it too). It is off unless allowed
  (`AllowPeerCtrlAltDel`, gate finding W-3), never runs while stopping, and runs at most once per
  `cad_gap_ms`, so a peer cannot hammer it; a refused one is logged at most once per `cad_gap_ms`
  (gate finding D2-2).

## Clipboard streams (sending)

- **`clipChunk`** is the peer's MaxPacketSize (and our cap) minus the 0x18 header, in whole UTF-16
  code units.
- **`clipStep`.** After the header went out with a grant the stream is active, so its data packets
  go without SendCmd (FS-035), one per step (an image can be 128 of them): mouse reports go out
  between them, and nothing else is transmitted until the stream ends, because its receiver reads
  the packets of the stream in a row (FS-019). A failure closes the half-sent stream on the device
  with FlushCmdReq, as after a failed transmit; the link stays. Each packet counts as traffic, so
  the link stays up during a long stream (gate finding G3-W1): the app refreshes its AliveTime
  this way only during file transfers (FS-035); for the clipboard it is ours, and still inside the
  3 s 0xC3 rule (review finding FW4-4).
- **Formats.** Only text (format 7) and DIB images (format 2) are sent (gate finding G3-W6); no
  image goes to a peer whose ConnectType is 4 (FS-034).
- **`requestMouseCross`** is refused while unlinked: the app sends a 0x50 only while connected
  (FS-033).
- **Received format 1** (the peer has files to paste) is not gated by clipboard sharing (FS-030).

## Bulk-Only reset recovery

- **`noteOwedResets`.** An owed Reset Recovery that ran at the top of a command is counted and
  logged like the others, with the end of the wait (gate finding I4).
- **`noteRecoveryPending`** logs one line per wait for an owed Reset Recovery; polls would repeat
  it every few ms.
- **A Bulk-Only reset may race a switch**: see [known-issues.md](known-issues.md), "The bridge
  vanishes after a switch press".

## Stop

- **`beginStop`.** A HID sequence in progress ends with its releases before the stop completes. A
  Ctrl+Alt+Delete sequence too: its rest is dropped and what it holds is released (gate finding
  W-1). A job coming in mid-way is canceled, because nothing of ours (the 0xC2) can go out before
  its stream ends; its type 5 ends the stream. A job we send is canceled too: its next packet is
  the canceled last one (flags 0x03, [0x04] 0), which ends the chain, and the 0xC2 waits for that
  (gate finding G11-S1). The 0xC2 is the app's `GlDestroyHostBridgeAp` (FS-048). Unlinked, there is
  nothing to tell the peer, and a pending DpConnect attempt is abandoned.
