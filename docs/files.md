# File transfer (phase 3c)

You can copy files and folders from one PC to the other through the link, with the macOS app's
protocol. One PC offers the files and the other PC pastes them. The protocol details and their
fw.asm evidence are in `docs/files-re.md` and protocol.md 8.10–8.11.

## Use

On the PC that has the files:

```sh
ugreen-link files send ~/Pictures/trip ~/notes.txt    # offer them (0x41 format 1 to the other PC)
```

On the other PC:

```sh
ugreen-link files paste                              # into a new folder under PasteDir (printed)
ugreen-link files paste ~/in --policy rename          # 0x42: "send me your files" into ~/in; shows progress
ugreen-link files paste . --policy rename --no-wait   # rename copies; do not wait
ugreen-link files status                              # what is offered, the running job, its progress
ugreen-link files cancel                              # stop the running job (either side)
ugreen-link files policy rename                       # = config set FileMode (ignore | overwrite | rename)
ugreen-link files limit 20                            # = config set FileRateLimit (MB/s; off = unlimited)
```

- **What gets offered:** `send` replaces the previous offer, which lasts until the daemon stops.
  The other PC can paste it any number of times.
- **Automatic paste:** set `[ugreen-link] AutoPasteDir=/home/you/Incoming` (an absolute folder),
  then run `ugreen-link files auto on` once the link is up. Until the link drops, each offer from
  the other PC is pasted into a **new** folder `Incoming/YYYYMMDD-HHMMSS` (local time), at most one per 2 s.
  Nothing in `Incoming` or anywhere else is overwritten or merged: automatic pastes always use
  `rename` inside their own new folder. Without `files auto on` an offer is only logged. (The app
  has no automatic paste; this is ours, made safe after gate P3 F-1: any peer can make an offer.)
- **Existing files** follow `FileMode`, as in the app:
  - `ignore` skips them.
  - `overwrite` replaces them. This is the app's default.
  - `rename` keeps both copies, with the number before the last dot: `a.txt` becomes
    `a(0001).txt`, and a folder becomes `Name(0001)`.
- **What is sent:**
  - Regular files and folders, including hidden files (only `.DS_Store` is skipped, as in the app).
  - Symlinks, devices and FIFOs are skipped, as are unreadable entries.
  - The paths you name on the command line are resolved (a symlink you name is followed); inside
    them, symlinks are never followed, also not if one is swapped in after the offer.
  - Modification and access times are kept, to the second.
- **Progress:** `paste` prints `N / M files copied, X MB of Y MB size copied, P%, R MB/sec` lines.
  With `--json` it prints status objects instead. `watch --events transfer` shows `offered`,
  `paste_requested` and `done` / `canceled` / `error` events.
- **Exit codes:** 0 done, 6 not linked, 7 busy, 8 the other PC sent nothing within 10 s,
  10 canceled, 1 error.
- **Errors** use the app's wording: "Not enough space on disk to copy", "File(s) not found",
  "Filename is too long", "File size is larger than 4GB" (FAT targets), "Error writing file".

## How it works

1. **The offer.** `send` walks the paths in the app's order:
   1. The selected folders, each one pre-order: the folder itself, then its subfolders, then its
      files (sorted by name).
   2. Then the selected files.

   It sends 0x41 format 1, which says "I have files" without any names.
2. **The paste.** The other PC sends 0x42. It accepts a job only within 10 s of its own 0x42; any
   other 0x44 is refused.
   - A 0x42 that has not gone out yet (waiting for the link, or for its grant) is dropped when the
     paste ends: the daemon's 10 s limit, `files cancel`, or the session's own relink limit (6 s
     from the link drop, checked between DpConnect attempts). If its grant comes after that, the
     request is closed with FlushCmdReq and nothing is sent (gate P3 r6 I2).
   - `files paste` without DIR removes the new folder again when the 0x42 cannot be queued.
   - The PC asked answers with its offer; with nothing offered, with an empty job (0x44 with no
     files, which the asking side reports as "File(s) not found"). The empty offer allocates
     nothing, so it cannot fail (`files.Offer.empty`; before 0.2.1 a failure there would have
     returned without a log line). When the job cannot start (a send already runs, or the session
     refuses it), the daemon logs `files: cannot start sending: ...` and the 0x42 stays
     unanswered: the protocol has no refusal for a 0x42, and the asking PC's own 10 s limit ends
     its paste.
3. **The job.** The PC with the files sends it on one stream, with TxSeq 1, 2, …, 255, 1, …:
   1. 0x44: the totals.
   2. For each folder, 0x87; for each file, 0x86 followed by its 0x88 data.
   3. 0x07 at the end. The receiver acks it with 0x85 code 4.

   Every packet announces the next one's length, so the data goes out in the open stream without
   a grant.
4. **Interleaving.** Other packets can go out between job packets: mouse crossing, clipboard,
   acks, but only while the job's stream is stopped (the receiver's pause, a packet not taken; see
   "Throttling" item 4). After one of them the job continues with a new grant, and a 0x84
   StreamAnnounce comes before a long packet (`GlTransmitPacket` @0x18959).
