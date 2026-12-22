# UGREEN macOS clipboard images: format 2 / 5 reverse engineering

Source: `~/ugreen-re/artifacts/fw.asm` (Host_bridge_Framework, x86_64). Addresses are framework VMAs.
One constant was read from the binary (x86_64 slice at file offset 0x4000; VMA 0x6a62 maps to file
0xaa62 = `55 48 89 e5`, which confirms the mapping): float @0x1b5b8 = **1.0**.
Tags: **OBS** = OBSERVED in the disassembly, **INF** = INFERRED, **UNK** = UNKNOWN.

---

## 1. Sender (format 2): `SendClipboardDataWithImage` @0x6a62

### 1.1 When an image is sent (`GetClipboardData` @0x6dad, called from `PollPasteboard` @0xec0c)

| Step | Condition | Action | Tag / addr |
|---|---|---|---|
| 0 | `PollPasteboard`: changeCount > previous (polled every 100 ms + 100 ms, i.e. `usleep(100000)` twice), previous ≠ −1, clipboard flag @0xebf6 set, `GetConnectedStatus` true, this PC is master (owns the cursor) | call `GetClipboardData` | OBS @0xebba..0xec0c |
| 1 | `readObjectsForClasses:[NSURL] options:{FileURLsOnly:YES}` → `path` count > 0 | thread `SendClipboardDataWithFiles` (format 1) | OBS @0x6f9d..0x6fbb |
| 2 | else `stringForType:NSPasteboardTypeString` ≠ nil | thread `SendClipboardDataWithString` (format 7) | OBS @0x6fc4..0x6fce |
| 3 | else `availableTypeFromArray:@[TIFF, PNG]` ≠ nil **and** `GetConnectType() != 4` | thread `SendClipboardDataWithImage` (format 2) | OBS @0x701a..0x702d |
| 4 | else | nothing | OBS @0x701d |

Priority is confirmed: files, then string, then image. A pasteboard that has both a string and an image
(for example, rich content copied from a browser) sends **text only**. OBS.

### 1.2 Conversion chain

| # | Call | Notes | Tag / addr |
|---|---|---|---|
| 1 | `[NSPasteboard generalPasteboard]` | | OBS @0x6a81 |
| 2 | `availableTypeFromArray:@[NSPasteboardTypeTIFF, NSPasteboardTypePNG, nil]` | TIFF is listed first, so it is preferred when both exist | OBS @0x6a95..0x6ad6 |
| 3 | `dataForType:<that type>`; nil → exit | | OBS @0x6af9..0x6b1a |
| 4 | static `isFinished` guard: if a previous image send is still running, **skip** (no queue) | | OBS @0x6b20..0x6b2d |
| 5 | `[[NSImage alloc] initWithData:data]` | | OBS @0x6b43..0x6b55 |
| 6 | `CGImageForProposedRect:NULL context:nil hints:nil` | | OBS @0x6b5e..0x6b73 |
| 7 | `[[NSBitmapImageRep alloc] initWithCGImage:cg]` | | OBS @0x6b7c..0x6b95 |
| 8 | `[rep setSize:[image size]]` | affects only the point size / DPI metadata (INF: biX/YPelsPerMeter) | OBS @0x6b9e..0x6bbc |
| 9 | `representationUsingType:1 properties:@{NSImageCompressionFactor: @1.0f}` | **1 = NSBitmapImageFileTypeBMP** (TIFF=0, BMP=1, GIF=2, JPEG=3, PNG=4). The factor 1.0 is irrelevant for BMP | OBS @0x6bc2..0x6c38; float @0x1b5b8 |
| 10 | `len32 = (u32)(bmp.length − 14)` (`addl $-0xe, %r15d`, 32-bit, zero-extended) | | OBS @0x6c74..0x6c77 |
| 11 | `buf = malloc(len32); memcpy(buf, bmp.bytes + 14, len32)` | strips the 14-byte BITMAPFILEHEADER **blindly** (no check of 'BM', bfSize or bfOffBits) | OBS @0x6c7b..0x6c93 |
| 12 | `SendDpClipboard({type 0x41, size len32, format 2, buf})` | `buf` is freed by `SendDpClipboard` @0x1781e | OBS @0x6c98..0x6cbf |

Edge case: if NSImage or ImageIO fails, `bytes` is NULL and `length` is 0, so `len32` = 0xFFFFFFF2 and
the memcpy reads from NULL+14. INF: crash. The sender has no other validation.

### 1.3 The DIB bytes (shape of the format-2 payload)

