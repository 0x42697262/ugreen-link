// SPDX-License-Identifier: GPL-3.0-or-later
//! The KWin hover guard (docs/kwin-hover-re.md, section 2 option (d)).
//!
//! While an InputCapture is active, KWin keeps moving the hidden pointer and sends
//! `wl_pointer.enter`/`leave` to the windows under it, so local windows show hover effects. The
//! guard maps a transparent full-output layer-shell overlay on the overlay layer while a capture
//! is active (every enter then goes to us) and, when it can, locks the pointer with
//! `zwp_locked_pointer_v1`, which freezes KWin's pointer position (`updatePosition` returns early
//! while `m_locked`) but still sends the deltas to the capture.
//!
//! The lock must be gone before the portal `Release`: KWin drops the release warp while the
//! pointer is locked. `GuardedBackend` therefore sits between `capture.Capture` and the real
//! backend: a Release while the overlay is up first destroys the lock and the overlay, sends a
//! `wl_display.sync`, and forwards the Release when the sync's `done` arrives (or after
//! `release_wait_ms`).
//!
//! Pure-Zig Wayland client (no libc): `Wire`, `Msg`, `Reader` from wayland_clip.zig. Opcodes are
//! the position of the request (event) in its interface, from 0.
//! Core (wayland.xml):
//!   wl_display     req: sync=0 get_registry=1             ev: error=0 delete_id=1
//!   wl_registry    req: bind=0                            ev: global=0 global_remove=1
//!   wl_callback                                           ev: done=0
//!   wl_compositor  req: create_surface=0
//!   wl_shm         req: create_pool(new_id, fd, size)=0
//!   wl_shm_pool    req: create_buffer(new_id, offset, w, h, stride, format)=0 destroy=1
//!   wl_buffer      req: destroy=0                         ev: release=0
//!   wl_surface     req: destroy=0 attach=1 damage=2 commit=6 damage_buffer=9 (v4)
//!   wl_seat        req: get_pointer=0 get_keyboard=1      ev: capabilities=0 name=1
//!   wl_pointer     ev: enter(serial, surface, x, y)=0 leave(serial, surface)=1 motion=2
//!                      button(serial, time, button, state)=3 (state: released 0, pressed 1)
//!   wl_keyboard    ev: keymap(format, fd, size)=0 enter=1 leave=2
//!                      key(serial, time, key, state)=3 (state: released 0, pressed 1)
//!
//! Uncaptured input (gate P3 r6 G6-H1): while a capture is active KWin hands buttons and keys to
//! EIS, never to a surface. A `wl_pointer.button` or `wl_keyboard.key` press that reaches us (our
//! only surface is the overlay) therefore means the compositor is not capturing any more (a
//! portal-side drop with no signal): the overlay goes at once and `takeUncaptured` tells the
//! daemon, which ends forwarding so local input comes back.
//! Layer shell (wlr-layer-shell-unstable-v1):
//!   zwlr_layer_shell_v1   req: get_layer_surface(new_id, surface, output?, layer, namespace)=0
//!   zwlr_layer_surface_v1 req: set_size=0 set_anchor=1 set_exclusive_zone=2
//!                              set_keyboard_interactivity=4 ack_configure=6 destroy=7
//!                         ev: configure(serial, w, h)=0 closed=1
//!   layer overlay = 3; anchor top 1 | bottom 2 | left 4 | right 8;
//!   keyboard_interactivity none 0, exclusive 1, on_demand 2 (v4+).
//! Pointer constraints (pointer-constraints-unstable-v1, not on disk; from the spec):
//!   zwp_pointer_constraints_v1 (v1) req: destroy=0
//!       lock_pointer(new_id zwp_locked_pointer_v1, surface, pointer, region?, lifetime uint)=1
//!       confine_pointer(...)=2; lifetime: oneshot 1, persistent 2
//!   zwp_locked_pointer_v1      req: destroy=0 set_cursor_position_hint(fixed x, fixed y)=1
//!                                   set_region(region?)=2
//!                              ev: locked=0 unlocked=1

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const wl = @import("wayland_clip.zig");
const capture_backend = @import("capture_backend.zig");
const Env = @import("env.zig").Env;
const logging = @import("logging.zig");

const Wire = wl.Wire;
const Msg = wl.Msg;
const Reader = wl.Reader;
const sysErr = wl.sysErr;
const closeFd = wl.closeFd;

pub const namespace = "ugreen-link-hover-guard";
const max_objs = 32;
/// The longest log line (longer lines are cut).
const log_line_max = 320;
/// The largest overlay side accepted from a configure (16384 x 16384 x 4 bytes fits a u32).
const max_overlay_side = 16384;

/// The interfaces the guard binds.
pub const iface = struct {
    pub const compositor = "wl_compositor";
    pub const shm = "wl_shm";
    pub const layer_shell = "zwlr_layer_shell_v1";
    pub const seat = "wl_seat";
    pub const constraints = "zwp_pointer_constraints_v1";
};

/// The interface versions the guard binds (at most `max_*`), and the versions features need.
pub const version = struct {
    pub const max_compositor = 4;
    pub const shm = 1;
    pub const max_layer_shell = 4;
    pub const max_seat = 5;
    pub const constraints = 1;
    /// wl_surface.damage_buffer.
    pub const compositor_damage_buffer = 4;
    /// zwlr_layer_surface_v1 keyboard_interactivity on_demand.
    pub const layer_shell_on_demand = 4;
};

/// wl_fixed: a signed 24.8 fixed-point number.
const fixed = struct {
    const frac_bits = 8;
    const frac_mask = (1 << frac_bits) - 1;
    const one = 1 << frac_bits;
    /// Printed with two decimals.
    const hundredths = 100;
};

pub const op = struct {
    pub const display = struct {
        pub const req_sync = 0;
        pub const req_get_registry = 1;
        pub const ev_error = 0;
        pub const ev_delete_id = 1;
    };
    pub const registry = struct {
        pub const req_bind = 0;
        pub const ev_global = 0;
        pub const ev_global_remove = 1;
    };
    pub const callback = struct {
        pub const ev_done = 0;
    };
    pub const compositor = struct {
        pub const req_create_surface = 0;
    };
    pub const shm = struct {
        pub const req_create_pool = 0;
        pub const format_argb8888 = 0;
        pub const argb8888_bytes_per_pixel = 4;
    };
    pub const pool = struct {
        pub const req_create_buffer = 0;
        pub const req_destroy = 1;
    };
    pub const buffer = struct {
        pub const req_destroy = 0;
    };
    pub const surface = struct {
        pub const req_destroy = 0;
        pub const req_attach = 1;
        pub const req_damage = 2;
        pub const req_commit = 6;
        pub const req_damage_buffer = 9;
    };
    pub const seat = struct {
        pub const req_get_pointer = 0;
        pub const req_get_keyboard = 1;
        pub const ev_capabilities = 0;
        pub const cap_pointer = 1;
        pub const cap_keyboard = 2;
    };
    pub const pointer = struct {
        pub const ev_enter = 0;
        pub const ev_leave = 1;
        pub const ev_button = 3;
        pub const state_pressed = 1;
    };
    pub const keyboard = struct {
        pub const ev_keymap = 0;
        pub const ev_key = 3;
        pub const state_pressed = 1;
        pub const keymap_format_xkb_v1 = 1;
    };
    pub const layer_shell = struct {
        pub const req_get_layer_surface = 0;
        pub const layer_overlay = 3;
    };
    pub const layer_surface = struct {
        pub const req_set_size = 0;
        pub const req_set_anchor = 1;
        pub const req_set_exclusive_zone = 2;
        pub const req_set_keyboard_interactivity = 4;
        pub const req_ack_configure = 6;
        pub const req_destroy = 7;
        pub const ev_configure = 0;
        pub const ev_closed = 1;
        pub const anchor_top = 1;
        pub const anchor_bottom = 2;
        pub const anchor_left = 4;
        pub const anchor_right = 8;
        pub const anchor_all = anchor_top | anchor_bottom | anchor_left | anchor_right;
        /// set_size 0: the compositor picks the size (here: the anchored output's).
        pub const size_from_anchors = 0;
        /// set_exclusive_zone -1: the surface ignores the other surfaces' exclusive zones.
        pub const exclusive_zone_ignore: i32 = -1;
        pub const keyboard_none = 0;
        pub const keyboard_on_demand = 2;
    };
    /// zwp_pointer_constraints_v1 (see the header comment).
    pub const constraints = struct {
        pub const req_destroy = 0;
        pub const req_lock_pointer = 1;
        pub const lifetime_oneshot = 1;
        pub const lifetime_persistent = 2;
    };
    /// zwp_locked_pointer_v1.
    pub const locked_pointer = struct {
        pub const req_destroy = 0;
        pub const ev_locked = 0;
        pub const ev_unlocked = 1;
    };
};

pub const Options = struct {
    lock: bool = true,
    /// Also log wl_pointer enter/leave (diagnostics; too chatty for the daemon).
    verbose: bool = false,
};
pub const LogFn = logging.Fn;
pub const State = enum { off, connecting, ready, mapping, mapped, unmapping, failed };

pub const Counters = struct {
    /// Overlays mapped (engage calls that started one).
    engaged: u64 = 0,
    /// `locked` / `unlocked` events.
    locked: u64 = 0,
    unlocked: u64 = 0,
    /// Engagements that asked for a lock and never got `locked`.
    lock_refused: u64 = 0,
    /// Releases sent before the compositor confirmed the overlay and lock were gone.
    released_late: u64 = 0,
    /// Button or key presses that reached the overlay: the compositor was not capturing (G6-H1).
    uncaptured_input: u64 = 0,
};

const StartupPhase = enum { none, globals, binds };

const Kind = enum { registry, callback, compositor, shm, pool, buffer, surface, layer_shell, layer_surface, seat, pointer, keyboard, constraints, locked_pointer };

const Obj = struct {
    live: bool = false,
    id: u32 = 0,
    kind: Kind = .registry,
    /// Destroyed by us (or a done callback), waiting for wl_display.delete_id.
    zombie: bool = false,
};

/// One wl_fixed as "123.45".
const Fixed = struct {
    v: i32,
    pub fn format(self: Fixed, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const a: u32 = @abs(self.v);
        try w.print("{s}{d}.{d:0>2}", .{ if (self.v < 0) "-" else "", a >> fixed.frac_bits, (a & fixed.frac_mask) * fixed.hundredths / fixed.one });
    }
};

