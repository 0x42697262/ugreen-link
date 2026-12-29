// SPDX-License-Identifier: GPL-3.0-or-later
//! The xdg-desktop-portal InputCapture backend (docs/mouse-crossing.md 3.1, 3a).
//!
//! D-Bus side (`dbus.zig`): Registry.Register (best effort), CreateSession2, Start (permission;
//! restore token), ConnectToEIS, GetZones, SetPointerBarriers, Enable, Disable, Release, and the
//! signals Activated, Deactivated, Disabled, ZonesChanged, Session.Closed.
//! EIS side (`eis.zig`): the input events while a capture is active.
//!
//! Works with the portal frontend 1.22 on KDE (impl version 2: CreateSession2 + Start, a permission
//! dialog on Start, restore tokens) and on Hyprland (xdph 1.5.0, impl version 1). With an impl of
//! version 1 the frontend (1.22.2 `input-capture.c`) leaves CreateSession2 and Start unhandled
//! (`impl_version < 2` → UnknownMethod) although its introspection lists them, and exposes
//! `version` 1: there the session comes from the legacy `CreateSession(parent_window, options)`,
//! whose Request Response carries `session_handle` and `capabilities` (no Start, no restore
//! token, no dialog). Everything is asynchronous: `dispatch` never blocks.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const dbus = @import("dbus.zig");
const constants = @import("constants.zig");
const eis = @import("eis.zig");
const cb = @import("capture_backend.zig");
const Env = @import("env.zig").Env;
const paths = @import("paths.zig");

const portal_dest = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";
const ic_iface = "org.freedesktop.portal.InputCapture";
const request_iface = "org.freedesktop.portal.Request";
const session_iface = "org.freedesktop.portal.Session";
const registry_iface = "org.freedesktop.host.portal.Registry";

/// The signals we take, besides the InputCapture ones (`IcSignal`).
const response_member = "Response";
const closed_member = "Closed";
const name_owner_changed_member = "NameOwnerChanged";

/// The InputCapture signals we act on, by member name.
const IcSignal = enum { Activated, Deactivated, Disabled, ZonesChanged };

/// The `response` of a Request's Response signal.
const response_success: u32 = 0;
const response_canceled: u32 = 1;

/// D-Bus errors meaning the portal, its interface or the method is not there.
const missing_errors = [_][]const u8{
    dbus.error_unknown_method,
    "org.freedesktop.DBus.Error.UnknownInterface",
    "org.freedesktop.DBus.Error.ServiceUnknown",
    "org.freedesktop.DBus.Error.UnknownObject",
};

/// The app id we register (D6). Needs `<app_id>.desktop` in an applications dir; without it the
/// registration fails and the portal names us by our process.
pub const default_app_id = "io.github.ugreen_link.UgreenLink";

/// Capabilities we ask for: keyboard (1) | pointer (2).
const capabilities: u32 = 3;
/// `persist_mode` of Start: 2, the permission lasts until it is revoked (a restore token).
const persist_until_revoked: u32 = 2;

/// Bounds for a zone from the portal: larger values are dropped.
const max_zone_size: u32 = 1 << 16;
const max_zone_offset: u32 = 1 << 20;

/// The token file's first line: this, then `constants.token_version`.
const token_magic = "ugreen-link-token ";
/// The token file's first line, formatted.
const token_header_bytes = 32;

/// Calls awaiting their reply.
const max_pending = 16;
/// An object path we keep (the session handle, a Request path).
const object_path_bytes = 256;
/// Why the session failed, for the log.
const detail_bytes = 320;
/// The portal's unique bus name.
const bus_name_bytes = 64;
/// The restore token.
const restore_token_bytes = 512;
/// Events queued for the daemon.
const max_events = 256;
/// A handle token we make (`newToken`).
const handle_token_bytes = 32;

pub const Options = struct {
    app_id: []const u8 = default_app_id,
    /// Where the restore token lives (KDE: no dialog after the first time). null = none.
    token_path: ?[]const u8 = null,
    /// For tests: connect to this already connected socket instead of the session bus.
    test_fd: ?posix.fd_t = null,
    /// The session bus address: $DBUS_SESSION_BUS_ADDRESS, else $XDG_RUNTIME_DIR/bus.
    env: Env = .{},
};

const Op = enum { start_service, name_owner, register, create_session, create_session_v1, start, connect_eis, get_zones, set_barriers, enable, disable, release, close };

const Pending = struct { serial: u32, op: Op };

const Phase = enum { idle, connecting, registering, creating, starting, connecting_eis, running, dead };

