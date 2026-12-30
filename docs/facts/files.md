# Facts: file transfer

Reverse-engineering facts behind the file transfer code (`files.zig`, `file_reader.zig`,
`file_writer.zig`); see the [documentation index](../README.md) and [files.md](../files.md).
Addresses are in the macOS framework unless noted ([reverse-engineering.md](../reverse-engineering.md)).

Tag (how the fact is known; AGENTS.md "Working rules"): **OBSERVED** = read directly at the cited
place: in the app at an address or function (static analysis of the framework or the app binary,
`@0x…`, `app:0x…`), in a capture (`cap:N`), on the hardware (a named run or test), or in a cited
source file, specification or document (`SOURCE`); a reference to another doc takes the tag of
the cited section. **INFERRED** = reasoned from observed facts (a gate or review finding, a code
note, platform behavior nobody looked up), with the reason in the Fact or the Source.
**UNVERIFIED** is added where nobody checked the inference.

| ID | Fact | Source | Tag | Consequence in the code |
|---|---|---|---|---|
| FF-001 | The app's receiver pauses the sender (type 5, later 0x85 code 0) when its writer ring has no free chunk, and resumes once it has drained. | `GlReceiveAndWriteFile` @0x53e8, @0x543e..0x5473 | OBSERVED | `FileWriter.backlogFull`, `FileWriter.backlogDraining`, `session.JobSink.backlog` |
| FF-002 | When `fread` returns fewer bytes than planned (the file shrank after its length was announced), the sender ends the job with 0x07 status 2. | `SendfilesProcess` @0x15ee4 | OBSERVED | `file_reader.Kind.short`, `files.Sender.step`, `files.Sender.giveUp` |
| FF-003 | The sender walks pass 1 the selected folders, each pre-order (the folder, its subfolders recursively, then its files), then pass 2 the selected files. It keeps readdir entries with `d_type` 4 and 8 only, in readdir order, and checks `access(R_OK)`. | `GetAllFolderAndFileOnDirByUrl` @0x5ee9, @0x5c4b..0x5ee4, @0x5ee9..0x6259, @0x646a..0x65f1 | OBSERVED | `Offer.init`, `Offer.walkDir`, `Offer.listDir` |
| FF-004 | The wire name is the path relative to the parent of the selected item, `/` turned into `\`, with a leading `\`; a folder's name also gets a trailing `\`. | @0x6548..0x6591, @0x15ab5 | OBSERVED | `Offer.wireName` |
| FF-005 | The sender's job is `SendfilesProcess`: 0x44, then per entry 0x87 or 0x86 and its 0x88s, then 0x07. | `SendfilesProcess` @0x132d7..0x13660; files-re 2 | OBSERVED | `files.Sender` |
| FF-006 | The 0x44 always has TxSeq 1. | @0x56e3 | OBSERVED | `Sender.step` |
| FF-007 | [0x18] of the 0x44 counts files only, not folders. | @0x158a5 | OBSERVED | `Offer.files` |
| FF-008 | The app's sender puts `st_ctime` at [0x28] of the 0x86; its receiver applies [0x28] as the mtime and [0x20] as the atime, seconds only. | `MAC_sendFileInfoPacket` @0x15c81; `CloseFileFunc` @0x142f6 -> `setFileStat` @0x14352; files-re 2.3 | OBSERVED | `infoOf` (sends the mtime instead), `Receiver.finishFile` |
| FF-009 | A job with nothing to send is a 0x44 {0, 0} followed by a 0x07 with status 1. | @0x13582, @0x135ad..0x135f2 | OBSERVED | `Sender.step` |
| FF-010 | A 0x88 carries min(chunk, left) bytes; each packet's [0x04] announces the next packet's length, the last 0x88 of a file and a zero-size file's 0x86 announce 0x800. | @0x15c15..0x15c58, @0x15f18..0x15f4c, @0x15e69; files-re 2.6 | OBSERVED | `Sender.dataLen`, `Sender.step` |
| FF-011 | A file that cannot be opened or reads short ends the job with 0x07 status 2; the 0x07 status lives at `FileCopyStatusStru+0x10`. | @0x16014, @0x16084, @0x160bb, @0x1592f | OBSERVED | `Sender.status`, `Sender.missing` |
| FF-012 | The receiver accepts a job only if the target's free space is greater than the job's total, strictly; the 0x44's prefix to skip must be 1. | @0x12d43..0x12d50; `getFileListSize` @0x13786, `getFileSysInfo` @0x13741 | OBSERVED | `enoughSpace`, `Receiver.begin` |
| FF-013 | The free space comes from `statvfs`, whose `f_frsize` Linux fills from `statfs` `f_frsize`, else `f_bsize`. | `getFileSysInfo` @0x13741 | OBSERVED | `freeBytes` |
| FF-014 | On FAT, a file of 4 GiB or more cancels the job. | `MAC_CreateFileFunc` @0x13b78..0x13ba8 | OBSERVED | `fat_limit`, `Receiver.fat` |
| FF-015 | The app's receiver joins the received name to the target directory without any check: `..`, a `/` inside a name and symlinks all lead outside the target. | `AppendFileName` @0x1520a; files-re 4.2 | OBSERVED | `Receiver.decodeName`, `openDir` (ours: checked) |
| FF-016 | Folder renames are remembered as prefix remaps; the longest matching prefix applies. | `ReplaceFolderName` @0x1533c | OBSERVED | `Receiver.decodeName`, `max_remaps` |
| FF-017 | The app sends a folder's 0x87 before anything inside it. | files-re 3 | OBSERVED | `openDir` (a missing parent is `unexpected`) |
| FF-018 | A renamed copy is `%s(%04d)` with the number before the last dot, 1..9999; the app reuses 9999 when all are taken. Folders are merged or renamed the same way. | `MAC_CreateFileFunc` @0x13bec..0x13d23, @0x13df5..0x13fbb | OBSERVED | `copyName`, `max_copy_number`, `Receiver.makeFolder` |
| FF-019 | The duplicate policy is the ini `FileMode` (`s_cfg+8`), used by the receiver's file creation. | `MAC_CreateFileFunc` @0x13b1a | OBSERVED | `files.Policy` |
| FF-020 | With policy ignore an existing file is skipped at once and counted as done; its data is discarded. | @0x13d6a..0x13d99 | OBSERVED | `Receiver.makeFile`, `Receiver.skipping` |
| FF-021 | Names are limited to 255 bytes per component and 4095 bytes in all. | `MAC_checkFileNameLength` @0x139f1 | OBSERVED | `name_max`, `path_max` |
| FF-022 | A 0x85 code 1 on a 0x88 makes the sender stop the current file and go on with the next entry (`FileCopyStatus+4`). | `TransmitDataWithResp` @0x16dc5 | OBSERVED | `Sender.skipFile` |
| FF-023 | The sender checks for a cancel before each 0x87, 0x86 and 0x88; the canceled packet gets flags 0x03 and [0x04] 0, and no 0x07 follows. | `getJobCancel` @0x15b42, @0x15d31, @0x15f51; `MAC_checkJobCancel` @0x160c6; files-re 2.7 | OBSERVED | `Sender.cancel` |
| FF-024 | The receiver's job is `PasteFilesProcess`; it reads the entry name with `MAC_getFileName` and creates entries in `MAC_CreateFileFunc`. | `PasteFilesProcess` @0x12bcc; `MAC_getFileName` @0x13808; `MAC_CreateFileFunc` @0x13b1a, @0x13d6a..0x14020 | OBSERVED | `files.Receiver`, `Receiver.entry`, `Receiver.makeFile` |
| FF-025 | The receiver's progress is kept in `FilePasteStatusStru`. | files-re 7 | OBSERVED | `Receiver.files_total` and the progress fields after it |
| FF-026 | A received job is canceled with 0x85 code 2. | files-re 4.5 | OBSERVED | `files.Action.cancel` |