pub const HoverGuard = struct {
    log_ctx: ?*anyopaque = null,
    log_fn: ?LogFn = null,
    counters: Counters = .{},

    gpa: Allocator,
    opts: Options,
    state: State = .off,
    wire: Wire = .{},
    objs: [max_objs]Obj = @splat(.{}),
    /// The next never-used client id; freed ids (after delete_id) are reused first, as
    /// libwayland does, so the compositor's object map does not grow with every crossing.
    next_id: u32 = wl.first_client_id,
    free_ids: [max_objs]u32 = undefined,
    n_free: usize = 0,

    registry: u32 = 0,
    /// The startup round trips: globals listed, then binds answered (seat capabilities).
    startup_cb: u32 = 0,
    startup_phase: StartupPhase = .none,
    compositor: u32 = 0,
    compositor_version: u32 = 0,
    shm: u32 = 0,
    layer_shell: u32 = 0,
    layer_shell_version: u32 = 0,
    seat: u32 = 0,
    pointer: u32 = 0,
    keyboard: u32 = 0,
    constraints: u32 = 0,
    /// A press reached the overlay since the last `takeUncaptured` (G6-H1).
    uncaptured: bool = false,

    // The overlay (one at a time).
    surface: u32 = 0,
    layer_surface: u32 = 0,
    buffer: u32 = 0,
    buf_w: u32 = 0,
    buf_h: u32 = 0,
    locked_pointer: u32 = 0,
    is_locked: bool = false,
    got_locked: bool = false,
    /// The sync after a disengage.
    unmap_cb: u32 = 0,
    no_lock_logged: bool = false,

    pub fn init(alloc: Allocator, opts: Options) HoverGuard {
        return .{ .gpa = alloc, .opts = opts };
    }

    pub fn deinit(self: *HoverGuard) void {
        // Closing the connection destroys the overlay and the lock in the compositor.
        self.wire.close();
        self.reset();
    }

    /// Connects to $WAYLAND_DISPLAY in $XDG_RUNTIME_DIR (from `env`; non-blocking) and starts the
    /// protocol.
    pub fn connect(self: *HoverGuard, env: Env) !void {
        if (self.state != .off) return error.AlreadyConnected;
        var path_buf: [wl.socket_path_len]u8 = undefined;
        _ = wl.socketPath(&path_buf, env.wayland_display, env.xdg_runtime_dir) catch {
            self.fail("no Wayland display (WAYLAND_DISPLAY / XDG_RUNTIME_DIR)", .{});
            return error.NoCompositor;
        };
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, wl.socket_protocol);
        if (sysErr(rc) != .SUCCESS) {
            self.fail("cannot create a socket", .{});
            return error.NoCompositor;
        }
        const fd: posix.fd_t = @intCast(rc);
        var addr = linux.sockaddr.un{ .path = path_buf };
        while (true) switch (sysErr(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un)))) {
            .SUCCESS => break,
            .INTR => continue,
            else => |e| {
                closeFd(fd);
                self.fail("cannot connect to the compositor ({s})", .{@tagName(e)});
                return error.NoCompositor;
            },
        };
        self.connectFd(fd);
    }

    /// Starts the protocol on an already connected socket (takes ownership).
    pub fn connectFd(self: *HoverGuard, fd: posix.fd_t) void {
        if (self.state != .off) {
            closeFd(fd);
            return;
        }
        self.wire.fd = fd;
        self.state = .connecting;
        wl.setNonBlockCloexec(fd) catch return self.fail("cannot set up the Wayland socket", .{});
        self.registry = self.newObj(.registry);
        self.reqArgs(wl.display_id, op.display.req_get_registry, &.{self.registry});
        self.startSync(.globals);
        self.flush();
    }

    /// The socket: POLLIN, plus POLLOUT while output is buffered. 0 when not connected.
    pub fn pollFds(self: *HoverGuard, out: []posix.pollfd) usize {
        if (self.wire.fd < 0 or out.len == 0) return 0;
        out[0] = .{ .fd = self.wire.fd, .events = linux.POLL.IN | (if (self.wire.out_len > 0) @as(i16, linux.POLL.OUT) else 0), .revents = 0 };
        return 1;
    }

    /// Non-blocking: read and handle what arrived, flush.
    pub fn dispatch(self: *HoverGuard) void {
        if (self.wire.fd < 0) return;
        self.flush();
        while (self.wire.fd >= 0) {
            self.parseBuffered();
            if (self.wire.fd < 0) return;
            switch (self.wire.recv(wl.max_read_per_dispatch)) {
                .data => {},
                .again => break,
                .eof => return self.fail("the compositor closed the connection", .{}),
                .err, .fds => return self.fail("cannot read from the compositor", .{}),
            }
        }
        self.flush();
    }

    /// Maps the overlay (and locks the pointer when possible). Only from `ready`; idempotent.
    pub fn engage(self: *HoverGuard) void {
        if (self.state != .ready) return;
        const ls = op.layer_surface;
        self.surface = self.newObj(.surface);
        self.layer_surface = self.newObj(.layer_surface);
        if (self.state == .failed) return;
        self.reqArgs(self.compositor, op.compositor.req_create_surface, &.{self.surface});
        var m = Msg.init(self.layer_shell, op.layer_shell.req_get_layer_surface);
        m.putU32(self.layer_surface);
        m.putU32(self.surface);
        m.putU32(wl.null_id); // output: the compositor's active output (follows the pointer in KWin)
        m.putU32(op.layer_shell.layer_overlay);
        m.putString(namespace);
        self.send(&m, null);
        self.reqArgs(self.layer_surface, ls.req_set_size, &.{ ls.size_from_anchors, ls.size_from_anchors });
        self.reqArgs(self.layer_surface, ls.req_set_anchor, &.{ls.anchor_all});
        // -1: over panels too (their exclusive zones are ignored).
        self.reqArgs(self.layer_surface, ls.req_set_exclusive_zone, &.{@as(u32, @bitCast(ls.exclusive_zone_ignore))});
        // KWin activates a layer surface that accepts focus; only an active (focused) surface
        // can hold a lock (pointer_input.cpp:711-715). on_demand needs layer shell v4.
        const kb: u32 = if (self.layer_shell_version >= version.layer_shell_on_demand) ls.keyboard_on_demand else ls.keyboard_none;
        self.reqArgs(self.layer_surface, ls.req_set_keyboard_interactivity, &.{kb});
        // The default input region is the whole surface.
        self.reqArgs(self.surface, op.surface.req_commit, &.{});
        self.got_locked = false;
        self.is_locked = false;
        if (self.canLock()) {
            self.locked_pointer = self.newObj(.locked_pointer);
            // null region: the whole surface; oneshot: an unlock (focus change) is final.
            self.reqArgs(self.constraints, op.constraints.req_lock_pointer, &.{ self.locked_pointer, self.surface, self.pointer, wl.null_id, op.constraints.lifetime_oneshot });
        }
        if (self.state == .failed) return;
        self.state = .mapping;
        self.counters.engaged += 1;
        self.flush();
    }

    /// Destroys the lock, the overlay and its buffer, then a sync: `unmapping` until its done.
    /// Idempotent; nothing when not engaged.
    pub fn disengage(self: *HoverGuard) void {
        if (!self.engaged()) return;
        if (self.locked_pointer != 0 and !self.got_locked) {
            self.counters.lock_refused += 1;
            self.log(.warn, "the compositor never locked the pointer (no keyboard focus for the overlay?)", .{});
        }
        // The lock goes first: KWin drops the Release warp while the pointer is locked.
        self.destroy(self.locked_pointer, op.locked_pointer.req_destroy);
        self.destroy(self.layer_surface, op.layer_surface.req_destroy);
        self.destroy(self.surface, op.surface.req_destroy);
        self.destroy(self.buffer, op.buffer.req_destroy);
        self.locked_pointer = 0;
        self.layer_surface = 0;
        self.surface = 0;
        self.buffer = 0;
        self.buf_w = 0;
        self.buf_h = 0;
        self.is_locked = false;
        if (self.state == .failed) return;
        self.unmap_cb = self.newObj(.callback);
        if (self.state == .failed) return;
        self.reqArgs(wl.display_id, op.display.req_sync, &.{self.unmap_cb});
        if (self.state == .failed) return;
        self.state = .unmapping;
        self.flush();
    }

    pub fn engaged(self: *const HoverGuard) bool {
        return self.state == .mapping or self.state == .mapped;
    }

    /// Not engaged and no unmapping sync outstanding (also when off, failed or disconnected).
    pub fn settled(self: *const HoverGuard) bool {
        return !self.engaged() and self.state != .unmapping;
    }

    pub fn locked(self: *const HoverGuard) bool {
        return self.is_locked;
    }

    /// True once after a button or key press reached the overlay (the compositor is not
    /// capturing; the overlay is already gone). The daemon then ends forwarding (G6-H1).
    pub fn takeUncaptured(self: *HoverGuard) bool {
        const u = self.uncaptured;
        self.uncaptured = false;
        return u;
    }

    /// A press on the overlay: during a real capture the compositor gives presses to EIS, so the
    /// capture is gone. Overlay off at once (local input comes back), and the daemon is told.
    /// Only while engaged: a press that crossed our destroy (unmapping) belongs to a capture that
    /// is ending anyway.
    fn onUncaptured(self: *HoverGuard, what: []const u8) void {
        if (!self.engaged()) return;
        self.counters.uncaptured_input += 1;
        self.uncaptured = true;
        self.log(.warn, "a {s} press reached the overlay: the compositor is not capturing; overlay removed", .{what});
        self.disengage();
    }

    // --- internals ---

    fn canLock(self: *const HoverGuard) bool {
        return self.opts.lock and self.constraints != 0 and self.pointer != 0 and self.layer_shell_version >= version.layer_shell_on_demand;
    }

    fn log(self: *HoverGuard, level: logging.Level, comptime fmt: []const u8, args: anytype) void {
        const f = self.log_fn orelse return;
        var buf: [log_line_max]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.print("hover guard: " ++ fmt, args) catch {};
        f(self.log_ctx, level, w.buffered());
    }

    /// Compositor error, EOF, a full buffer: everything off, the connection closed.
    fn fail(self: *HoverGuard, comptime fmt: []const u8, args: anytype) void {
        self.log(.warn, fmt ++ "; hover guard off", args);
        self.wire.close();
        self.reset();
        self.state = .failed;
    }

    /// Forgets every object (the caller closed the connection); keeps logging, counters, state.
    fn reset(self: *HoverGuard) void {
        var fresh = HoverGuard.init(self.gpa, self.opts);
        fresh.log_ctx = self.log_ctx;
        fresh.log_fn = self.log_fn;
        fresh.counters = self.counters;
        fresh.state = self.state;
        fresh.no_lock_logged = self.no_lock_logged;
        fresh.uncaptured = self.uncaptured;
        self.* = fresh;
    }

    fn newObj(self: *HoverGuard, kind: Kind) u32 {
        if (self.state == .failed) return 0;
        for (&self.objs) |*o| if (!o.live) {
            const id = if (self.n_free > 0) blk: {
                self.n_free -= 1;
                break :blk self.free_ids[self.n_free];
            } else blk: {
                self.next_id += 1;
                break :blk self.next_id - 1;
            };
            o.* = .{ .live = true, .id = id, .kind = kind };
            return id;
        };
        self.fail("too many Wayland objects", .{});
        return 0;
    }

    fn find(self: *HoverGuard, id: u32) ?*Obj {
        if (id == 0) return null;
        for (&self.objs) |*o| if (o.live and o.id == id) return o;
        return null;
    }

    fn freeObj(self: *HoverGuard, o: *Obj) void {
        if (self.n_free < self.free_ids.len) {
            self.free_ids[self.n_free] = o.id;
            self.n_free += 1;
        }
        o.* = .{};
    }

    fn send(self: *HoverGuard, m: *Msg, fd: ?posix.fd_t) void {
        if (self.wire.fd < 0) {
            if (fd) |f| closeFd(f);
            return;
        }
        const bytes = m.bytes() orelse {
            if (fd) |f| closeFd(f);
            return self.fail("request too long", .{});
        };
        self.wire.queue(bytes, fd) catch return self.fail("output buffer full", .{});
    }

    fn flush(self: *HoverGuard) void {
        if (self.wire.fd < 0) return;
        self.wire.flush() catch self.fail("cannot write to the compositor", .{});
    }

    fn reqArgs(self: *HoverGuard, id: u32, opcode: u16, args: []const u32) void {
        var m = Msg.init(id, opcode);
        for (args) |a| m.putU32(a);
        self.send(&m, null);
    }

    /// A destructor request; the id stays reserved until delete_id.
    fn destroy(self: *HoverGuard, id: u32, opcode: u16) void {
        if (id == 0) return;
        self.reqArgs(id, opcode, &.{});
        if (self.find(id)) |o| o.zombie = true;
    }

    fn startSync(self: *HoverGuard, phase: StartupPhase) void {
        self.startup_cb = self.newObj(.callback);
        self.startup_phase = phase;
        self.reqArgs(wl.display_id, op.display.req_sync, &.{self.startup_cb});
    }

    fn bind(self: *HoverGuard, name: u32, interface: []const u8, ver: u32, kind: Kind) u32 {
        const id = self.newObj(kind);
        var m = Msg.init(self.registry, op.registry.req_bind);
        m.putU32(name);
        m.putString(interface);
        m.putU32(ver);
        m.putU32(id);
        self.send(&m, null);
        return id;
    }

    fn parseBuffered(self: *HoverGuard) void {
        var pos: usize = 0;
        defer if (self.wire.fd >= 0) self.wire.consume(pos);
        while (self.wire.fd >= 0) {
            const h = (wl.peekHeader(self.wire.in_buf[pos..self.wire.in_len]) catch
                return self.fail("malformed message from the compositor", .{})) orelse return;
            if (self.wire.in_len - pos < h.size) return;
            var r = Reader{ .data = self.wire.in_buf[pos + wl.header_len .. pos + h.size] };
            pos += h.size;
            self.handle(h.id, h.opcode, &r) catch
                return self.fail("truncated event {d}.{d} from the compositor", .{ h.id, h.opcode });
        }
    }

    fn handle(self: *HoverGuard, id: u32, opcode: u16, r: *Reader) error{Truncated}!void {
        if (id == wl.display_id) return self.onDisplay(opcode, r);
        const o = self.find(id) orelse return;
        // Events for objects we destroyed (a configure for a removed overlay, ...) are ignored.
        if (o.zombie) return;
        switch (o.kind) {
            .registry => if (opcode == op.registry.ev_global) {
                const name = try r.getU32();
                const interface = (try r.getString()) orelse "";
                const ver = try r.getU32();
                self.onGlobal(name, interface, ver);
            },
            .callback => if (opcode == op.callback.ev_done) {
                o.zombie = true;
                if (id == self.startup_cb) {
                    self.startup_cb = 0;
                    self.onStartupDone();
                } else if (id == self.unmap_cb) {
                    self.unmap_cb = 0;
                    if (self.state == .unmapping) {
                        self.state = .ready;
                        self.log(.debug, "overlay removed", .{});
                    }
                }
            },
            .seat => if (opcode == op.seat.ev_capabilities) {
                const caps = try r.getU32();
                if (caps & op.seat.cap_pointer != 0 and self.pointer == 0) {
                    self.pointer = self.newObj(.pointer);
                    self.reqArgs(self.seat, op.seat.req_get_pointer, &.{self.pointer});
                }
                if (caps & op.seat.cap_keyboard != 0 and self.keyboard == 0) {
                    self.keyboard = self.newObj(.keyboard);
                    self.reqArgs(self.seat, op.seat.req_get_keyboard, &.{self.keyboard});
                }
            },
            // Presses count whatever `verbose` says; only enter/leave logging is verbose.
            .pointer => switch (opcode) {
                op.pointer.ev_button => {
                    _ = try r.getU32();
                    _ = try r.getU32();
                    _ = try r.getU32();
                    if (try r.getU32() == op.pointer.state_pressed) self.onUncaptured("button");
                },
                op.pointer.ev_enter => if (self.opts.verbose) {
                    _ = try r.getU32();
                    const s = try r.getU32();
                    const x: i32 = @bitCast(try r.getU32());
                    const y: i32 = @bitCast(try r.getU32());
                    self.log(.debug, "pointer enter {s} at {f},{f}", .{ self.whose(s), Fixed{ .v = x }, Fixed{ .v = y } });
                },
                op.pointer.ev_leave => if (self.opts.verbose) {
                    _ = try r.getU32();
                    self.log(.debug, "pointer leave {s}", .{self.whose(try r.getU32())});
                },
                else => {},
            },
            .keyboard => switch (opcode) {
                // The keymap's fd is not needed: closed at once (a kept fd would pile up).
                op.keyboard.ev_keymap => if (self.wire.takeFd()) |f| closeFd(f),
                op.keyboard.ev_key => {
                    _ = try r.getU32();
                    _ = try r.getU32();
                    _ = try r.getU32();
                    if (try r.getU32() == op.keyboard.state_pressed) self.onUncaptured("key");
                },
                else => {},
            },
            .layer_surface => try self.onLayerSurface(opcode, r),
            .locked_pointer => switch (opcode) {
                op.locked_pointer.ev_locked => {
                    self.is_locked = true;
                    self.got_locked = true;
                    self.counters.locked += 1;
                    self.log(.debug, "pointer locked", .{});
                },
                op.locked_pointer.ev_unlocked => {
                    self.is_locked = false;
                    self.counters.unlocked += 1;
                    self.log(.debug, "pointer unlocked by the compositor", .{});
                },
                else => {},
            },
            else => {},
        }
    }

    fn whose(self: *const HoverGuard, s: u32) []const u8 {
        return if (s != 0 and s == self.surface) "overlay" else "another surface";
    }

    fn onDisplay(self: *HoverGuard, opcode: u16, r: *Reader) error{Truncated}!void {
        switch (opcode) {
            op.display.ev_error => {
                const obj = try r.getU32();
                const code = try r.getU32();
                const msg = (try r.getString()) orelse "";
                const kind = if (self.find(obj)) |o| @tagName(o.kind) else "?";
                self.fail("compositor error on object {d} ({s}) code {d}: {s}", .{ obj, kind, code, msg });
            },
            op.display.ev_delete_id => {
                const id = try r.getU32();
                if (self.find(id)) |o| self.freeObj(o);
            },
            else => {},
        }
    }

    fn onGlobal(self: *HoverGuard, name: u32, interface: []const u8, ver: u32) void {
        if (std.mem.eql(u8, interface, iface.compositor) and self.compositor == 0) {
            self.compositor_version = @min(ver, version.max_compositor);
            self.compositor = self.bind(name, interface, self.compositor_version, .compositor);
        } else if (std.mem.eql(u8, interface, iface.shm) and self.shm == 0) {
            self.shm = self.bind(name, interface, version.shm, .shm);
        } else if (std.mem.eql(u8, interface, iface.layer_shell) and self.layer_shell == 0) {
            self.layer_shell_version = @min(ver, version.max_layer_shell);
            self.layer_shell = self.bind(name, interface, self.layer_shell_version, .layer_shell);
        } else if (std.mem.eql(u8, interface, iface.seat) and self.seat == 0) {
            self.seat = self.bind(name, interface, @min(ver, version.max_seat), .seat);
        } else if (std.mem.eql(u8, interface, iface.constraints) and self.constraints == 0) {
            self.constraints = self.bind(name, interface, version.constraints, .constraints);
        }
    }

    fn onStartupDone(self: *HoverGuard) void {
        if (self.startup_phase == .globals) {
            if (self.layer_shell == 0)
                return self.fail("the compositor has no zwlr_layer_shell_v1 (layer shell)", .{});
            if (self.compositor == 0 or self.shm == 0)
                return self.fail("the compositor lacks wl_compositor or wl_shm", .{});
            // A second round trip: the seat's capabilities (and so the pointer) answer the binds.
            return self.startSync(.binds);
        }
        self.state = .ready;
        if (!self.opts.lock) {
            self.log(.info, "ready (layer shell v{d}; pointer lock off)", .{self.layer_shell_version});
        } else if (self.canLock()) {
            self.log(.info, "ready (layer shell v{d}, pointer constraints)", .{self.layer_shell_version});
        } else if (!self.no_lock_logged) {
            self.no_lock_logged = true;
            const why = if (self.constraints == 0)
                "the compositor has no zwp_pointer_constraints_v1"
            else if (self.layer_shell_version < version.layer_shell_on_demand)
                "layer shell below v4 has no on-demand keyboard focus, which a lock needs"
            else
                "the seat has no pointer";
            self.log(.warn, "ready (layer shell v{d}) without a pointer lock: {s}; the overlay still takes the hover", .{ self.layer_shell_version, why });
        }
    }

    fn onLayerSurface(self: *HoverGuard, opcode: u16, r: *Reader) error{Truncated}!void {
        switch (opcode) {
            op.layer_surface.ev_configure => {
                const serial = try r.getU32();
                const w = try r.getU32();
                const h = try r.getU32();
                self.reqArgs(self.layer_surface, op.layer_surface.req_ack_configure, &.{serial});
                if (w == 0 or h == 0 or w > max_overlay_side or h > max_overlay_side) {
                    self.log(.warn, "overlay configured with size {d}x{d}; removed", .{ w, h });
                    return self.disengage();
                }
                if (self.buffer == 0 or w != self.buf_w or h != self.buf_h) {
                    self.destroy(self.buffer, op.buffer.req_destroy);
                    self.buffer = 0;
                    self.createBuffer(w, h) catch |e| {
                        self.log(.warn, "cannot create the {d}x{d} shm buffer ({s}); overlay removed", .{ w, h, @errorName(e) });
                        return self.disengage();
                    };
                    if (self.state == .failed) return;
                }
                self.reqArgs(self.surface, op.surface.req_attach, &.{ self.buffer, 0, 0 });
                const dmg: u16 = if (self.compositor_version >= version.compositor_damage_buffer) op.surface.req_damage_buffer else op.surface.req_damage;
                self.reqArgs(self.surface, dmg, &.{ 0, 0, w, h });
                self.reqArgs(self.surface, op.surface.req_commit, &.{});
                if (self.state == .mapping) {
                    self.state = .mapped;
                    self.log(.debug, "overlay mapped {d}x{d}{s}", .{ w, h, if (self.locked_pointer != 0) ", pointer lock requested" else ", no pointer lock" });
                }
            },
            op.layer_surface.ev_closed => {
                self.log(.warn, "overlay closed by the compositor", .{});
                self.disengage();
            },
            else => {},
        }
    }

    fn createBuffer(self: *HoverGuard, w: u32, h: u32) !void {
        const stride = w * op.shm.argb8888_bytes_per_pixel;
        const size: u32 = stride * h;
        const rc = linux.memfd_create(namespace, linux.MFD.CLOEXEC);
        if (sysErr(rc) != .SUCCESS) return error.MemfdCreate;
        const fd: posix.fd_t = @intCast(rc);
        // Zero-filled (never mapped): transparent ARGB8888.
        if (sysErr(linux.ftruncate(fd, size)) != .SUCCESS) {
            closeFd(fd);
            return error.Ftruncate;
        }
        const pool = self.newObj(.pool);
        if (pool == 0) {
            closeFd(fd);
            return error.TooManyObjects;
        }
        var m = Msg.init(self.shm, op.shm.req_create_pool);
        m.putU32(pool);
        m.putU32(size);
        self.send(&m, fd);
        self.buffer = self.newObj(.buffer);
        self.reqArgs(pool, op.pool.req_create_buffer, &.{ self.buffer, 0, w, h, stride, op.shm.format_argb8888 });
        self.destroy(pool, op.pool.req_destroy);
        self.buf_w = w;
        self.buf_h = h;
    }
};