| Property | Value | Tag |
|---|---|---|
| Payload | `BMPfile[14 .. end]`, exactly what ImageIO's BMP encoder writes after the file header | OBS @0x6c86 |
| Header size (biSize 40 / 108 V4 / 124 V5) | decided by the macOS ImageIO BMP writer (system framework, not in this binary) | **UNK** |
| bpp (24/32), compression (BI_RGB 0 / BI_BITFIELDS 3), row order (height sign), alpha | decided by ImageIO, depending on the CGImage (alpha or not) and the macOS version | **UNK** |
| Row padding | BMP rule (rows padded to 4 bytes) from ImageIO; no padding code in the app | INF |
| Gap between header and pixels | if ImageIO's bfOffBits leaves a gap, the gap stays in the DIB (the app does not parse bfOffBits) | INF |
| Image size cap / downscale | **none**; no width, height or byte check before sending | OBS (no compare in @0x6a62..0x6cbf) |
| Too-large behavior | none on the sender. The payload size is u32 (step 10), so a BMP > 4 GiB would be truncated mod 2³² (theoretical) | OBS/INF |

Recommendation for the outbound allowlist (INF; the bytes cannot be confirmed without running macOS
ImageIO): accept biSize ∈ {40, 108, 124}, biBitCount ∈ {24, 32}, biCompression ∈ {0 BI_RGB, 3 BI_BITFIELDS},
biHeight ≠ 0 (either sign), biPlanes = 1, no palette. For what **we** send, use the shape that the
receiver's rebuilt header (2.2) gets right: **40-byte BITMAPINFOHEADER, 32 bpp (or 24), BI_RGB,
bottom-up (positive height), no palette or masks, pixels directly after the header**. With that shape,
bfOffBits = 54 is correct.

### 1.4 0x41 header bytes for format 2 (`SendDpClipboard` @0x17631)

Argument struct `_ClipFromServer` (passed on the stack, 0x18 bytes): +0 u32 type 0x41, **+4 u64 size**
(unaligned), +0xC u32 format, +0x10 data ptr. OBS @0x17642/0x17646, @0x6c98..0x6caa.

Packet buffer: `malloc(GetMaxPacketSize())`, then `ZeroMemory`. OBS @0x17675..0x1768e.

| Off | Size | Value (format 2) | Tag / addr |
|---|---|---|---|
| 0x00 | u32 | 0x800 (Length) | OBS @0x1769e |
| 0x04 | u32 | NextPacketSize = min(Max − 0x18, min(size, 0xFFFFFFFF)) + 0x18. **Not rounded** (protocol.md says "rounded"; the code does not round) | OBS @0x176df..0x17708 |
| 0x08 | u32 | 0 is written; the transport assigns the StreamId, and `GlTransmitPacketWithRetryAndSleep` returns it | OBS @0x17697, @0x1771f/0x1775b |
| 0x0C | u8 | 0x41 | OBS @0x17693 |
| 0x0D | u8 | 0 | OBS (zeroed) |
| 0x0E | u8 | 0x02 | OBS @0x17713 |
| 0x0F | u8 | TxSeq: not set here; the transport sets it (protocol.md: 1) | OBS (absence) |
| 0x10 | u64 | TotalSize = DIB size (`bmp.length − 14`) | OBS @0x1770b |
| 0x18 | u8 | Format = 2 | OBS @0x1770f |
| 0x19..0x7FF | | zero; **no width, height, bpp or other field** | OBS (ZeroMemory @0x1768e, no other stores) |

If size == 0 and format ≠ 1, `SendDpClipboard` returns 0 and sends nothing. OBS @0x1764a..0x17655.
Header transmit: 3 tries, 200 ms apart (`usleep(0x30d40)`); on failure, `DoDisConnectDevice`. OBS @0x17007.., @0x177d7.

---

## 2. Receiver: `ReceiveDpClipboard` @0x17844 → `SetClipboard` @0x70de

### 2.1 Buffers and data loop (same for every format ≠ 1)