pub const PortalBackend = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    conn: ?dbus.Conn = null,
    receiver: ?eis.Receiver = null,
    phase: Phase = .idle,

    pending: [max_pending]Pending = undefined,
    n_pending: usize = 0,
    token_n: u32 = 0,

    session_buf: [object_path_bytes]u8 = undefined,
    session_len: usize = 0,
    /// The portal's impl is version 1: the session came from the legacy CreateSession.
    legacy: bool = false,
    /// Why the session failed (or how it runs), for the log.
    detail_buf: [detail_bytes]u8 = undefined,
    detail_len: usize = 0,
    /// The detail is a note from `start` (the restore token), not a reason for a close.
    detail_is_note: bool = false,
    /// Request paths we wait a Response on.
    start_req: [object_path_bytes]u8 = undefined,
    start_req_len: usize = 0,
    zones_req: [object_path_bytes]u8 = undefined,
    zones_req_len: usize = 0,
    barriers_req: [object_path_bytes]u8 = undefined,
    barriers_req_len: usize = 0,

    /// The portal's unique bus name: only its signals are trusted.
    owner_buf: [bus_name_bytes]u8 = undefined,
    owner_len: usize = 0,
    /// Signals dropped: another sender, a wrong path, or malformed.
    bad_signals: u64 = 0,
    zone_set: u32 = 0,
    zones: [cb.max_zones]cb.Zone = undefined,
    n_zones: usize = 0,
    /// Zones handed out with the last `.zones` event (stable until the next dispatch).
    zones_out: [cb.max_zones]cb.Zone = undefined,
    /// We passed a restore token to Start (KDE then skips the dialog if it is still valid; the
    /// portal does not say whether it did).
    restored: bool = false,
    sent_token: bool = false,
    /// Start returned a restore token (saved for the next start).
    remembered: bool = false,
    /// The new restore token could not be saved (the error only; never the token).
    token_error: ?anyerror = null,
    token_buf: [restore_token_bytes]u8 = undefined,
    token_len: usize = 0,

    /// EIS devices currently emulating (KWin starts two: pointer and keyboard).
    emulating: u32 = 0,

    events: [max_events]cb.Event = undefined,
    ev_head: usize = 0,
    ev_len: usize = 0,
    /// Events dropped because the queue was full (input only; control events are never dropped
    /// silently: a full queue ends the session).
    dropped: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, opts: Options) PortalBackend {
        return .{ .gpa = gpa, .opts = opts };
    }

    pub fn deinit(self: *PortalBackend) void {
        self.teardown();
    }

    pub fn backend(self: *PortalBackend) cb.CaptureBackend {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = cb.VTable{
        .start = vStart,
        .stop = vStop,
        .set_barriers = vSetBarriers,
        .enable = vEnable,
        .disable = vDisable,
        .release = vRelease,
        .poll_fds = vPollFds,
        .dispatch = vDispatch,
        .next_event = vNextEvent,
        .name = vName,
        .detail = vDetail,
    };

    fn cast(p: *anyopaque) *PortalBackend {
        return @ptrCast(@alignCast(p));
    }
    fn vStart(p: *anyopaque) anyerror!void {
        return cast(p).start();
    }
    fn vStop(p: *anyopaque) void {
        cast(p).stop();
    }
    fn vSetBarriers(p: *anyopaque, b: []const cb.Barrier) anyerror!void {
        return cast(p).setBarriers(b);
    }
    fn vEnable(p: *anyopaque) anyerror!void {
        return cast(p).simpleCall(.enable, "Enable");
    }
    fn vDisable(p: *anyopaque) anyerror!void {
        return cast(p).simpleCall(.disable, "Disable");
    }
    fn vRelease(p: *anyopaque, id: u32, cursor: ?cb.Point) void {
        cast(p).release(id, cursor);
    }
    fn vPollFds(p: *anyopaque, out: []posix.pollfd) usize {
        return cast(p).pollFds(out);
    }
    fn vDispatch(p: *anyopaque) void {
        cast(p).dispatch();
    }
    fn vNextEvent(p: *anyopaque) ?cb.Event {
        return cast(p).nextEvent();
    }
    fn vName(p: *anyopaque) []const u8 {
        return if (cast(p).legacy) "portal (InputCapture version 1)" else "portal";
    }
    fn vDetail(p: *anyopaque) []const u8 {
        return cast(p).detail();
    }

    // ---- control ---------------------------------------------------------------------------

    pub fn start(self: *PortalBackend) !void {
        self.teardown();
        self.legacy = false;
        self.detail_len = 0;
        self.detail_is_note = false;
        self.loadToken();
        var c = if (self.opts.test_fd) |fd| try dbus.Conn.fromFd(self.gpa, fd, .{}) else blk: {
            const addr = dbus.sessionAddress(self.opts.env.dbus_session_bus_address, self.opts.env.xdg_runtime_dir) catch return error.NoSessionBus;
            break :blk try dbus.Conn.connect(self.gpa, &addr, .{});
        };
        errdefer c.deinit();
        self.conn = c;
        self.phase = .connecting;
        self.flushAll();
    }

    /// The bus accepted us (SASL done, Hello sent): match rules, then the first portal call.
    fn begin(self: *PortalBackend) !void {
        const c = &self.conn.?;
        // Match rules before any call (the Request documentation requires it for Response). The
        // bus resolves the well-known sender to the portal's unique name; we also check it.
        _ = try c.addMatch("type='signal',sender='" ++ portal_dest ++ "',interface='" ++ request_iface ++ "',member='" ++ response_member ++ "'");
        _ = try c.addMatch("type='signal',sender='" ++ portal_dest ++ "',interface='" ++ ic_iface ++ "',path='" ++ portal_path ++ "'");
        _ = try c.addMatch("type='signal',sender='" ++ portal_dest ++ "',interface='" ++ session_iface ++ "',member='" ++ closed_member ++ "'");
        _ = try c.addMatch("type='signal',sender='" ++ dbus.bus_name ++ "',interface='" ++ dbus.bus_interface ++ "',member='" ++ name_owner_changed_member ++ "',arg0='" ++ portal_dest ++ "'");
        // Start the portal if it is not running yet (D-Bus activation; GetNameOwner alone would
        // not, gate N3), then ask who it is: signals from anyone else are dropped.
        var sb = dbus.Builder.init(self.gpa);
        defer sb.deinit();
        try sb.string(portal_dest);
        try sb.uint32(0);
        const s1 = try c.call(dbus.bus_name, "/org/freedesktop/DBus", "org.freedesktop.DBus", "StartServiceByName", &sb);
        try self.track(s1, .start_service);
        self.phase = .registering;
        self.flushAll();
    }

    fn askOwner(self: *PortalBackend) !void {
        const c = &(self.conn orelse return error.NotConnected);
        var nb = dbus.Builder.init(self.gpa);
        defer nb.deinit();
        try nb.string(portal_dest);
        const serial = try c.call(dbus.bus_name, "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner", &nb);
        try self.track(serial, .name_owner);
    }

    /// Registry.Register must be the first portal call; it may fail (no .desktop file).
    fn register(self: *PortalBackend) !void {
        var b = dbus.Builder.init(self.gpa);
        defer b.deinit();
        try b.string(self.opts.app_id);
        try b.beginVardict();
        try b.endVardict();
        try self.call(.register, portal_path, registry_iface, "Register", &b);
        self.flushAll();
    }

    pub fn stop(self: *PortalBackend) void {
        if (self.conn) |*c| {
            if (self.session_len > 0 and c.isReady()) {
                _ = c.call(portal_dest, self.session(), session_iface, "Close", null) catch {};
                c.flush() catch {};
            }
        }
        self.teardown();
    }

    fn teardown(self: *PortalBackend) void {
        if (self.receiver) |*r| r.deinit();
        self.receiver = null;
        if (self.conn) |*c| c.deinit();
        self.conn = null;
        self.phase = .idle;
        self.n_pending = 0;
        self.owner_len = 0;
        self.session_len = 0;
        self.start_req_len = 0;
        self.zones_req_len = 0;
        self.barriers_req_len = 0;
        self.emulating = 0;
        self.n_zones = 0;
        self.restored = false;
        self.token_error = null;
        self.ev_len = 0;
        self.ev_head = 0;
    }

    pub fn setBarriers(self: *PortalBackend, barriers: []const cb.Barrier) !void {
        if (self.phase != .running) return error.NotRunning;
        var b = dbus.Builder.init(self.gpa);
        defer b.deinit();
        try b.objectPath(self.session());
        try b.beginVardict();
        var tok: [handle_token_bytes]u8 = undefined;
        const t = self.newToken(&tok);
        try b.entry("handle_token", t);
        try b.endVardict();
        try b.beginArray("a{sv}");
        for (barriers) |bar| {
            try b.beginVardict();
            try b.entry("barrier_id", bar.id);
            try b.beginEntry("position", "(iiii)");
            try b.beginStruct();
            try b.int32(bar.x1);
            try b.int32(bar.y1);
            try b.int32(bar.x2);
            try b.int32(bar.y2);
            try b.endStruct();
            try b.endEntry();
            try b.endVardict();
        }
        try b.endArray();
        try b.uint32(self.zone_set);
        self.barriers_req_len = self.requestPath(&self.barriers_req, t);
        try self.call(.set_barriers, portal_path, ic_iface, "SetPointerBarriers", &b);
        self.flushAll();
    }

    fn simpleCall(self: *PortalBackend, op: Op, member: []const u8) !void {
        if (self.phase != .running) return error.NotRunning;
        var b = dbus.Builder.init(self.gpa);
        defer b.deinit();
        try b.objectPath(self.session());
        try b.beginVardict();
        try b.endVardict();
        try self.call(op, portal_path, ic_iface, member, &b);
        self.flushAll();
    }

    pub fn release(self: *PortalBackend, id: u32, cursor: ?cb.Point) void {
        if (self.phase != .running) return;
        // On failure local input comes back anyway when the session closes: end it.
        self.releaseInner(id, cursor) catch self.fail(.io_error);
        self.flushAll();
    }

    fn releaseInner(self: *PortalBackend, id: u32, cursor: ?cb.Point) !void {
        var b = dbus.Builder.init(self.gpa);
        defer b.deinit();
        try b.objectPath(self.session());
        try b.beginVardict();
        try b.entry("activation_id", id);
        if (cursor) |p| {
            try b.beginEntry("cursor_position", "(dd)");
            try b.beginStruct();
            try b.double(p.x);
            try b.double(p.y);
            try b.endStruct();
            try b.endEntry();
        }
        try b.endVardict();
        try self.call(.release, portal_path, ic_iface, "Release", &b);
    }

    // ---- poll ------------------------------------------------------------------------------

    pub fn pollFds(self: *PortalBackend, out: []posix.pollfd) usize {
        var n: usize = 0;
        if (self.conn) |*c| if (n < out.len) {
            var ev: i16 = posix.POLL.IN;
            if (c.wantWrite()) ev |= posix.POLL.OUT;
            out[n] = .{ .fd = c.fd, .events = ev, .revents = 0 };
            n += 1;
        };
        if (self.receiver) |*r| if (n < out.len and r.fd() >= 0) {
            var ev: i16 = posix.POLL.IN;
            if (r.wantWrite()) ev |= posix.POLL.OUT;
            out[n] = .{ .fd = r.fd(), .events = ev, .revents = 0 };
            n += 1;
        };
        return n;
    }

    pub fn dispatch(self: *PortalBackend) void {
        if (self.conn) |*c| {
            c.onReadable() catch return self.fail(.io_error);
            while (true) {
                var m = (c.nextMessage() catch return self.fail(.io_error)) orelse break;
                defer m.deinit();
                self.handleMessage(&m);
                if (self.conn == null) return;
            }
            if (self.phase == .connecting) {
                if (c.state == .failed) return self.fail(.io_error);
                // Ready = Hello answered: the unique name (request paths) is known.
                if (c.state == .ready) self.begin() catch return self.fail(.io_error);
            }
        }
        // EIS events stay in the receiver's queue (it stops reading when that is full, so nothing
        // is lost) and are handed out one by one in `nextEvent`.
        if (self.receiver) |*r| r.onReadable();
        self.flushAll();
    }

    pub fn nextEvent(self: *PortalBackend) ?cb.Event {
        while (self.ev_len == 0) {
            const r = if (self.receiver) |*x| x else return null;
            const ev = r.nextEvent() orelse {
                r.flush(); // pongs
                return null;
            };
            self.handleEis(ev);
        }
        const e = self.events[self.ev_head];
        self.ev_head = (self.ev_head + 1) % self.events.len;
        self.ev_len -= 1;
        return e;
    }

    fn flushAll(self: *PortalBackend) void {
        if (self.conn) |*c| c.flush() catch return self.fail(.io_error);
        if (self.receiver) |*r| r.flush();
    }

    // ---- helpers ---------------------------------------------------------------------------

    fn session(self: *const PortalBackend) []const u8 {
        return self.session_buf[0..self.session_len];
    }

    fn newToken(self: *PortalBackend, buf: []u8) []const u8 {
        self.token_n += 1;
        return std.fmt.bufPrint(buf, "ugl{d}_{d}", .{ linux.getpid(), self.token_n }) catch "ugl";
    }

    /// /org/freedesktop/portal/desktop/request/<sender without ':' and '.' as '_'>/<token>
    fn requestPath(self: *const PortalBackend, out: []u8, token: []const u8) usize {
        return objPath(self, out, "request", token);
    }

    fn objPath(self: *const PortalBackend, out: []u8, kind: []const u8, token: []const u8) usize {
        const name = if (self.conn) |*c| (c.uniqueName() orelse "") else "";
        var w = std.Io.Writer.fixed(out);
        w.print(portal_path ++ "/{s}/", .{kind}) catch return 0;
        for (name) |ch| {
            if (ch == ':') continue;
            w.writeByte(if (ch == '.') '_' else ch) catch return 0;
        }
        w.print("/{s}", .{token}) catch return 0;
        return w.end;
    }

    fn call(self: *PortalBackend, op: Op, path: []const u8, iface: []const u8, member: []const u8, b: ?*const dbus.Builder) !void {
        const c = &(self.conn orelse return error.NotConnected);
        const serial = try c.call(portal_dest, path, iface, member, b);
        try self.track(serial, op);
    }

    fn track(self: *PortalBackend, serial: u32, op: Op) !void {
        if (self.n_pending == self.pending.len) return error.TooManyCalls;
        self.pending[self.n_pending] = .{ .serial = serial, .op = op };
        self.n_pending += 1;
    }

    fn takePending(self: *PortalBackend, serial: u32) ?Op {
        for (self.pending[0..self.n_pending], 0..) |p, i| if (p.serial == serial) {
            self.pending[i] = self.pending[self.n_pending - 1];
            self.n_pending -= 1;
            return p.op;
        };
        return null;
    }

    fn push(self: *PortalBackend, e: cb.Event) void {
        if (self.ev_len == self.events.len) {
            switch (e) {
                .motion, .button, .key, .scroll, .scroll_discrete, .scroll_stop, .frame => {
                    self.dropped += 1;
                    return;
                },
                else => {},
            }
            // Never lose a control event: drop the oldest instead.
            self.ev_head = (self.ev_head + 1) % self.events.len;
            self.ev_len -= 1;
        }
        self.events[(self.ev_head + self.ev_len) % self.events.len] = e;
        self.ev_len += 1;
    }

    /// End the session: local input comes back (the compositor ends a capture whose session
    /// closes), then report it.
    /// Fail with a reason for the log (`detail`).
    fn failWith(self: *PortalBackend, why: cb.CloseReason, comptime fmt: []const u8, args: anytype) void {
        if (self.phase == .dead) return;
        self.setDetail(fmt, args);
        self.fail(why);
    }

    fn setDetail(self: *PortalBackend, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.detail_buf, fmt, args) catch self.detail_buf[0..];
        self.detail_len = s.len;
        self.detail_is_note = false;
    }

    /// Why the session ended (or how it runs), for the log; empty if nothing is known.
    pub fn detail(self: *const PortalBackend) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }

    fn fail(self: *PortalBackend, why: cb.CloseReason) void {
        if (self.phase == .dead) return;
        if (self.detail_len == 0 or self.detail_is_note) self.setDetail("{s}", .{@tagName(why)});
        self.stop();
        self.phase = .dead;
        self.push(.{ .closed = why });
    }

    // ---- D-Bus messages --------------------------------------------------------------------

    fn handleMessage(self: *PortalBackend, m: *dbus.Message) void {
        switch (m.type) {
            .method_return, .@"error" => {
                const rs = m.reply_serial orelse return;
                const op = self.takePending(rs) orelse return;
                if (m.type == .@"error") return self.onError(op, m);
                self.onReturn(op, m) catch |e| self.failWith(.io_error, "unexpected answer to {s}: {s}", .{ opMethod(op), @errorName(e) });
            },
            .signal => self.onSignal(m) catch {
                // Malformed (or a call we could not queue): ignore it; a broken connection is
                // noticed by the next read or flush.
                self.bad_signals += 1;
            },
            else => {},
        }
    }

    fn onError(self: *PortalBackend, op: Op, m: *dbus.Message) void {
        const name = m.error_name orelse "";
        var br = m.body();
        const text: []const u8 = if (m.signature.len > 0 and m.signature[0] == 's') (br.readString() catch "") else "";
        const why: cb.CloseReason = if (isMissing(name)) .unavailable else .io_error;
        switch (op) {
            // Registration is optional (no .desktop file, or already registered).
            .register => self.createSession() catch self.fail(.io_error),
            // Frontend 1.22 with an impl of version 1 (xdph 1.5.0): CreateSession2 is not handled
            // there; use the legacy CreateSession.
            .create_session => if (std.mem.eql(u8, name, dbus.error_unknown_method)) {
                self.createSessionV1() catch |e| self.failWith(.io_error, "CreateSession (version 1) could not be sent: {s}", .{@errorName(e)});
            } else self.failWith(why, "InputCapture.CreateSession2 failed: {s}: {s}", .{ name, text }),
            .create_session_v1 => self.failWith(why, "InputCapture.CreateSession (version 1) failed: {s}: {s}", .{ name, text }),
            // A Release or Disable for a capture that is gone is harmless.
            // A Release the portal refused leaves the capture on: close the session, which
            // always releases.
            .release => self.failWith(.io_error, "InputCapture.Release failed: {s}: {s}", .{ name, text }),
            // Started or not (already running, or no activation file): ask for the owner anyway.
            .start_service => self.askOwner() catch self.fail(.io_error),
            .name_owner => self.failWith(.unavailable, "no portal: GetNameOwner(" ++ portal_dest ++ ") failed: {s}: {s}", .{ name, text }),
            .disable, .close => {},
            else => self.failWith(why, "InputCapture.{s} failed: {s}: {s}", .{ opMethod(op), name, text }),
        }
    }

    fn opMethod(op: Op) []const u8 {
        return switch (op) {
            .start_service => "StartServiceByName",
            .name_owner => "GetNameOwner",
            .register => "Register",
            .create_session => "CreateSession2",
            .create_session_v1 => "CreateSession",
            .start => "Start",
            .connect_eis => "ConnectToEIS",
            .get_zones => "GetZones",
            .set_barriers => "SetPointerBarriers",
            .enable => "Enable",
            .disable => "Disable",
            .release => "Release",
            .close => "Session.Close",
        };
    }

    fn isMissing(name: []const u8) bool {
        for (missing_errors) |e| if (std.mem.eql(u8, name, e)) return true;
        return false;
    }

    fn onReturn(self: *PortalBackend, op: Op, m: *dbus.Message) !void {
        switch (op) {
            .start_service => try self.askOwner(),
            .name_owner => {
                var r = m.body();
                const o = try r.readString();
                if (o.len == 0 or o.len > self.owner_buf.len) return error.BadOwner;
                @memcpy(self.owner_buf[0..o.len], o);
                self.owner_len = o.len;
                try self.register();
            },
            .register => try self.createSession(),
            .create_session => {
                var r = m.body();
                var vd = try r.enterVardict();
                var sr = (try vd.find("session_handle")) orelse return error.NoSessionHandle;
                const sh = try sr.readObjectPath();
                if (sh.len > self.session_buf.len) return error.PathTooLong;
                @memcpy(self.session_buf[0..sh.len], sh);
                self.session_len = sh.len;
                try self.startSession();
            },
            .start, .create_session_v1, .get_zones, .set_barriers => {
                // The Request object path; the Response signal carries the result. The portal
                // may use another path than the one we predicted (old frontends): follow it.
                var r = m.body();
                const p = try r.readObjectPath();
                const slot: struct { *[object_path_bytes]u8, *usize } = switch (op) {
                    .start, .create_session_v1 => .{ &self.start_req, &self.start_req_len },
                    .get_zones => .{ &self.zones_req, &self.zones_req_len },
                    else => .{ &self.barriers_req, &self.barriers_req_len },
                };
                if (p.len <= slot[0].len) {
                    @memcpy(slot[0][0..p.len], p);
                    slot[1].* = p.len;
                }
            },
            .connect_eis => {
                if (m.n_fds == 0) return error.NoFd;
                const fd = m.takeFd(0) orelse return error.NoFd;
                // A second answer replaces the first receiver (gate P3 r3 G3-X4: no fd leak).
                if (self.receiver) |*old| old.deinit();
                self.receiver = null;
                setNonBlock(fd) catch {
                    posix.close(fd);
                    return error.BadFd;
                };
                self.receiver = eis.Receiver.init(fd, "ugreen-link");
                try self.receiver.?.start();
                self.phase = .running;
                self.push(.{ .ready = .{ .restored = self.restored, .remembered = self.remembered, .token_error = self.token_error } });
                try self.getZones();
            },
            .enable, .disable, .release, .close => {},
        }
    }

    fn createSession(self: *PortalBackend) !void {
        self.phase = .creating;
        var b = dbus.Builder.init(self.gpa);
        defer b.deinit();
        var tok: [handle_token_bytes]u8 = undefined;
        try b.beginVardict();
        try b.entry("session_handle_token", self.newToken(&tok));
        try b.endVardict();
        try self.call(.create_session, portal_path, ic_iface, "CreateSession2", &b);
    }

    /// Session handle and capabilities from the legacy CreateSession's Response.
    fn legacySession(self: *PortalBackend, vd: anytype) !u32 {
        var shr = (try vd.find("session_handle")) orelse return error.NoSessionHandle;
        const sh = try shr.readObjectPath();
        if (sh.len == 0 or sh.len > self.session_buf.len) return error.PathTooLong;
        @memcpy(self.session_buf[0..sh.len], sh);
        self.session_len = sh.len;
        return (try vd.get("capabilities", u32)) orelse return error.NoCapabilities;
    }

    /// The legacy call for an impl of version 1: the session and the "start" in one Request.
    fn createSessionV1(self: *PortalBackend) !void {
        self.phase = .starting;
        self.legacy = true;
        var b = dbus.Builder.init(self.gpa);
        defer b.deinit();
        try b.string("");
        var tok: [handle_token_bytes]u8 = undefined;
        var stok: [handle_token_bytes]u8 = undefined;
        const t = self.newToken(&tok);
        try b.beginVardict();
        try b.entry("handle_token", t);
        try b.entry("session_handle_token", self.newToken(&stok));
        try b.entry("capabilities", capabilities);
        try b.endVardict();
        self.sent_token = false;
        self.start_req_len = self.requestPath(&self.start_req, t);
        try self.call(.create_session_v1, portal_path, ic_iface, "CreateSession", &b);
    }

    fn startSession(self: *PortalBackend) !void {
        self.phase = .starting;
        var b = dbus.Builder.init(self.gpa);
        defer b.deinit();
        try b.objectPath(self.session());
        try b.string("");
        var tok: [handle_token_bytes]u8 = undefined;
        const t = self.newToken(&tok);
        try b.beginVardict();
        try b.entry("handle_token", t);
        try b.entry("capabilities", capabilities);
        try b.entry("persist_mode", persist_until_revoked);
        if (self.token_len > 0) try b.entry("restore_token", self.token_buf[0..self.token_len]);
        self.sent_token = self.token_len > 0;
        try b.endVardict();
        self.start_req_len = self.requestPath(&self.start_req, t);
        try self.call(.start, portal_path, ic_iface, "Start", &b);
    }

    fn getZones(self: *PortalBackend) !void {
        var b = dbus.Builder.init(self.gpa);
        defer b.deinit();
        try b.objectPath(self.session());
        var tok: [handle_token_bytes]u8 = undefined;
        const t = self.newToken(&tok);
        try b.beginVardict();
        try b.entry("handle_token", t);
        try b.endVardict();
        self.zones_req_len = self.requestPath(&self.zones_req, t);
        try self.call(.get_zones, portal_path, ic_iface, "GetZones", &b);
    }

    fn onSignal(self: *PortalBackend, m: *dbus.Message) !void {
        const path = m.path orelse return;
        const sender = m.sender orelse "";
        if (m.is(dbus.bus_interface, name_owner_changed_member) and std.mem.eql(u8, sender, dbus.bus_name)) {
            var r = m.body();
            const name = try r.readString();
            if (!std.mem.eql(u8, name, portal_dest)) return;
            // The portal went away or was replaced: our session is gone with it.
            if (self.owner_len > 0) self.fail(.closed);
            return;
        }
        if (self.owner_len == 0 or !std.mem.eql(u8, sender, self.owner_buf[0..self.owner_len])) {
            self.bad_signals += 1;
            return;
        }
        if (m.is(request_iface, response_member)) {
            var r = m.body();
            const code = try r.readU32();
            if (self.start_req_len > 0 and std.mem.eql(u8, path, self.start_req[0..self.start_req_len])) {
                self.start_req_len = 0;
                if (code != response_success) return self.failWith(if (code == response_canceled) .denied else .io_error, "InputCapture.{s}: the portal answered {d} ({s})", .{ if (self.legacy) "CreateSession" else "Start", code, if (code == response_canceled) "canceled by the user" else "other error" });
                var vd = try r.enterVardict();
                self.remembered = false;
                if (self.legacy) {
                    // A malformed answer ends the session with a reason (gate P3 X-4); it must not
                    // leave it starting forever.
                    const caps = self.legacySession(&vd) catch |e| return self.failWith(.io_error, "InputCapture.CreateSession (version 1): malformed answer ({s})", .{@errorName(e)});
                    if (caps & capabilities != capabilities) return self.failWith(.unavailable, "InputCapture.CreateSession (version 1) granted capabilities {d}, need keyboard and pointer (3)", .{caps});
                    self.setDetail("InputCapture version 1 (legacy CreateSession; no restore token)", .{});
                    // No dialog exists on this path, so nothing has to be remembered: no "may ask
                    // again" hint.
                    self.remembered = true;
                } else if (try vd.get("restore_token", []const u8)) |t| {
                    if (self.saveToken(t)) |_| {
                        self.remembered = true;
                    } else |e| {
                        // Never the token itself in the log, only why it was not kept.
                        self.token_error = e;
                    }
                } else {
                    // No token: the user did not allow "without asking next time" (KDE), or the
                    // portal does not persist (xdph). The stored one was single-use: forget it.
                    self.clearToken();
                }
                self.restored = self.sent_token;
                self.phase = .connecting_eis;
                var b = dbus.Builder.init(self.gpa);
                defer b.deinit();
                try b.objectPath(self.session());
                try b.beginVardict();
                try b.endVardict();
                try self.call(.connect_eis, portal_path, ic_iface, "ConnectToEIS", &b);
            } else if (self.zones_req_len > 0 and std.mem.eql(u8, path, self.zones_req[0..self.zones_req_len])) {
                self.zones_req_len = 0;
                if (code != response_success) return self.fail(.io_error);
                var vd = try r.enterVardict();
                if (try vd.get("zone_set", u32)) |zs| self.zone_set = zs;
                self.n_zones = 0;
                if (try vd.find("zones")) |zr0| {
                    var zr = zr0;
                    var arr = try zr.enterArray();
                    while (!arr.atEnd()) {
                        const z = try arr.read(struct { w: u32, h: u32, x: i32, y: i32 });
                        // Ignore zones no real screen has (and that would overflow later math).
                        const sane = z.w > 0 and z.h > 0 and z.w <= max_zone_size and z.h <= max_zone_size and @abs(z.x) <= max_zone_offset and @abs(z.y) <= max_zone_offset;
                        if (sane and self.n_zones < self.zones.len) {
                            self.zones[self.n_zones] = .{ .width = z.w, .height = z.h, .x = z.x, .y = z.y };
                            self.n_zones += 1;
                        }
                    }
                }
                @memcpy(self.zones_out[0..self.n_zones], self.zones[0..self.n_zones]);
                self.push(.{ .zones = self.zones_out[0..self.n_zones] });
            } else if (self.barriers_req_len > 0 and std.mem.eql(u8, path, self.barriers_req[0..self.barriers_req_len])) {
                self.barriers_req_len = 0;
                if (code != response_success) return self.push(.{ .barriers_set = .{ .failed = std.math.maxInt(u32) } });
                var vd = try r.enterVardict();
                var failed: u32 = 0;
                if (try vd.find("failed_barriers")) |fr0| {
                    var fr = fr0;
                    var arr = try fr.enterArray();
                    while (!arr.atEnd()) {
                        _ = try arr.readU32();
                        failed += 1;
                    }
                }
                self.push(.{ .barriers_set = .{ .failed = failed } });
            }
            return;
        }
        if (m.is(session_iface, closed_member)) {
            if (self.session_len > 0 and std.mem.eql(u8, path, self.session())) self.fail(.closed);
            return;
        }
        if (m.interface == null or !std.mem.eql(u8, m.interface.?, ic_iface)) return;
        if (!std.mem.eql(u8, path, portal_path)) {
            self.bad_signals += 1;
            return;
        }
        var r = m.body();
        const sh = try r.readObjectPath();
        if (self.session_len == 0 or !std.mem.eql(u8, sh, self.session())) return;
        var vd = try r.enterVardict();
        const signal = std.meta.stringToEnum(IcSignal, m.member orelse return) orelse return;
        if (signal == .Activated) {
            const id = (try vd.get("activation_id", u32)) orelse 0;
            var cursor: ?cb.Point = null;
            if (try vd.find("cursor_position")) |cr0| {
                var cr = cr0;
                const p = cr.read(struct { x: f64, y: f64 }) catch null;
                if (p) |q| cursor = .{ .x = q.x, .y = q.y };
            }
            const bid = try vd.get("barrier_id", u32);
            self.push(.{ .activated = .{ .activation_id = id, .cursor = cursor, .barrier_id = bid } });
        } else if (signal == .Deactivated) {
            const id = (try vd.get("activation_id", u32)) orelse 0;
            self.push(.{ .deactivated = .{ .activation_id = id } });
        } else if (signal == .Disabled) {
            self.push(.disabled);
        } else if (signal == .ZonesChanged) {
            if (self.phase == .running) try self.getZones();
        }
    }

    // ---- EIS -------------------------------------------------------------------------------

    fn handleEis(self: *PortalBackend, ev: eis.Event) void {
        switch (ev) {
            .ready, .frame => {},
            .start_emulating => self.emulating += 1,
            .stop_emulating => self.emulating -|= 1,
            .disconnected => self.fail(.io_error),
            else => {
                if (self.emulating == 0) return;
                switch (ev) {
                    .motion => |mv| self.push(.{ .motion = .{ .dx = mv.dx, .dy = mv.dy } }),
                    .button => |b| self.push(.{ .button = .{ .code = b.code, .pressed = b.pressed } }),
                    .key => |k| self.push(.{ .key = .{ .code = k.code, .pressed = k.pressed } }),
                    .scroll => |s| self.push(.{ .scroll = .{ .dx = s.dx, .dy = s.dy } }),
                    .scroll_discrete => |s| self.push(.{ .scroll_discrete = .{ .dx = s.dx, .dy = s.dy } }),
                    .scroll_stop, .scroll_cancel => self.push(.scroll_stop),
                    else => {},
                }
            },
        }
    }

    // ---- restore token ---------------------------------------------------------------------

    /// Read the restore token: `ugreen-link-token 1` then the token (`constants.token_version`),
    /// or the token alone (version 0, before versioning; rewritten as version 1 at the next
    /// save). A file from a newer version (`TokenFileFromNewerVersion`) or with a broken header
    /// (`TokenFileBroken`) is deleted: that is the fix, the desktop asks for the permission once
    /// more and a new token is saved. Reported in `token_error` and at once in `detail` (logged by
    /// the capture at the start, also when the start fails or the session never becomes ready).
    fn loadToken(self: *PortalBackend) void {
        self.token_len = 0;
        const p = self.opts.token_path orelse return;
        // Never through a symlink (gate N4).
        const fd = posix.open(p, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch return;
        const f = std.fs.File{ .handle = fd };
        defer f.close();
        const n = f.readAll(&self.token_buf) catch return;
        if (n == self.token_buf.len) return;
        var body = self.token_buf[0..n];
        if (std.mem.startsWith(u8, body, token_magic)) {
            const nl = std.mem.indexOfScalar(u8, body, '\n') orelse body.len;
            const ver = std.fmt.parseInt(u32, std.mem.trim(u8, body[token_magic.len..nl], " \t\r"), 10) catch 0;
            if (ver == 0) {
                self.dropTokenFile(p, error.TokenFileBroken, "the restore token file has a broken header line; deleted it, so the desktop asks for the permission once more");
                return;
            }
            if (ver > constants.token_version) {
                self.dropTokenFile(p, error.TokenFileFromNewerVersion, "the restore token file was written by a newer ugreen-link; deleted it, so the desktop asks for the permission once more");
                return;
            }
            body = body[@min(nl + 1, body.len)..];
        }
        const t = std.mem.trim(u8, body, " \t\r\n");
        if (t.len == 0) return;
        std.mem.copyForwards(u8, self.token_buf[0..t.len], t);
        self.token_len = t.len;
    }

    fn dropTokenFile(self: *PortalBackend, p: []const u8, why: anyerror, note: []const u8) void {
        self.token_error = why;
        std.fs.cwd().deleteFile(p) catch {};
        self.setDetail("{s}", .{note});
        self.detail_is_note = true;
    }

    /// Remove a used token that was not renewed (it would only fail next time).
    fn clearToken(self: *PortalBackend) void {
        self.token_len = 0;
        const p = self.opts.token_path orelse return;
        std.fs.cwd().deleteFile(p) catch {};
    }

    /// Save the new single-use token (0600, in a directory we create 0700; a symlink is not
    /// followed). Any failed step is an error (the permission is then not remembered); a token
    /// that may not be private is removed.
    fn saveToken(self: *PortalBackend, t: []const u8) !void {
        if (t.len == 0 or t.len >= self.token_buf.len) return error.TokenTooLong;
        @memcpy(self.token_buf[0..t.len], t);
        self.token_len = t.len;
        const p = self.opts.token_path orelse return;
        if (std.fs.path.dirname(p)) |d| {
            try std.fs.cwd().makePath(d);
            // The directory itself: 0700, but never through a symlink (gate N4).
            const dfd = try posix.open(d, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
            defer posix.close(dfd);
            try posix.fchmod(dfd, paths.dir_private);
        }
        const fd = try posix.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, paths.file_private);
        errdefer std.fs.cwd().deleteFile(p) catch {};
        defer posix.close(fd);
        // An existing file keeps its mode on open: make it 0600.
        try posix.fchmod(fd, paths.file_private);
        const f = std.fs.File{ .handle = fd };
        var hb: [token_header_bytes]u8 = undefined;
        try f.writeAll(try std.fmt.bufPrint(&hb, "{s}{d}\n", .{ token_magic, constants.token_version }));
        try f.writeAll(t);
        try f.writeAll("\n");
    }
};