/// The default GuardedBackend clock: CLOCK_MONOTONIC in ms.
pub fn defaultMono(_: ?*anyopaque) u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ms_per_s + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

/// A CaptureBackend between `capture.Capture` and the real backend: maps the guard while a
/// capture is active and holds a Release back until the compositor confirmed that the lock and
/// the overlay are gone (or `release_wait_ms` passed).
pub const GuardedBackend = struct {
    inner: capture_backend.CaptureBackend,
    guard: *HoverGuard,
    enabled: bool = false,
    /// ms clock (injectable for tests)
    clock_ctx: ?*anyopaque = null,
    clock_fn: *const fn (?*anyopaque) u64 = defaultMono,
    /// The deferred Release (one slot: a newer one replaces it).
    pending: ?Pending = null,

    pub const release_wait_ms: u64 = 150;
    const Pending = struct { id: u32, cursor: ?capture_backend.Point, since: u64 };

    pub fn backend(self: *GuardedBackend) capture_backend.CaptureBackend {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Off: the overlay is removed at once.
    pub fn setEnabled(self: *GuardedBackend, on: bool) void {
        self.enabled = on;
        if (!on) self.guard.disengage();
    }

    /// Sends a deferred Release once the guard settled or `release_wait_ms` passed.
    pub fn tick(self: *GuardedBackend) void {
        const p = self.pending orelse return;
        if (self.guard.settled()) return self.sendPending();
        const now = self.clock_fn(self.clock_ctx);
        if (now -| p.since >= release_wait_ms) {
            self.guard.log(.warn, "no answer from the compositor after {d} ms; sending the Release anyway", .{release_wait_ms});
            self.sendPending();
        }
    }

    /// When `tick` must run for a deferred Release.
    pub fn wakeAt(self: *const GuardedBackend) ?u64 {
        const p = self.pending orelse return null;
        return p.since + release_wait_ms;
    }

    pub fn pendingRelease(self: *const GuardedBackend) bool {
        return self.pending != null;
    }

    fn sendPending(self: *GuardedBackend) void {
        const p = self.pending orelse return;
        self.pending = null;
        if (!self.guard.settled()) self.guard.counters.released_late += 1;
        self.inner.release(p.id, p.cursor);
    }

    fn cast(p: *anyopaque) *GuardedBackend {
        return @ptrCast(@alignCast(p));
    }

    fn start(p: *anyopaque) anyerror!void {
        const self = cast(p);
        self.sendPending();
        return self.inner.start();
    }
    fn stop(p: *anyopaque) void {
        const self = cast(p);
        self.guard.disengage();
        // In the caller's order: a deferred Release goes before the stop.
        self.sendPending();
        self.inner.stop();
    }
    fn setBarriers(p: *anyopaque, b: []const capture_backend.Barrier) anyerror!void {
        const self = cast(p);
        self.sendPending();
        return self.inner.setBarriers(b);
    }
    fn enable(p: *anyopaque) anyerror!void {
        const self = cast(p);
        self.sendPending();
        return self.inner.enable();
    }
    fn disable(p: *anyopaque) anyerror!void {
        const self = cast(p);
        self.guard.disengage();
        self.sendPending();
        return self.inner.disable();
    }
    fn release(p: *anyopaque, id: u32, cursor: ?capture_backend.Point) void {
        const self = cast(p);
        if (self.enabled and (self.guard.engaged() or self.guard.state == .unmapping)) {
            self.guard.disengage();
            if (!self.guard.settled()) {
                const since = if (self.pending) |old| old.since else self.clock_fn(self.clock_ctx);
                self.pending = .{ .id = id, .cursor = cursor, .since = since };
                return;
            }
        }
        // An older deferred Release is replaced by this one.
        self.pending = null;
        self.inner.release(id, cursor);
    }
    fn pollFds(p: *anyopaque, out: []posix.pollfd) usize {
        const self = cast(p);
        const n = self.inner.pollFds(out);
        return n + self.guard.pollFds(out[n..]);
    }
    fn dispatch(p: *anyopaque) void {
        const self = cast(p);
        self.inner.dispatch();
        self.guard.dispatch();
        self.tick();
    }
    fn nextEvent(p: *anyopaque) ?capture_backend.Event {
        const self = cast(p);
        const ev = self.inner.nextEvent() orelse return null;
        switch (ev) {
            .activated => if (self.enabled) self.guard.engage(),
            // Every event that ends (or suspends) the capture removes the overlay, enabled or not:
            // an overlay without a capture would eat the user's clicks.
            .deactivated, .disabled, .closed, .zones => self.guard.disengage(),
            else => {},
        }
        return ev;
    }
    fn name(p: *anyopaque) []const u8 {
        return cast(p).inner.name();
    }
    fn detail(p: *anyopaque) []const u8 {
        return cast(p).inner.detail();
    }

    const vtable = capture_backend.VTable{
        .start = start,
        .stop = stop,
        .set_barriers = setBarriers,
        .enable = enable,
        .disable = disable,
        .release = release,
        .poll_fds = pollFds,
        .dispatch = dispatch,
        .next_event = nextEvent,
        .name = name,
        .detail = detail,
    };
};

// ---------------------------------------------------------------------------------------------
// Test helper: the compositor side

/// The compositor on the server end of a socket pair. Globals: 1 wl_compositor v6, 2 wl_shm v2,
/// 3 zwlr_layer_shell_v1 (`layer_shell_version`, 0 = absent), 4 wl_seat v7 (pointer),
/// 5 zwp_pointer_constraints_v1 v1 (if `constraints`), 6 wl_output. Every request is appended
/// to `trace` as "kind.name args\n" (display requests too; fds as "fd"). New client ids follow
/// libwayland's rule (a free id, or the next one). A layer surface gets configure(serial,
/// `out_w` x `out_h`) on its first commit; a lock gets `locked` once its surface has a buffer
/// committed (if `auto_lock`). `hold_sync`: done for wl_display.sync waits for `releaseSyncs`.
pub const TestCompositor = struct {
    pub const FKind = enum { registry, callback, compositor, shm, pool, buffer, surface, region, layer_shell, layer_surface, seat, pointer, keyboard, constraints, locked_pointer };
    const ReqSig = struct { kind: FKind, opcode: u16, name: []const u8, sig: []const u8 };
    const sigs = [_]ReqSig{
        .{ .kind = .registry, .opcode = 0, .name = "bind", .sig = "usuu" },
        .{ .kind = .compositor, .opcode = 0, .name = "create_surface", .sig = "n" },
        .{ .kind = .compositor, .opcode = 1, .name = "create_region", .sig = "n" },
        .{ .kind = .shm, .opcode = 0, .name = "create_pool", .sig = "nhu" },
        .{ .kind = .pool, .opcode = 0, .name = "create_buffer", .sig = "nuuuuu" },
        .{ .kind = .pool, .opcode = 1, .name = "destroy", .sig = "" },
        .{ .kind = .buffer, .opcode = 0, .name = "destroy", .sig = "" },
        .{ .kind = .surface, .opcode = 0, .name = "destroy", .sig = "" },
        .{ .kind = .surface, .opcode = 1, .name = "attach", .sig = "uuu" },
        .{ .kind = .surface, .opcode = 2, .name = "damage", .sig = "uuuu" },
        .{ .kind = .surface, .opcode = 5, .name = "set_input_region", .sig = "u" },
        .{ .kind = .surface, .opcode = 6, .name = "commit", .sig = "" },
        .{ .kind = .surface, .opcode = 9, .name = "damage_buffer", .sig = "uuuu" },
        .{ .kind = .region, .opcode = 0, .name = "destroy", .sig = "" },
        .{ .kind = .layer_shell, .opcode = 0, .name = "get_layer_surface", .sig = "nuuus" },
        .{ .kind = .layer_surface, .opcode = 0, .name = "set_size", .sig = "uu" },
        .{ .kind = .layer_surface, .opcode = 1, .name = "set_anchor", .sig = "u" },
        .{ .kind = .layer_surface, .opcode = 2, .name = "set_exclusive_zone", .sig = "u" },
        .{ .kind = .layer_surface, .opcode = 4, .name = "set_keyboard_interactivity", .sig = "u" },
        .{ .kind = .layer_surface, .opcode = 6, .name = "ack_configure", .sig = "u" },
        .{ .kind = .layer_surface, .opcode = 7, .name = "destroy", .sig = "" },
        .{ .kind = .seat, .opcode = 0, .name = "get_pointer", .sig = "n" },
        .{ .kind = .seat, .opcode = 1, .name = "get_keyboard", .sig = "n" },
        .{ .kind = .constraints, .opcode = 0, .name = "destroy", .sig = "" },
        .{ .kind = .constraints, .opcode = 1, .name = "lock_pointer", .sig = "nuuuu" },
        .{ .kind = .locked_pointer, .opcode = 0, .name = "destroy", .sig = "" },
        .{ .kind = .locked_pointer, .opcode = 2, .name = "set_region", .sig = "u" },
    };
    const FObj = struct { live: bool = false, id: u32 = 0, kind: FKind = .registry, data: u32 = 0 };
    /// The name of every destructor request in `sigs`.
    const destroy_request = "destroy";
    /// The most arguments of a request in `sigs`.
    const max_args = 6;
    const max_held = 8;
    const max_fobjs = 64;
    const recv_limit = 8192;
    /// The globals' versions (see the struct's doc comment).
    const global_version = struct {
        const compositor = 6;
        const shm = 2;
        const seat = 7;
        const constraints = 1;
        const output = 4;
    };
    /// The objects a bind of the global with name `n` makes: `bindable[n - first_global]`
    /// (wl_output is not bindable here).
    const first_global = 1;
    const bindable = [_]FKind{ .compositor, .shm, .layer_shell, .seat, .constraints };
    /// The keymap fd sent to a new keyboard: its size.
    const keymap_len = 64;
    /// The time argument of the input events sent.
    const event_time = 1234;
    /// Where `pointerEnter` puts the pointer.
    const enter_x = 10;
    const enter_y = 20;

    gpa: Allocator,
    wire: Wire = .{},
    layer_shell_version: u32 = version.max_layer_shell,
    constraints: bool = true,
    auto_lock: bool = true,
    hold_sync: bool = false,
    held: [max_held]u32 = undefined,
    n_held: usize = 0,
    out_w: u32 = 1920,
    out_h: u32 = 1080,
    objs: [max_fobjs]FObj = @splat(.{}),
    /// libwayland's client id map size: a new id must be free and at most this.
    id_count: u32 = wl.first_client_id,
    trace: std.ArrayList(u8) = .empty,
    serial: u32 = 1000,
    pointer: u32 = 0,
    keyboard: u32 = 0,
    layer_surface: u32 = 0,
    surface: u32 = 0,
    configured: bool = false,
    has_buffer: bool = false,
    attached: bool = false,
    locked_pointer: u32 = 0,
    lock_sent: bool = false,
    memfd_size: i64 = -1,
    violation: ?[]const u8 = null,

    pub fn init(gpa: Allocator, sock: posix.fd_t) TestCompositor {
        return .{ .gpa = gpa, .wire = .{ .fd = sock } };
    }

    pub fn deinit(self: *TestCompositor) void {
        self.wire.close();
        self.trace.deinit(self.gpa);
    }

    fn violate(self: *TestCompositor, what: []const u8) error{ClientViolation} {
        self.violation = what;
        return error.ClientViolation;
    }

    pub fn kindOf(self: *TestCompositor, id: u32) ?FKind {
        if (id == 0) return null;
        for (&self.objs) |*o| if (o.live and o.id == id) return o.kind;
        return null;
    }

    fn add(self: *TestCompositor, id: u32, kind: FKind) !void {
        if (id >= wl.server_id_start or id > self.id_count or self.kindOf(id) != null) return self.violate("bad new id");
        if (id == self.id_count) self.id_count += 1;
        for (&self.objs) |*o| if (!o.live) {
            o.* = .{ .live = true, .id = id, .kind = kind };
            return;
        };
        return self.violate("too many objects");
    }

    fn remove(self: *TestCompositor, id: u32) !void {
        for (&self.objs) |*o| if (o.live and o.id == id) {
            o.* = .{};
        };
        try self.ev(wl.display_id, op.display.ev_delete_id, &.{id});
    }

    pub fn emit(self: *TestCompositor, m: *Msg) !void {
        try self.wire.queue(m.bytes() orelse return error.Io, null);
    }

    pub fn ev(self: *TestCompositor, id: u32, opcode: u16, args: []const u32) !void {
        var m = Msg.init(id, opcode);
        for (args) |a| m.putU32(a);
        try self.emit(&m);
    }

    /// Handles everything the client sent; never blocks.
    pub fn serve(self: *TestCompositor) !void {
        while (self.wire.fd >= 0) {
            switch (self.wire.recv(recv_limit)) {
                .data => {},
                .again => break,
                .eof => {
                    // The client is gone: whatever we still had to say is dropped.
                    self.wire.out_len = 0;
                    break;
                },
                .err, .fds => return error.Io,
            }
            var pos: usize = 0;
            while (true) {
                const h = (wl.peekHeader(self.wire.in_buf[pos..self.wire.in_len]) catch return self.violate("bad header")) orelse break;
                if (self.wire.in_len - pos < h.size) break;
                var r = Reader{ .data = self.wire.in_buf[pos + wl.header_len .. pos + h.size] };
                pos += h.size;
                self.handle(h.id, h.opcode, &r) catch |e| switch (e) {
                    error.Truncated => return self.violate("truncated request"),
                    else => |x| return x,
                };
            }
            self.wire.consume(pos);
        }
        if (self.wire.fd >= 0) try self.wire.flush();
    }

    /// Sends the held sync answers.
    pub fn releaseSyncs(self: *TestCompositor) !void {
        for (self.held[0..self.n_held]) |cb| try self.syncDone(cb);
        self.n_held = 0;
        try self.wire.flush();
    }

    fn syncDone(self: *TestCompositor, cb: u32) !void {
        try self.ev(cb, op.callback.ev_done, &.{self.serial});
        try self.remove(cb);
    }

    fn handle(self: *TestCompositor, id: u32, opcode: u16, r: *Reader) !void {
        if (id == wl.display_id) {
            const new_id = try r.getU32();
            try self.trace.print(self.gpa, "display.{s} {d}\n", .{ if (opcode == op.display.req_sync) "sync" else "get_registry", new_id });
            if (opcode == op.display.req_sync) {
                try self.add(new_id, .callback);
                if (self.hold_sync and self.n_held < self.held.len) {
                    self.held[self.n_held] = new_id;
                    self.n_held += 1;
                } else try self.syncDone(new_id);
            } else {
                try self.add(new_id, .registry);
                const globals = [_]struct { []const u8, u32, bool }{
                    .{ iface.compositor, global_version.compositor, true },
                    .{ iface.shm, global_version.shm, true },
                    .{ iface.layer_shell, self.layer_shell_version, self.layer_shell_version > 0 },
                    .{ iface.seat, global_version.seat, true },
                    .{ iface.constraints, global_version.constraints, self.constraints },
                    .{ "wl_output", global_version.output, true },
                };
                for (globals, first_global..) |g, gname| if (g[2]) {
                    var m = Msg.init(new_id, op.registry.ev_global);
                    m.putU32(@intCast(gname));
                    m.putString(g[0]);
                    m.putU32(g[1]);
                    try self.emit(&m);
                };
            }
            return;
        }
        const kind = self.kindOf(id) orelse return self.violate("request on an unknown object");
        const sig = for (sigs) |s| {
            if (s.kind == kind and s.opcode == opcode) break s;
        } else return self.violate("unknown request");
        var u: [max_args]u32 = undefined;
        var nu: usize = 0;
        var fd: posix.fd_t = -1;
        defer closeFd(fd);
        try self.trace.print(self.gpa, "{s}.{s}", .{ @tagName(kind), sig.name });
        for (sig.sig) |c| switch (c) {
            'u', 'n' => {
                u[nu] = try r.getU32();
                try self.trace.print(self.gpa, " {d}", .{u[nu]});
                nu += 1;
            },
            's' => {
                const s = (try r.getString()) orelse return self.violate("null string");
                try self.trace.print(self.gpa, " {s}", .{s});
            },
            else => {
                fd = self.wire.takeFd() orelse return self.violate("missing fd");
                try self.trace.appendSlice(self.gpa, " fd");
            },
        };
        try self.trace.append(self.gpa, '\n');
        if (std.mem.eql(u8, sig.name, destroy_request)) {
            try self.remove(id);
            if (id == self.layer_surface) {
                self.layer_surface = 0;
                self.configured = false;
            }
            if (id == self.surface) {
                self.surface = 0;
                self.attached = false;
            }
            if (id == self.locked_pointer) self.locked_pointer = 0;
            return;
        }
        switch (kind) {
            .registry => {
                if (u[0] < first_global or u[0] - first_global >= bindable.len) return self.violate("bind of an unknown global");
                const k = bindable[u[0] - first_global];
                try self.add(u[2], k);
                if (k == .seat) try self.ev(u[2], op.seat.ev_capabilities, &.{op.seat.cap_pointer | op.seat.cap_keyboard});
            },
            .compositor => try self.add(u[0], if (opcode == op.compositor.req_create_surface) .surface else .region),
            .shm => {
                try self.add(u[0], .pool);
                var st: linux.Stat = undefined;
                if (sysErr(linux.fstat(fd, &st)) != .SUCCESS) return self.violate("bad pool fd");
                self.memfd_size = st.size;
                if (st.size < u[1]) return self.violate("pool larger than the fd");
            },
            .pool => try self.add(u[0], .buffer),
            .seat => if (opcode == op.seat.req_get_keyboard) {
                try self.add(u[0], .keyboard);
                self.keyboard = u[0];
                // keymap(xkb_v1, fd, size): a small memfd, as a real compositor sends one.
                const rc = linux.memfd_create("test-keymap", linux.MFD.CLOEXEC);
                if (sysErr(rc) != .SUCCESS) return error.Io;
                const kfd: posix.fd_t = @intCast(rc);
                _ = linux.ftruncate(kfd, keymap_len);
                var m = Msg.init(u[0], op.keyboard.ev_keymap);
                m.putU32(op.keyboard.keymap_format_xkb_v1);
                m.putU32(keymap_len);
                try self.wire.queue(m.bytes() orelse return error.Io, kfd);
            } else {
                try self.add(u[0], .pointer);
                self.pointer = u[0];
            },
            .layer_shell => {
                if (self.kindOf(u[1]) != .surface) return self.violate("layer surface on a non-surface");
                try self.add(u[0], .layer_surface);
                self.layer_surface = u[0];
                self.surface = u[1];
                self.configured = false;
                self.attached = false;
                self.lock_sent = false;
            },
            .layer_surface => if (opcode == op.layer_surface.req_set_keyboard_interactivity and u[0] == op.layer_surface.keyboard_on_demand and self.layer_shell_version < version.layer_shell_on_demand)
                return self.violate("on_demand keyboard interactivity needs layer shell v4"),
            .surface => if (id == self.surface) {
                if (opcode == op.surface.req_attach) self.attached = u[0] != 0;
                if (opcode == op.surface.req_commit) {
                    if (self.layer_surface != 0 and !self.configured) {
                        self.configured = true;
                        self.serial += 1;
                        try self.ev(self.layer_surface, op.layer_surface.ev_configure, &.{ self.serial, self.out_w, self.out_h });
                    } else if (self.attached) self.has_buffer = true;
                    try self.maybeLock();
                }
            },
            .constraints => {
                if (self.kindOf(u[1]) != .surface or self.kindOf(u[2]) != .pointer) return self.violate("lock_pointer on a bad surface or pointer");
                if (u[4] != op.constraints.lifetime_oneshot and u[4] != op.constraints.lifetime_persistent) return self.violate("bad lifetime");
                try self.add(u[0], .locked_pointer);
                self.locked_pointer = u[0];
                try self.maybeLock();
            },
            else => {},
        }
    }

    fn maybeLock(self: *TestCompositor) !void {
        if (!self.auto_lock or self.lock_sent or self.locked_pointer == 0 or self.surface == 0 or !self.attached or !self.configured) return;
        self.lock_sent = true;
        try self.ev(self.locked_pointer, op.locked_pointer.ev_locked, &.{});
    }

    pub fn pointerEnter(self: *TestCompositor, surface: u32) !void {
        self.serial += 1;
        try self.ev(self.pointer, op.pointer.ev_enter, &.{ self.serial, surface, enter_x << fixed.frac_bits, enter_y << fixed.frac_bits });
    }

    pub fn pointerLeave(self: *TestCompositor, surface: u32) !void {
        self.serial += 1;
        try self.ev(self.pointer, op.pointer.ev_leave, &.{ self.serial, surface });
    }

    /// wl_pointer.button(serial, time, button, state) to the client's pointer (the surface with
    /// pointer focus gets it; the client's only surface is its overlay).
    pub fn pointerButton(self: *TestCompositor, button: u32, pressed: bool) !void {
        self.serial += 1;
        try self.ev(self.pointer, op.pointer.ev_button, &.{ self.serial, event_time, button, @intFromBool(pressed) });
    }

    /// wl_keyboard.key(serial, time, key, state) to the client's keyboard.
    pub fn keyboardKey(self: *TestCompositor, key: u32, pressed: bool) !void {
        self.serial += 1;
        try self.ev(self.keyboard, op.keyboard.ev_key, &.{ self.serial, event_time, key, @intFromBool(pressed) });
    }

    pub fn traceHas(self: *const TestCompositor, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.trace.items, needle) != null;
    }

    pub fn traceCount(self: *const TestCompositor, needle: []const u8) usize {
        return std.mem.count(u8, self.trace.items, needle);
    }
};