| Step | Behavior | Tag / addr |
|---|---|---|
| Dispatch | `ReceiveThread` handles 0x41 only while connected | OBS @0xaf7c..0xb037 |
| Format 1 | `CopyFileUrlToPasteboard`, return | OBS @0x17875..0x17885 |
| pkt buf | `malloc(hdr[0x04])` (NextPacketSize, u32), **no cap**. The transport copies each received packet in full by **its own Length [0x00]** (`CopyMemory(req, pkt, pkt[0])` @0x194e8), so a data packet longer than hdr[0x04] overflows this buffer | OBS @0x17890; INF overflow |
| data buf | `malloc(hdr[0x10])` (TotalSize, u64), **no cap**, no format-specific limit | OBS @0x178a1..0x178a8 |
| TotalSize 0 | loop skipped, `SetClipboard(data, 0, fmt)` | OBS @0x178ba/0x17950 |
| Loop | `GlReceivePacket(pkt, hdr[0x08])` (3 s timeout @0x19bea); `CopyMemory(data + off, pkt+0x18, pkt[0x10])`; `off += pkt[0x10]` (**u32** offset). **No check** of the 0x88 type, of DataSize ≤ remaining, or of the overall bound, so overshooting TotalSize causes a heap overflow | OBS @0x178cd..0x17908 |
| End | stops when hdr flags bit0 is set (never, for format ≠ 1) or when `hdr.TotalSize −= DataSize` reaches **exactly 0**. The 0x03 flag on the last data packet is **not** what ends the loop | OBS @0x1790e..0x17919 |
| Rx failure | `DoDisConnectDevice`, then **SetClipboard is still called** with the partial data (`off` bytes) and the format | OBS @0x17955..0x1796b |
| malloc fail | logs "Rcv_DP_CLIPBOARD DataPacket/data malloc fail", returns 0, **data packets are not consumed**. INF: they match no request, so `ReceiveData` waits 4 s ("Receiver timeout"), drops them, and `SetConnected(0)` | OBS @0x1791d/0x17935; INF @0x19480..0x194c5 |

### 2.2 `SetClipboard(data, len, fmt)` @0x70de (common part)

| Step | Behavior | Tag / addr |
|---|---|---|
| Gate | `GetGlobalConfig()->[4]` (clipboard sharing) == 0 → return, nothing changes | OBS @0x7117..0x7122 |
| Clear | `clearContents` **before** the format switch, so an unknown format (3, 4, 6, 8, …) just empties the pasteboard | OBS @0x7128, @0x716f..0x7173 |
| Copy | `malloc(len)` + memcpy (a second copy) | OBS @0x7138..0x7156 |
| Anti-echo | `iPreviousChangeCount = changeCount` | OBS @0x7535..0x7545 |

### 2.3 Format 2: header rebuild @0x724c..0x73d6

`bmp = malloc(len + 14)`; then:

| Off | Size | Field | Value written | Tag |
|---|---|---|---|---|
| 0x00 | u16 | bfType | 0x4D42 ('BM') | OBS @0x7269 |
| 0x02 | u32 | bfSize | **0x00000036 = 54, hard-coded** (byte 0x36 @+2, then u32 0 @+3), not the file size | OBS @0x726e..0x7274 |
| 0x06 | u16+u16 | bfReserved1/2 | 0 | OBS @0x7278 |
| 0x0A | u32 | bfOffBits | `*(u32*)dib + 14` = **biSize + 14**. Palette and the 12-byte BI_BITFIELDS masks after a 40-byte header are **not** counted | OBS @0x7250..0x727c |
| 0x0E | len | DIB | memcpy of the received bytes | OBS @0x7280..0x728a |

Then `[NSData dataWithBytes:bmp length:len+14]` → `[NSBitmapImageRep imageRepWithData:]` →
`representationUsingType:4 (PNG) properties:{CompressionFactor 1.0}` → `declareTypes:@[NSPasteboardTypePNG]` →
`setData:png forType:NSPasteboardTypePNG`; free(bmp). OBS @0x728f..0x73cd.
Only **public.png** is set (no TIFF, no string). OBS.

DIB checks: **none** apart from reading biSize. There is no len ≥ 4 check (an OOB read if len < 4), and
no bpp, compression or size validation. Acceptance is whatever ImageIO's BMP decoder accepts when
bfOffBits = 14 + biSize. OBS (absence) / INF.

| DIB shape | bfOffBits correct? | Expected (INF) |
|---|---|---|
| 40-byte, BI_RGB, 24/32 bpp | yes (54) | OK |
| 108/124 (V4/V5), BI_RGB or BI_BITFIELDS (masks in the header) | yes | OK |
| 40-byte + BI_BITFIELDS (3 masks after the header) | no (12 bytes short) | shifted or garbage, unless ImageIO ignores bfOffBits (UNK) |
| ≤ 8 bpp with palette | no | wrong unless ImageIO ignores bfOffBits (UNK) |

Decode failure: the rep is nil, so PNG data is nil. `declareTypes:PNG` + `setData:nil` leaves an empty or
broken pasteboard. INF.

### 2.4 Format 5 @0x73db..0x750c

`[NSData dataWithBytes:data length:len]` → **`[NSBitmapImageRep imageRepWithData:]`** (not NSImage
initWithData) → PNG (type 4, factor 1.0) → `declareTypes:@[PNG]` + `setData:forType:PNG`. Any format that
ImageIO's bitmap decoder handles works (PNG, JPEG, TIFF, GIF, BMP-with-file-header, HEIC, …). There is no
check. OBS (calls) / INF (format list).