5. **Pause and resume (sender, as the app; user decision P1 (a)).** If the other PC does not take a
   packet (the app's receiver pauses about every 0.4 s with a type 5 abort), the sender sends
   nothing of its own again. It keeps polling and waits up to 40 s for the other PC's 0x85
   (`GlTransmitPacketEnd` @0x18ca8..0x18d61); without one the job ends.
   - **Code 0** (resume): first the *backup* goes out again, the last packet that was taken, with
     its own TxSeq, after a new grant and with a 0x84 first when it is longer than 0x800 (up to 3
     tries, @0x18dc3). 1 ms later the packet that was not taken follows on the stream the backup
     opened (`TransmitDataWithResp` @0x16e48). The receiver drops the backup if it already had it
     (TxSeq check). A packet not taken 3 times ends the job.
   - A code 0 while nothing failed resends only the backup (`ReceiveData` @0x195b6).
   - **Code 1** skips the file; when the backup is not a 0x88 (the file's data has not started) it
     resends like code 0 instead, as the app does (@0x18d87).
   - **Code 2** cancels the job.
   - A packet the gate refuses ends the job at once.
   - The receiver here pauses the sender like the app (item 7); the sender side handles a pause
     from either receiver the same way.
6. **Receiving a stream (filetest-1 wedge).** The receiver follows the job's stream packet after
   packet, each read the length the previous packet announced ([0x04]), until the last packet, a
   packet announcing nothing, or a failed read, like `ReceiveData` @0x18fd0..0x1921a:
   - After 64 packets it leaves its read loop so the daemon can do other work (while it forwards
     the mouse with `HidPiggyback=1`, also whenever a report slot is due: "HID during transfers"),
     but the very next step reads on, without a GetState poll in between (the bridge did not show the next packet of
     the stream in GetState in the filetest-1 log, so the stream stalled).
   - While a stream comes in, this PC transmits nothing of its own: no 0xC3, no 0x50, no acks, no
     clipboard, no 0x42, no job packets (a SendCmd while the other PC's next packet is pending made
     the bridge fail that packet; that started the wedge). Mouse and keyboard reports still go out.
     The only exception is the type 5 of a pause or a cancel, which is what ends the stream. The end
     of the stream counts as traffic at the moment it ends.
   - A failed read ends the stream: the next read is 0x800 again, never the length announced
     before (a long read against the sender's next 0x84 was the second failure of the wedge).
   - Packets with a TxSeq behind the expected one are the sender's backup resent: dropped, the
     stream followed on (@0x1922f). A gap (TxSeq ahead) cancels the job: data would be missing.
   - Canceling or refusing a job while its stream comes in sends the type 5 first (it ends the
     stream), then the 0x85 code 2. A stop does the same before its 0xC2.
7. **Pacing (receiver, as the app; user decision R5 (a)).** On by default
   (`[ugreen-link] ReceiverPacing=1`; set 0 to turn it off if it misbehaves). Before each read of
   the job's next 0x88, if more than 400 ms passed since `CommandStartTime` (or the writer's ring
   is full, "Throttling" item 1), the receiver pauses the sender (`GlReceiveAndWriteFile`
   x536b..0x54b3). While this PC forwards the mouse and keyboard to the other PC, each read of the
   stream carries the next report (`HidPiggyback=1`, the default, as the app: "HID during
   transfers" below), so the app's 400 ms costs the cursor nothing. The trade-off: anything of ours
   that needs a transmit during the transfer (a 0x50 crossing, a clipboard change) waits for the
   pause, up to about 0.4 s. With `HidPiggyback=0` the reports go only between the stream's reads,
   so the limit is 100 ms while forwarding (ours; 2gb-run2 measured 412 ms gaps at 400 ms, about
   110 ms at 100 ms), at the cost of about a fifth of the throughput meanwhile.
   1. It sends type 5 (`GlAbortTransfer`). That ends the stream: the sender's next packet is not
      taken, and the sender waits for an 0x85 (item 5).
   2. The app then waits until its writer ring has 15 free chunks and at most 10 ms more. Here
      the code 0 waits until the writer thread's ring is half free again ("Throttling", item 1).
   3. It sends 0x85 code 0 to the job's StreamId, with a normal SendCmd and grant
      (`ReceiveFileData` x4cbe). Packets of ours queued while the stream came in go first
      (item 8).
   4. The sender resends the backup (dropped by TxSeq when it was already taken, taken when the
      type 5 dropped it in the bridge), then the packet that was not taken, and streams on.

   `CommandStartTime` is set by every command packet received (the 0x44 starts it) and, while
   unset, by the first 0x86..0x88 taken; each pause unsets it. So a long file pauses about every
   0.4 s of streaming, the 0x87, 0x86 and 0x07 packets never wait for a pause, and a small job
   never pauses. In the simulator a 300-packet job of 3.3 s pauses 7 times, each pause takes about
   10 ms plus one grant on each side, and every byte arrives once. A failed type 5 ends the job
   with an error and sends no 0x85 (x5539); the stream is followed to its end and dropped.
   Canceling during a pause sends only the 0x85 code 2 (the stream is already stopped, no second
   type 5, no code 0). A second stream refused during a pause gets its type 5 at once if it is
   mid-way (unlike the app; docs/protocol.md 12c), and its code 2 after the pause's
   code 0; if the paused job is canceled meanwhile, both code 2 go out, the older first. `FileRateLimit` adds a second reason for the same pause, ours: the received
   data ran ahead of the limit; its code 0 then waits until the limit allows more ("Throttling").
8. **Sending while receiving.** The pauses are when this PC's own packets go out during a job: a
   0x50 (moving the cursor to the other PC), a clipboard change, acks or a 0x53 asked for while the
   job's stream came in go out in the next pause, before the 0x85 code 0, so within about 0.4 s
   (tested in the simulator: `bridge_sim.zig`, "R5: a 0x50 and a clipboard text ... go out in a
   pause"). A job with pacing off still holds them until it has arrived.
9. **Cancel.**
   - The sender marks its next packet as the last one (flags 0x03) and sends no 0x07. A cancel
     while a packet waits for the other PC's 0x85, or while the backup resend after a code 0
     waits for its grant, drops the backup and the packet not taken: the canceled packet goes
     instead, with the TxSeq the dropped one had.
   - The receiver sends type 5 (abort) and then 0x85 code 2, as the app's Cancel button does. The
     partial file is removed, and the packets still queued for the writer are dropped, so no file
     is published after the cancel (gate P3 r9 G9-W3) beyond the one whose packet the writer is
     writing at that moment; files published before stay. The same holds when the job fails or the link goes down.

## Throttling

A 200 MB job at the link's full speed (about 115 MB/s) made the desktop of the receiving PC lag:
the disk was busy with a burst of writes. None of this is in the app, which copies as fast as it
can. Five things keep a transfer in the background. Defaults first; each can be changed in
`[ugreen-link]` (`ugreen-link config set KEY VALUE`; a running daemon applies it at once).

| Key | Default | Values |
|---|---|---|
| `FileRateLimit` | `50` | MB (10^6 bytes) per second, 10..10000; `0` or `off` = unlimited. (Below 10 the sender's wait between two packets of one stream holds up the receiving PC's loop, and the mouse it forwards, for up to about 1 s; gate P3 r8 G8-P3.) `config set` refuses 1..9; a 1..9 already in the file (written before the minimum) is read as 10 with a warning that names the line, the old value and 10 (daemon start, `config get`); `ugreen-link files limit 10` updates the file (G9-C1). Also `ugreen-link files limit [MBps\|off]`. |
| `FileIoPriority` | `idle` | `idle`, `low`, `normal` |
| `ReceiverPacing` | `1` | the receive side of the limit needs it (item 7 above) |

1. **Disk I/O priority (`FileIoPriority`), both sides, never the daemon thread.** Received files
   are written on a
   writer thread of their own (`src/file_writer.zig`); the daemon thread hands each job packet
   over, copied: a 0x88 into one of 8 data slots of 0x80000 bytes (4 MiB), a 0x87, 0x86 or 0x07
   into one of 4096 small slots of 0x800 bytes (8 MiB); one queue of descriptors keeps them in
   order. While a job is received, the **writer thread**
   lowers its own I/O priority with the raw `ioprio_set` syscall (`IOPRIO_WHO_PROCESS`, who 0 = the
   calling thread): `idle` = `IOPRIO_CLASS_IDLE` (the disk serves the writes only when nobody else
   needs it), `low` = best effort level 7 (the lowest normal level; use it if `idle` stalls a
   transfer on a disk that is always busy), `normal` = left alone. The value from before
   (`ioprio_get`) is put back when the job ends, fails or is canceled, also when the daemon stops
   during a job (the thread aborts the job, removes the partial file and restores, then exits). If
   the kernel refuses (EPERM in a sandbox, for example) the daemon logs it once and the job runs at
   the normal priority. If putting the old value back is refused, class NONE level 0 is set instead
   (the priority follows the nice value), so the next job never saves the lowered value as the one
   to go back to; if that is refused too, the writer is not lowered again until the daemon
   restarts (gate P3 r8 G8-P5).
   - The **daemon thread's** priority is never lowered (gate P3 r8 G8-P4): it forwards the mouse
     and keyboard to the other PC (a report every few ms) and answers the bridge's grants (a 6 s
     CDB timeout); an `IOPRIO_CLASS_IDLE` request can wait from 200 ms to 10 s on a busy disk, and
     the cursor would freeze that long. Its CPU priority is left alone for the same reason.
   - **Sending:** the files are read on a reader thread of their own (`src/file_reader.zig`,
     item 6), which lowers its own I/O priority the same way (get, set, the value from before put
     back when the job's reading is over, fails, is canceled, or the daemon stops; refusals logged
     once). The daemon thread never calls `ioprio_set` on either side.
   - It covers disk I/O only. The USB traffic to the bridge (usbfs) is not block I/O, so the link
     itself is not slowed down. The writer's `write`, `sync_file_range` and `fsync` run at the lower
     priority; the kernel's own writeback threads write much of the received data, which is why the
     limit and the writeback cadence below matter more for writes. The daemon's own CPU during a
     transfer is small (item 4).
   - With `ReceiverPacing=1`, fewer than 3 free data slots (or fewer than 256 free small slots)
     pause the sender before its next 0x88 (type 5; the 0x85 code 0 once both queues are half free
     again; counted in `backlog_pauses`), as the app's receiver pauses on a full writer ring
     (`GlReceiveAndWriteFile` @0x53e8). Only 0x88 can be paused (as in the app); the 0x87, 0x86
     and 0x07 that come meanwhile (a run of folders or empty files while the writer syncs the file
     before) go to the small slots.
   - **The daemon thread never waits for the writer** (gate P3 r9 G9-W1). If a queue is full all
     the same, the packet is not taken and the job is canceled (type 5 + 0x85 code 2), with the
     reason "the disk did not keep up: the writer's queue was full". With pacing on that needs
     more than 4096 folder or empty-file entries queued behind a disk that takes none of them.
     **With `ReceiverPacing=0` nothing pauses the sender,** so a disk slower than the link fills
     the 8 data slots and the job is canceled; the reason then says to set `ReceiverPacing=1`.
2. **Bandwidth cap (`FileRateLimit`).** A token bucket: the limit in bytes per second, holding at
   most 100 ms worth (at least one packet; 5 MB at the default), full at the start of each job. Only
   file data (the 0x88 payload) counts.
   - **Sending:** before each 0x88 of our job goes out, it waits until the bucket holds its payload.
     The packet goes out as it was built, never split or changed; nothing more is read from the
     file meanwhile, so reads keep to the limit too. The wait is a gap between two packets of the
     open stream (as the app's own file reads make), about 6 ms per packet at 50 MB/s against a
     115 MB/s link.
   - **Packet size (sending; ours, the app always uses its max packet size):** at the job's start
     the data packet length is set to what the limit lets through in 10 ms, rounded down to the
     app's 0x800 steps, at least 0x800 and at most the peer's MaxPacketSize (0x80000): 0x7A000 at
     50 MB/s, 0x18000 at 10 MB/s, 0x80000 unlimited (`throttle.packetForRate`, `jobChunk`). It is
     fixed for the job. The receiver sits in a blocking read for each packet of the stream; at the
     limit one packet takes about 10 ms, so the gap between the HID reports that ride on those reads
     stays near 10 ms ("HID during transfers"). With 0x80000 packets at 10 MB/s it was about 52 ms.
     The lengths are ones the app's receiver reads anyway (any multiple of 0x800 up to its
     MaxPacketSize, `ReceiveData` @0x19210), and the gate's packet rules are unchanged.
   - **Receiving:** when the data written runs ahead of the bucket (it is below zero), the next
     0x88 is preceded by the R5 pause: type 5, and the 0x85 code 0 only once the bucket is half full
     again (and holds at least the next packet). That is the app-exact way to slow a sender: the
     app's receiver pauses the same way when its writer ring is full and waits until it has drained
     (`GlReceiveAndWriteFile` @0x53e8, @0x543e..0x5473), so an app sender sees nothing new. The
     receive bucket holds 200 ms worth, so a sender that keeps to the same limit (ours, at the
     default) is never paused for it; an app sender (no limit) is paused about once per 100..200 ms
     worth of data. Pauses for the rate count in `rate_pauses` (also in `pauses`).
   - **Without pacing (`ReceiverPacing=0`) the receive side is not limited:** there is no other
     app-shaped way to slow the sender down. The sending side's limit applies regardless.
   - Tested in the simulator (`bridge_sim.zig`, "FileRateLimit"): a job limited to L takes size / L
     (within 15%) on the sending and on the receiving side, the receiver gets byte-identical data,
     the receiving side pauses only with type 5 + 0x85 code 0, and a limit above the link's speed
     changes nothing on the wire.
3. **Writeback.** The receiver starts writeback every 4 MiB of a file (`sync_file_range` with
   `SYNC_FILE_RANGE_WRITE` only, never the WAIT flags, so the writer never waits for it) and
   drops the pages written back two steps (8 MiB) behind from the page cache
   (`posix_fadvise(POSIX_FADV_DONTNEED)` through the raw `fadvise64` syscall); after the final fsync
   a file of 4 MiB or more is dropped again from offset 0 (a drop behind skips pages still under
   writeback when the disk is slower than the link). Dirty data stays at a few MiB instead of
   piling up until the kernel flushes hundreds of MB at once, and a large transfer does not push the
   desktop's working set out of the page cache. The sender's reader drops what it has read, 4 MiB
   at a time behind its read position and the rest when the file is closed; files under 4 MiB are
   not touched. It gives no `POSIX_FADV_SEQUENTIAL` (it did before the reader thread): the reader
   buffers 8 MiB ahead itself (item 6), so the kernel's doubled read-ahead window adds nothing, and
   under memory pressure (2gb-run2: swap, a 2 GB send) speculative pages beyond the read position
   are the first to be evicted before use and read again, which is read amplification. The kernel's
   normal read-ahead stays. The disk bytes read per job are logged against the bytes sent
   ("files: disk read X MB for Y MB sent"; /proc/self/io of the whole process, so swap-in of the
   daemon's own pages counts too, UNVERIFIED how much of the 2gb-run2 excess that was).
4. **No other transmit while our stream is mid-chain (2gb-run2).** Once a job packet of ours
   announced the next one, the receiver sits in its read for it. A SendCmd of ours at that point
   (a 0x50 crossing, an ack, the clipboard) got no grant on the hardware: after 4 s the link was
   dropped, and the receiving PC's read failed only after 5.5 s, stalling its mouse forwarding for
   that long. Everything else that needs a transmit now waits until the stream stops: the
   receiver's pause (about every 0.4 s), a packet not taken, or the job's end. A crossing then
   waits at most about 0.4 s (0.1 s when the receiver is ours, forwards the mouse and has
   `HidPiggyback=0`; with the peer's `ReceiverPacing=0` until the job ends; the crossing gives up
   after 5 s and the cursor stays). Counted as `deferred_mid_chain`. The hold also covers
   local vendor commands (SwitchUFP, KmKey), which are not SendCmds: broader than the evidence,
   kept for safety. A daemon stop cancels our job first (its next packet is the canceled last one,
   which ends the chain), then sends its 0xC2 (gate P3 r11 G11-S1).
5. **Polling while sending (S3, as the app).** While our job stream goes out back to back, no
   GetState goes between its packets: the app pauses its polling while its own stream is active
   (`GlTransmitPacket` @0x18a7c) and resumes when the stream ends or a packet is not taken
   (@0x18c5a). Here polling resumes as soon as anything else needs the bridge (a transmit of ours,
   a packet not taken, a backup resend) or the next packet is more than one busy poll interval
   (10 ms) away (a long `FileRateLimit` wait). Nothing else changes on the wire. In the simulator a
   200 MB send (0x80000 packets, 4 ms each) issues 11 GetStates instead of 98 (6.8/s instead of
   59.9/s). The daemon's own CPU per MB did not change measurably in that benchmark (about 0.35 ms
   per MB for both sessions and the simulated bridge, mostly copying): GetState polling was never a
   CPU cost that matters; the lag came from the disk.
6. **Read-ahead and the resume gate (sender, 2gb-run2).** Under memory and swap pressure one
   0x80000-byte read took seconds. On the daemon thread that stalled this PC's mouse forwarding,
   and, because each job packet announces the next one ([0x04]) and the receiver then sits in a
   blocking read for it, the **receiving** PC's loop and its mouse forwarding too.
   - **Read-ahead.** A reader thread opens the job's files in order (below the pinned root, no
     symlinks, still a regular file) and reads each one ahead into a ring of 16 chunk buffers
     (16 x 0x80000 bytes = 8 MiB, allocated once at the first send); one queue of items (opened,
     open failed, a chunk, a short read) keeps the order, at most 64. The daemon thread builds the
     packets from it as before (same bytes, same backup copy) but never waits: a packet whose file or
     chunk is not read yet is asked for again after 20 ms, or at once when the reader's eventfd says
     it has read more (it is in the daemon's poll set). HID reports and everything else go on
     meanwhile (`job_data_waits` counts these waits). A 0x85 code 1 drops the file's queued chunks
     and the reader stops reading it; a cancel or the job's end stops the reader (it closes its
     file); a file that shrank ends the job with 0x07 status 2 at the same packet as before.
   - **Resume gate.** Our job stream is inactive at the job's start and after every receiver pause
     (its type 5 makes our next type 0 fail; the receiver's 0x85 code 0 brings the backup resend).
     Before the chain starts again (the 0x44, the backup resend, the first packet of a stopped
     stream) the packets after the pending one must be read ahead: one receiver pause period while
     it forwards the mouse with `HidPiggyback=0` (100 ms, item 7 of "How it works"; the shortest
     pause period of a receiver of ours) at `FileRateLimit` (5 MB = 10 packets
     of 0x80000 at 50 MB/s; unlimited: as much as the ring holds), or the rest of the job, or a full
     ring. So the receiver enters its chained reads only with data ready for its next pause. The gate
     waits at most 4 s at the start (the receiver takes a job only within 10 s of its 0x42) and 8 s
     at a resume (below its 15 s idle limit, "Safety"), then the stream starts anyway
     (`gate_waits`, `gate_timeouts`). Mid-chain, a chunk not read yet still makes the receiver wait
     in its read (the protocol has no way around it; a [0x04] of 0 mid-file would end the job). The
     gate covers one 100 ms pause period; any other receiver (one that does not forward the mouse,
     or forwards it with `HidPiggyback=1`) pauses only every 400 ms, so with a disk slower than the cap (run 2: about 20 MB/s under memory pressure)
     such mid-chain waits are likely, not rare. They are bounded: a packet not read within 3 s
     (`job_stall_ms`, below the receiver's ~5.5 s read failure) ends the job with the 0x07 status 2,
     the app's shape for a file that shrank after its length was announced (@0x15ee4), logged as
     "the disk did not deliver the next packet" (`job_stalls`; gate P3 r11 G11-S2). Tested in the simulator (`bridge_sim.zig`,
     "resume gate"; `daemon.zig`, "files (resume gate)", "files (reader thread)").

## HID during transfers

The PC that forwards the mouse and keyboard to the other PC (crossing) keeps doing so while a file
job streams. With `HidPiggyback=1` (the default, as the app's `GlIssueScsiCommand` @0x8d22) each
report rides in the CDB of the next transmit, receive or GetState command that goes out at its slot
(docs/safety.md "HID piggyback on types 0, 1 and 4"); type 2 carries it only when no such command
goes out (a quiet loop, a sender waiting for its rate bucket). So a PC that receives a job sends a
report with nearly every chained read of the stream instead of only between its reads, and a PC
that sends one rides its reports on its own job packets. Releases (stop, send error, device open),
`debug hid` batches and Ctrl+Alt+Delete always go as type 2. The slots stay on the `MouseReportMs`
grid: one report per 10 ms on average, never two closer than 5 ms. The daemon reads new input only
between two steps of its loop, so while it forwards the mouse the receive loop leaves the stream
whenever a report slot is due (the next step reads on at once, no GetState in between, as after 64
packets): the next read then carries the newest input, not the input from before the loop. No type 2
goes between the reads of a stream.

What the receiver waits for in a read is one packet of the stream, so the gap between two reports is
about one packet time. At the link's speed a 0x80000 packet takes about 4.6 ms; at `FileRateLimit`
the packets are sized to about 10 ms ("Throttling" item 2), so the gap stays near 10 ms at any
rate.

Measured in the simulator (`bridge_sim.zig`, "HID during transfers"; real packet times: 115 MB/s
link, packets at a tenth of their size with time scaled to match; a mouse that moves throughout,
its motion reaching the stream only between the forwarding PC's steps, as the daemon reads it; 2 s
of a running job; the gaps between consecutive reports the forwarding PC sends, type 2 and
piggybacked):

| Forwarding PC | Rate | `HidPiggyback=1`: worst / median | `HidPiggyback=0`: worst / median | Throughput 1 / 0 |
|---|---|---|---|---|
| receives | unlimited | 19 / 9 ms | 116 / 14 ms | 107 / 97 MB/s |
| receives | 50 MB/s | 20 / 10 ms | 128 / 10 ms | 50 / 50 MB/s |
| receives | 10 MB/s | 19 / 9 ms | 119 / 10 ms | 9.9 / 9.9 MB/s |
| sends | unlimited | 14 / 9 ms | 14 / 13 ms | 107 / 107 MB/s |
| sends | 50 MB/s | 15 / 10 ms | 14 / 10 ms | 50 / 50 MB/s |
| sends | 10 MB/s | 11 / 10 ms | 11 / 10 ms | 9.9 / 9.9 MB/s |

With `HidPiggyback=0` the receiving PC's reports go only between its chained reads, so its worst gap
is the receiver's pause period (100 ms while forwarding, plus the pause); its median is low because
many reports go during the pauses. Unlimited, piggyback on is also faster: the receiver pauses the
sender every 400 ms instead of every 100 ms. At 10 MB/s with data packets of the max size (before
"Throttling" item 2) the receiving PC sat about 52 ms in each read: 55 / 52 ms even with piggyback.
With a mouse whose report waits at every slot (`AlwaysMoving`) the numbers are the same within
3 ms. Without leaving the read loop at a due slot, the reads would carry only the input from before
the loop: about 400 ms gaps at the receiving PC (the old "2gb-run2" test had become vacuous that
way; it now counts piggybacked reports and feeds input between steps).
UNVERIFIED on the hardware (docs/hardware-test-mouse.md, M7).

## Safety

- **Files appear only when complete.** Each file is written to a hidden temporary file in its
  folder (`.name.ugreen-part-N`), synced, then renamed to its name: atomically over the old one
  with `overwrite`, never over anything otherwise. A cancel, a lost link or an error removes only
  the temporary file, so the file you had stays as it was (gate P3 F-3). An overwritten file gets
  mode 0644 and its hard links to other names are not written through.
- **The job must keep its word.** More files, or more bytes, than its 0x44 announced cancel it, as
  does running out of space (checked again before each file, with 1 MiB to spare). A job that sends
  nothing for 15 s is canceled. Time while this PC holds the sender (a pause of ours) or the
  writer still has packets to take does not count (gate P3 r9 G9-F1); instead, a writer that takes
  none of its queued packets for 15 s cancels the job with "the disk did not take the data for
  15 s". (A write that never returns, a dead USB stick for example, keeps the job closing until it
  does; the daemon thread goes on.) An early 0x07 with files missing is reported as a failure.
- **Received names.** The app's receiver joins the received names as they come (files-re 4.2). Ours
  never writes outside the folder you paste into:
  - `..`, `.`, `/`, NUL or control characters in a name cancel the job.
  - So do DEL, C1 controls and the bidi controls U+202A..U+202E, U+2066..U+2069 (names that would
    look different in a file manager); the sender skips such names too.
  - Every folder below the target is opened with O_NOFOLLOW, so a symlink planted there is never
    followed.
  - Files are created with O_NOFOLLOW, and new ones with O_EXCL.
- **Unrequested jobs.** A peer cannot push files without your paste: an unrequested 0x44 is
  refused.
- **Checks taken from the app:**
  - Free space must be greater than the job's total.
  - On FAT, a file of 4 GiB or more cancels the job.
  - Names are limited to 255 bytes per component and 4095 bytes in all.
- **Gate.** Every packet goes through the gate in the exact shape the app builds. See
  `docs/safety.md`, "Phase 3c widening".

## Differences from the app

- **Modification time.** [0x28] of 0x86 carries the real modification time. The app sends the
  status-change time there and its receiver applies it as the modification time.
- **Unrequested jobs.** A 0x44 we did not ask for is refused. The app accepts any.
- **Unsafe names.** Names that would leave the target folder cancel the job (see above).
- **Ignore policy.** With `ignore`, the receiver discards an existing file's data instead of
  sending 0x85 code 1 (our gate allows only codes 0, 2 and 4).
- **Alive packets.** During a job, the PC sending it treats its own job packets as traffic, so it
  sends no 0xC3 between them.
- **TxSeq gaps.** A received job packet whose TxSeq skips one cancels the job; the app accepts the
  gap silently and the file would be missing data.
- **Pacing.** As the app's (type 5 + 0x85 code 0 about every 0.4 s, and when the writer's ring
  is full: fewer than 3 of 8 data slots free here, no free chunk in the app). A writer error cancels
  the job here instead of pausing it. `FileRateLimit` adds a pause of the same shape when the
  received data runs ahead of the limit.
- **Throttling.** The app has none: no bandwidth cap, no I/O priority, no writeback cadence, no
  resume gate (see "Throttling"). The packets on the wire are the app's shapes; their timing
  changes, and at `FileRateLimit` the data packets are shorter (10 ms worth at the limit; the app
  always uses its max packet size).
- **Sending while receiving.** This PC's own packets (0x50, clipboard, acks) wait for the next
  pause, so at most about 0.4 s plus the pause; the app's receiver sends them from other threads
  while its paste thread is paused, which comes to the same. With `ReceiverPacing=0` they wait
  until the job has arrived. Mouse and keyboard reports to the other PC always go out.
- **File manager integration.** There is none yet. The app's receiver detects a paste in Finder of
  a placeholder file (`~/genelink/sharelink.txt`, FSEvents on `/`). Here the paste is the
  `files paste` command or `AutoPasteDir`.

## Known limits

- A temporary `.name.ugreen-part-N` file left by a crash (power loss, `kill -9`) is not cleaned up;
  delete it by hand.
- Each file is synced before it is published, on the writer thread. Writeback starts every 4 MiB
  while it arrives, so little is left at the end. A received job is reported done once the writer
  has finished it; no new paste starts before.
- The daemon thread never waits for the writer: a job whose packets would not fit the writer's
  queues is canceled instead ("Throttling", item 1). With `ReceiverPacing=0` a disk slower than the
  link cancels the job that way; keep pacing on.
- `FileIoPriority` takes effect at the next job when changed during one (`FileRateLimit` applies
  at once).
- A cancel on the sending PC while the reader waits for the disk goes out with the next chunk (the
  canceled 0x88 carries it, as before), so after the stall. With `idle` on a disk that something else keeps busy all the time, a job can crawl; use
  `low` then.
- Parent folders are never made implicitly: each folder needs its own 0x87 first (as the app sends
  them), else the job is canceled. At most 64 levels. More than 1024 free inodes are needed
  (filesystems that report no inode count pass). Automatic pastes keep 1 GiB free.
- Folders already made stay after a cancel (they may be empty).
- An automatic paste gets a `-2`, `-3`, .. suffix when two land in the same second; its folder is
  0700 (only you can read it), its files 0644.
- An early 0x07 (the sender ended with files missing) is acknowledged as the app does (0x85 code
  4): the sender may show "done" while this PC reports the failure.
- Automatic pastes: at most 50 per armed link and 20 GiB in all (a paste's declared size counts at
  its start), 100 000 entries each, 1 GiB and 5 % of the inodes kept free. AutoPasteDir must be
  private (only you can write to it).
- `files paste` without DIR (user decision G3-F4) pastes into a **new private folder per paste**:
  `<PasteDir>/<YYYYmmdd-HHMMSS>/` (in local time: the TZif zone of `$TZ`, else /etc/localtime;
  after the zone's last transition its POSIX TZ footer rule applies, so slim zone files and
  dates after 2037 get DST right; 0700, created exclusively; a second one in the same second
  gets `-2`), with the rename policy forced and the 1 GiB / 5 % inode reserve. The folder is printed.
  `PasteDir` defaults to `$XDG_DOWNLOAD_DIR/ugreen-link` (xdg-user-dirs; fallback
  `~/Downloads/ugreen-link`, created 0700). In `user-dirs.dirs`, a value of `"$HOME/"` alone means
  the directory is disabled (the xdg-user-dirs convention), so `config.defaultPasteBase` takes the
  fallback then instead of `$HOME` itself. A PasteDir under /tmp, /run or /dev/shm (also through
  a symlink) is refused unless `AllowVolatilePasteDir=1`: those are RAM and lost at reboot. With an
  explicit DIR nothing changes: that folder, the configured policy (the peer chooses the names, so
  don't pass `$HOME`).
- Temporary files are 0644 while they arrive.
- A type 5 the bridge fails during a pause ends the job here with an error and no 0x85 goes out
  (as the app); the rest of the stream is read and dropped, so the sender may show "done".
- If the bridge is unplugged or re-enumerates during a transfer, the job ends at once on both sides;
  nothing of it goes out on the next link.

## Implementation notes

How the code in `src/files.zig`, `src/file_reader.zig`, `src/file_writer.zig` and
`src/throttle.zig` maps to the behavior above, and why it is built that way. App evidence for the
file transfer code is in [facts/files.md](facts/files.md).

### Throttle (`throttle.zig`)

- **Ours, not the app's.** The app copies as fast as the link and the disks go. `IoPrio` and
  `TokenBucket` exist only here ("Throttling").
- **Only the reader and writer threads.** `IoPrio.lower` changes the calling thread's I/O priority
  (`ioprio_who_process` = `IOPRIO_WHO_PROCESS`, who 0 = the calling thread; `class_shift` =
  `IOPRIO_CLASS_SHIFT`; `level_mask` = `IOPRIO_PRIO_MASK`; `low` = best effort level 7, the lowest
  best-effort level). It is never called on the daemon thread: that thread forwards the mouse and
  keyboard (HID reports every few ms) and answers the bridge's grants, and a disk request it made
  at a low priority could wait for seconds. Its CPU priority is left alone for the same reason.
  Only disk I/O is deprioritized: usbfs traffic is not block I/O, so the link itself does not
  slow down.
- **`IoPrio.warned`:** a failure such as EPERM in a sandbox is logged once, then the job goes on
  quietly at the current priority.
- **`IoPrio.restore`:** if the old value is refused, class NONE level 0 is set (the priority then
  follows the nice value), so the thread is never left lowered and the next job does not save the
  lowered value as the one to go back to. Older kernels report a thread that never set a priority
  as class NONE with a level, which `ioprio_set` refuses (EINVAL); NONE level 0 is the same thing,
  so that case counts as restored, not as a failure. If NONE level 0 is refused too, `restore_failed` is
  set and `lower` never lowers the thread again: a later `lower` would otherwise save the lowered
  value as the one to go back to.
- **`packetForRate`:** ours; the app always uses its max packet size. At the limit a packet takes
  about `packet_ms` (10 ms), which bounds the time the receiver sits in its read for the next one
  and the gap between the HID reports that ride on its reads ("Throttling" item 2).
- **`TokenBucket`:** tokens may go negative, for a packet that went out without a check; the next
  `waitMs` is longer by that much. `mb` is 10^6 bytes, as in the progress line's MB/sec.

### Writer thread (`file_writer.zig`)

- **Why a thread.** A slow disk, or an I/O priority that the disk serves last, must never hold up
  the daemon thread, which forwards the mouse and keyboard. `FileWriter` runs the job's
  `files.Receiver` on its own thread and lowers that thread's I/O priority (`FileIoPriority`)
  while the job runs.
- **The `inline` mode** does the same work in the caller, without a thread: the simulator tests
  run on a virtual clock that a real thread would race.
- **Pacing.** When the slots run low (`backlogFull`), the session pauses the sender before its
  next 0x88, as the app's receiver does when its writer ring is full; `backlogDraining` holds the
  pause's 0x85 code 0 until both pools are half free again (`Pool.overHalfFull`, `overHalfFullLocked`).
  The session's pause keeps the data slots from filling while pacing is on; `push` never waits for
  the writer, and a full queue is `error.Overflow`, after which the daemon cancels the job
  ("Throttling" item 1).
- **Shared state.** The fields from `mu` to `efd` are shared with the writer thread and used under
  `mu`; `dropQueued` and `overHalfFullLocked` run under `mu`. `receiver`, `ioprio` and the test hooks
  are the writer's own (the thread's; the caller's in the inline mode), from `start` to the
  result. In `push`, the free slot at the pool's tail (`Pool.tail`) belongs to the daemon thread
  until `Pool.count` is raised to cover it, so the copy into it runs without the lock.
- **`handle`** treats each packet as the daemon did before the thread: parse it, then a 0x87 or
  0x86 is an entry, a 0x88 data, a 0x07 the end. A last flag on anything but the 0x07 means the
  sender canceled and this was its last packet.
- **`finish`** reads the counts first (deinit leaves the receiver undefined), then aborts if
  asked, takes the sender's status, deinits the receiver and puts the I/O priority back.
- **Stop and abort.** Stopped mid-job (or before its end was written), the writer drops what is
  queued and aborts the job. An aborted job (`close(abort=true)`) drops its queue too, so a
  canceled job publishes no file that was still queued (gate finding G9-W3).
- **Wake.** The eventfd turns readable when both pools are half free again (the paused sender
  may come back), when the writer refused a packet, and when it finished the job.

### Reader thread (`file_reader.zig`)

- **Why a thread.** A disk that is slow (memory pressure, swap, an I/O priority that the disk
  serves last) must never hold up the daemon thread, which forwards the mouse and keyboard and
  keeps our job stream going ("Throttling" item 6).
- **What the thread does.** It walks the offer's entries in the job's order. For each file it
  opens it (below its pinned root, no symlinks) and queues an `opened` item (or `failed`), then
  reads it from start to end into the ring, one `data` item per chunk (`short` when the file ended
  early). One queue of items keeps them in order. It lowers its own I/O priority
  (`FileIoPriority`) while it reads a job, drops the pages it has read from the page cache
  (POSIX_FADV_DONTNEED behind the read position every `files.range_sync_step`, the rest at
  close, `closeFile`) and closes each file after its last chunk.
- **The `inline` mode** does the same work in the caller when the caller asks for an item
  (`readInline`): the simulator tests run on a virtual clock that a real thread would race, and a lone
  `files.Sender` reads that way.
- **Shared state.** The fields from `mu` to `efd` are shared with the reader thread, under `mu`
  (`dropQueued` and `wakeLocked` run under it). `cur` (a `Cursor`: the job generation it belongs
  to and whether it is still reading) and the fields after it are the reader's own: the thread's,
  or the caller's in the inline mode.
- **The offer.** The thread uses the offer only between files (the entries, the open below its
  roots), and only for the job it belongs to; `offer_busy` says so, and `offerFree` tells the
  daemon when an offer may be freed.
- **`gen`.** `start` and `stop` bump it, so `push` never queues an item of an older job, and an
  entry skipped meanwhile (`skip_to`) gets nothing more queued.
- **Test hook.** `before_read` returning false holds the reader (a disk that does not answer); the
  thread asks it again after `hold_retry_ns`.
- **A file that shrank** since the walk (fewer bytes read than planned) ends with a `short` item:
  the job ends with 0x07 status 2, as the app does ([facts/files.md](facts/files.md) FF-002).

### Sender (`files.Offer`, `files.Sender`)

- **The walk (`Offer.init`).** Pass 1 takes the selected directories in the given order, each
  pre-order (`walkDir`: subdirectories first, recursively, then the files); pass 2 the selected
  regular files, as the app does (FF-003). Inside a directory the entries are sorted by name in
  byte order; the app uses readdir order. `listDir` keeps only directories and regular files
  (the app reads `d_type` 4 and 8; we `lstat` each name, so symlinks, devices, FIFOs and sockets
  are skipped, selected ones too). `finder_metadata_name` (`.DS_Store`, Finder's per-folder
  metadata file) is skipped like the app; other hidden files are included. Entries that cannot be
  opened are skipped and counted (the app checks `access(R_OK)`). `walkDir` keeps one open
  directory at a time, whatever the depth.
- **Wire names (`Offer.wireName`).** The path relative to the parent of the selected item, with
  `/` turned into `\` and a leading `\`; folders also get a trailing `\` (FF-004). Names that are
  not valid UTF-8, longer than `packet.max_name_units`, or contain `\`, a control character or a
  bidi control are skipped and counted, a deviation from the app: they would change meaning or
  look different on the receiver. `.` and `..` components are refused in the selected paths
  (`BadPath`): they would end up in the wire names, and the app's receiver follows them.
- **Pinned roots.** The parent directory of each selected item is opened (O_PATH) when the offer
  is made and kept (`Offer.roots`, `openRoot`); the walk and the later sends open every entry
  below it without following symlinks (`openBeneath`, `openEntry`; gate finding F-5), so a folder
  of the tree swapped for a symlink after the offer cannot leak another file. `openEntry` opens
  with O_NONBLOCK so a FIFO swapped in does not block the open.
- **Times (`infoOf`).** birth = btime when the filesystem reports it, else mtime; access = atime;
  change = **mtime**. The app puts `st_ctime` at [0x28] of the 0x86 and its receiver applies
  [0x28] as the mtime, so an app copy gets the inode change time as its modification time
  (FF-008). We send the real mtime instead, so the receiver keeps the file's modification time
  ("Differences from the app").
- **Packets (`Sender.step`).** A job with nothing to send is a 0x44 {0, 0} then 0x07 status 1. A
  zero-size file is a 0x86 only, announcing 0x800 next. Each 0x88 announces the next one's length
  (`dataLen`), the last one of a file 0x800 (FF-010). The reader opened the file below the pinned
  parent (`openEntry`); a file it could not open, or one that shrank since the walk, ends the job
  with 0x07 status 2 (FF-002).
  `Sender.init` returns an error union, unlike the signature first planned, because it allocates
  the packet copy for `again` and checks `chunk`.
- **Cancel and give up.** After a packet built while canceled the job is over
  (`endIfCanceled`). `giveUp` is the session's answer to a disk that did not deliver a packet
  mid-chain within `job_stall_ms`; it uses the app's shape for a file that shrank (FF-002).
- **Waiting for the reader.** `currentEntryItem` returns the reader's next item only when it belongs to the
  current entry; `waitOrEndMissing` waits for it, or ends the job with status 2 when it never comes.

### Receiver (`files.Receiver`)

- **Where we differ from the app on purpose.** The app joins the peer's name to the target
  directory without any check (FF-015): `..`, a `/` inside a name and symlinks all lead outside
  the target. `decodeName` decodes and checks every name component; the receiver walks the target
  with `openat(O_NOFOLLOW)` one component at a time (`openDir`, `openParentDir`) and never writes through or
  replaces a symlink.
- **Forbidden characters (`forbiddenChar`).** C0 controls (below `c0_end`, 0x20), DEL, C1 controls
  (0x80..0x9F), the bidi embedding and override controls LRE..RLO (U+202A..U+202E) and the
  isolates LRI..PDI (U+2066..U+2069), in both directions: they make a name look like another one.
  They are all in the BMP outside the surrogates, so `decodeName` checks them one UTF-16 unit at a
  time.
- **Folder renames (`decodeName`).** With `rename`, a folder that exists gets a new
  `Name(0001)` and later entries below it are remapped (`max_remaps`, each one a prefix remap):
  the longest matching prefix wins, the latest on a tie, as the app's `ReplaceFolderName`
  (FF-016). `makeFolder` numbers the name as sent, so a folder sent again after a rename gives
  `Name(0002)`. A non-folder in the way gives a renamed folder with `rename`; otherwise the job is
  canceled (`unsafe_path`). An existing folder is merged with `ignore` and `overwrite`.
- **No implicit parents (`openDir`, `openParentDir`).** A missing parent folder is `unexpected`: the app
  sends a folder's 0x87 before anything inside it (FF-017), and creating parents would let one
  entry make about 490 folders (gate finding F2-2). `max_depth` (64 components) is ours, from the
  same finding (`name_too_long`).
- **Limits on what a job may hold (`countEntry`).** No more entries than `limit` (`max_entries`),
  no more files than the 0x44 announced, and no larger sum of sizes than its total; ours (gate
  finding F-2), the app checks neither.
- **Temporary files (`createTemp`, `publish`).** Every file is written to a temporary
  `.<name>.ugreen-part-<n>` (`part_suffix`; `last` cut to `part_name_keep_bytes` bytes at a UTF-8 character
  boundary, n = 1..`max_copy_number`, created with O_EXCL) next to its final name, and published with a
  rename only when it is complete, so a cancel, a lost link or an error never truncates or
  deletes an existing file (gate finding F-3). `OpenFile.tmp_ino` and the device numbers let
  `tmpIsOurs` touch the temporary name only while it still names the file we created.
- **Publishing (`publish`).** The policy is decided again against the final name, which may have
  appeared since the 0x86: a free name gets `renameNoReplace`, so a name that appears meanwhile is
  not replaced; a taken name with `ignore` drops the temporary file (counted in
  `skipped_existing`); a regular file with `overwrite` is replaced by `renameat`, an atomic
  replace of the directory entry (never a write through a symlink or into a hard-linked inode);
  anything else (`rename`, or `overwrite` of something that is not a regular file) gets the first
  free `name(000n).ext` (`copyName`). A name that appeared meanwhile is decided again, at most
  `max_rename_tries` times. A name that became a directory meanwhile is kept.
- **`copyName`.** The number goes before the last `.`: `a.tar.gz` gives `a.tar(0001).gz`,
  `.bashrc` gives `(0001).bashrc`, no dot gives `name(0001)` (FF-018). The caller tries 1..9999;
  the app reuses 9999.
- **File times (`finishFile`).** atime = [0x20], mtime = [0x28], seconds only, as the app applies
  them (FF-008); Linux cannot set a birth time. The file is then flushed to disk, closed and
  published.
- **Writeback (`rangeSync`, `finishFile`).** Every complete `range_sync_step` written starts its
  writeback with `sync_file_range(SYNC_FILE_RANGE_WRITE)` (`sync_file_range_write`, never the WAIT
  flags), which does not wait for it, so the fsync in `finishFile` does not have to write a whole
  large file at the end (gate finding F2-7). Errors are ignored: the final fsync reports a real
  write error. The step written back `drop_behind_steps` (two) steps ago leaves the page cache:
  POSIX_FADV_DONTNEED starts writeback of anything still dirty without waiting, then drops the
  clean pages, and two steps behind they are written back already. After the final fsync a file
  of at least one step is dropped again from offset 0 (length 0 = to the end), not from
  `OpenFile.cache_dropped`: a drop behind skips pages still under writeback when the disk is slower than
  the link, and those would otherwise stay cached.
- **Space and inodes.** The job check is the app's: free > total, strictly (`enoughSpace`,
  FF-012). The per-file check is ours: free > size + `space_margin` (1 MiB) + `min_free`
  (`fileFits`), on the filesystem of the file's folder (a mount below the target may differ).
  `freeBytes` is `f_bavail * f_frsize`, as the app's `statvfs` (FF-013). `enoughInodes` needs
  more than `inode_margin` free inodes (ours, gate finding F2-2); a filesystem that reports no
  inode count (`f_files` 0: btrfs, vfat, many FUSE filesystems) allocates inodes as it goes and
  passes, and its free space is checked instead. `enoughInodesPct` keeps a percentage of all
  inodes free for automatic pastes (gate finding G3-F3). A folder costs space too (btrfs and
  others report no inode count), so `makeFolder` keeps the `min_free` reserve as well (gate finding
  G4-F1).
- **FAT (`Receiver.fat`).** `msdos_magic` is the `statfs` `f_type` of vfat/msdos
  (MSDOS_SUPER_MAGIC); on it a file of `fat_limit` (4 GiB) or more cancels the job, as in the app
  (FF-014).
- **The ignore policy (`makeFile`).** An existing name is skipped at once, counted as done, its
  data discarded (FF-020). The app may answer the data with 0x85 code 1; our gate allows only
  codes 0, 2 and 4 ("Differences from the app").
- **An early 0x07 (`Receiver.end`).** Fewer files done than announced is a failure
  (`sender_error`, gate finding F-7); files skipped by the ignore policy count as done. So is a
  file still incomplete at the 0x07, and its temporary file is removed. After an earlier cancel
  the job keeps that cancel's reason. The status byte is kept in `sender_status`.

### System calls (`files.zig`)

- **`openBeneath`.** `openat2` with `RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH |
  RESOLVE_NO_MAGICLINKS`, plus `O_NOFOLLOW` and `O_CLOEXEC` (`OpenHow` is its
  `struct open_how`). Where `openat2` is missing (ENOSYS, before Linux 5.6), refused by a seccomp
  filter (EPERM) or does not know a flag (EINVAL), the fallback opens one `O_NOFOLLOW` component at
  a time, every directory and then the last component, with `.` and `..` refused (EXDEV) like
  `RESOLVE_BENEATH`. A symlink anywhere gives ELOOP (or EXDEV or ENOTDIR).
- **`renameNoReplace`.** `renameat2(RENAME_NOREPLACE)`; on filesystems without it (EINVAL, some
  FUSE filesystems) `linkat` + `unlink`, which fails with EEXIST the same way; without hard links
  either (EPERM, EOPNOTSUPP, EMLINK) a check, then a plain rename (a name created between the two
  is replaced).
- **`statxFd`** is fstat through `statx`, which has no architecture-specific `struct stat`.
  `Statfs` is `struct statfs` of the 64-bit Linux ABIs (x86_64 and asm-generic).
- **Errors.** A raw syscall result in -4095..-1 is an error number (`max_errno`, the kernel's
  MAX_ERRNO).
- **Test hooks** (read only in test builds) select the fallbacks of kernels or filesystems without
  `openat2`, `renameat2(RENAME_NOREPLACE)` or hard links: `test_openat2_errno` makes `openat2`
  "return" that error without calling it, `test_rename_fallback` picks a rename fallback, and
  `test_inodes` sets `f_files` and `f_ffree` of every `statfs` taken before a creation.
- **UTF-8.** `utf8_per_unit` (3) is the most UTF-8 bytes per UTF-16 code unit (a BMP character
  takes 3; a surrogate pair 4 for 2 units). `max_units` is the most UTF-16 units of a received
  name after the skipped prefix: a longer one cannot give a path of at most PATH_MAX - 1 bytes plus
  a trailing `\`.
