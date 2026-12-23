# Clipboard sharing (phase 3b): text

Copy on one PC, paste on the other, as the macOS app's **Share Clipboard** does. Text only in this
milestone (user decision C3); images and file lists come later.

## How it works

- **Local clipboard:** the daemon is a Wayland clipboard client through the `ext_data_control_v1`
  protocol (`zwlr_data_control_manager_v1` as a fallback), written in Zig (`src/wayland_clip.zig`,
  decision C1). KDE Plasma 6.8 and Hyprland 0.57 both offer it; no dialog is involved. It reads the
  text of a new selection (UTF-8; `text/plain;charset=utf-8`, `UTF8_STRING`, `text/plain`, `STRING`,
  `TEXT`), and it becomes the clipboard owner to hand out text from the other PC.
- **Wire** (protocol.md 8.9, `SendDpClipboard` @0x17631): a 0x41 header (format 7, total size) and
  0x88 data packets with UTF-16LE text plus a 2-byte NUL, in one sequenced stream; the receiver
  acknowledges its end with 0x85 code 4. Packets go up to the peer's MaxPacketSize (0x80000).
- **When text is sent** (the app's rules plus decision C2):
  - sharing is on (`ClipboardMode=1`, the default; while linked the Master's setting wins, and a
    0x53 ChgOrien changes it on both PCs);
  - the link is Connected;
  - this PC owns the cursor: nothing is sent while it forwards its input to the other PC;
  - the item is **not** marked `x-kde-passwordManagerHint: secret` (KeePassXC, KDE apps mark
    passwords that way);
  - it is not the text that just came from the other PC (no echo);
  - at most 4 MiB of UTF-16 (2 Mi characters).
- **When received text is applied:** only while sharing is on here; the text becomes the clipboard
  of this PC (paste with Ctrl+V as usual).
- If a new copy happens while the previous text is still being sent, the newest one goes out right
  after it (older ones are dropped).

## Commands

```sh
ugreen-link clipboard                      # sharing on/off, backend, counters
ugreen-link clipboard share on|off         # = config set ClipboardMode (0x53 to the peer while linked)
ugreen-link clipboard send --text "hello"  # push one text now (--stdin to read it; --force even if sharing is off)
ugreen-link clipboard recv                 # print the last text received from the other PC
```
`[ugreen-link] ClipboardBackend=none` turns the desktop clipboard connection off (`send`/`recv` still
work).

## Safety and privacy

- Everything copied as text on one PC goes to the other while sharing is on. Turn it off with
  `ugreen-link clipboard share off` (both PCs follow while linked).
- Secret-marked items are never sent; the daemon log notes it ("an item marked secret was not
  shared"), never the content.
- The daemon never logs clipboard contents, nor text lengths (only the size and dimensions of
  images). A `--trace` file does contain the text and image bytes (in the 0x88 packets); it is
  created 0600.
- Gate widening: docs/safety.md "Phase 3b widening: the clipboard text stream".

## Limits worth knowing (gate P3)

- **Which password items are recognized:** only items marked with KDE's
  `x-kde-passwordManagerHint` (KeePassXC, KDE apps). `pass -c` through `wl-copy`, KWallet and many
  browser password managers do not set it: their passwords are shared like any text while sharing
  is on. The mark fails closed: an empty, unreadable or differently cased `secret` value is not
  shared either.
- **The Master's setting wins** (as in the app): while linked, the other PC's 0x53 or DpConnect can
  turn sharing on here even with `ClipboardMode=0`. The local hard off is
  `[ugreen-link] ClipboardBackend=none` (no connection to the desktop clipboard at all).
- **Hung sources:** reading an item gets 10 s (its mark 2 s); a new copy drops the reads of the old
  one. `ugreen-link clipboard` counts read failures (`read_errors`).
- **Command socket:** `clipboard send` / `recv` carry at most 12 KiB measured as JSON (control
  characters count 6), valid UTF-8 only; larger texts go through the
  desktop clipboard.
- **Echo protection** remembers only the last text: a clipboard tool that re-offers an older text
  can send it again once.

## Images

Copy a picture on one PC, paste it on the other.

- **Sending:** when the local clipboard holds an image (`image/png`, else `image/bmp`) and **no
  text** (the app's order: files, text, then image, `GetClipboardData` @0x6f9d..0x702d), it goes
  out as the app's **format 2**: a BMP without its file header (a DIB): 40-byte header, 32 bits per
  pixel, BI_RGB, rows bottom-up, the alpha in the 4th byte (`SendClipboardDataWithImage` @0x6a62;
  docs/clip-img-re.md). The same rules as for text: sharing on, linked, this PC owns the cursor,
  never an item marked secret. Not to a peer whose DpConnect says ConnectType 4 (the app sends no
  images then).
- **Receiving:** format 2 (from the Mac app or us) is decoded and offered as `image/png`; format 5
  (image file bytes) is refused: the app never sends it, and nothing the peer sends reaches local
  apps undecoded. A copied image marked secret is skipped (logged, never read).
- **Limits:** at most 16 Mi pixels (4096 x 4096, or a 5K screen), 64 MiB on the wire; larger
  images are not sent. The decoders refuse anything malformed without crashing (fuzz-tested).
- **Speed:** an image is sent one 512 KiB packet per loop step, so the mouse keeps moving during a
  large one.
