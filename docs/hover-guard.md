# The KWin hover guard (`hoverguard.zig`)

How the hover guard works and why. The problem it solves and the options that were weighed are in
[kwin-hover-re.md](kwin-hover-re.md) (it implements option (d)); the user-facing behavior and the
hardware result are in [mouse-crossing.md](mouse-crossing.md) section 15.2b; the facts (`FM-…`) are
in [facts/mouse.md](facts/mouse.md).

## 1. What it does

While an InputCapture is active, KWin keeps moving the hidden pointer and sends
`wl_pointer.enter` / `leave` to the windows under it, so local windows show hover effects
(FM-021). `HoverGuard` maps a transparent full-output layer-shell overlay on the overlay layer
while a capture is active, so every enter goes to us, and, when it can, locks the pointer with
`zwp_locked_pointer_v1`. A locked pointer freezes KWin's pointer position (`updatePosition`
returns early while `m_locked`), but the deltas still go to the capture (FM-022).

`HoverGuard` is a pure-Zig Wayland client without libc, built on `Wire`, `Msg` and `Reader` from
`wayland_clip.zig`.

## 2. Mapping the overlay (`engage`)

- Only from the `ready` state; idempotent.
- `get_layer_surface` passes a null output: the compositor picks its active output, which in KWin
  follows the pointer (FM-024).
- `set_size(0, 0)` (`size_from_anchors`) with all four anchors: the compositor sizes the surface
  to the anchored output.
- `set_exclusive_zone(-1)` (`exclusive_zone_ignore`): the overlay covers panels too, because their
  exclusive zones are ignored.
- `keyboard_interactivity` is `on_demand` when the layer shell is version 4 or later
  (`version.layer_shell_on_demand`), else `none`. KWin activates a layer surface that accepts focus,
  and only an active (focused) surface can hold a pointer lock (FM-023).
- The first commit has no input region request: the default input region is the whole surface.
- The lock: `lock_pointer` with a null region (the whole surface) and lifetime `oneshot`, so an
  unlock (a focus change) is final.
- The buffer is a memfd of the configured size, zero-filled and never mapped: a transparent
  ARGB8888 image. `max_overlay_side` (16384) bounds a configure, so 16384 x 16384 x 4 bytes still
  fits a u32.

## 3. Taking it down (`disengage`, `GuardedBackend`)

- The lock goes first, then the layer surface, the surface and the buffer, then a
  `wl_display.sync`: the guard is `unmapping` until the sync's `done`. KWin drops the Release warp
  while the pointer is locked (FM-025), so the lock must be gone before the portal `Release`.
- `GuardedBackend` is a `CaptureBackend` between `capture.Capture` and the real backend. A Release
  while the overlay is up first takes the overlay down and holds the Release back until the sync's
  `done` arrives (`HoverGuard.settled`), or until `GuardedBackend.release_wait_ms` passed
  (`released_late` counts those).
- The deferred Release has one slot: a newer Release replaces it, keeping the first one's start
  time. Every other backend call (`start`, `stop`, `setBarriers`, `enable`, `disable`) sends the
  deferred Release first, so the calls keep the caller's order.
- Every event that ends or suspends the capture (`deactivated`, `disabled`, `closed`, `zones`)
  removes the overlay, enabled or not: an overlay without a capture would eat the user's clicks.
- Closing the Wayland connection (`deinit`, or a daemon crash) destroys the overlay and the lock in
  the compositor.

## 4. Uncaptured input (`takeUncaptured`, `onUncaptured`)

While a capture is active, KWin hands buttons and keys to EIS, never to a surface (FM-026). Our only
surface is the overlay, so a `wl_pointer.button` or `wl_keyboard.key` press that reaches it means
the compositor is not capturing any more (a portal-side drop with no signal). The overlay goes at
once (local input comes back), `counters.uncaptured_input` counts it, and `takeUncaptured` tells
the daemon, which ends forwarding with `capture.Reason.capture_lost` (gate P3 r6 G6-H1).

- Only while engaged: a press that crossed our destroy (`unmapping`) belongs to a capture that is
  ending anyway.
- Presses count whatever `Options.verbose` says; only the enter/leave logging is verbose (too
  chatty for the daemon).

## 5. Protocol housekeeping

- Startup takes two round trips (`startup_cb`): the first lists the globals, the second answers
  the binds, so the seat's capabilities (and with them the pointer) are known.
