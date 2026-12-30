# Codecs for standard external formats

ugreen-link has no libc and no external libraries, so it carries its own small readers and
writers for the standard formats it meets. This file explains how each one is built and why.
The wire facts behind them are in [facts/wire.md](facts/wire.md).

## Local time from TZif (`localtime`)

Paste folder names (`files paste`, `AutoPasteDir`) use the user's local time as `YYYYmmdd-HHMMSS`
(repository exception E1; log timestamps stay UTC). The hardware re-test asked for local time.

**Where the zone comes from.** `utcOffset` takes the value of `$TZ` (read once into `env.Env.tz`):

- an `Area/City` name, optionally with a leading `:` (`tz_name_prefix`), is looked up in the
  zoneinfo folders `zone_dirs` in order: `/etc/zoneinfo` (NixOS keeps them there),
  `/usr/share/zoneinfo`, `/usr/lib/zoneinfo`;
- only plain zone names are looked up: no absolute path, no `..` (`parent_dir`), at most
  `max_zone_name_len` bytes. A TZ value is not trusted with paths;
- otherwise, or when the lookup fails, `/etc/localtime` is read (`ZoneSource`).

Anything unreadable gives UTC (offset 0). `test_source` pins the zone in tests, so the paste
folder's local time is checked end to end with a fixture zone (gate 7 finding G7-M1 L-utc).

**The TZif file (RFC 8536 section 3).** `tzif` names the layout: a header (magic, the version byte,
then six 4-byte counts at `counts_at`: isutcnt, isstdcnt, leapcnt, timecnt, typecnt, charcnt), the
data block, and for version 2 and later (`version_2`) a second header, a 64-bit data block and the
footer. The data block holds the transition times (4 bytes in v1, 8 in v2+), one type index per
transition, the ttinfo records (a 4-byte UTC offset, isdst, the abbreviation index: 6 bytes), the
abbreviations, the leap second records (a time and a 4-byte correction), and one std/wall and one
UT/local indicator byte per type. `blockEnd` adds these up; the whole block must be present, or
the file counts as broken. `max_count` (2^20) bounds each count: a sanity bound, not from the RFC.

`offsetAt` reads the v2+ 64-bit block when there is one (skipping the v1 block), else v1. The
offset at `t` is that of the type of the last transition at or before `t`; before the first
transition, the first type.

**The footer.** After the last transition, or with no transitions, the POSIX TZ string of a v2+
footer (between two `\n`, right after the v2 data block, `footer`) decides when it parses. That
matters because slim zone files end their table at the last rule change, and every file ends it
by 2037 (RFC 8536 3.3). When the footer does not parse, the last transition's type stays.

**POSIX TZ strings (RFC 8536 3.3 and 3.3.1).** `Posix` and `posix_tz` take
`std offset [dst [offset] ,start[/time],end[/time]]`:

- names have 3 or more letters, or are quoted in `<...>` (letters, digits, `+`, `-`);
- offsets are `[+-]hh[:mm[:ss]]`, positive west of Greenwich (stored east-positive), hours up to
  24; the DST offset defaults to one hour ahead of standard time;
