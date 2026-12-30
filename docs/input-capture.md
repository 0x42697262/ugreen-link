# Input capture: the backend interface, the portal backend and the libei client

How `src/capture_backend.zig`, `src/portal.zig` and `src/eis.zig` work and why. The design they
implement is in [mouse-crossing.md](mouse-crossing.md) sections 3 and 3a; the facts they rest on
(`FM-…`) are in [facts/mouse.md](facts/mouse.md).

## 1. The backend interface (`capture_backend.CaptureBackend`)

The crossing state machine (`capture.Capture`) talks only to this interface, so another way to
capture input (an evdev hotkey-only mode, X11 pointer barriers, mouse-crossing.md 3a.4) can be added
without touching it. Today the only implementation is `portal.PortalBackend`.

Contract:

- Everything is non-blocking. The owner polls the descriptors from `pollFds`, then calls `dispatch`,
  then drains `nextEvent` until it returns null.
- `start` asks for a capture session; it may show a permission dialog. The answer comes as an
  event: `.ready` (then `.zones`), or `.closed`.
- Input events are delivered only while a capture is active (between `.activated` and
  `.deactivated` / `.disabled` / `.closed`). The backend drops input that does not belong to the
  current activation.
- The compositor may end a capture at any time (its own escape key, a crash of ours). The backend
  reports that as `.deactivated` or `.disabled`, never silently.
- `release` gives the pointer and keyboard back to the local desktop. It must not block and must
  not fail visibly: if the backend cannot reach the compositor, local input comes back when the
  backend's connection closes (`stop`, FM-010).
- `set_barriers` suspends capturing until the next `enable`.

`Event.ready` flags:

- `restored`: a stored permission (restore token) was presented, so no dialog is expected. The
  portal does not say whether it was honored (FM-008).
- `remembered`: the permission will be remembered for the next start (the user allowed it).
- `token_error`: the restore token could not be saved (so it is not remembered), or the stored one
  was broken or came from a newer version and was removed (section 2.6).

Input events carry evdev codes (`button`, `key`), relative motion in logical pixels already
accelerated by the compositor (`motion`), wheel clicks in 1/120 units and smooth scroll in logical
pixels, both positive down / right.

`barriersFor` returns one barrier per zone whose exit edge lies on the outer boundary of the union
of all zones: nothing can sit beyond such an edge, so the portal accepts the barrier (KWin and xdph
both validate this, mouse-crossing.md 1.3 and 3a.3). Barriers use the portal's convention: a right
or bottom edge sits at `x + width` / `y + height`, the line is inclusive, and the ids are 1-based
zone indexes.

## 2. The portal backend (`portal.PortalBackend`)

### 2.1 Calls and versions

D-Bus side (over `dbus.zig`): `Registry.Register` (best effort), `CreateSession2`, `Start`
(permission, restore token), `ConnectToEIS`, `GetZones`, `SetPointerBarriers`, `Enable`,
`Disable`, `Release`, and the signals `Activated`, `Deactivated`, `Disabled`, `ZonesChanged` and
`Session.Closed`. EIS side (`eis.Receiver`): the input events while a capture is active.
Everything is asynchronous: `dispatch` never blocks.

It works with the portal frontend 1.22 on KDE (impl version 2: CreateSession2 + Start, a dialog on
Start, restore tokens; FM-002) and on Hyprland (xdph 1.5.0, impl version 1). With an impl of version
1 the frontend answers CreateSession2 with UnknownMethod (FM-001); `onError` then sends the legacy
`CreateSession` (`createSessionV1`), whose Request carries the session and the "start" in one
answer (`legacySession`). `PortalBackend.legacy` records that path.

Values sent: `capabilities` = 3 (keyboard 1 | pointer 2); `persist_until_revoked` = 2, the
`persist_mode` under which the permission lasts until it is revoked (a restore token). A Request's
`Response` code `response_success` = 0, `response_canceled` = 1 (reported as `denied`).

### 2.2 Startup order (`begin`, `register`, `askOwner`)

- The bus accepted us (SASL done, Hello answered): the unique name, and with it the Request paths,
  is known. `dispatch` then calls `begin`.
- Match rules go in before any call, because the Request documentation requires it for `Response`
  (FM-004). The rules name the portal as sender; the bus resolves that to the portal's unique name,
  and `onSignal` checks the sender again.
- `StartServiceByName` starts the portal if it is not running yet (D-Bus activation), because
  `GetNameOwner` alone would not (FM-003). Started or not (already running, or no activation
  file), the backend then asks for the owner. Signals from anyone but that owner are dropped and
  counted in `bad_signals`.
- `Registry.Register` must be the first portal call; it may fail (no `.desktop` file, or already
  registered). Registration is optional (FM-006), so an error goes on with `createSession`.
- `default_app_id` (decision D6) needs `<app_id>.desktop` in an applications directory; without
  it the registration fails and the portal names us by our process.