- Client ids: freed ids (after `wl_display.delete_id`) are reused first, as libwayland does, so the
  compositor's object map does not grow with every crossing (`next_id`, `free_ids`). An object we
  destroyed (or a `done` callback) is a zombie until its `delete_id`; events for zombies (a
  configure for a removed overlay, ...) are ignored.
- The keymap fd of `wl_keyboard.keymap` is closed at once: it is not needed, and a kept fd would
  pile up.
- Log lines are cut at `log_line_max`. A compositor error, EOF or a full buffer is logged, then
  everything is off and the connection is closed (`logFail`).
- `wl_fixed` is a signed 24.8 fixed-point number, printed with two decimals (`Fixed`).

## 6. Protocol numbers

Opcodes are the position of the request (event) in its interface, from 0 (`hoverguard.op`).

Core (wayland.xml):

| Interface | Requests | Events |
|---|---|---|
| wl_display | sync=0, get_registry=1 | error=0, delete_id=1 |
| wl_registry | bind=0 | global=0, global_remove=1 |
| wl_callback | | done=0 |
| wl_compositor | create_surface=0 | |
| wl_shm | create_pool(new_id, fd, size)=0 | |
| wl_shm_pool | create_buffer(new_id, offset, w, h, stride, format)=0, destroy=1 | |
| wl_buffer | destroy=0 | release=0 |
| wl_surface | destroy=0, attach=1, damage=2, commit=6, damage_buffer=9 (v4) | |
| wl_seat | get_pointer=0, get_keyboard=1 | capabilities=0, name=1 |
| wl_pointer | | enter(serial, surface, x, y)=0, leave(serial, surface)=1, motion=2, button(serial, time, button, state)=3 (state: released 0, pressed 1) |
| wl_keyboard | | keymap(format, fd, size)=0, enter=1, leave=2, key(serial, time, key, state)=3 (state: released 0, pressed 1) |

Layer shell (wlr-layer-shell-unstable-v1):

| Interface | Requests | Events |
|---|---|---|
| zwlr_layer_shell_v1 | get_layer_surface(new_id, surface, output?, layer, namespace)=0 | |
| zwlr_layer_surface_v1 | set_size=0, set_anchor=1, set_exclusive_zone=2, set_keyboard_interactivity=4, ack_configure=6, destroy=7 | configure(serial, w, h)=0, closed=1 |

Values: layer overlay = 3; anchor top 1, bottom 2, left 4, right 8; keyboard_interactivity none 0,
exclusive 1, on_demand 2 (v4 and later).

Pointer constraints (pointer-constraints-unstable-v1; not installed on disk, taken from the spec):

| Interface | Requests | Events |
|---|---|---|
| zwp_pointer_constraints_v1 (v1) | destroy=0, lock_pointer(new_id zwp_locked_pointer_v1, surface, pointer, region?, lifetime uint)=1, confine_pointer(...)=2 | |
| zwp_locked_pointer_v1 | destroy=0, set_cursor_position_hint(fixed x, fixed y)=1, set_region(region?)=2 | locked=0, unlocked=1 |

Lifetime: oneshot 1, persistent 2.

## 7. The test compositor (`hoverguard.TestCompositor`)

The compositor on the server end of a socket pair, for the tests:

- Globals: 1 wl_compositor v6, 2 wl_shm v2, 3 zwlr_layer_shell_v1 (`layer_shell_version`, 0 =
  absent), 4 wl_seat v7 (pointer), 5 zwp_pointer_constraints_v1 v1 (if `constraints`), 6
  wl_output (not bindable). A bind of global `n` makes `bindable[n - first_global]`.
- Every request is appended to `trace` as `kind.name args\n` (display requests too; fds as `fd`).
  The request signatures in `sigs` use wayland.xml's argument types; any type other than `u`, `n`
  or `s` is an fd (`h`).
- New client ids follow libwayland's rule: a free id, or the next one (`id_count`).
- A layer surface gets `configure(serial, out_w x out_h)` on its first commit; a lock gets
  `locked` once its surface has a committed buffer (if `auto_lock`). With `hold_sync`, the `done`
  of `wl_display.sync` waits for `releaseSyncs`.
- A new keyboard gets a small memfd keymap (`xkb_v1`), as a real compositor sends one.
- When the client is gone, whatever the compositor still had to say is dropped.