- rule times default to 02:00 and are signed with hours up to 167 (3.3.1);
- rules are `Mm.w.d` (month 1..12, week 1..5 where week 5 is the last such weekday, weekday
  Sunday = 0 .. Saturday = 6), `Jn` (1..365, February 29 never counted, so from `J60` (March 1)
  on a leap year's days are one later) or `n` (0..365);
- a DST name without rules is not guessed (POSIX leaves it to the implementation): no offset.

`Posix.offsetAt` works in the year of local standard time, with the start transition in standard
time and the end in DST. When the start falls after the end in the year (the southern
hemisphere), DST spans the new year. Times farther out than `max_abs_time` (2^40 s, about 34 800
years) are not computed.

**The calendar.** `civil` counts the proleptic Gregorian calendar with H. Hinnant's civil-date
algorithms (`days_from_civil`, `civil_from_days`): years start on March 1 (month index 0) and end
with February (11), so January and February belong to the next year (`mp_january`); an era is
400 years; `epoch_shift_days` is the day count from 0000-03-01 to 1970-01-01; the day of the year
of month index `mp` is (153 * mp + 2) / 5, and back (5 * doy + 2) / 153. 1970-01-01 was a
Thursday (`epoch_wday`, Sunday = 0).

## Clipboard images: PNG, DIB and BMP (`image`)

Background on the app's formats: [clip-img-re.md](clip-img-re.md) sections 1.3, 2.3 and 2.4.

**What goes on the wire.** The app sends an image as clipboard format 2: a BMP file without its
14-byte file header (a DIB). The Mac receiver rebuilds the file header with
bfOffBits = 14 + biSize and hands the result to ImageIO, so `encodeDib` sends the one shape that
rebuild gets right: a 40-byte BITMAPINFOHEADER, 32 bpp, BI_RGB, bottom-up, BGRA pixels right after
the header, 72 dpi (`pels_per_meter_72dpi`). Format 5 is an image file of any type (PNG, JPEG, ...);
`sniffMime` recognizes it by its magic bytes (`file_magic`; WebP's tag follows the RIFF tag and the
4-byte RIFF size, `webp_at`). Locally, images go through PNG, the clipboard type every Wayland and
X11 program offers, and RGBA.

**Untrusted input.** Every input comes from another PC or another program, so no input may panic:
lengths and offsets use checked arithmetic, every slice is bounds-checked, and the dimensions are
checked against `max_side` and `max_pixels` (`rgbaLen`; both sides are at most 2^14, so their
product cannot overflow) before anything is allocated for them. The decoders are fuzz-tested.

**Size limits.**

- `max_png_encoded` is `encodePng`'s output for the worst shape within the limits: 1024 x 16384
  (the most rows, so the most filter bytes), 67 130 436 bytes. A comptime assertion checks that
  `max_pixels` divides into `max_side` rows of at most `max_side` pixels, which that bound assumes.
- `max_png_bytes` adds 1 MiB to it for other encoders' overhead (smaller stored blocks, split
  IDATs, metadata chunks).
- `max_raw_bytes` bounds the inflated stream: 16-bit RGBA at `max_pixels` plus one filter byte per
  row.

**PNG layout (as `image` names it).** The signature `png_sig`; then chunks (`chunk_layout`): a
4-byte big-endian data length, the 4-byte type, the data, and a 4-byte CRC of the type and the
data (an empty chunk is `overhead` bytes). Bit 5 of the first type byte (`ancillary_bit`) is set in
ancillary chunks and clear in critical ones. IHDR (`ihdr_layout`) gives the size, bit depth, color
type and interlace; each color type allows only its bit depths (`gray_depths` and the others). A
PLTE entry is R, G, B, at most 256 entries; tRNS color keys are one 16-bit gray sample or 16-bit
R, G, B. Every scanline starts with its filter type byte; the filters work on at least one byte
per pixel, also below 8 bits per pixel.

**Decoding PNG (`decodePng`).**

- IDATs must be consecutive. An unknown critical chunk is `Unsupported`; an invalid tRNS chunk is
  ignored, as libpng does. Without an IDAT the zlib stream is empty and refused.
- The zlib header (RFC 1950, `zlib_format`) must say deflate with a window of at most 32 KiB,
  pass FCHECK ((CMF << 8 | FLG) a multiple of 31) and have no preset dictionary.
- The inflated stream is one filter byte and the packed samples per row; its length is bounded by
  the pixel limit (at most 8 bytes per pixel) before it is allocated, and it must come out exactly
  that long. The row before the first one is all zeros (for the Up, Average and Paeth filters).
- 16-bit samples keep their high byte, but a tRNS color key compares the full samples.

**Inflate in direct mode (`inflateExact`).** The decompressor (`std.compress.flate`) runs in
direct mode, with no buffer of its own, writing into a fixed `Writer` over the output: matches are
copied inside the output (the window is the output itself), and a write past its end fails with
`error.WriteFailed` instead of calling `rebase`. Zig 0.15.2's buffered (indirect) mode is not used:
its fixed-Huffman path writes a match without checking the space left and reaches `unreachable` in
`Writer.rebase` on valid streams (review finding G3-I1; regression test "png: fixed Huffman ...").
Re-check this on every Zig upgrade. The output has one spare byte (`inflate_spare`): a stream that
fills it holds extra data, and it lets a final empty stored block (which asks the writer for one
byte of room) pass when the output is complete. The decompressor reads the big-endian Adler-32 as
a little-endian integer, so it is byte-swapped before the compare.

**Encoding PNG (`encodePng`).** Color type 6, bit depth 8, filter 0 on every row, one IDAT holding
a zlib stream of stored deflate blocks (RFC 1951 3.2.4: a BFINAL/BTYPE byte, LEN, NLEN, then at most
65535 bytes; `stored_block`). The zlib header is `78 01`: deflate, 32 KiB window, no dictionary,
"fastest", and 0x7801 is a multiple of 31 (FCHECK). `pngEncodedLen` gives the exact output size
(signature, IHDR, the IDAT with 5 header bytes per stored block and the Adler-32, IEND).