### 2.3 Request paths and answers

- `requestPath` predicts `/org/freedesktop/portal/desktop/request/<sender without ':' and with '.'
  as '_'>/<token>`. The method return carries the real Request path; the portal may use another
  one than predicted (old frontends, FM-005), so `onReturn` follows it.
- A second `ConnectToEIS` answer replaces the first receiver, so its fd does not leak (gate P3 r3
  G3-X4).
- The legacy CreateSession answer: a malformed one ends the session with a reason (gate P3 X-4)
  instead of leaving it starting forever. No dialog exists on that path, so nothing has to be
  remembered: `remembered` is set and the "may ask again" hint is not shown.
- `NameOwnerChanged` for the portal: it went away or was replaced, and our session is gone with it.
- Zones no real screen has (zero size, a side over `max_zone_size`, an offset over
  `max_zone_offset`) are ignored: they would overflow later math.
- A malformed signal (or a call we could not queue) is ignored and counted in `bad_signals`; a
  broken connection is noticed by the next read or flush.

### 2.4 Errors (`onError`, `release`, `failWith`)

- A D-Bus error in `missing_errors` (UnknownMethod, UnknownInterface, ServiceUnknown, UnknownObject)
  means the portal, its interface or the method is not there: the close reason is `unavailable`.
- A Release or Disable for a capture that is gone is harmless (FM-011): errors of `Disable` and of
  the session's `Close` are ignored.
- A Release the portal refused leaves the capture on, so the session is closed, which always
  releases (FM-010). The same holds when a Release cannot be sent at all (`release`).
- `failWith` ends the session with a reason for the log (`detail`): local input comes back because
  the compositor ends a capture whose session closes, then `.closed` is reported.

### 2.5 The event queue (`push`, `nextEvent`)

- A new control event is always queued: when the queue is full, `push` drops the oldest queued
  event to make room, whatever its kind (a control event too; this drop is not counted). A new
  input event that finds the queue full is dropped itself and counted in `dropped`.
- EIS events stay in the receiver's own queue, which stops reading the socket when it is full, so
  nothing is lost; `nextEvent` hands them out one by one (gate finding K1, mouse-crossing.md
  15.4). When the receiver's queue is empty, `nextEvent` flushes its pongs.

### 2.6 The restore token file (`loadToken`, `saveToken`, `clearToken`)

The format and the user-facing rules are in mouse-crossing.md 3.1. In the code:

- The first line is `token_magic` followed by `constants.token_version`; a file with the token
  alone is version 0 (before versioning) and is rewritten as version 1 at the next save.
- A file from a newer version (`TokenFileFromNewerVersion`) or with a broken header
  (`TokenFileBroken`) is deleted: that is the fix, because the desktop asks for the permission once
  more and a new token is saved. It is reported in `token_error` and at once in `detail`, which the
  capture logs at the start (`capture.Capture.logStartNote`), also when the start fails or the
  session never becomes ready. `detail_is_note` marks such a note, so a later close reason replaces
  it.
- The file and its directory are never opened through a symlink (`O_NOFOLLOW`, gate N4). The
  directory is created 0700 and its mode is set through an `O_NOFOLLOW` fd.
- An existing file keeps its mode on open, so `saveToken` sets 0600 with `fchmod`. Any failed step
  is an error (the permission is then not remembered); a token that may not be private is removed.
- The token itself is never logged, only why it was not kept (`token_error`).
- No token in the Start answer: the user did not allow "without asking next time" (KDE) or the
  portal does not persist (xdph, FM-007). The stored token was single-use, so `clearToken` removes
  it (it would only fail next time).

## 3. The libei client (`eis.Receiver`)

### 3.1 Role

The portal's `ConnectToEIS` hands us a Unix stream socket to the compositor's EIS implementation
(KWin 6.8: libeis). On it we are a *receiver* context: the compositor creates a seat, we bind it,
it creates a "capture pointer" device (ei_pointer + ei_button + ei_scroll) and a "capture keyboard"
device (ei_keyboard, XKB keymap fd), and on portal activation it calls
`eis_device_start_emulating(dev, activation_id)` and sends the captured input as events.

Protocol source: libei 1.6.0, `proto/protocol.xml`. The interfaces and the highest versions this
client speaks are `eis.Interface` and `eis.client_versions`: ei_handshake v1, ei_connection v1,
ei_callback v1, ei_pingpong v1, ei_seat v2, ei_device v3, ei_pointer v1, ei_scroll v1, ei_button v1,
ei_keyboard v1. ei_pointer_absolute, ei_touchscreen and ei_text are deliberately not announced and
never bound: KWin would otherwise create its absolute device (FM-015). Opcodes and `since` versions
follow FM-012; the wire format is FM-013.

### 3.2 Behavior (as the libei client, `src/libei*.c`)