fn setNonBlock(fd: posix.fd_t) !void {
    const fl = try posix.fcntl(fd, posix.F.GETFL, 0);
    const nb: usize = @as(u32, @bitCast(posix.O{ .NONBLOCK = true }));
    _ = try posix.fcntl(fd, posix.F.SETFL, fl | nb);
}

// ---- tests: a fake portal on a fake bus, a fake EIS behind ConnectToEIS -----------------------

const testing = std.testing;

const FakePortal = struct {
    srv: dbus.TestServer,
    eis_server: ?eis.FakeEis = null,
    deny: bool = false,
    no_input_capture: bool = false,
    calls: [64][32]u8 = undefined,
    n_calls: usize = 0,
    last_release_id: ?u32 = null,
    last_release_cursor: ?[2]f64 = null,
    last_restore_token: ?[64]u8 = null,
    last_restore_len: usize = 0,
    last_barriers: [8][4]i32 = undefined,
    n_last_barriers: usize = 0,
    last_zone_set: u32 = 0,
    failed_barriers: []const u32 = &.{},
    session_path: [128]u8 = undefined,
    session_len: usize = 0,
    /// The client closed its connection.
    gone: bool = false,
    last_capabilities: ?u32 = null,
    fail_release: bool = false,
    /// Answer Start without a restore token (the user did not tick "remember").
    no_token: bool = false,
    /// The impl is version 1 (xdph 1.5.0): CreateSession2 and Start are unknown, the legacy
    /// CreateSession works (frontend 1.22.2 `handle_create_session`).
    impl_v1: bool = false,
    /// Capabilities the legacy CreateSession grants.
    v1_caps: u32 = 3,
    /// CreateSession2 fails with this D-Bus error (null = per the modes above).
    cs2_error: ?[]const u8 = null,
    /// The legacy Response is malformed: no capabilities, or a session handle of the wrong type.
    v1_bad: enum { none, no_caps, caps_string } = .none,
    /// Extra zones (beyond the 1920x1080 one) for GetZones.
    extra_zone: ?[4]i64 = null,

    fn session(self: *const FakePortal) []const u8 {
        return self.session_path[0..self.session_len];
    }

    fn record(self: *FakePortal, member: []const u8) void {
        if (self.n_calls == self.calls.len) return;
        const n = @min(member.len, 31);
        @memcpy(self.calls[self.n_calls][0..n], member[0..n]);
        self.calls[self.n_calls][n] = 0;
        self.n_calls += 1;
    }

    fn called(self: *const FakePortal, member: []const u8) usize {
        var c: usize = 0;
        for (self.calls[0..self.n_calls]) |*x| {
            const len = std.mem.indexOfScalar(u8, x, 0) orelse 31;
            if (std.mem.eql(u8, x[0..len], member)) c += 1;
        }
        return c;
    }

    /// The request path for the TestServer's unique name ":1.42".
    fn requestPathFrom(_: *FakePortal, out: []u8, token: []const u8) []const u8 {
        return std.fmt.bufPrint(out, "/org/freedesktop/portal/desktop/request/1_42/{s}", .{token}) catch unreachable;
    }

    fn handleToken(r: *dbus.Reader) ![]const u8 {
        var vd = try r.enterVardict();
        return (try vd.get("handle_token", []const u8)) orelse "x";
    }

    fn response(self: *FakePortal, path: []const u8, code: u32, b: *dbus.Builder) !void {
        // b holds the a{sv} results; prepend the code.
        var full = dbus.Builder.init(testing.allocator);
        defer full.deinit();
        try full.uint32(code);
        var rd = try b.reader();
        try full.appendFrom(&rd);
        try self.srv.signal(path, request_iface, "Response", &full);
    }

    /// Answer every call the client made.
    fn serve(self: *FakePortal) !void {
        if (self.gone) return;
        self.srv.serve() catch |e| switch (e) {
            error.Disconnected => {
                self.gone = true;
                // What arrived with the EOF still counts.
                while (self.srv.conn.nextMessage() catch null) |m0| {
                    var m = m0;
                    defer m.deinit();
                    if (m.member) |mb| self.record(mb);
                }
                return;
            },
            else => return e,
        };
        if (self.eis_server) |*e| try e.serve();
        while (self.srv.nextMessage()) |m0| {
            var m = m0;
            defer m.deinit();
            const member = m.member orelse continue;
            self.record(member);
            const a = testing.allocator;
            var b = dbus.Builder.init(a);
            defer b.deinit();
            var r = m.body();
            if (std.mem.eql(u8, member, "Register")) {
                try self.srv.replyError(&m, "org.freedesktop.portal.Error.Failed", "no desktop file");
            } else if (std.mem.eql(u8, member, "CreateSession2")) {
                if (self.cs2_error) |name| {
                    try self.srv.replyError(&m, name, "refused");
                    continue;
                }
                if (self.no_input_capture or self.impl_v1) {
                    try self.srv.replyError(&m, "org.freedesktop.DBus.Error.UnknownMethod", "No such method CreateSession2");
                    continue;
                }
                var vd = try r.enterVardict();
                const tok = (try vd.get("session_handle_token", []const u8)) orelse "s";
                const p = try std.fmt.bufPrint(&self.session_path, "/org/freedesktop/portal/desktop/session/1_42/{s}", .{tok});
                self.session_len = p.len;
                try b.beginVardict();
                try b.entryObjectPath("session_handle", p);
                try b.endVardict();
                try self.srv.reply(&m, &b);
            } else if (std.mem.eql(u8, member, "CreateSession")) {
                if (!self.impl_v1) {
                    try self.srv.replyError(&m, "org.freedesktop.DBus.Error.UnknownMethod", "no");
                    continue;
                }
                if (!std.mem.eql(u8, try r.readString(), "")) return error.BadParentWindow;
                var vd = try r.enterVardict();
                const tok = (try vd.get("handle_token", []const u8)) orelse "x";
                const stok = (try vd.get("session_handle_token", []const u8)) orelse "s";
                self.last_capabilities = try vd.get("capabilities", u32);
                const sp = try std.fmt.bufPrint(&self.session_path, "/org/freedesktop/portal/desktop/session/1_42/{s}", .{stok});
                self.session_len = sp.len;
                var pb: [160]u8 = undefined;
                const rp = self.requestPathFrom(&pb, tok);
                try b.objectPath(rp);
                try self.srv.reply(&m, &b);
                var res = dbus.Builder.init(a);
                defer res.deinit();
                try res.beginVardict();
                if (!self.deny) {
                    try res.entryObjectPath("session_handle", sp);
                    switch (self.v1_bad) {
                        .none => try res.entry("capabilities", self.v1_caps),
                        .no_caps => {},
                        .caps_string => try res.entry("capabilities", "3"),
                    }
                }
                try res.endVardict();
                try self.response(rp, if (self.deny) 2 else 0, &res);
            } else if (std.mem.eql(u8, member, "Start")) {
                if (self.impl_v1) {
                    try self.srv.replyError(&m, "org.freedesktop.DBus.Error.UnknownMethod", "No such method Start");
                    continue;
                }
                _ = try r.readObjectPath();
                _ = try r.readString();
                var vd = try r.enterVardict();
                const tok = (try vd.get("handle_token", []const u8)) orelse "x";
                self.last_capabilities = try vd.get("capabilities", u32);
                if (try vd.get("restore_token", []const u8)) |t| {
                    var buf: [64]u8 = undefined;
                    @memcpy(buf[0..t.len], t);
                    self.last_restore_token = buf;
                    self.last_restore_len = t.len;
                }
                var pb: [160]u8 = undefined;
                const rp = self.requestPathFrom(&pb, tok);
                try b.objectPath(rp);
                try self.srv.reply(&m, &b);
                var res = dbus.Builder.init(a);
                defer res.deinit();
                try res.beginVardict();
                if (!self.deny) {
                    try res.entry("capabilities", @as(u32, 3));
                    if (!self.no_token) try res.entry("restore_token", "tok-2");
                }
                try res.endVardict();
                try self.response(rp, if (self.deny) 1 else 0, &res);
            } else if (std.mem.eql(u8, member, "ConnectToEIS")) {
                const pair = try eis.socketPair();
                self.eis_server = try eis.FakeEis.init(pair[0], 2);
                try b.fd(pair[1]);
                try self.srv.reply(&m, &b);
                posix.close(pair[1]);
            } else if (std.mem.eql(u8, member, "GetZones")) {
                _ = try r.readObjectPath();
                const tok = try handleToken(&r);
                var pb: [160]u8 = undefined;
                const rp = self.requestPathFrom(&pb, tok);
                try b.objectPath(rp);
                try self.srv.reply(&m, &b);
                var res = dbus.Builder.init(a);
                defer res.deinit();
                try res.beginVardict();
                try res.beginEntry("zones", "a(uuii)");
                try res.beginArray("(uuii)");
                try res.beginStruct();
                try res.uint32(1920);
                try res.uint32(1080);
                try res.int32(0);
                try res.int32(0);
                try res.endStruct();
                if (self.extra_zone) |z| {
                    try res.beginStruct();
                    try res.uint32(@intCast(z[0]));
                    try res.uint32(@intCast(z[1]));
                    try res.int32(@intCast(z[2]));
                    try res.int32(@intCast(z[3]));
                    try res.endStruct();
                }
                try res.endArray();
                try res.endEntry();
                try res.entry("zone_set", @as(u32, 7));
                try res.endVardict();
                try self.response(rp, 0, &res);
            } else if (std.mem.eql(u8, member, "SetPointerBarriers")) {
                _ = try r.readObjectPath();
                const tok = try handleToken(&r);
                var arr = try r.enterArray();
                self.n_last_barriers = 0;
                while (!arr.atEnd()) {
                    var vd = try arr.enterVardict();
                    var pr = (try vd.find("position")).?;
                    const p = try pr.read(struct { a: i32, b: i32, c: i32, d: i32 });
                    self.last_barriers[self.n_last_barriers] = .{ p.a, p.b, p.c, p.d };
                    self.n_last_barriers += 1;
                }
                self.last_zone_set = try r.readU32();
                var pb: [160]u8 = undefined;
                const rp = self.requestPathFrom(&pb, tok);
                try b.objectPath(rp);
                try self.srv.reply(&m, &b);
                var res = dbus.Builder.init(a);
                defer res.deinit();
                try res.beginVardict();
                try res.beginEntry("failed_barriers", "au");
                try res.beginArray("u");
                for (self.failed_barriers) |x| try res.uint32(x);
                try res.endArray();
                try res.endEntry();
                try res.endVardict();
                try self.response(rp, 0, &res);
            } else if (std.mem.eql(u8, member, "Release")) {
                if (self.fail_release) {
                    try self.srv.replyError(&m, "org.freedesktop.portal.Error.Failed", "no");
                    continue;
                }
                _ = try r.readObjectPath();
                var vd = try r.enterVardict();
                self.last_release_id = try vd.get("activation_id", u32);
                self.last_release_cursor = null;
                if (try vd.find("cursor_position")) |cr0| {
                    var cr = cr0;
                    const p = try cr.read(struct { x: f64, y: f64 });
                    self.last_release_cursor = .{ p.x, p.y };
                }
                try self.srv.reply(&m, null);
            } else {
                // Enable, Disable, Close
                try self.srv.reply(&m, null);
            }
        }
        if (self.eis_server) |*e| try e.serve();
    }

    fn icSignal(self: *FakePortal, member: []const u8, fill: anytype) !void {
        var b = dbus.Builder.init(testing.allocator);
        defer b.deinit();
        try b.objectPath(self.session());
        try b.beginVardict();
        try fill(&b);
        try b.endVardict();
        try self.srv.signal(portal_path, ic_iface, member, &b);
    }
};

