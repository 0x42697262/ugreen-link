# File transfer (0x41 fmt 1, 0x42, 0x44/0x87/0x86/0x88/0x07, 0x85) — exact shapes from fw.asm

Source: `~/ugreen-re/artifacts/fw.asm` (x86_64 Host_bridge_Framework). Addresses are fw.asm VAs.
Tags: **O** = OBSERVED in code at the cited range, **I** = INFERRED (reason given), **U** = UNKNOWN.
Data-table addresses (bss, filled by `InitPasteBoardFunc` @0x13049..0x132c6) were resolved by computing
RIP-relative targets: `fileCopy` @0x26ab8 (sender side), `filePaste` @0x26b38 (receiver side).

| fileCopy slot | fn | filePaste slot | fn |
|---|---|---|---|
| +0x08 0x26ac0 | NSArray clipboard paths | +0x08 | abort flag (0x43, sleep) |
| +0x10 0x26ac8 | NSArray dragged paths | +0x0c | placeholder active |
| +0x20 | collectCopyFilesURL @0x156c6 | +0x18/+0x20 | placeholder dir / name "sharelink.txt" |
| +0x28 | sendFilesPacket @0x15853 | +0x28 0x26b60 | NSString paste target dir |
| +0x30 | sendFileEndPacket @0x1592f | +0x38..+0x118 | init, endProcess, getFileSysInfo, getFileListSize, getFileName, checkFileNameLength, openFile, closeFile, Create/Write/CloseFileFunc (+0x78/+0x80/+0x88), setFileStat, showUi(+0x98), closeUi, isUiCancelEvent, showTitle, setProcessBarValue, 9 error handlers, cancelHandle(+0x100), skipHandle(+0x108), getJobCancel(+0x110), pasteJobCancelHandle(+0x118) |
| +0x38/+0x40/+0x48 | sendFolderInfo/FileInfo/FileData | | |
| +0x50 | MAC_getJobCancel @0x1367e | | |
| +0x58 | MAC_checkJobCancel @0x160c6 | | |
| +0x60/+0x68/+0x70/+0x78 | fileEmpty/fileRead/fileName err, copyJobCancel | | |

Common rules used below (O, GlTransmitPacket @0x1886d..0x18c11, GlTransmitPacketEnd @0x18c17..0x18ef7):
- [0x00] and [0x04] are rounded **up to a multiple of 0x800** by the transport (@0x1892a..0x18956); builder values like 0x18 never reach the wire.
- [0x08]=0 → new id `s_u32StreamIndex++` (wrap → 1) (@0x189f6..0x18a1c).
- TxSeq [0x0F] written only if retrans-arg==0 && flags&2 && type≠0x84 (@0x18acd..0x18ae6); value = per-stream counter, starts 1, advanced only after a **successful** non-retransmitted send (@0x18e1e..0x18e3a → `BackupPacketAndIncreaseTxSeqByStreamId` @0x573e: `seq+1`, if that is 0 then `seq+2` ⇒ **255 → 1**, 0 never used). Rx side identical (`UpdateRxSeqByStreamId` @0x585e).
- **[0x0D] side effect**: if flags&1 && [0x04]≠0 the transport writes [0x0D]=2 before sending (@0x18a81..0x18a8d). Never true for file-job packets (cancel sets [0x04]=0). On a retry after a failed send, the buffer still holds the peer's response code in [0x0D] (copied by ReceiveData @0x19339); TransmitDataWithResp @0x16dc5 retries on code 0, and on code 1 for non-0x88 ⇒ the Mac can emit a 0x86/0x87 with [0x0D]=1. Our sender must always send [0x0D]=0 (I: receiver rejects [0x0D]≠0, see 4.1).
- 0x84 StreamAnnounce precedes a packet only if the stream is not "active" and Length≠0x800 (@0x18959..0x189a9). The job stream stays active while each sent packet has [0x04]≠0 and flags&1==0 (@0x18c35..0x18c4f). After any failed send (pause/skip) it is inactive ⇒ the next 0x88 (Length>0x800) gets a new grant + `0x84 {L=0x800,[4]=real L,[8]=S,flags 0x02,TxSeq 0}`. **Allowlist must accept 0x84 with [8]=S inside a job.**

---

## 1. 0x42 PasteFiles — `SendDpPasteFiles(bool drag)` @0x17992..0x17a46 (O)