// ---------------------------------------------------------------------------------------------
// Tests

const testing = std.testing;

const LogSink = struct {
    buf: std.ArrayList(u8) = .empty,
    fn write(ctx: ?*anyopaque, _: logging.Level, msg: []const u8) void {
        const self: *LogSink = @ptrCast(@alignCast(ctx.?));
        self.buf.appendSlice(testing.allocator, msg) catch {};
        self.buf.append(testing.allocator, '\n') catch {};
    }
    fn has(self: *const LogSink, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.buf.items, needle) != null;
    }
};

const H = struct {
    fake: TestCompositor,
    guard: HoverGuard,
    sink: LogSink = .{},

    /// `setup` configures the fake before the client connects.
    fn init(self: *H, opts: Options, setup: anytype) !void {
        const sp = try wl.FakeCompositor.socketPair();
        self.* = .{ .fake = TestCompositor.init(testing.allocator, sp[1]), .guard = HoverGuard.init(testing.allocator, opts) };
        setup.apply(&self.fake);
        self.guard.log_ctx = &self.sink;
        self.guard.log_fn = LogSink.write;
        self.guard.connectFd(sp[0]);
    }

    fn deinit(self: *H) void {
        self.guard.deinit();
        self.fake.deinit();
        self.sink.buf.deinit(testing.allocator);
    }

    fn pump(self: *H) !void {
        for (0..12) |_| {
            self.fake.serve() catch |e| {
                std.debug.print("fake compositor: {s} ({s})\n--- trace ---\n{s}\n", .{ @errorName(e), self.fake.violation orelse "", self.fake.trace.items });
                return e;
            };
            self.guard.dispatch();
        }
    }

    fn expectTrace(self: *H, needle: []const u8) !void {
        if (!self.fake.traceHas(needle)) {
            std.debug.print("missing in the request trace: '{s}'\n--- trace ---\n{s}\n", .{ needle, self.fake.trace.items });
            return error.TestExpectedRequest;
        }
    }

    fn expectLogged(self: *H, needle: []const u8) !void {
        if (!self.sink.has(needle)) {
            std.debug.print("missing in the log: '{s}'\n--- log ---\n{s}\n", .{ needle, self.sink.buf.items });
            return error.TestExpectedLogLine;
        }
    }
};