const Rig = struct {
    fp: FakePortal = undefined,
    pb: PortalBackend = undefined,
    evs: [256]cb.Event = undefined,
    n_evs: usize = 0,

    fn init(self: *Rig, opts: Options) !void {
        const pair = try dbus.socketPair();
        self.fp = .{ .srv = try dbus.TestServer.init(testing.allocator, pair[0]) };
        var o = opts;
        o.test_fd = pair[1];
        self.pb = PortalBackend.init(testing.allocator, o);
        self.n_evs = 0;
    }

    fn deinit(self: *Rig) void {
        self.pb.deinit();
        if (self.fp.eis_server) |*e| e.deinit();
        self.fp.srv.deinit();
    }

    /// Run both sides until quiet, collecting the backend's events.
    fn pump(self: *Rig) !void {
        for (0..12) |_| {
            try self.fp.serve();
            self.pb.dispatch();
            while (self.pb.nextEvent()) |e| {
                self.evs[self.n_evs] = e;
                self.n_evs += 1;
            }
        }
    }

    fn count(self: *const Rig, tag: std.meta.Tag(cb.Event)) usize {
        var c: usize = 0;
        for (self.evs[0..self.n_evs]) |e| {
            if (e == tag) c += 1;
        }
        return c;
    }

    fn lastOf(self: *const Rig, tag: std.meta.Tag(cb.Event)) ?cb.Event {
        var i = self.n_evs;
        while (i > 0) {
            i -= 1;
            if (self.evs[i] == tag) return self.evs[i];
        }
        return null;
    }
};