| Off | Value | Evidence |
|---|---|---|
| 0x00 u32 | 0x00000800 | `movq $0x800` @0x179d1 (8-byte store ⇒ [0x04]=0) |
| 0x04 u32 | 0 | same |
| 0x08 u32 | 0 → new StreamId | @0x179c9 |
| 0x0C | 0x42 | @0x179c4 |
| 0x0D | 0 | zeroed @0x179bf; flags&1 && [4]==0 ⇒ not touched |
| 0x0E | 0x01 | @0x179d8 |
| 0x0F | 0 (flags&2 clear ⇒ no TxSeq, not sequenced, no code-4 ack) | @0x18ad2 |
| 0x10 u8 | drag: 0 = clipboard paste (`SendPasteFileCmd` @0x6621, `TransmitThread` @0xb15f), 1 = drop (`SendDraggedPasteFileCmd` @0xab62) | @0x179dd |
| 0x11..0x7FF | 0 | ZeroMemory 0x800 @0x179bf |

```
00: 00 08 00 00 00 00 00 00 SS SS SS SS 42 00 01 00
10: DD 00 00 ... (DD = 00 or 01)
```
Send guards (O): not sent if `GetPastefileStatus()` (connected && mIsPastefileStatus) or `GetSendfileStatus()` (@0x179e3..0x179f3). Before sending: `SetPastefileStatus(1)`; after: `filePaste.showUi` (+0x98, paste window), `CloseDraggingWindow`; send failure ⇒ `DoDisConnectDevice`. Sent via `GlTransmitPacketWithRetryAndSleep` (3 × 200 ms).

Receiver of 0x42 (O): dispatched by `ReceiveThread` @0xaf50 only while connected (@0xaf7c..0xaf93) → `ReceiveDpPasteFiles` @0x17ada → `SendfilesProcess` @0x132d7.
| Condition | Checked? | Evidence |
|---|---|---|
| send job already running (`mIsSendfileStatus`) | yes → ignored, returns 0 | @0x13304 |
| link connected | only via dispatcher | @0xaf7c |
| cursor owner / clipboard-sharing / file-transfer-enabled flag | **no** | absent in @0x132d7..0x13660 |
| [0x10] | `== 1` → dragged list, anything else → clipboard list | @0x13351..0x13359 |
| a 0x41 fmt 1 was sent before | **no**; walks whatever NSArray is stored (fileCopy+8 / +0x10). Empty/nil ⇒ 0x44 {count 0,total 0} then 0x07 status 1 (+0xC2 if role≠'H'), alert "File(s) not found" | @0x13582, @0x135ad..0x135f2 |

0x43 AbortFiles (receiver side) only sets filePaste+8=1 (@0x17acc); it is read only at job end to pick an error message (@0x12f16). It stops nothing (O).

---

## 2. File job packets (sender = owner of the files) — all on one StreamId S

S = id assigned to the 0x44 (`GlTransmitPacket` returns [0x08], @0x18ebe); every later builder stores S explicitly (`movl %edi/%r13d,0x8(..)` @0x15a6b, 0x15c48, 0x15f00, 0x1597c). All have flags&2 ⇒ TxSeq = 1,2,3,…,255,1,2… (skip 0) across the whole job (O, see common rules). Retries of the same packet reuse the same TxSeq; retransmitted backups (`retrans=1`) keep their original TxSeq.

M = negotiated `GetMaxPacketSize()` (≤ 0x80000). Max chunk = M − 0x18 (0x7FFE8 at M = 0x80000). `GetMinPacketSize()` = 0x800 (@0xc0d4).