const Plain = struct {
    fn apply(_: Plain, _: *TestCompositor) void {}
};
const Setup = struct {
    layer_shell_version: u32 = 4,
    constraints: bool = true,
    auto_lock: bool = true,
    hold_sync: bool = false,
    fn apply(s: Setup, f: *TestCompositor) void {
        f.layer_shell_version = s.layer_shell_version;
        f.constraints = s.constraints;
        f.auto_lock = s.auto_lock;
        f.hold_sync = s.hold_sync;
    }
};

test "startup: binds compositor, shm, layer shell v4, seat (+ pointer) and pointer constraints; ready after two round trips" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try testing.expectEqual(State.connecting, h.guard.state);
    try testing.expect(h.guard.settled());
    // Ready only once the seat's pointer exists (so the first engage can lock).
    for (0..12) |_| {
        try h.fake.serve();
        h.guard.dispatch();
        if (h.guard.state == .ready) try testing.expect(h.guard.pointer != 0);
    }
    try testing.expectEqual(State.ready, h.guard.state);
    try h.expectTrace("display.get_registry 2\ndisplay.sync 3\n");
    try h.expectTrace("registry.bind 1 wl_compositor 4 ");
    try h.expectTrace("registry.bind 2 wl_shm 1 ");
    try h.expectTrace("registry.bind 3 zwlr_layer_shell_v1 4 ");
    try h.expectTrace("registry.bind 4 wl_seat 5 ");
    try h.expectTrace("registry.bind 5 zwp_pointer_constraints_v1 1 ");
    try h.expectTrace("seat.get_pointer ");
    try testing.expect(h.guard.pointer != 0);
    try h.expectLogged("hover guard: ready (layer shell v4, pointer constraints)");
    var pfd: [2]posix.pollfd = undefined;
    try testing.expectEqual(@as(usize, 1), h.guard.pollFds(&pfd));
    try testing.expectEqual(@as(i16, linux.POLL.IN), pfd[0].events);
    // POLLOUT while output is buffered.
    try h.guard.wire.queue("x" ** 8, null);
    try testing.expectEqual(@as(usize, 1), h.guard.pollFds(&pfd));
    try testing.expectEqual(@as(i16, linux.POLL.IN | linux.POLL.OUT), pfd[0].events);
    h.guard.wire.out_len = 0;
}