test "portal: register (refused is fine), session, start, EIS, zones: ready then zones" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try testing.expectEqual(@as(usize, 1), r.fp.called("Register"));
    try testing.expectEqual(@as(usize, 1), r.fp.called("CreateSession2"));
    try testing.expectEqual(@as(usize, 1), r.fp.called("Start"));
    try testing.expectEqual(@as(?u32, 3), r.fp.last_capabilities); // keyboard | pointer, no touch
    try testing.expectEqual(@as(usize, 1), r.fp.called("ConnectToEIS"));
    try testing.expectEqual(@as(usize, 1), r.fp.called("GetZones"));
    try testing.expectEqual(@as(usize, 1), r.count(.ready));
    const z = r.lastOf(.zones).?.zones;
    try testing.expectEqual(@as(usize, 1), z.len);
    try testing.expectEqual(@as(u32, 1920), z[0].width);
    try testing.expectEqual(Phase.running, r.pb.phase);
    // Match rules were added before the first call.
    try testing.expectEqual(@as(usize, 4), r.fp.srv.match_rules.items.len);
    // The EIS receiver bound the seat.
    try testing.expect(r.fp.eis_server.?.bound_caps != null);
}

test "portal: barriers in the portal's shape with the current zone set; failed count reported" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    r.fp.failed_barriers = &.{2};
    try r.pb.setBarriers(&.{ .{ .id = 1, .x1 = 1920, .y1 = 0, .x2 = 1920, .y2 = 1079 }, .{ .id = 2, .x1 = 0, .y1 = 0, .x2 = 0, .y2 = 1079 } });
    try r.pump();
    try testing.expectEqual(@as(usize, 2), r.fp.n_last_barriers);
    try testing.expectEqualSlices(i32, &.{ 1920, 0, 1920, 1079 }, &r.fp.last_barriers[0]);
    try testing.expectEqual(@as(u32, 7), r.fp.last_zone_set);
    try testing.expectEqual(@as(u32, 1), r.lastOf(.barriers_set).?.barriers_set.failed);
    try r.pb.backend().enable();
    try r.pump();
    try testing.expectEqual(@as(usize, 1), r.fp.called("Enable"));
}