### 2.1 0x44 SendFiles — `MAC_sendFilesPacket` @0x15853..0x1592a (O)
| Off | Value | Evidence |
|---|---|---|
| 0x00 | 0x800 | @0x15892 |
| 0x04 | 0x800 (MinPacketSize) | @0x15898..0x1589d |
| 0x08 | 0 → new S | @0x1588b |
| 0x0C | 0x44 | @0x15887 |
| 0x0D | 0 | |
| 0x0E | 0x02 | @0x158a0..0x158c1 |
| 0x0F | 1 | first GetTxSeq of a new stream (@0x56e3) |
| 0x10 u64 | total bytes = Σ lstat st_size of the regular files at walk time (FileInfoStru+0xf18) | @0x158ae; @0x64aa, @0x60f0 |
| 0x18 u32 | **number of files** (FileInfoStru+0xf04; folders not counted) — doc 8.11 "entry count" is wrong | @0x158a5; @0x5e97, @0x6100 |
| 0x1C u16 | 0x0001 (prefix to skip, UTF-16 units = the leading `\`) | @0x158b9 |
| 0x1E..0x7FF | 0 | |
Retry: up to 3 sends while connected and [0x0D]==0, else `DoDisConnectDevice` (@0x158c4..0x15902). Since Length=0x800 no 0x84.

### 2.2 0x87 FolderInfo — `MAC_sendFolderInfoPacket` @0x15a0e..0x15bb7 (O)
| Off | Value | Evidence |
|---|---|---|
| 0x00 | 0x800 | @0x15a6f |
| 0x04 | 0x800; **0 if job canceled** | @0x15a77, @0x15b50 |
| 0x08 | S | @0x15a6b |
| 0x0C/0x0D | 0x87 / 0 | @0x15a66 |
| 0x0E | 0x02; **0x03 if canceled** | @0x15a80..0x15a9d, @0x15b58 |
| 0x0F | TxSeq | |
| 0x10..0x33 | all 0 (size, 3 times, attributes) | @0x15a88..0x15a95 |
| 0x34 u32 | name length in UTF-16 code units (= bytes/2) | @0x15b25..0x15b3e |
| 0x38.. | `sprintf("%s\\", node.name)` → NSString(UTF-8) → `cStringUsingEncoding:0x94000100` (UTF-16LE, no BOM, no NUL). Form: `\Top\Sub\` (leading **and trailing** `\`) | @0x15ab5..0x15b36 |
| rest | 0 | ZeroMemory(M) @0x15a61 |
Edge (O): name memcpy is not bounded; only the first 0x800 bytes are sent ⇒ names > 0x3E4 units are truncated on the wire while [0x34] is not. Allowlist: require 0x38+2·[0x34] ≤ 0x800.

### 2.3 0x86 FileInfo — `MAC_sendFileInfoPacket` @0x15bd1..0x15da3 (O)
| Off | Value | Evidence |
|---|---|---|
| 0x00 | 0x800 | @0x15c4c |
| 0x04 | roundup(min(M−0x18, size)+0x18, 0x800); zero-size file ⇒ 0x18 → **0x800**; **0 if canceled** | @0x15c15..0x15c58, @0x15d3c |
| 0x08/0x0C/0x0D | S / 0x86 / 0 | @0x15c43..0x15c48 |
| 0x0E | 0x02; **0x03 if canceled** | @0x15c5c..0x15cb3, @0x15d44 |
| 0x10 u64 | file size = node+0x848 (lstat st_size at walk time) | @0x15c60 |
| 0x18 u64 | FILETIME(birth time; `GetMacFileCreatDateByTimeSpec`, node+0x830) | @0x15c9e..0x15cad |
| 0x20 u64 | FILETIME(st_atime, node+0x800) | @0x15c64..0x15c7d |
| 0x28 u64 | FILETIME(**st_ctime**, node+0x820 = stat+0x40) — receiver applies it as mtime ⇒ confirmed app bug | @0x15c81..0x15c92; node fill @0x6593..0x65b5 |
| 0x30 u32 | 0x00000020 (constant; receiver ignores it) | @0x15c96 |
| 0x34 u32 | name length, UTF-16 units | @0x15d14..0x15d2d |
| 0x38.. | UTF-16LE of node.name, form `\Top\Sub\file.ext` (leading `\`, **no** trailing) | @0x15cb7..0x15d25 |
FILETIME = tv_sec·10 000 000 + 0x019DB1DED53E8000 (116444736000000000); tv_nsec dropped (O @0x15c64 `imulq $0x989680`).

### 2.4 0x88 file data — `MAC_sendFileDataPacket` @0x15dbd..0x160c1 (O)
Per chunk (buffer zeroed each time @0x15eb7..0x15ec1):
| Off | Value | Evidence |
|---|---|---|
| 0x00 | roundup(n+0x18, 0x800) | @0x15eed..0x15ef0 |
| 0x04 | remaining>0 ? roundup(min(M−0x18, remaining)+0x18) : **0x800** (the next 0x86/0x87/0x07); **0 if canceled** | @0x15f18..0x15f4c, @0x15f6a |
| 0x08/0x0C/0x0D | S / 0x88 / 0 | @0x15ef4..0x15f00 |
| 0x0E | 0x02; **0x03 if canceled** | @0x15f05..0x15f13, @0x15f73 |
| 0x10 u32 | n = bytes read (fread must return exactly the planned n) | @0x15f0a, @0x15ee4 |
| 0x14 u32 | 0 | |
| 0x18.. | n data bytes, then zero padding to Length | |
n = min(M−0x18, remaining); every chunk except the last is exactly M−0x18 (O @0x15e79..0x15e8b, @0x15f22..0x15f38). Chunking uses the **current** lstat size (@0x15e25), while 0x86 used the walk-time size (edge, sizes can disagree).
Zero-size file: `sendFileData` is still called but returns 0 before sending (@0x15e69 → 0x16041) ⇒ 0x86 only.

### 2.5 0x07 FileEnd — `MAC_sendFileEndPacket` @0x1592f..0x15a08 (O)
| Off | Value |
|---|---|
| 0x00 / 0x04 | 0x800 / 0 (@0x15980..0x15987) |
| 0x08/0x0C/0x0D | S / 0x07 / 0 |
| 0x0E | 0x03 (@0x1598e) ⇒ receiver auto-acks 0x85 code 4 |
| 0x0F | TxSeq |
| 0x10 u8 | status = FileCopyStatusStru+0x10: 0 OK, 1 nothing to send (@0x13582), 2 open/read error (@0x16014, 0x16084, 0x160bb). 3 has a UI handler (`fileNameErrorHandle`) but no setter in x86 (O, searched @0x132d7..0x160c1) |
| rest | 0 |
Retry: up to 3 sends while device alive, connected and [0x0D]==0 (@0x15998..0x159d8). **Does not wait for the code-4 ack** (returns right after the type-0 succeeds); the ack only releases the Tx backup (`ReceiveData` @0x192ad..0x192bb).

### 2.6 NextPacketSize chain (wire values)
| After | [0x04] |
|---|---|
| 0x44 | 0x800 |
| 0x87 | 0x800 |
| 0x86, size>0 | roundup(min(M−0x18,size)+0x18) = Length of first 0x88 |
| 0x86, size 0 | 0x800 |
| 0x88, not last | Length of next 0x88 |
| 0x88, last of file | 0x800 |
| 0x07 | 0 |
| any packet built while canceled | 0 (and flags 0x03) |

### 2.7 Cancel flag (+0x01 in flags) — where (O)
Each of 0x87/0x86/0x88 calls `fileCopy.getJobCancel` (= `mIsCancel`) right before sending (@0x15b42, @0x15d31, @0x15f51). If set: [0x04]=0, flags 0x03. After that packet `MAC_checkJobCancel` (@0x160c6: mIsCancel && last [0x04]==0) ends the loop **without 0x07** (@0x13474, 0x134fd, 0x13562 → 0x135ad). So a canceled job's last packet is the 0x87/0x86/0x88 with flags 0x03, [0x04]=0 (it gets a code-4 ack).
`mIsCancel` is set only by `SleepProcess` @0x9bec (followed by 0xC2) and `Send_disconnect` @0x17d08 (only if a paste job runs); cleared at job start @0x13314 and `PowerOnProcess` @0x9d24. The sender has no Cancel button.

---

## 3. Sender job loop — `SendfilesProcess` @0x132d7..0x13660 (O)

1. `collectCopyFilesURL(info, drag)` @0x156c6 → `GetAllFolderAndFileOnDirByUrl` @0x5ee9.
2. `sendFilesPacket` (0x44) → S; `mIsSendfileStatus=1`. S==0 ⇒ stop, nothing else sent.
3. For each node (list order): folder (node+0x840==0) → 0x87; file → lstat; if size>0, or (size==0 and walk size==0) → 0x86 then 0x88s; if current size 0/lstat fails and walk size ≠ current → **0x07 status 0 immediately (rest of the list silently dropped)** (@0x13405..0x1349d).
4. After each packet: stop **without 0x07** if result&0xFE==2 (code 2 cancel or 3 error), `checkJobCancel`, or not connected. Result 1 (skip) ⇒ continue with next node.
5. After last node → 0x07 status 0. FileEnd also sent on status≠0 (read error ⇒ 0x07 status 2).
6. If last result==3 and this PC's role byte ≠ 'H' (slave) ⇒ `SendDpDisconnect` (@0x135ad..0x135bc). Then error alert by status (table @0x20380: 1 "File(s) not found", 2 "Error reading file", 3 name error); cancel ⇒ `copyJobCancelHandle`.

Directory walk (O @0x5c4b..0x5ee4, @0x5ee9..0x6259, @0x646a..0x65f1):
| Item | Behavior |
|---|---|
| Top-level order | pass 1: selected items that `lstat` as directories (selection order); pass 2: selected regular files |
| Inside a dir | pre-order: the dir itself (0x87), then each subdir (readdir order, unsorted) recursively, **then** the dir's regular files |
| Entry types | readdir `d_type` 4 (DIR) and 8 (REG) only ⇒ symlinks, devices, FIFOs skipped; top-level symlinks skipped (lstat not DIR/REG) |
| Hidden files | included; only `.DS_Store` skipped; `.`/`..` skipped |
| Unreadable | entries failing `access(R_OK)` skipped (unreadable dirs not recursed); top-level items not access-checked |
| Name | full path minus the parent of the top item, `/`→`\` ⇒ `\Top\a\b` (O @0x6548..0x6591); top-level file `\b` |
| Buffers | names/paths `strncpy` 0x400 (no NUL if longer; edge) |

Responses during the job (O, `TransmitDataWithResp` @0x16dc5, `GlTransmitPacketEnd` @0x18c17):
| 0x85 code (target S) | Sender action |
|---|---|
| none (send OK) | continue; no per-packet ack is awaited |
| arrives while a type-0 send of S is failing | copied into [0x0D] of the pending packet (@0x19314..0x19349) |
| 0 | resend backup (last good packet, retrans, TxSeq kept) up to 2×, then retry current packet (≤3 tries, 1 ms apart) |
| 1 on 0x88 | stop this file (FileCopyStatus+4=1), next node; no more 0x88 of that file |
| 1 on 0x86/0x87 | resend backup, then retry current packet with [0x0D]=1 still set (quirk) |
| 2 | ReleaseTxSeq(S); job ends, no 0x07 |
| 3 (local: 40 waits elapsed) / device id changed | `DoDisConnectDevice`; job ends |
| 4 | ReleaseTxSeq(S) only (@0x192ad) |
| any code with **no** pending send of S | ReceiveData resends the backup packet (@0x195b6..0x195e2) — regardless of code |
Timeouts (O): grant SendCmd ≤30×(0.1 s + 4 s); type-0 CDB 6 s; after a failed type-0 up to 40 iterations of 1 s wait for 0x85 / 0.5–1 s sleep (@0x18ca8..0x18d61) before code 3.

---

## 4. Receiver — `PasteFilesProcess` @0x12bcc..0x13038 (O)

### 4.1 Sequence
Entered from `ReceiveDpSendFiles` @0x17aee for **any** 0x44 while connected (no "did I send 0x42" check, no re-entrancy guard: `mIsPastefileStatus` set @0x12c1f but not tested). Clears filePaste+8.
1. `getFileListSize` @0x13786: total=[0x10], count=[0x18], skip=[0x1C] (u16), S=[0x08].
2. `getFileSysInfo` @0x13741: statvfs/pathconf/statfs of filePaste+0x28 (paste target dir). Free = f_bavail·f_frsize; need **free > total** (strict) else type 5 + 0x85 code 2 + "Not enough space" (@0x12d43..0x12d50).
3. Loop: `GlReceivePacket(buf, S)` (3 s timeout @0x19bea; fails if [0x0D]≠0 @0x194fe) → type 0x89: type 5, 1 s, 0x85 code 0. Types other than 0x86/0x87/0x07 → `getFileName` fails → cancel (type 5 + 0x85 code 2). One stray 0x88 is re-read and ignored if the previous file returned 0/1 (@0x12dbe..0x12dd2).
4. 0x87/0x86 → name build, `checkFileNameLength`, `GlReceiveAndWriteFile` @0x51e0 (create, then for 0x86 with size>0 read 0x88s via ring buffer until Σ DataSize ≥ [0x10]).
5. 0x07 → `getFileName` sets end flag (+0x40) and stores [0x10] at status+0xc8 (no reader found); loop ends; `endProcess` closes the window. The **0x85 code 4 is sent automatically by `ReceiveData`** for any flags 0x03 packet (@0x1914f..0x191d3): `85 04 01`, [0x10]=S, via `TransmitPacketInRcvThread` (retrans, ≤3 tries).
6. 3 s without the next packet (GlReceivePacket/ReceiveFileData @0x4d90) ⇒ job error (`fileDataErrorHandle`; in the data phase also `DoDisConnectDevice` @0x1302e).

### 4.2 `MAC_getFileName` @0x13808..0x139f0 — fields read, validation
| Type | Fields used |
|---|---|
| 0x07 | [0x10] |
| 0x86 | [0x10] size, [0x18]→birth, [0x20]→atime, [0x28]→mtime, [0x34], name |
| 0x87 | [0x34], name; if [0x34]==skip → empty path |
| other | fail |
FILETIME→sec: `ft>EPOCH ? (ft−EPOCH)/10⁷ : 0`, nsec=0 (@0x1389b..0x1397b). [0x30] ignored.
Name (`AppendFileName` @0x1520a): bytes = name+2·skip, len = 2·([0x34]−skip) → `initWithBytes:… UTF16LE` → UTF-8 → strncpy 0x4FF → every `\` → `/` → strip one trailing `/` → `sprintf(dst,"%s/%s", targetDir, name)`. Then `ReplaceFolderName` @0x1533c (prefix remap after a folder rename).
| Check | Done? |
|---|---|
| `..` components, absolute path, leading `/`/`\` | **No** (path traversal possible; leading `\` just gives `dir//x`) |
| `/` inside a UTF-16 name | No (becomes a separator) |
| skip ≤ [0x34], 0x38+2·[0x34] ≤ packet | **No** (negative length → nil string) |
| UTF-16 validity, NUL, control chars | No |
| length: file component ≤ NAME_MAX, path ≤ PATH_MAX (pathconf 4/5); folder path ≤ PATH_MAX | Yes, `MAC_checkFileNameLength` @0x139f1; fail ⇒ type 5 + 0x85 code 2 + "name too long" |

### 4.3 Create (`MAC_CreateFileFunc` @0x13b1a..0x140fe), policy = s_cfg+8 (status+0xa4, local only)
| Case | 0 Ignore | 1 Overwrite | 2 Rename |
|---|---|---|---|
| folder exists as dir | merge (return 0) | merge | `%s(%04d)` = `Name(0001)`…`(9999)` while that dir exists; mkdir 0777; later paths remapped (@0x13bec..0x13d23) |
| folder missing | mkdir 0777 + `setFileStat` (all-zero times ⇒ 1970 dates, quirk) | same | same |
| file exists (regular) | skip: files_done++, bytes_done+=size; return 1 if size > M−0x18 else 0 (@0x13d6a..0x13d99) | `fopen "w"` truncates (@0x13fc0) | `%s(%04d).%s` with number **before** the last `.` after the last `/` (`a.tar.gz`→`a.tar(0001).gz`, `.bashrc`→`(0001).bashrc`); no dot → `%s(%04d)`; 1..9999, at 9999 used even if existing (@0x13df5..0x13fbb) |
| file missing | fopen "w" | same | same |
- FAT32 rule: statfs f_fstypename starts with `msdos` (@0x6402..0x642f) and [0x10] ≥ 0x100000000 ⇒ alert + **return 2 = cancel the whole job** (type 5 + 0x85 code 2) (@0x13b78..0x13ba8).
- fopen: 3 tries, 5 s sleeps; failure or ≥60 s ⇒ cancel (code 2). Device id changed ⇒ 3.
- files_done incremented at open, before data (@0x14020).
- mtime/atime/birth applied after close (`CloseFileFunc` @0x142f6 → `setFileStat` @0x14352): `utimes(path,{atime=[0x20],mtime=[0x28]})`, `SetFileCreateDateByTimeSpec([0x18])`; seconds only.

### 4.4 Data path (`GlReceiveAndWriteFile` @0x51e0, `ReceiveFileData` @0x4c24, `CopyPacketToRingBuffer` @0x4b97)
- Create runs in a thread; if not done within 100 ms or non-zero (`FileOpSync` @0x5097) ⇒ `PauseFileStream` @0x4fa2: type 5, wait, then result 0/1 ⇒ remember "paused S, code r" (sent as 0x85 r by the next GlReceivePacket/ReceiveFileData, @0x19b1d/0x4cbe); result ≥2 ⇒ 0x85 r now. Exception: single-chunk file, result 1, its 0x88 already received ⇒ drop it locally, no 0x85 (≤20 in a row).
- Ring = 16·M. Before each chunk request: if ≥≈0.4 s since `CommandStartTime` (set by the stream's first 0x86..0x88 or any command packet) or < 1 chunk free or writer error ⇒ type 5, wait until 15 chunks free, then pause+code 0 (or 0x85 code ≥2 now) (@0x536b..0x54ae). I: this is periodic pacing, expect type-5 + 0x85 code 0 roughly every 0.4 s on big files.
- `CopyPacketToRingBuffer`: copies header (0x18) and **DataSize=[0x10] bytes** from +0x18, wrapping; returns DataSize if [0x0D]==0 else 0. **No** check of type, DataSize vs Length/M/remaining. Writer writes at most [0x10] of the 0x86 (@0x4a85..0x4a96).
- A packet with flags&1 before Σ ≥ size, or a 0 return ⇒ if its type is 0x07 keep its status, return 3 ⇒ if status 0: `fileDataErrorHandle` + `DoDisConnectDevice` (@0x1300a..0x1302e).

### 4.5 What the receiver sends
| Event | Wire | Evidence |
|---|---|---|
| skip (Ignore, existing multi-chunk file) | type 5 then (on next receive) 0x85 **code 1**, [0x10]=S | @0x4fa2..0x5087, @0x19b12 |
| `MAC_skipHandle` (SendDpResponse code 1) | dead code: filePaste+0x108 never called | grep of all indirect calls |
| user Cancel (`-[PasteWindowController cancel:]` @0x1200d sets bIsPasteCancel) | type 5 + 0x85 **code 2** to S: at loop top via `MAC_pasteJobCancelHandle` @0x151c5 (SendDpResponse); in Write via @0x542c..0x5552 (SendRespPacket); in Close via PauseFileStream | @0x12d92, @0x1416c, @0x14328 |
| disk full, bad type, name too long, FAT32 ≥4 GiB, open fail/timeout, write timeout, mIsCancel | type 5 + 0x85 code 2 | above |
| fwrite error, device changed | type 5 + 0x85 **code 3** | @0x142b8, @0x55bc |
| resume after pause, 0x89 | 0x85 **code 0** | @0x4cbe, @0x19b1d, @0x12e0e |
| flags 0x03 packet (0x07 or canceled last) | 0x85 **code 4** (automatic) | @0x1918a |
Cancel button exists only on the receiver (paste window shown by the 0x42 sender). Sender-side cancel = flags 0x03 packet (2.7); the Mac receiver then errors (3 s timeout) and may `DoDisConnectDevice`.

### 4.6 "Receiver timeout" 4 s (O @0x19400..0x194ca)
Any non-command packet (type&0x40==0: 0x07, 0x86..0x89) with no pending `GlReceivePacket`/file-write request for its StreamId: wait up to 4000 ms on RcvReqReady; then "Receiver timeout", packet dropped, **SetConnected(0)** (no 0xC2 sent).

---

## 5. 0x41 format 1 — `SendClipboardDataWithFiles` @0x662c → `SendDpClipboard` @0x17631..0x176da (O)
```
00: 00 08 00 00 00 00 00 00 SS SS SS SS 41 00 01 00
10: 00 00 00 00 00 00 00 00 01 00 ... (rest 0)
```
[0x04]=0 (@0x176aa), [0x10] u64 TotalSize=0 (@0x176b1), [0x18]=1 (@0x176b9), flags 0x01 (@0x176bd), TxSeq 0, [0x0D]=0. Sent via GlTransmitPacketWithRetryAndSleep. Not sent if no file URLs, or exactly one URL equal to `~/genelink/sharelink.txt` (@0x6783..0x6814). Stores the path NSArray in fileCopy+8 (@0x6837) — that list is what a later 0x42 sends.
Receiver: `ReceiveDpClipboard` @0x17875 → fmt 1 → `CopyFileUrlToPasteboard` @0x79b4: only if GlobalConfig+0x98 (I: file-transfer enabled; also gates drag @0x173f8) — **not** gated by clipboard sharing (s_cfg+4) (O). `CopyDummyFileUrlToPasteboard` @0x763d: creates a **directory** `$HOME/genelink/sharelink.txt` (mkdir 0777), writes its file URL (isDirectory:YES) + path string to the pasteboard, sets filePaste+0xc=1, +0x18=`~/genelink`, +0x20=`sharelink.txt`.
Trigger of 0x42: FSEvents stream on `/` (flags 0x10 file events, `InitClipboardModule` @0x7b57..0x7bce) → `fileCreateCallback` @0x7bf8: event path whose basename == `sharelink.txt`, parent ≠ `~/genelink`, ≠ `~/.Trash`, ≠ filePaste+0x18 → if a job runs just `remove()` it; else filePaste+0x14=1, **filePaste+0x28 = parent dir (paste target)**, thread `SendPasteFileCmd` @0x65f2: usleep 1 s, `remove(pasted copy)`, `SendDpPasteFiles(0)`.

---

## 6. 0x85 as sent during jobs, and type 5 CDB (O)
`SendRespPacket(S,code)` @0x4e25 (≤3 tries while connected; code 2/3 also `ReleaseRxSeqByStreamId(S)`), `SendDpResponse(S,code)` @0x172e2 (GlTransmitPacketWithRetryAndSleep; failure ⇒ DoDisConnectDevice), auto-ack @0x1918a — identical bytes:
```
00: 00 08 00 00 00 00 00 00 NN NN NN NN 85 CC 01 00     NN = fresh StreamId, CC = code 0..4
10: SS SS SS SS 00 ...                                   SS = the job StreamId S (the 0x44's id)
```
[0x04]=0 (8-byte `movq $0x800`), TxSeq 0 (flags&2 clear), everything else 0.
`GlAbortTransfer(S)` @0x19689: CDB `F2 09 05 00 00 00 00 00 00 00 00 00 00 00 00 00`, no data phase (dir 2, @0x1973f..0x19760). Not issued if TransferStop already set (returns 1); sets TransferAbort/TransferStop, drops a buffered received packet of S. I: a pending HID report may be piggybacked into bytes 3 and 8..15 (protocol.md 3.4). S is not in the CDB.

---

## 7. Progress counters (receiver only; sender has none) (O)
| Where | Field |
|---|---|
| FilePasteStatusStru (stack @-0x1158 in PasteFilesProcess) +0x08 | bytes done (@0x141ca, +size on skip @0x13d82) |
| +0x10 | total bytes (0x44 [0x10]) |
| +0x18 | files done (@0x12e98, 0x13d77, 0x14020) |
| +0x20 | file count (0x44 [0x18]) |
| +0xc0 | current file bytes; +0xa8/+0xb8 start time (MAC_init @0x136bd) |
| uiStruct @0x269c0 (+0x30 percent u8, +0x38 files done, +0x40 count, +0x48 bytes done, +0x50 total) | `MAC_setProcessBarValue` @0x14806, `MAC_showTitle` @0x145fa ("%llu / %llu files copied", "%.2lf MB/GB size copied") |

---

## 8. Outbound allowlist summary (for our sender)
| Pkt | Must be |
|---|---|
| 0x42 | L 0x800, [4] 0, new S', flags 0x01, [0x0D] 0, [0x0F] 0, [0x10]∈{0,1}, rest 0 |
| 0x41 fmt1 | L 0x800, [4] 0, flags 0x01, TxSeq 0, [0x10..0x17] 0, [0x18]=1, rest 0 |
| 0x44 | L 0x800, [4] 0x800, flags 0x02, TxSeq 1, [0x10] total, [0x18] file count, [0x1C]=1, rest 0 |
| 0x87 | L 0x800, [4] 0x800 (0 if cancel), S, flags 0x02 (0x03 cancel), [0x10..0x33] 0, [0x34]=n, 0x38+2n ≤ 0x800, name `\…\` UTF-16LE, rest 0 |
| 0x86 | L 0x800, [4] per 2.6, S, flags 0x02/0x03, [0x10] size, [0x18]/[0x20]/[0x28] FILETIMEs (multiple of 10⁷ offset), [0x30]=0x20, [0x34]=n, name `\…` |
| 0x88 | L roundup(n+0x18), [4] per 2.6, S, flags 0x02/0x03, [0x10]=n ≤ M−0x18 (=M−0x18 unless last of file), [0x14..0x17] 0, padding 0 |
| 0x07 | L 0x800, [4] 0, S, flags 0x03, [0x10]∈{0,1,2}, rest 0 |
| 0x84 | L 0x800, [4]=next L, [8]=S, flags 0x02, TxSeq 0 |
| 0x85 | L 0x800, [4] 0, new id, flags 0x01, [0x0D]∈{0,1,2,3,4}, [0x10]=S, TxSeq 0 |
All job packets: [0x0D]=0, TxSeq consecutive per S from 1 with 255→1 (retries/retransmits repeat a TxSeq).

UNKNOWN: (a) how the bridge makes the peer's in-flight type-0 fail after a type 5 (firmware; @0x19760 is the last host-side step); (b) whether a code-2 0x85 arriving between sender packets stops the Mac sender (code path @0x195b6 only resends the backup; next send outcome depends on (a)); (c) Windows build behavior (0x89 sender, status 3).