test "engage: overlay layer, all anchors, 0x0, zone -1, on_demand keyboard, commit, then lock_pointer(oneshot, null region); transparent buffer of the configured size" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try h.pump();
    h.guard.engage();
    try testing.expectEqual(State.mapping, h.guard.state);
    try testing.expect(h.guard.engaged() and !h.guard.settled());
    try h.pump();
    const s = h.guard.surface;
    const l = h.guard.layer_surface;
    const k = h.guard.locked_pointer;
    var b: [512]u8 = undefined;
    try h.expectTrace(try std.fmt.bufPrint(&b, "compositor.create_surface {d}\nlayer_shell.get_layer_surface {d} {d} 0 3 ugreen-link-hover-guard\n" ++
        "layer_surface.set_size 0 0\nlayer_surface.set_anchor 15\nlayer_surface.set_exclusive_zone 4294967295\nlayer_surface.set_keyboard_interactivity 2\n" ++
        "surface.commit\nconstraints.lock_pointer {d} {d} {d} 0 1\nlayer_surface.ack_configure 1001\n", .{ s, l, s, k, s, h.guard.pointer }));
    try testing.expectEqual(@as(i64, 1920 * 1080 * 4), h.fake.memfd_size);
    try h.expectTrace(" 0 1920 1080 7680 0\npool.destroy\n");
    try h.expectTrace(try std.fmt.bufPrint(&b, "surface.attach {d} 0 0\nsurface.damage_buffer 0 0 1920 1080\nsurface.commit\n", .{h.guard.buffer}));
    try testing.expectEqual(State.mapped, h.guard.state);
    try h.expectLogged("hover guard: overlay mapped 1920x1080, pointer lock requested");
    // Idempotent.
    h.guard.engage();
    try h.pump();
    try testing.expectEqual(@as(usize, 1), h.fake.traceCount("get_layer_surface"));
    try testing.expectEqual(@as(u64, 1), h.guard.counters.engaged);
}

test "locked/unlocked events: locked() and the counters" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try h.pump();
    try testing.expect(!h.guard.locked());
    h.guard.engage();
    try h.pump();
    try testing.expect(h.guard.locked());
    try testing.expectEqual(@as(u64, 1), h.guard.counters.locked);
    try h.expectLogged("hover guard: pointer locked");
    // Not verbose: pointer enter/leave are not logged.
    try h.fake.pointerEnter(h.fake.surface);
    try h.pump();
    try testing.expect(!h.sink.has("pointer enter"));
    try h.fake.ev(h.fake.locked_pointer, op.locked_pointer.ev_unlocked, &.{});
    try h.pump();
    try testing.expect(!h.guard.locked());
    try testing.expectEqual(@as(u64, 1), h.guard.counters.unlocked);
    try testing.expectEqual(State.mapped, h.guard.state);
    h.guard.disengage();
    try h.pump();
    try testing.expectEqual(@as(u64, 0), h.guard.counters.lock_refused);
}

test "disengage: lock destroyed before the layer surface, then a sync; settled only after its done" {
    var h: H = undefined;
    try h.init(.{}, Setup{});
    defer h.deinit();
    try h.pump();
    h.guard.engage();
    try h.pump();
    try testing.expect(h.guard.locked());
    h.fake.hold_sync = true;
    const before = h.fake.trace.items.len;
    h.guard.disengage();
    try testing.expect(!h.guard.locked());
    try testing.expectEqual(State.unmapping, h.guard.state);
    try testing.expect(!h.guard.engaged() and !h.guard.settled());
    try h.pump();
    try testing.expect(!h.guard.settled());
    const tail = h.fake.trace.items[before..];
    try testing.expect(std.mem.startsWith(u8, tail, "locked_pointer.destroy\nlayer_surface.destroy\nsurface.destroy\nbuffer.destroy\ndisplay.sync "));
    // Idempotent: no second sync.
    h.guard.disengage();
    h.guard.engage(); // not from unmapping
    try h.pump();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, tail, "display.sync"));
    try testing.expectEqual(@as(usize, 1), h.fake.traceCount("get_layer_surface"));
    try h.fake.releaseSyncs();
    try h.pump();
    try testing.expect(h.guard.settled());
    try testing.expectEqual(State.ready, h.guard.state);
    try h.expectLogged("hover guard: overlay removed");
    // Not engaged: nothing at all.
    const n = h.fake.trace.items.len;
    h.guard.disengage();
    try h.pump();
    try testing.expectEqual(n, h.fake.trace.items.len);
}

test "ids: freed ids are reused after delete_id (50 crossings keep the id space small)" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try h.pump();
    for (0..50) |_| {
        h.guard.engage();
        try h.pump();
        try testing.expectEqual(State.mapped, h.guard.state);
        h.guard.disengage();
        try h.pump();
        try testing.expectEqual(State.ready, h.guard.state);
    }
    try testing.expect(h.guard.next_id < 24);
    try testing.expectEqual(@as(u64, 50), h.guard.counters.locked);
}

