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
3. **The job.** The PC with the files sends it on one stream, with TxSeq 1, 2, …, 255, 1, …:
   1. 0x44: the totals.
   2. For each folder, 0x87; for each file, 0x86 followed by its 0x88 data.
   3. 0x07 at the end. The receiver acks it with 0x85 code 4.

   Every packet announces the next one's length, so the data goes out in the open stream without
   a grant.
4. **Interleaving.** Other packets can go out between job packets: mouse crossing, clipboard,
   acks. After one of them the job continues with a new grant, and a 0x84 StreamAnnounce comes
   before a long packet (`GlTransmitPacket` @0x18959).
5. **Pause and resume.** If the other PC does not take a packet (the app's receiver pauses about
   every 0.4 s), the same packet goes out again with the same TxSeq: 3 times 1 s apart, then every
   5 s, for up to 40 s in all.
   - **Pending change (user decision P1):** once the file hardware test passes, this becomes the
     app's behavior: no resends of our own, only a wait of up to 40 s for the peer's 0x85
     (`GlTransmitPacketEnd` @0x18ca8..0x18dde). Not built yet.
   - 0x85 code 0 resends it at once.
   - Code 1 skips the file.
   - Code 2 cancels the job.
6. **Cancel.**
   - The sender marks its next packet as the last one (flags 0x03) and sends no 0x07.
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
  sending 0x85 code 1 (our gate allows only codes 2 and 4).
- **Alive packets.** During a job, the PC sending it treats its own job packets as traffic, so it
  sends no 0xC3 between them.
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
  `<PasteDir>/<YYYYmmdd-HHMMSS>/` (0700, created exclusively; a second one in the same second gets
  `-2`), with the rename policy forced and the 1 GiB / 5 % inode reserve. The folder is printed.
  `PasteDir` defaults to `$XDG_DOWNLOAD_DIR/ugreen-link` (xdg-user-dirs; fallback
  `~/Downloads/ugreen-link`, created 0700). A PasteDir under /tmp, /run or /dev/shm (also through
  a symlink) is refused unless `AllowVolatilePasteDir=1`: those are RAM and lost at reboot. With an
  explicit DIR nothing changes: that folder, the configured policy (the peer chooses the names, so
  don't pass `$HOME`).
- Temporary files are 0644 while they arrive.
- If the bridge is unplugged or re-enumerates during a transfer, the job ends at once on both sides;
  nothing of it goes out on the next link.