- Handshake (`start`): handshake_version(1), context_type(receiver), name, interface_version for
  each interface above in libei's order (`ei_handshake_initialize`) minus the interfaces we do not
  use, finish.
- On `ei_handshake.connection` we send `ei_connection.sync` like libei (`sync`); the callback is
  dropped on `ei_callback.done`. ei_handshake is destroyed by that connection event, so later
  messages to it are skipped. `ei_connection.ping` is answered at once with `ei_pingpong.done(0)`
  (`pong_data`); ei_pingpong.done is a destructor, so the pingpong object is never registered.
- On `ei_seat.done` we bind the OR of the advertised masks for ei_pointer, ei_button, ei_scroll and
  ei_keyboard only, then emit `.ready` (once, for the first seat).
- On `ei_device.done` of a device with version >= 3 we send `ei_device.ready` (FM-014).
- Received keymap fds are closed at once: the keymap is not needed to forward evdev codes. An fd is
  kept only until every message starting in the read that delivered it has been handled
  (`closeFdsBefore`, FM-018), so the fd of a skipped message is closed then and can never be taken
  for a later message.
- `onReadable` reads at most `max_read_per_call` bytes (the socket stays readable for the rest)
  and writes the automatic answers (pongs, sync, bind, ready) between reads, so a flood of pings
  cannot overflow the output buffer while the peer keeps reading.
- Parsing pauses while fewer queue slots than `min_free_event_slots` are free: one message can emit at
  most one event per live device (a seat destroyed while emulating) plus `.ready`. The last queue
  slot is reserved for `.disconnected`.
- Versions: the version of each interface is min(ours, the server's `interface_version` event). A
  server-created object with version 0 or above the negotiated version is a protocol error (libei:
  `DISCONNECT_IF_INVALID_VERSION`), as is a known event whose `since` exceeds the object version.
  `eventSince` knows the `since` of every event: event opcodes are dense from 0, so an interface has
  its last opcode + 1 events, and ei_pingpong has none. `destroyed(serial)` has the same opcode
  (`input_ev_destroyed`) on the four input sub-interfaces.
- Events for unknown or destroyed objects are skipped by length (libei: lookup ENOENT).
- Device state is checked like libei: `start_emulating` needs a resumed, non-emulating device;
  `stop_emulating`, `frame` and input events need an emulating device; otherwise it is a protocol
  error.
- `ei_connection.disconnected` ends the connection even when its arguments are malformed.
- A protocol error found here sends `ei_connection.disconnect` (best effort), like
  `ei_disconnect()`; EOF, transport errors and the server's `disconnected` event do not. A socket
  closed with unread data reports ECONNRESET, which counts as EOF (FM-019).
- Raw system calls return -errno in (-`errno_max`, 0).

### 3.3 Deviations from libei

- libei waits for the server's `handshake_version` event before sending; we queue the handshake in
  `start` because v1 is the only version and every valid server version is >= 1 (FM-016).
- An unknown opcode on a known object is skipped by length (libei disconnects, FM-020).
- If a device is paused or destroyed while emulating we emit `.stop_emulating` (libei emits
  DEVICE_PAUSED / DEVICE_REMOVED, which this API does not have).
- `ei_seat.capability` and `ei_device.interface` for interfaces we do not use (pointer_absolute,
  touchscreen, text, unknown names) are ignored rather than rejected; such sub-objects are not
  registered, so their events are skipped as unknown objects.
- Non-finite floats in motion and scroll events are replaced by 0.
- Bounded memory: messages longer than `max_message_len` (libei: 1 MiB), more than `max_objects`
  live objects, more than `max_fds` unconsumed fds, or more than `out_buf_len` unsent bytes end the
  connection. So do lengths that are not a multiple of 4. The largest real message is a seat or
  device name.

### 3.4 The test peer (`eis.FakeEis`)

`FakeEis` plays KWin's role on the server end of a socket pair, as libeis behaves for KWin 6.8.2
`eisinputcapture.cpp`. It is pumped with `serve` and never blocks.

- On a new client it sends `handshake_version(1)` at once and forces a ping before it reports the
  client as connected, as libeis does; it checks the client's handshake in libeis's order
  (`client_msg_finish`).
- On connect it creates the seat with KWin's allowed capabilities (`advertised`: pointer, absolute,
  keyboard, touch, scroll, button). On bind it creates the devices as KWin does on
  EIS_EVENT_SEAT_BIND: createPointer, createAbsoluteDevice, createKeyboard (FM-015).
- `device_version` 2 is KWin's (FM-014); 3 makes the devices wait for `ei_device.ready` before they
  are resumed (`deviceDone`).
- Differences from libeis: the seat advertises pointer_absolute and touchscreen although the client
  did not announce them (the worst case for the bind mask check), and client violations are
  returned as `error.ClientViolation` instead of a disconnect.
- The keymap fd it sends is one end of a socket pair; `keymap_peer` reads EOF once every copy of the
  sent fd is closed, which proves the client closed it.