**DIB layout.** `dib_layout` is the BITMAPINFOHEADER (also the start of the V4 and V5 headers);
the R, G, B, A masks sit inside a V4/V5 header or right after a 40-byte one (`masks`). biSize 40,
108 and 124 (BITMAPINFOHEADER, V4, V5) are taken; the OS/2 and V2/V3 sizes (12, 16, 52, 56, 64) are
`Unsupported`. biBitCount 0 (implied by JPEG/PNG), palettes and 16 bpp are unsupported. Color table
entries (RGBQUAD) are 4 bytes; rows are padded to a multiple of 4 bytes.

**Decoding a DIB (`decodeDib`).** 24 or 32 bpp; BI_RGB, BI_BITFIELDS or BI_ALPHABITFIELDS (RLE,
JPEG and PNG compression are `Unsupported`); either row order. Masks must be contiguous; a channel
with an empty mask is absent. 32-bit BI_RGB has BGRA bytes, and an all-zero alpha channel there
means "no alpha". A color table is not expected at 24/32 bpp; biClrUsed entries are skipped only
when that fits.

**BMP files (`bmpFile`, `bmpFileDib`).** `bmpFile` puts the BITMAPFILEHEADER (`bmp_layout`) before
a received DIB. `bmpFileDib` takes the DIB out of a BMP file only when its pixels start right after
the header (and the masks), as `decodeDib` expects (gate P3 r3 finding G3-I7). A BMP with a color
table (biClrUsed) at 24/32 bpp is not taken: the table would shift the pixels `decodeDib` reads
(gate P3 r4 finding G4-I1).

## D-Bus client (`dbus`)

The InputCapture portal client (`portal`) talks to the session bus through `dbus`, a
small non-blocking client built from the D-Bus specification ("Message Protocol",
"Authentication Protocol", "Type System", "Server Addresses", "Valid Object Paths"). It runs in
the daemon's single-threaded poll loop; `TestServer` plays the bus daemon and a service on a
socket pair for tests.

**Addresses.** `sessionAddress` takes the values of `$DBUS_SESSION_BUS_ADDRESS` and
`$XDG_RUNTIME_DIR` as arguments (they are read once in `env.Env`, which also keeps it testable): the
variable when set and non-empty, else `$XDG_RUNTIME_DIR/bus` (`runtime_bus_socket`).
`parseAddress` takes the first `unix:path=` or `unix:abstract=` entry of the `;`-separated list
(`address_syntax`); values may be %-escaped (`%` and two hex digits stand for one byte). The path
must fit `sockaddr_un.sun_path`. Abstract names are length-delimited: trailing zeros would be part
of the name, so `Address.sockaddrLen` passes the exact length.

**SASL (`sasl`).** The client sends one NUL byte, then `AUTH EXTERNAL` with its uid as hex digits of
its decimal text (`uid_text_len`, `auth_line_len`, `hex_digits_per_byte`), waits for `OK <guid>`
(a 32-hex-digit server GUID), sends `NEGOTIATE_UNIX_FD`, takes `AGREE_UNIX_FD` (or `ERROR`: no fd
passing), then `BEGIN` and the `Hello` call. `REJECTED EXTERNAL` fails the connection.
`TestServer` answers with a fixed GUID (`test_guid`).

**Messages.** The fixed header (`fixed_header`): the endianness mark (`l` or `B`), the message
type (0 is invalid), flags, the major protocol version (1), the body length, the serial, and the
length of the header fields array `a(yv)` that follows; the header is padded to 8 bytes and the
body starts there (`body_align`). Header field code 0 is invalid. `encodeMessage` writes
little-endian and the fields in code order; `Message.parse` reads both byte orders, validates the
whole message and skips unknown header fields; messages of unknown types are ignored by `Conn`,
as the specification requires. The bus's own methods (`bus_method`) and the automatic replies
(`Peer.Ping`, and the `UnknownMethod` error, "No such method", to any other incoming call) are
handled by `Conn.dispatch`.