test "portal: Activated, EIS input while emulating, Release with id and cursor, Deactivated" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try r.fp.eis_server.?.startEmulating(11);
    try r.fp.icSignal("Activated", struct {
        fn f(b: *dbus.Builder) !void {
            try b.entry("activation_id", @as(u32, 11));
            try b.beginEntry("cursor_position", "(dd)");
            try b.beginStruct();
            try b.double(1920.5);
            try b.double(400);
            try b.endStruct();
            try b.endEntry();
            try b.entry("barrier_id", @as(u32, 1));
        }
    }.f);
    try r.fp.eis_server.?.motion(3, -2);
    try r.fp.eis_server.?.key(30, true);
    try r.fp.eis_server.?.button(0x110, true);
    try r.fp.eis_server.?.scrollDiscrete(0, 120);
    try r.fp.eis_server.?.scrollStop(false, true, true);
    try r.pump();
    const a = r.lastOf(.activated).?.activated;
    try testing.expectEqual(@as(u32, 11), a.activation_id);
    try testing.expectEqual(@as(f64, 1920.5), a.cursor.?.x);
    try testing.expectEqual(@as(?u32, 1), a.barrier_id);
    const mv = r.lastOf(.motion).?.motion;
    try testing.expectEqual(@as(f64, 3), mv.dx);
    try testing.expectEqual(@as(f64, -2), mv.dy);
    try testing.expectEqual(@as(u32, 30), r.lastOf(.key).?.key.code);
    try testing.expectEqual(@as(u32, 0x110), r.lastOf(.button).?.button.code);
    try testing.expectEqual(@as(i32, 120), r.lastOf(.scroll_discrete).?.scroll_discrete.dy);
    try testing.expectEqual(@as(usize, 1), r.count(.scroll_stop));
    r.pb.release(11, .{ .x = 1918, .y = 400 });
    try r.pump();
    try testing.expectEqual(@as(?u32, 11), r.fp.last_release_id);
    try testing.expectEqual(@as(f64, 1918), r.fp.last_release_cursor.?[0]);
    try r.fp.eis_server.?.stopEmulating();
    try r.fp.icSignal("Deactivated", struct {
        fn f(b: *dbus.Builder) !void {
            try b.entry("activation_id", @as(u32, 11));
        }
    }.f);
    try r.pump();
    try testing.expectEqual(@as(u32, 11), r.lastOf(.deactivated).?.deactivated.activation_id);
    try testing.expectEqual(@as(u32, 0), r.pb.emulating);
    // Without a cursor: no cursor_position.
    r.pb.release(12, null);
    try r.pump();
    try testing.expect(r.fp.last_release_cursor == null);
}

test "portal: Disabled, ZonesChanged (zones again), and signals of another session are ignored" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try r.fp.icSignal("ZonesChanged", struct {
        fn f(b: *dbus.Builder) !void {
            try b.entry("zone_set", @as(u32, 7));
        }
    }.f);
    try r.pump();
    try testing.expectEqual(@as(usize, 2), r.fp.called("GetZones"));
    try testing.expectEqual(@as(usize, 2), r.count(.zones));
    // Another session's Disabled.
    var b = dbus.Builder.init(testing.allocator);
    defer b.deinit();
    try b.objectPath("/org/freedesktop/portal/desktop/session/1_42/other");
    try b.beginVardict();
    try b.endVardict();
    try r.fp.srv.signal(portal_path, ic_iface, "Disabled", &b);
    try r.pump();
    try testing.expectEqual(@as(usize, 0), r.count(.disabled));
    try r.fp.icSignal("Disabled", struct {
        fn f(_: *dbus.Builder) !void {}
    }.f);
    try r.pump();
    try testing.expectEqual(@as(usize, 1), r.count(.disabled));
}

test "portal: the user refuses: closed(denied); no InputCapture: closed(unavailable)" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    r.fp.deny = true;
    try r.pb.start();
    try r.pump();
    try testing.expectEqual(cb.CloseReason.denied, r.lastOf(.closed).?.closed);
    try testing.expectEqual(@as(usize, 0), r.fp.called("ConnectToEIS"));
    try testing.expect(r.pb.conn == null);
    var u = Rig{};
    try u.init(.{});
    defer u.deinit();
    u.fp.no_input_capture = true;
    try u.pb.start();
    try u.pump();
    try testing.expectEqual(cb.CloseReason.unavailable, u.lastOf(.closed).?.closed);
}

test "portal: Session.Closed and an EIS disconnect end the session" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try r.fp.srv.signal(r.fp.session(), session_iface, "Closed", null);
    try r.pump();
    try testing.expectEqual(cb.CloseReason.closed, r.lastOf(.closed).?.closed);
    var pf: [4]posix.pollfd = undefined;
    try testing.expectEqual(@as(usize, 0), r.pb.pollFds(&pf));
    var e = Rig{};
    try e.init(.{});
    defer e.deinit();
    try e.pb.start();
    try e.pump();
    try e.fp.eis_server.?.disconnect();
    try e.pump();
    try testing.expectEqual(cb.CloseReason.io_error, e.lastOf(.closed).?.closed);
}