### 2.5 Format 7 (for comparison) @0x7179..0x722a

If len ≥ 3 and the last two bytes are 0, drop 2; `initWithBytes:length:encoding:0x94000100` (UTF-16LE),
`setString:forType:NSPasteboardTypeString`. OBS.

---

## 3. Senders of formats 2 / 5: every write of [0x18]

| Addr | Function | Write | Meaning |
|---|---|---|---|
| 0x176b9 | SendDpClipboard | `movb $1` | format 1 (files) |
| 0x1770f | SendDpClipboard | `movb %r15b` (struct format) | 2 or 7 (see the struct builders below) |
| 0x16efb | SendDpConnect | `movb %cl` | DpConnect clipboard flag, not a format |
| 0x8c20 | (SCSI CDB on the stack) | `movb $0` | unrelated |

`_ClipFromServer` builders (`movl $0x41, …`): @0x684e (format 1 @0x685b), @0x69e9 (format 7 @0x69f4), and
@0x6c98 (format 2 @0x6ca3). That is the complete list (grep). OBS.

Other `SendDpClipboard` caller: `TransmitThread` @0xb158 (forwards an arbitrary struct). It is reached only
via `PostMessageWrapper` msg 7 (jump table @0xae54: 4→SendDpConnect, 5→ret, 6→ReceiveThread,
7→TransmitThread, 8→TerminateXferThread). The only `PostMessageWrapper` call uses msg **4** (@0x48ad..0x48b4),
so this path is dead. OBS (direct refs) / INF (no indirect ones).

Drag (`OSXDragView`, `SendDraggedPasteFileCmd` @0xab5e) sends 0x42 only. `GetDropImage` builds UI only.
`app.asm` has no clipboard packet code (only the `shareClipboard:` setting). OBS.
**Result: the macOS build never sends format 5. Format 2 comes only from `SendClipboardDataWithImage`.** OBS.

---

## 4. 0x88 data packets for images: identical to text (`SendDpClipboard` @0x1773a..0x177fe)

| Off | Value | Tag |
|---|---|---|
| 0x00 | chunk + 0x18 (Length; **not** 0x800-padded) | OBS @0x1775e..0x17763 |
| 0x04 | next chunk + 0x18, or **0** on the last packet | OBS @0x177b2..0x177b6, @0x177eb |
| 0x08 | StreamId of the 0x41 header | OBS @0x17758..0x1775b |
| 0x0C | 0x88 | OBS @0x17754 |
| 0x0E | 0x02; the **last data-bearing** packet gets 0x03 (there is no extra empty packet) | OBS @0x17769, @0x177f2 |
| 0x10 | u32 DataSize = chunk | OBS @0x17765 |
| 0x18 | data | OBS @0x1777e |

chunk = min(MaxPacketSize − 0x18, min(remaining, 0xFFFFFFFF)). The first chunk equals hdr[0x04] − 0x18.
Each packet goes through `TransmitDataWithResp` (3 tries, 1 ms apart); a non-zero response code stops the
loop without sending the 0x03 packet. The buffer is zeroed once, before the first chunk only. Bytes past
Length are stale but not sent (INF). There is **no difference between format 2 and format 7.** OBS.

---

## 5. Largest TotalSize accepted

| | Text (7) | Image (2/5) | Tag |
|---|---|---|---|
| Explicit cap | none | none | OBS (no compare in 0x17844..0x17991 or 0x70de..) |
| Effective limit | `malloc(TotalSize)` + `malloc(len)` in SetClipboard (+ `malloc(len+14)` for format 2): about 2× (3× for format 2) the size in RAM | same | OBS |
| 32-bit limits | the receive offset `r13d` and the length passed to SetClipboard are u32, so above 4 GiB − 1 the offset wraps (overwrites the start of the buffer) and the length is truncated. The sender's image size is u32 anyway | same | OBS @0x1790b, @0x1795d |
| Above the malloc limit | log, return 0, the 0x88s are not consumed, INF 4 s "Receiver timeout" → `SetConnected(0)` (link drops) | same | OBS/INF (2.1) |
| Stall mid-stream | 3 s `GlReceivePacket` timeout → `DoDisConnectDevice` + partial data still applied to the pasteboard | same | OBS |

Implications for ugreen-link (INF): keep our own cap (for example, a few tens of MiB) on both directions.
Make sum(DataSize) == TotalSize exactly. Keep every data packet's Length ≤ hdr[0x04] (equal-sized chunks,
last one smaller). Never send a DIB < 40 bytes. Send the 40-byte BI_RGB bottom-up shape from 1.3.