test "layer shell v3: no keyboard interactivity and no lock (logged)" {
    var h: H = undefined;
    try h.init(.{}, Setup{ .layer_shell_version = 3 });
    defer h.deinit();
    try h.pump();
    try h.expectTrace("registry.bind 3 zwlr_layer_shell_v1 3 ");
    try h.expectLogged("without a pointer lock: layer shell below v4");
    h.guard.engage();
    try h.pump();
    try h.expectTrace("layer_surface.set_keyboard_interactivity 0\nsurface.commit\n");
    try testing.expect(!h.fake.traceHas("lock_pointer"));
    try testing.expectEqual(State.mapped, h.guard.state);
    try h.expectLogged("overlay mapped 1920x1080, no pointer lock");
}

test "no pointer constraints (or lock off): the overlay without a lock, logged once" {
    var h: H = undefined;
    try h.init(.{}, Setup{ .constraints = false });
    defer h.deinit();
    try h.pump();
    try testing.expectEqual(State.ready, h.guard.state);
    try h.expectLogged("without a pointer lock: the compositor has no zwp_pointer_constraints_v1");
    for (0..2) |_| {
        h.guard.engage();
        try h.pump();
        try testing.expectEqual(State.mapped, h.guard.state);
        try h.expectTrace("layer_surface.set_keyboard_interactivity 2\n");
        h.guard.disengage();
        try h.pump();
    }
    try testing.expect(!h.fake.traceHas("lock_pointer"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.sink.buf.items, "zwp_pointer_constraints_v1"));
    try testing.expectEqual(@as(u64, 0), h.guard.counters.lock_refused);

    var h2: H = undefined;
    try h2.init(.{ .lock = false }, Plain{});
    defer h2.deinit();
    try h2.pump();
    h2.guard.engage();
    try h2.pump();
    try testing.expectEqual(State.mapped, h2.guard.state);
    try testing.expect(!h2.fake.traceHas("lock_pointer"));
    try h2.expectLogged("pointer lock off");
}

test "a lock the compositor never grants is counted as refused" {
    var h: H = undefined;
    try h.init(.{}, Setup{ .auto_lock = false });
    defer h.deinit();
    try h.pump();
    h.guard.engage();
    try h.pump();
    try h.expectTrace("lock_pointer");
    try testing.expect(!h.guard.locked());
    h.guard.disengage();
    try h.pump();
    try testing.expectEqual(@as(u64, 1), h.guard.counters.lock_refused);
    try h.expectLogged("never locked the pointer");
}

test "missing layer shell: failed, settled, fd closed, engage does nothing" {
    var h: H = undefined;
    try h.init(.{}, Setup{ .layer_shell_version = 0 });
    defer h.deinit();
    try h.pump();
    try testing.expectEqual(State.failed, h.guard.state);
    try testing.expect(h.guard.settled() and !h.guard.engaged());
    try testing.expectEqual(@as(posix.fd_t, -1), h.guard.wire.fd);
    var pfd: [1]posix.pollfd = undefined;
    try testing.expectEqual(@as(usize, 0), h.guard.pollFds(&pfd));
    try h.expectLogged("no zwlr_layer_shell_v1 (layer shell); hover guard off");
    h.guard.engage();
    h.guard.disengage();
    h.guard.dispatch();
    try testing.expectEqual(State.failed, h.guard.state);
}

test "compositor EOF while engaged: failed, settled, unlocked, fd closed" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try h.pump();
    h.guard.engage();
    try h.pump();
    try testing.expect(h.guard.locked());
    h.fake.wire.close();
    h.guard.dispatch();
    try testing.expectEqual(State.failed, h.guard.state);
    try testing.expect(h.guard.settled() and !h.guard.locked() and !h.guard.engaged());
    try testing.expectEqual(@as(posix.fd_t, -1), h.guard.wire.fd);
    try h.expectLogged("the compositor closed the connection; hover guard off");
    h.guard.disengage();
    try testing.expectEqual(State.failed, h.guard.state);
}

test "protocol error: failed with the compositor's message" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try h.pump();
    h.guard.engage();
    try h.pump();
    var m = Msg.init(wl.display_id, op.display.ev_error);
    m.putU32(h.guard.locked_pointer);
    m.putU32(1);
    m.putString("already constrained");
    try h.fake.emit(&m);
    try h.pump();
    try testing.expectEqual(State.failed, h.guard.state);
    try testing.expect(h.guard.settled());
    try h.expectLogged("compositor error on object");
    try h.expectLogged("(locked_pointer) code 1: already constrained");
}

test "a configure for an overlay we already destroyed is ignored; closed removes the overlay and goes ready" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try h.pump();
    h.guard.engage();
    try h.pump();
    const old = h.guard.layer_surface;
    h.guard.disengage();
    // The compositor's configure crosses our destroy.
    try h.fake.ev(old, op.layer_surface.ev_configure, &.{ 4242, 800, 600 });
    try h.fake.wire.flush();
    h.guard.dispatch();
    try h.pump();
    try testing.expect(!h.fake.traceHas("ack_configure 4242"));
    try testing.expectEqual(State.ready, h.guard.state);

    h.guard.engage();
    try h.pump();
    try testing.expectEqual(State.mapped, h.guard.state);
    try h.fake.ev(h.fake.layer_surface, op.layer_surface.ev_closed, &.{});
    try h.pump();
    try h.expectLogged("overlay closed by the compositor");
    try testing.expectEqual(State.ready, h.guard.state);
    try testing.expectEqual(@as(usize, 2), h.fake.traceCount("layer_surface.destroy"));
    try testing.expectEqual(@as(?TestCompositor.FKind, null), h.fake.kindOf(old));
}

test "verbose: pointer enter/leave are logged" {
    var h: H = undefined;
    try h.init(.{ .verbose = true }, Plain{});
    defer h.deinit();
    try h.pump();
    h.guard.engage();
    try h.pump();
    try h.fake.pointerEnter(h.fake.surface);
    try h.fake.pointerLeave(h.fake.surface);
    try h.fake.pointerEnter(999);
    try h.pump();
    try h.expectLogged("pointer enter overlay at 10.00,20.00\nhover guard: pointer leave overlay\nhover guard: pointer enter another surface");
}

test "G6-H1: a button press on the overlay (also without verbose) means the compositor is not capturing: unmapped within one dispatch, counted, logged, flagged once; a release does nothing" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try h.pump();
    h.guard.engage();
    try h.pump();
    try testing.expectEqual(State.mapped, h.guard.state);
    try testing.expect(h.guard.locked());
    // A release alone (a button held from before the overlay) proves nothing.
    try h.fake.pointerButton(0x110, false);
    try h.fake.wire.flush();
    h.guard.dispatch();
    try testing.expectEqual(State.mapped, h.guard.state);
    try testing.expectEqual(@as(u64, 0), h.guard.counters.uncaptured_input);
    try testing.expect(!h.guard.takeUncaptured());
    // The press: one dispatch takes the lock and the overlay down.
    try h.fake.pointerButton(0x110, true);
    try h.fake.wire.flush();
    h.guard.dispatch();
    try testing.expect(!h.guard.engaged());
    try testing.expect(!h.guard.locked());
    try testing.expectEqual(State.unmapping, h.guard.state);
    try testing.expectEqual(@as(u64, 1), h.guard.counters.uncaptured_input);
    try h.expectLogged("hover guard: a button press reached the overlay: the compositor is not capturing; overlay removed");
    try testing.expect(h.guard.takeUncaptured());
    try testing.expect(!h.guard.takeUncaptured());
    try h.pump();
    try h.expectTrace("locked_pointer.destroy\nlayer_surface.destroy\n");
    try testing.expectEqual(State.ready, h.guard.state);
    // Not engaged: a press is not ours to judge (no overlay, nothing counted).
    try h.fake.pointerButton(0x111, true);
    try h.pump();
    try testing.expectEqual(@as(u64, 1), h.guard.counters.uncaptured_input);
    try testing.expect(!h.guard.takeUncaptured());
}

test "G6-H1: the seat's keyboard is bound and its keymap fd closed; a key press on the overlay unmaps it like a button; a key release does not" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try h.pump();
    try h.expectTrace("seat.get_keyboard ");
    try testing.expect(h.guard.keyboard != 0);
    // The keymap's fd was taken and closed (none left queued on the wire).
    try testing.expectEqual(@as(usize, 0), h.guard.wire.in_fd_count);
    h.guard.engage();
    try h.pump();
    try testing.expectEqual(State.mapped, h.guard.state);
    try h.fake.keyboardKey(30, false);
    try h.pump();
    try testing.expectEqual(State.mapped, h.guard.state);
    try h.fake.keyboardKey(30, true);
    try h.fake.wire.flush();
    h.guard.dispatch();
    try testing.expect(!h.guard.engaged());
    try testing.expectEqual(@as(u64, 1), h.guard.counters.uncaptured_input);
    try h.expectLogged("a key press reached the overlay");
    try testing.expect(h.guard.takeUncaptured());
}

test "configure (G6-M1 H-cfgsize): a 20000 x 20000 overlay is removed and logged, no buffer made (16384 x 16384 x 4 is the largest that fits a u32)" {
    var h: H = undefined;
    try h.init(.{}, Plain{});
    defer h.deinit();
    try h.pump();
    h.fake.out_w = 20000;
    h.fake.out_h = 20000;
    h.guard.engage();
    try h.pump();
    try h.expectLogged("hover guard: overlay configured with size 20000x20000; removed");
    try testing.expectEqual(State.ready, h.guard.state);
    try testing.expect(!h.fake.traceHas("shm.create_pool"));
    try testing.expectEqual(@as(i64, -1), h.fake.memfd_size);
    try h.expectTrace("layer_surface.ack_configure 1001\n");
    // The largest allowed size still works.
    h.fake.out_w = 16384;
    h.fake.out_h = 16384;
    h.guard.engage();
    try h.pump();
    try testing.expectEqual(State.mapped, h.guard.state);
    try testing.expectEqual(@as(i64, 16384 * 16384 * 4), h.fake.memfd_size);
}