**Signatures and values.** `type_code` and `type_sig` name the type codes and the compound
signatures this module writes or reads (`vardict` `a{sv}`, `header_fields` `a(yv)`, ...).
Structs and dict entries start on an 8-byte boundary (`struct_align`); an array starts with its
u32 length in bytes, then padding to its element's alignment, which is present even when the
array is empty; the length excludes that padding. A dict entry `{..}` is accepted only directly as
an array element, and an empty struct `()` is invalid. A signature is at most 255 bytes. Object
paths are `/`-separated elements of `[A-Za-z0-9_]`. `Reader.skip` does not check an array of
bytes element by element. The `Reader`'s bounds checks avoid `n + 1`, which overflows a 32-bit
usize for n = 0xffffffff. `Builder` copies the expected signature before it grows its store,
because the expected type may point into that store.

**Fd passing.** A control message carries SCM_RIGHTS (`buildRights`, `collectFds`; a cmsghdr is
`size_t cmsg_len; int cmsg_level; int cmsg_type`). Senders attach the fds to the first byte of
their message and the kernel delivers them with that byte, so `Conn` keeps each received fd with
the stream range of the read that delivered it (`InFd`) and gives a message only the fds of the
read that delivered its first byte (`claimFds`). Fds whose read lies entirely before the next
message start are closed (`closeFdsBefore`): every message starting in that read has been handled.
The receive control buffer holds SCM_MAX_FD (253, `max_fds_per_read`) fds, the most one sendmsg
carries, so the kernel never truncates the fds of one send; a truncated control message
(MSG_CTRUNC) means fds were dropped and fails the connection. So does a message that declares
more fds than arrived with its first byte (fds travel with the first byte of their message), and
any fd during the handshake or without negotiation.

**Fail-soft limits.** A bus peer must not be able to end our connection, so these drop instead of
failing (counted in `Conn.dropped_messages` and `Conn.dropped_replies`):

- A message longer than `Options.max_message` (16 MiB) is skipped by its declared length, its bytes
  discarded as they arrive. The declared length must still be within the protocol maximum of
  128 MiB (`max_message_size`): a longer one cannot be skipped safely, the header itself being
  suspect, so it fails the connection.
- A message with more than `max_fds` (16) fds is dropped and its fds closed; the bus may allow more
  than we do, and the portals pass at most one. `Message.parseAnyFds` does not check the fd count,
  so its caller must check `unix_fds` (`Message.parse` refuses with `TooManyFds`; the connection's
  reader claims the fds and drops the message). A read with more than `max_fds` fds has them
  closed on arrival and leaves a marker (`InFd.fd` = -1), so the message they came with is dropped.
- Automatic replies stop while the unsent output is at or above half of `Options.max_out`
  (`auto_reply_out_divisor`): a call flood must not fill the output (`OutputFull` there would fail
  the connection), and the other half keeps room for our own calls.
- `onReadable` reads at most `Options.max_read_per_call` (256 KiB) per call; the rest waits in the
  socket for the next poll round, so one busy peer cannot hold the loop.

Missing fds, fds during the handshake or without negotiation, and more than `max_pending_fds`
waiting fds stay fatal: they are framing errors of the bus itself.

**Tests.** `pump` runs a client and a `TestServer` for `pump_rounds` (8) rounds, enough for the
handshake and a call with its reply; all I/O is non-blocking. Every well-known name is owned by
the fake service.

## Wayland clipboard client (`wayland_clip`)

Clipboard sharing ([clipboard.md](clipboard.md)) reads and sets the local clipboard
through `wayland_clip.Client`, a small non-blocking Wayland client for the data-control protocols.

**Protocols.** Sources: `wayland.xml` (core) and `ext-data-control-v1.xml`. The client binds
`ext_data_control_manager_v1`, or `zwlr_data_control_manager_v1` when only that exists, and the
first `wl_seat`, all at version 1 (`bind_version`). zwlr-data-control-unstable-v1 has the same
requests and events in the same order; its primary-selection parts are `since="2"`, so with the
wlr manager no primary-selection events arrive at all. Opcodes are the position of the request
(event) within its interface in document order, from 0; requests and events have separate ranges
(`op`):

| Interface | Requests | Events |
|---|---|---|
| wl_display | sync=0 get_registry=1 | error=0 delete_id=1 |
| wl_registry | bind=0 | global=0 global_remove=1 |
| wl_callback | | done=0 |
| manager | create_data_source=0 get_data_device=1 destroy=2 | |
| device | set_selection=0 destroy=1 set_primary_selection=2 | data_offer=0 selection=1 finished=2 primary_selection=3 |
| source | offer=0 destroy=1 | send=0 cancelled=1 |
| offer | receive=0 destroy=1 | offer=0 |

