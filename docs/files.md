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
```

- **What gets offered:** `send` replaces the previous offer, which lasts until the daemon stops.
  The other PC can paste it any number of times.
- **Automatic paste:** set `[ugreen-link] AutoPasteDir=/home/you/Incoming` (an absolute folder),
  then run `ugreen-link files auto on` once the link is up. Until the link drops, each offer from
  the other PC is pasted into a **new** folder `Incoming/YYYYMMDD-HHMMSS` (UTC), at most one per 2 s.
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
  10 cancelled, 1 error.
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
3. **The job.** The PC with the files sends it on one stream, with TxSeq 1, 2, …, 255, 1, …:
   1. 0x44: the totals.
   2. For each folder, 0x87; for each file, 0x86 followed by its 0x88 data.
   3. 0x07 at the end. The receiver acks it with 0x85 code 4.

   Every packet announces the next one's length, so the data goes out in the open stream without
   a grant.
4. **Interleaving.** Other packets can go out between job packets: mouse crossing, clipboard,
   acks. After one of them the job continues with a new grant, and a 0x84 StreamAnnounce comes
   before a long packet (`GlTransmitPacket` @0x18959).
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
   - After 64 packets it leaves its read loop so the daemon can do other work, but the very next
     step reads on, without a GetState poll in between (the bridge did not show the next packet of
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
   - Cancelling or refusing a job while its stream comes in sends the type 5 first (it ends the
     stream), then the 0x85 code 2. A stop does the same before its 0xC2.
7. **Pacing (receiver, as the app; user decision R5 (a)).** On by default
   (`[ugreen-link] ReceiverPacing=1`; set 0 to turn it off if it misbehaves). Before each read of
   the job's next 0x88, if more than 400 ms passed since `CommandStartTime`, the receiver pauses the
   sender (`GlReceiveAndWriteFile` x536b..0x54b3):
   1. It sends type 5 (`GlAbortTransfer`). That ends the stream: the sender's next packet is not
      taken, and the sender waits for an 0x85 (item 5).
   2. The app then waits until its writer ring has 15 free chunks and at most 10 ms more. The
      writes here are synchronous, so nothing is left to wait for.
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
   Cancelling during a pause sends only the 0x85 code 2 (the stream is already stopped, no second
   type 5, no code 0).
8. **Sending while receiving.** The pauses are when this PC's own packets go out during a job: a
   0x50 (moving the cursor to the other PC), a clipboard change, acks or a 0x53 asked for while the
   job's stream came in go out in the next pause, before the 0x85 code 0, so within about 0.4 s
   (tested in the simulator: `bridge_sim.zig`, "R5: a 0x50 and a clipboard text ... go out in a
   pause"). A job with pacing off still holds them until it has arrived.
9. **Cancel.**
   - The sender marks its next packet as the last one (flags 0x03) and sends no 0x07. A cancel
     while a packet waits for the other PC's 0x85, or while the backup resend after a code 0
     waits for its grant, drops the backup and the packet not taken: the cancelled packet goes
     instead, with the TxSeq the dropped one had.
   - The receiver sends type 5 (abort) and then 0x85 code 2, as the app's Cancel button does. The
     partial file is removed.

## Safety

- **Files appear only when complete.** Each file is written to a hidden temporary file in its
  folder (`.name.ugreen-part-N`), synced, then renamed to its name: atomically over the old one
  with `overwrite`, never over anything otherwise. A cancel, a lost link or an error removes only
  the temporary file, so the file you had stays as it was (gate P3 F-3). An overwritten file gets
  mode 0644 and its hard links to other names are not written through.
- **The job must keep its word.** More files, or more bytes, than its 0x44 announced cancel it, as
  does running out of space (checked again before each file, with 1 MiB to spare). A job that sends
  nothing for 15 s is cancelled. An early 0x07 with files missing is reported as a failure.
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
- **Pacing.** As the app's (type 5 + 0x85 code 0 about every 0.4 s), but only the timer: the app
  also pauses when its writer ring is full or its writer failed, which cannot happen with the
  synchronous writes here. A slow disk therefore holds the sender up in the bridge between pauses.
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
- Each file is synced before it is published. Writeback starts every 16 MiB while it arrives, so
  little is left at the end; a slow disk (USB stick) can still hold the daemon's loop briefly.
- Parent folders are never made implicitly: each folder needs its own 0x87 first (as the app sends
  them), else the job is cancelled. At most 64 levels. More than 1024 free inodes are needed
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
  `~/Downloads/ugreen-link`, created 0700). A PasteDir under /tmp, /run or /dev/shm (also through
  a symlink) is refused unless `AllowVolatilePasteDir=1`: those are RAM and lost at reboot. With an
  explicit DIR nothing changes: that folder, the configured policy (the peer chooses the names, so
  don't pass `$HOME`).
- Temporary files are 0644 while they arrive.
- A type 5 the bridge fails during a pause ends the job here with an error and no 0x85 goes out
  (as the app); the rest of the stream is read and dropped, so the sender may show "done".
- If the bridge is unplugged or re-enumerates during a transfer, the job ends at once on both sides;
  nothing of it goes out on the next link.