test "portal: stop closes the session and every descriptor" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    var fds: [4]posix.pollfd = undefined;
    try testing.expectEqual(@as(usize, 2), r.pb.pollFds(&fds));
    r.pb.stop();
    try r.fp.serve();
    try testing.expectEqual(@as(usize, 1), r.fp.called("Close"));
    try testing.expectEqual(@as(usize, 0), r.pb.pollFds(&fds));
    try testing.expect(r.pb.nextEvent() == null);
}

test "portal: the restore token is saved 0600 and passed to the next Start" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tpath = try std.fmt.bufPrint(&tb, "{s}/state/inputcapture.token", .{root});
    var r = Rig{};
    try r.init(.{ .token_path = tpath });
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try testing.expect(r.fp.last_restore_token == null);
    try testing.expect(!r.lastOf(.ready).?.ready.restored);
    const st = try std.fs.cwd().statFile(tpath);
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.mode & 0o777)));
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("ugreen-link-token 1\ntok-2\n", try std.fs.cwd().readFile(tpath, &b));
    var r2 = Rig{};
    try r2.init(.{ .token_path = tpath });
    defer r2.deinit();
    try r2.pb.start();
    try r2.pump();
    try testing.expectEqualStrings("tok-2", r2.fp.last_restore_token.?[0..r2.fp.last_restore_len]);
    try testing.expect(r2.lastOf(.ready).?.ready.restored);
}

test "portal: object paths from the unique name" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    var out: [128]u8 = undefined;
    const n = r.pb.requestPath(&out, "tok");
    try testing.expectEqualStrings("/org/freedesktop/portal/desktop/request/1_42/tok", out[0..n]);
}

test "portal: EIS input is delivered only while a device emulates" {
    var pb = PortalBackend.init(testing.allocator, .{});
    defer pb.deinit();
    pb.handleEis(.{ .motion = .{ .dx = 1, .dy = 1 } });
    pb.handleEis(.{ .key = .{ .code = 30, .pressed = true } });
    try testing.expect(pb.nextEvent() == null);
    pb.handleEis(.{ .start_emulating = .{ .sequence = 5 } });
    pb.handleEis(.{ .start_emulating = .{ .sequence = 5 } }); // KWin: pointer and keyboard
    pb.handleEis(.stop_emulating);
    pb.handleEis(.{ .key = .{ .code = 30, .pressed = true } });
    try testing.expectEqual(@as(u32, 30), pb.nextEvent().?.key.code);
    pb.handleEis(.stop_emulating);
    pb.handleEis(.stop_emulating); // never below zero
    pb.handleEis(.{ .motion = .{ .dx = 1, .dy = 1 } });
    try testing.expect(pb.nextEvent() == null);
}

test "portal (gate L3): signals from another sender or path are dropped; malformed ones do not end the session" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try testing.expectEqualStrings(":1.7", r.pb.owner_buf[0..r.pb.owner_len]);
    // Every match rule names the portal as sender (or the bus for NameOwnerChanged).
    for (r.fp.srv.match_rules.items) |rule| try testing.expect(std.mem.indexOf(u8, rule, "sender='") != null);
    var b = dbus.Builder.init(testing.allocator);
    defer b.deinit();
    try b.objectPath(r.fp.session());
    try b.beginVardict();
    try b.endVardict();
    // Disabled from a stranger: dropped.
    try r.fp.srv.signalFrom(":1.99", portal_path, ic_iface, "Disabled", &b);
    // Disabled from the portal on another path: dropped.
    try r.fp.srv.signal("/evil", ic_iface, "Disabled", &b);
    // Session.Closed from a stranger: dropped.
    try r.fp.srv.signalFrom(":1.99", r.fp.session(), session_iface, "Closed", null);
    // A malformed Activated from the portal: ignored.
    var bad = dbus.Builder.init(testing.allocator);
    defer bad.deinit();
    try bad.uint32(5);
    try r.fp.srv.signal(portal_path, ic_iface, "Activated", &bad);
    try r.pump();
    try testing.expectEqual(@as(usize, 0), r.count(.disabled));
    try testing.expectEqual(@as(usize, 0), r.count(.closed));
    try testing.expectEqual(@as(usize, 0), r.count(.activated));
    try testing.expect(r.pb.bad_signals >= 3);
    try testing.expectEqual(Phase.running, r.pb.phase);
    // The real one still works.
    try r.fp.srv.signal(portal_path, ic_iface, "Disabled", &b);
    try r.pump();
    try testing.expectEqual(@as(usize, 1), r.count(.disabled));
}

test "portal (gate L3): the portal leaving the bus ends the session" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    var b = dbus.Builder.init(testing.allocator);
    defer b.deinit();
    try b.string(portal_dest);
    try b.string(":1.7");
    try b.string("");
    // From a stranger: ignored.
    try r.fp.srv.signalFrom(":1.99", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameOwnerChanged", &b);
    try r.pump();
    try testing.expectEqual(@as(usize, 0), r.count(.closed));
    try r.fp.srv.signalFrom(dbus.bus_name, "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameOwnerChanged", &b);
    try r.pump();
    try testing.expectEqual(cb.CloseReason.closed, r.lastOf(.closed).?.closed);
}

test "portal (gate L3): zones no screen has are dropped" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    r.fp.extra_zone = .{ 0x7fff_0000, 1080, 0x7fff_0000, 0 };
    try r.pb.start();
    try r.pump();
    try testing.expectEqual(@as(usize, 1), r.lastOf(.zones).?.zones.len);
}

test "portal (gate L1): a refused Release closes the session (which releases)" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    r.fp.fail_release = true;
    try r.pb.start();
    try r.pump();
    r.pb.release(3, null);
    try r.pump();
    try testing.expectEqual(cb.CloseReason.io_error, r.lastOf(.closed).?.closed);
    try testing.expect(r.pb.conn == null);
}

test "portal (gate K1): a burst of input larger than the queue loses no key or button event" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    const e = &r.fp.eis_server.?;
    try e.startEmulating(1);
    try e.key(30, true);
    try e.button(0x110, true);
    // 400 motions in steps, each followed by a dispatch that does not drain (a stalled daemon
    // reads but the state machine has not run yet). The old 256-event queue dropped the tail.
    for (0..4) |_| {
        for (0..100) |_| try e.motion(1, 0);
        r.pb.dispatch();
    }
    try e.button(0x110, false);
    try e.key(30, false);
    // Drain like the daemon: dispatch, then every event.
    var keys: usize = 0;
    var buttons: usize = 0;
    var motions: usize = 0;
    for (0..64) |_| {
        r.pb.dispatch();
        while (r.pb.nextEvent()) |ev| switch (ev) {
            .key => keys += 1,
            .button => buttons += 1,
            .motion => motions += 1,
            else => {},
        };
        try e.serve();
    }
    try testing.expectEqual(@as(usize, 2), keys);
    try testing.expectEqual(@as(usize, 2), buttons);
    try testing.expectEqual(@as(usize, 400), motions);
    try testing.expectEqual(@as(u64, 0), r.pb.dropped);
}

test "portal: a Start answer without a restore token removes the used one and reports not remembered" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tpath = try std.fmt.bufPrint(&tb, "{s}/inputcapture.token", .{root});
    try std.fs.cwd().writeFile(.{ .sub_path = tpath, .data = "old-token" });
    var r = Rig{};
    try r.init(.{ .token_path = tpath });
    defer r.deinit();
    r.fp.no_token = true;
    try r.pb.start();
    try r.pump();
    const ready = r.lastOf(.ready).?.ready;
    try testing.expect(ready.restored); // a token was presented
    try testing.expect(!ready.remembered); // but none came back
    try testing.expectError(error.FileNotFound, std.fs.cwd().statFile(tpath));
    // With a token back: remembered.
    var k = Rig{};
    try k.init(.{ .token_path = tpath });
    defer k.deinit();
    try k.pb.start();
    try k.pump();
    try testing.expect(k.lastOf(.ready).?.ready.remembered);
}

test "portal (4.6): a restore token that cannot be saved is an error on the ready event (not remembered), never silent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    // The token's directory is a regular file: the save fails.
    try tmp.dir.writeFile(.{ .sub_path = "state", .data = "" });
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tpath = try std.fmt.bufPrint(&tb, "{s}/state/inputcapture.token", .{root});
    var r = Rig{};
    try r.init(.{ .token_path = tpath });
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    const ready = r.lastOf(.ready).?.ready;
    try testing.expect(ready.token_error != null);
    try testing.expect(!ready.remembered);
    // A token that is saved: no error.
    var k = Rig{};
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    try k.init(.{ .token_path = try std.fmt.bufPrint(&ob, "{s}/ok/inputcapture.token", .{root}) });
    defer k.deinit();
    try k.pb.start();
    try k.pump();
    try testing.expect(k.lastOf(.ready).?.ready.token_error == null);
    try testing.expect(k.lastOf(.ready).?.ready.remembered);
}

test "portal (4.4): the token file is versioned; a version 0 file (token alone) still works; a newer one is removed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tpath = try std.fmt.bufPrint(&tb, "{s}/inputcapture.token", .{root});
    // Version 0: presented as it is, then saved as version 1.
    try std.fs.cwd().writeFile(.{ .sub_path = tpath, .data = "legacy-tok\n" });
    var r = Rig{};
    try r.init(.{ .token_path = tpath });
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try testing.expectEqualStrings("legacy-tok", r.fp.last_restore_token.?[0..r.fp.last_restore_len]);
    var rb: [256]u8 = undefined;
    try testing.expectEqualStrings("ugreen-link-token 1\ntok-2\n", try std.fs.cwd().readFile(tpath, &rb));
    // Version 1 reads back.
    var k = Rig{};
    try k.init(.{ .token_path = tpath });
    defer k.deinit();
    try k.pb.start();
    try k.pump();
    try testing.expectEqualStrings("tok-2", k.fp.last_restore_token.?[0..k.fp.last_restore_len]);
    try testing.expect(k.lastOf(.ready).?.ready.token_error == null);
    // A newer version: not presented, removed, reported.
    try std.fs.cwd().writeFile(.{ .sub_path = tpath, .data = "ugreen-link-token 2\nfuture\n" });
    var n = Rig{};
    try n.init(.{ .token_path = tpath });
    defer n.deinit();
    n.fp.no_token = true;
    try n.pb.start();
    try n.pump();
    try testing.expect(n.fp.last_restore_token == null);
    try testing.expectEqual(@as(?anyerror, error.TokenFileFromNewerVersion), n.lastOf(.ready).?.ready.token_error);
    try testing.expectError(error.FileNotFound, std.fs.cwd().statFile(tpath));
}