**Wire format.** A u32 object id, a u32 `size << 16 | opcode`, then the arguments in native byte
order, each a multiple of 4 bytes: uint, int, object and new_id are 4 bytes; a string is a u32
length including the NUL (0 = the null string), the bytes, the NUL and zero padding to 4; an fd
takes no bytes and travels as SCM_RIGHTS, one per fd argument, in order. An untyped new_id
(wl_registry.bind) is the string interface, the uint version and the new_id. Client ids are
1..0xfeffffff (1 = wl_display), server ids 0xff000000 and up. A message is at most
`max_message_len` (4096) bytes, libwayland's classic buffer size. Since every argument is
4-aligned, a size that is not a multiple of 4 would misalign the next header, so it is malformed.

**Following libwayland.** Messages for unknown object ids are skipped by their size, as
libwayland does; like libwayland we cannot know whether such a message carried an fd. An unknown
opcode on a known object is an error (libwayland: "no event"). The fds of a `send` event to a
zombie source are closed, as libwayland closes the fds of messages to zombies. wl_callback.done is
a destructor event: the callback becomes a zombie, and delete_id follows. wl_seat's events
(capabilities, name) are not needed and are ignored. A `global_remove` needs no handling: the data
device reports `finished`. The two deviations: wl_seat events are not checked for their opcode,
and WAYLAND_SOCKET is used but not removed from the environment (there is no setenv without libc).

**The socket.** `socketPath` builds `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` (an absolute
`WAYLAND_DISPLAY` is used as is; `wayland-0` when unset or empty) as a NUL-terminated
`sockaddr_un.path`; `WAYLAND_SOCKET`, a decimal fd number, takes precedence. The variables come
from `env.Env`. `Wire` sends queued fds with the first sendmsg that transmits bytes, so no later
than the first byte of the message they belong to.

**Selections and offers.** Every selection event creates a new offer. On `selection(X)` every
older offer (the previous selection, orphans) is destroyed, and any new selection (also our own, a
stale one, or a clear) ends the reads of the old one (`dropStaleReads`; gate P3 r2 finding C2-1).
The selection id reported to the owner is a counter (`sel_gen`), not the object id, so a stale id
can never read a newer selection.

**Own selections ("echo").** Each `setText` source also offers a private marker mime
`application/x-ugreen-link-source-<nonce>-<n>` (`marker_prefix`; a random 64-bit nonce per
`Client`, a counter per `setText`). A selection whose offer lists the current marker while our
source is alive (not canceled) is ours and is not reported. Between our set_selection and its
echo (`echo_pending`), foreign `selection` events are stale and are not reported either: the
compositor sent them before it processed our request, because a later foreign copy would cancel
our source first, and compositors send `cancelled` before the new selection. This needs no timing
assumption.

**Transfers.** At most `max_pipes` pipes run at once, reads and writes together. `readText` and
`readHint` use pipe2(O_CLOEXEC|O_NONBLOCK); the write end goes out with `receive` and our copy is
closed as soon as the bytes carrying it were sent. For a `send` event the received fd is made
non-blocking and written from `dispatch`. Writes use send(MSG_NOSIGNAL) on sockets and write() on
pipes; Zig's start code ignores SIGPIPE, and an EPIPE means the reader is gone. Delivered image
results are freed at the next dispatch like text results; otherwise their slots would never be
freed (gate P3 r3 finding G3-C1). Every read and write has a deadline (`startRead`:
`hint_deadline_ms`, 2 s, for a hint read and `text_deadline_ms`, 10 s, for a text or image read;
`write_deadline_ms`, 10 s, for a write to a paste target), so a source or paste target that never
closes its pipe cannot hold a slot (gate P3 finding C-1; `expire`). When the connection fails
(`Client.fail`), results already queued stay valid, and running transfers are aborted.

**Limits.** `max_text` is the peer's largest text, 4 MiB of UTF-16, in UTF-8: up to 3 bytes per
BMP unit, so 6 MiB (gate P3 finding C-6). `max_image` is image.zig's PNG cap, which holds our own
worst-case PNG at the pixel limit (gate P3 r3 finding G3-I5). The event queue keeps its last slot
for `.closed`, so handling a message needs two free slots (`min_free_event_slots`).

**The fake compositor (`FakeCompositor`).** Its globals are 1 = wl_seat, 2 =
zwlr_data_control_manager_v1 (when `wlr`) and 3 = ext_data_control_manager_v1 (when `ext`). Like
KWin and wlroots it sends the current selection when the data device is created, sends
`cancelled` to the replaced client source before announcing a new selection, and announces the
client's own selection back to it. With `hang`, foreign sources keep the pipe write ends open and
write nothing, like a hung app.