/// A CaptureBackend that records calls; `on_release` runs inside release (ordering checks).
const RecBackend = struct {
    calls: std.ArrayList(u8) = .empty,
    events: [8]capture_backend.Event = undefined,
    n_ev: usize = 0,
    head: usize = 0,
    hook_ctx: ?*H = null,
    trace_at_release: ?usize = null,

    fn cast(p: *anyopaque) *RecBackend {
        return @ptrCast(@alignCast(p));
    }
    fn rec(p: *anyopaque, comptime fmt: []const u8, args: anytype) void {
        cast(p).calls.print(testing.allocator, fmt ++ ";", args) catch {};
    }
    fn start(p: *anyopaque) anyerror!void {
        rec(p, "start", .{});
    }
    fn stop(p: *anyopaque) void {
        rec(p, "stop", .{});
    }
    fn setBarriers(p: *anyopaque, b: []const capture_backend.Barrier) anyerror!void {
        rec(p, "barriers {d}", .{b.len});
    }
    fn enable(p: *anyopaque) anyerror!void {
        rec(p, "enable", .{});
    }
    fn disable(p: *anyopaque) anyerror!void {
        rec(p, "disable", .{});
    }
    fn release(p: *anyopaque, id: u32, cursor: ?capture_backend.Point) void {
        const self = cast(p);
        if (cursor) |c| rec(p, "release {d} {d},{d}", .{ id, c.x, c.y }) else rec(p, "release {d} null", .{id});
        if (self.hook_ctx) |h| {
            h.fake.serve() catch {};
            self.trace_at_release = h.fake.trace.items.len;
        }
    }
    fn pollFds(_: *anyopaque, out: []posix.pollfd) usize {
        out[0] = .{ .fd = 77, .events = linux.POLL.IN, .revents = 0 };
        return 1;
    }
    fn dispatch(p: *anyopaque) void {
        rec(p, "dispatch", .{});
    }
    fn nextEvent(p: *anyopaque) ?capture_backend.Event {
        const self = cast(p);
        if (self.head == self.n_ev) {
            self.head = 0;
            self.n_ev = 0;
            return null;
        }
        self.head += 1;
        return self.events[self.head - 1];
    }
    fn push(self: *RecBackend, e: capture_backend.Event) void {
        if (self.head == self.n_ev) {
            self.head = 0;
            self.n_ev = 0;
        }
        self.events[self.n_ev] = e;
        self.n_ev += 1;
    }
    fn name(_: *anyopaque) []const u8 {
        return "rec";
    }
    fn detail(_: *anyopaque) []const u8 {
        return "why";
    }
    const vtable = capture_backend.VTable{ .start = start, .stop = stop, .set_barriers = setBarriers, .enable = enable, .disable = disable, .release = release, .poll_fds = pollFds, .dispatch = dispatch, .next_event = nextEvent, .name = name, .detail = detail };
    fn backend(self: *RecBackend) capture_backend.CaptureBackend {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn has(self: *const RecBackend, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.calls.items, needle) != null;
    }
};

var test_ms: u64 = 0;
fn testClock(_: ?*anyopaque) u64 {
    return test_ms;
}

const GH = struct {
    h: H,
    rb: RecBackend = .{},
    gb: GuardedBackend,
    cb: capture_backend.CaptureBackend,

    fn init(self: *GH, setup: Setup) !void {
        try self.h.init(.{}, setup);
        self.rb = .{};
        self.gb = .{ .inner = self.rb.backend(), .guard = &self.h.guard, .clock_fn = testClock };
        self.cb = self.gb.backend();
        test_ms = 10_000;
        try self.h.pump();
        self.gb.setEnabled(true);
    }
    fn deinit(self: *GH) void {
        self.rb.calls.deinit(testing.allocator);
        self.h.deinit();
    }
    fn activate(self: *GH, id: u32) !void {
        self.rb.push(.{ .activated = .{ .activation_id = id, .cursor = null, .barrier_id = 1 } });
        const e = self.cb.nextEvent().?;
        try testing.expectEqual(id, e.activated.activation_id);
        try self.h.pump();
    }
    /// The daemon's loop: compositor answers, then backend dispatch.
    fn loop(self: *GH) !void {
        for (0..6) |_| {
            try self.h.fake.serve();
            self.cb.dispatch();
        }
    }
};

test "GuardedBackend: a Release while engaged waits for the sync's done, then goes out with the same id and cursor, after the guard's destroy+sync" {
    var g: GH = undefined;
    try g.init(.{});
    defer g.deinit();
    try g.activate(7);
    try testing.expectEqual(State.mapped, g.h.guard.state);
    try testing.expect(g.h.guard.locked());
    g.h.fake.hold_sync = true;
    g.rb.hook_ctx = &g.h;
    g.cb.release(7, .{ .x = 12.5, .y = 30 });
    try testing.expect(g.gb.pendingRelease());
    try testing.expect(!g.rb.has("release"));
    try testing.expectEqual(@as(?u64, 10_000 + 150), g.gb.wakeAt());
    try g.loop();
    try testing.expect(!g.rb.has("release"));
    try g.h.fake.releaseSyncs();
    try g.loop();
    try testing.expect(g.rb.has("release 7 12.5,30;"));
    try testing.expect(!g.gb.pendingRelease());
    try testing.expectEqual(@as(?u64, null), g.gb.wakeAt());
    try testing.expectEqual(@as(u64, 0), g.h.guard.counters.released_late);
    // At the time of the inner release the compositor had the lock and overlay destroys and the sync.
    const at = g.rb.trace_at_release.?;
    const seen = g.h.fake.trace.items[0..at];
    const i = std.mem.lastIndexOf(u8, seen, "locked_pointer.destroy\nlayer_surface.destroy\nsurface.destroy\nbuffer.destroy\ndisplay.sync ") orelse return error.TestUnexpectedResult;
    _ = i;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, g.rb.calls.items, "release"));
}

test "GuardedBackend: a Release when disabled or not engaged goes out at once" {
    var g: GH = undefined;
    try g.init(.{});
    defer g.deinit();
    g.rb.hook_ctx = &g.h;
    // Not engaged.
    g.cb.release(3, null);
    try testing.expect(g.rb.has("release 3 null;"));
    try testing.expect(!g.gb.pendingRelease());
    // Engaged but the guard is switched off: off disengages at once, the release is not held.
    try g.activate(4);
    try testing.expect(g.h.guard.engaged());
    g.h.fake.hold_sync = true;
    g.gb.setEnabled(false);
    try testing.expectEqual(State.unmapping, g.h.guard.state);
    g.cb.release(4, .{ .x = 1, .y = 2 });
    try testing.expect(g.rb.has("release 4 1,2;"));
    try testing.expect(!g.gb.pendingRelease());
    // Disabled: an activation does not engage.
    try g.h.fake.releaseSyncs();
    try g.loop();
    try g.activate(5);
    try testing.expectEqual(State.ready, g.h.guard.state);
}

test "GuardedBackend: no answer within 150 ms: the Release goes out anyway and counts as released_late" {
    var g: GH = undefined;
    try g.init(.{});
    defer g.deinit();
    try g.activate(9);
    g.h.fake.hold_sync = true;
    g.cb.release(9, .{ .x = 5, .y = 6 });
    test_ms += 149;
    try g.loop();
    g.gb.tick();
    try testing.expect(!g.rb.has("release"));
    test_ms += 1;
    g.gb.tick();
    try testing.expect(g.rb.has("release 9 5,6;"));
    try testing.expectEqual(@as(u64, 1), g.h.guard.counters.released_late);
    try testing.expect(!g.gb.pendingRelease());
    try g.h.expectLogged("sending the Release anyway");
    // The late done changes nothing more.
    try g.h.fake.releaseSyncs();
    try g.loop();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, g.rb.calls.items, "release"));
    try testing.expectEqual(State.ready, g.h.guard.state);
}

test "GuardedBackend: a newer Release replaces a pending one (newest id and cursor, first deadline)" {
    var g: GH = undefined;
    try g.init(.{});
    defer g.deinit();
    try g.activate(11);
    g.h.fake.hold_sync = true;
    g.cb.release(11, .{ .x = 1, .y = 1 });
    test_ms += 100;
    g.cb.release(12, .{ .x = 2, .y = 2 });
    try testing.expectEqual(@as(?u64, 10_000 + 150), g.gb.wakeAt());
    try g.loop();
    try testing.expect(!g.rb.has("release"));
    try g.h.fake.releaseSyncs();
    try g.loop();
    try testing.expectEqualStrings("release 12 2,2;", g.rb.calls.items[std.mem.indexOf(u8, g.rb.calls.items, "release").?..][0..15]);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, g.rb.calls.items, "release"));
}

test "GuardedBackend: activated engages; deactivated, disabled, closed and zones disengage; events pass unchanged" {
    var g: GH = undefined;
    try g.init(.{});
    defer g.deinit();
    const ends = [_]capture_backend.Event{ .{ .deactivated = .{ .activation_id = 1 } }, .disabled, .{ .closed = .closed }, .{ .zones = &.{} } };
    for (ends) |e| {
        try g.activate(1);
        try testing.expectEqual(State.mapped, g.h.guard.state);
        g.rb.push(.{ .motion = .{ .dx = 1, .dy = 0 } });
        try testing.expectEqual(@as(f64, 1), g.cb.nextEvent().?.motion.dx);
        try testing.expect(g.h.guard.engaged());
        g.rb.push(e);
        const got = g.cb.nextEvent().?;
        try testing.expectEqual(std.meta.activeTag(e), std.meta.activeTag(got));
        try testing.expectEqual(State.unmapping, g.h.guard.state);
        try g.loop();
        try testing.expectEqual(State.ready, g.h.guard.state);
    }
    try testing.expect(g.cb.nextEvent() == null);
}

test "GuardedBackend: stop and disable disengage, then forward (a pending Release first); poll fds, forwards" {
    var g: GH = undefined;
    try g.init(.{});
    defer g.deinit();
    inline for (.{ "stop", "disable" }) |which| {
        g.rb.calls.clearRetainingCapacity();
        try g.activate(2);
        g.h.fake.hold_sync = true;
        g.cb.release(2, null);
        try testing.expect(g.gb.pendingRelease());
        if (comptime std.mem.eql(u8, which, "stop")) g.cb.stop() else try g.cb.disable();
        try testing.expectEqualStrings("release 2 null;" ++ which ++ ";", g.rb.calls.items);
        try testing.expect(!g.gb.pendingRelease());
        try g.h.fake.releaseSyncs();
        g.h.fake.hold_sync = false;
        try g.loop();
        // Engaged without a release: stop/disable remove the overlay at once.
        try g.activate(3);
        g.rb.calls.clearRetainingCapacity();
        if (comptime std.mem.eql(u8, which, "stop")) g.cb.stop() else try g.cb.disable();
        try testing.expectEqualStrings(which ++ ";", g.rb.calls.items);
        try testing.expectEqual(State.unmapping, g.h.guard.state);
        try g.loop();
    }
    g.rb.calls.clearRetainingCapacity();
    try g.cb.start();
    try g.cb.setBarriers(&.{.{ .id = 1, .x1 = 0, .y1 = 0, .x2 = 0, .y2 = 9 }});
    try g.cb.enable();
    try testing.expectEqualStrings("start;barriers 1;enable;", g.rb.calls.items);
    try testing.expectEqualStrings("rec", g.cb.name());
    try testing.expectEqualStrings("why", g.cb.detail());
    var pfd: [3]posix.pollfd = undefined;
    try testing.expectEqual(@as(usize, 2), g.cb.pollFds(&pfd));
    try testing.expectEqual(@as(posix.fd_t, 77), pfd[0].fd);
    try testing.expectEqual(g.h.guard.wire.fd, pfd[1].fd);
    try testing.expectEqual(@as(usize, 1), g.cb.pollFds(pfd[0..1]));
}