test "HR-8: a newer or broken token file is deleted and noted at load, also when the session is then denied" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tpath = try std.fmt.bufPrint(&tb, "{s}/inputcapture.token", .{root});
    const cases = [_]struct { []const u8, anyerror, []const u8 }{
        .{ "ugreen-link-token 2\nfuture\n", error.TokenFileFromNewerVersion, "written by a newer ugreen-link; deleted it" },
        .{ "ugreen-link-token x\ntok\n", error.TokenFileBroken, "broken header line; deleted it" },
        .{ "ugreen-link-token 0\ntok\n", error.TokenFileBroken, "broken header line; deleted it" },
    };
    for (cases) |c| {
        try std.fs.cwd().writeFile(.{ .sub_path = tpath, .data = c[0] });
        var r = Rig{};
        try r.init(.{ .token_path = tpath });
        defer r.deinit();
        r.fp.deny = true;
        try r.pb.start();
        // Noted at load, before any answer from the portal.
        try testing.expect(std.mem.indexOf(u8, r.pb.backend().detail(), c[2]) != null);
        try testing.expectEqual(@as(?anyerror, c[1]), r.pb.token_error);
        try testing.expectError(error.FileNotFound, std.fs.cwd().statFile(tpath));
        try r.pump();
        try testing.expect(r.fp.last_restore_token == null);
        try testing.expectEqual(cb.CloseReason.denied, r.lastOf(.closed).?.closed);
        // The close has its own reason, not the note.
        try testing.expect(std.mem.indexOf(u8, r.pb.backend().detail(), "deleted it") == null);
    }
    // A session that runs and is closed later: its reason replaces the note too.
    try std.fs.cwd().writeFile(.{ .sub_path = tpath, .data = cases[0][0] });
    var s = Rig{};
    try s.init(.{ .token_path = tpath });
    defer s.deinit();
    s.fp.no_token = true;
    try s.pb.start();
    try s.pump();
    try testing.expect(s.lastOf(.ready) != null);
    try s.fp.srv.signal(s.fp.session(), session_iface, "Closed", null);
    try s.pump();
    try testing.expectEqual(cb.CloseReason.closed, s.lastOf(.closed).?.closed);
    try testing.expectEqualStrings("closed", s.pb.backend().detail());
}

test "portal (gate N3): the portal is D-Bus-activated before its owner is asked" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try testing.expectEqual(@as(u32, 1), r.fp.srv.service_starts);
    try testing.expectEqual(Phase.running, r.pb.phase);
}

test "portal (gate N4): the token is never read or written through a symlink, an existing file becomes 0600" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tpath = try std.fmt.bufPrint(&tb, "{s}/inputcapture.token", .{root});
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const other = try std.fmt.bufPrint(&ob, "{s}/elsewhere", .{root});
    try std.fs.cwd().writeFile(.{ .sub_path = other, .data = "planted-token" });
    try std.posix.symlink(other, tpath);
    var r = Rig{};
    try r.init(.{ .token_path = tpath });
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try testing.expect(r.fp.last_restore_token == null); // not read through the link
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("planted-token", try std.fs.cwd().readFile(other, &b)); // not written through it
    // A plain existing 0644 file is made 0600 on save.
    try std.fs.cwd().deleteFile(tpath);
    try std.fs.cwd().writeFile(.{ .sub_path = tpath, .data = "old" });
    try std.posix.fchmodat(posix.AT.FDCWD, tpath, 0o644, 0);
    var k = Rig{};
    try k.init(.{ .token_path = tpath });
    defer k.deinit();
    try k.pb.start();
    try k.pump();
    const st = try std.fs.cwd().statFile(tpath);
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.mode & 0o777)));
}

test "portal (gate tests): the trusted portal's Closed for another session and a Response for another request are ignored" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try r.fp.srv.signal("/org/freedesktop/portal/desktop/session/1_42/other", session_iface, "Closed", null);
    var b = dbus.Builder.init(testing.allocator);
    defer b.deinit();
    try b.uint32(1); // "denied" for a request that is not ours
    try b.beginVardict();
    try b.endVardict();
    try r.fp.srv.signal("/org/freedesktop/portal/desktop/request/1_42/other", request_iface, "Response", &b);
    try r.pump();
    try testing.expectEqual(@as(usize, 0), r.count(.closed));
    try testing.expectEqual(Phase.running, r.pb.phase);
}

test "portal (Hyprland, impl version 1): CreateSession2 is unknown, the legacy CreateSession gives the session; barriers, Enable and signals work" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    r.fp.impl_v1 = true;
    try r.pb.start();
    try r.pump();
    try testing.expectEqual(@as(usize, 1), r.fp.called("CreateSession2"));
    try testing.expectEqual(@as(usize, 1), r.fp.called("CreateSession"));
    try testing.expectEqual(@as(usize, 0), r.fp.called("Start"));
    try testing.expectEqual(@as(?u32, 3), r.fp.last_capabilities);
    try testing.expectEqual(@as(usize, 1), r.fp.called("ConnectToEIS"));
    try testing.expectEqual(@as(usize, 1), r.count(.ready));
    try testing.expect(!r.lastOf(.ready).?.ready.restored);
    try testing.expectEqual(@as(usize, 0), r.count(.closed));
    try testing.expect(r.lastOf(.ready).?.ready.remembered); // no "may ask again" hint: there is no dialog
    try testing.expectEqual(Phase.running, r.pb.phase);
    try testing.expectEqualStrings(r.fp.session(), r.pb.session());
    try testing.expectEqualStrings("portal (InputCapture version 1)", r.pb.backend().name());
    try r.pb.setBarriers(&.{.{ .id = 1, .x1 = 1920, .y1 = 0, .x2 = 1920, .y2 = 1079 }});
    try r.pump();
    try testing.expectEqual(@as(usize, 1), r.count(.barriers_set));
    try r.pb.backend().enable();
    try r.pump();
    try testing.expectEqual(@as(usize, 1), r.fp.called("Enable"));
    // The session's Closed signal (on the path from the Response) still ends it.
    try r.fp.srv.signal(r.fp.session(), session_iface, "Closed", null);
    try r.pump();
    try testing.expectEqual(cb.CloseReason.closed, r.lastOf(.closed).?.closed);
}

test "portal: the exact reason is kept for the log when InputCapture is unusable" {
    var u = Rig{};
    try u.init(.{});
    defer u.deinit();
    u.fp.no_input_capture = true;
    try u.pb.start();
    try u.pump();
    try testing.expectEqual(cb.CloseReason.unavailable, u.lastOf(.closed).?.closed);
    try testing.expect(std.mem.indexOf(u8, u.pb.backend().detail(), "InputCapture.CreateSession (version 1) failed: org.freedesktop.DBus.Error.UnknownMethod") != null);
    // A version-1 session without the pointer capability.
    var c = Rig{};
    try c.init(.{});
    defer c.deinit();
    c.fp.impl_v1 = true;
    c.fp.v1_caps = 1;
    try c.pb.start();
    try c.pump();
    try testing.expectEqual(cb.CloseReason.unavailable, c.lastOf(.closed).?.closed);
    try testing.expect(std.mem.indexOf(u8, c.pb.backend().detail(), "granted capabilities 1") != null);
    // A failing Start on KDE names the call and the answer.
    var d = Rig{};
    try d.init(.{});
    defer d.deinit();
    d.fp.deny = true;
    try d.pb.start();
    try d.pump();
    try testing.expect(std.mem.indexOf(u8, d.pb.backend().detail(), "InputCapture.Start: the portal answered 1 (canceled by the user)") != null);
}

test "portal (gate P3 X-3, X-4): only UnknownMethod falls back to the legacy call; a malformed legacy answer ends the session" {
    var a = Rig{};
    try a.init(.{});
    defer a.deinit();
    a.fp.cs2_error = "org.freedesktop.DBus.Error.AccessDenied";
    try a.pb.start();
    try a.pump();
    try testing.expectEqual(cb.CloseReason.io_error, a.lastOf(.closed).?.closed);
    try testing.expectEqual(@as(usize, 0), a.fp.called("CreateSession"));
    for ([_]@TypeOf(a.fp.v1_bad){ .no_caps, .caps_string }) |bad| {
        var r = Rig{};
        try r.init(.{});
        defer r.deinit();
        r.fp.impl_v1 = true;
        r.fp.v1_bad = bad;
        try r.pb.start();
        try r.pump();
        try testing.expectEqual(cb.CloseReason.io_error, r.lastOf(.closed).?.closed);
        try testing.expect(std.mem.indexOf(u8, r.pb.backend().detail(), "malformed answer") != null);
    }
}

// Gate P3 round 4 reviewer probe. Append to src/portal.zig at 0a5325f. Run: -Dtest-filter=PROBE4
fn openFds() usize {
    var d = std.fs.openDirAbsolute("/proc/self/fd", .{ .iterate = true }) catch return 0;
    defer d.close();
    var it = d.iterate();
    var n: usize = 0;
    while (it.next() catch null) |_| n += 1;
    return n;
}

test "portal (gate P3 r4 G4-X1, G3-X4): a second ConnectToEIS answer closes the first EIS socket" {
    var r = Rig{};
    try r.init(.{});
    defer r.deinit();
    try r.pb.start();
    try r.pump();
    try testing.expect(r.pb.receiver != null);
    const n0 = openFds();
    // Keep the fake's first server open (so the first receiver sees no EOF); the fake makes a new one.
    var old_srv = r.fp.eis_server;
    defer if (old_srv) |*e| e.deinit();
    r.fp.eis_server = null;
    var b = dbus.Builder.init(testing.allocator);
    defer b.deinit();
    try b.objectPath(r.pb.session());
    try b.beginVardict();
    try b.endVardict();
    try r.pb.call(.connect_eis, portal_path, ic_iface, "ConnectToEIS", &b);
    try r.pump();
    const n1 = openFds();
    try testing.expect(r.pb.receiver != null);
    try testing.expectEqual(n0 + 2, n1);
}
