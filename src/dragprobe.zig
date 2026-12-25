//! `ugreen-link debug dragprobe`: a hardware probe for the file drag design (docs/file-drag.md
//! section 3.6). It answers the unknowns with real compositors before the full build: it maps
//! transparent layer-shell surfaces, logs every pointer and drag-and-drop event with a
//! millisecond timestamp (one line per event, stdout), and never touches the bridge.
//!
//! Modes:
//! - `strip`: SENDER. A permanent N px layer-shell strip on one edge (KWin recipe). A drag that
//!   reaches it is read (`text/uri-list`, decoded paths) and accepted with COPY only.
//! - `overlay`: SENDER for Hyprland. A full-output overlay mapped N ms after start, or while the
//!   daemon's mouse state is pending/crossing/forwarding (polled over the control socket).
//! - `drop`: RECEIVER. A full-output overlay; the first left press on it starts a drag of a
//!   MOVE-only placeholder file, the overlay's input region is emptied at once, and at the end
//!   the placeholder's location (readlink of an O_PATH fd) tells whether the target moved it.
//!
//! Wire: the pure-Zig client pieces of wayland_clip.zig (`Wire`, `Msg`, `Reader`, `peekHeader`,
//! `socketPath`). Opcodes are the position of the request (event) in its interface, from 0.
//! Core (wayland.xml):
//!   wl_display        req: sync=0 get_registry=1                ev: error=0 delete_id=1
//!   wl_registry       req: bind=0                               ev: global=0 global_remove=1
//!   wl_callback                                                 ev: done=0
//!   wl_compositor     req: create_surface=0 create_region=1
//!   wl_shm            req: create_pool(new_id, fd, size)=0      ev: format=0
//!   wl_shm_pool       req: create_buffer(new_id, offset, w, h, stride, format)=0 destroy=1
//!   wl_buffer         req: destroy=0                            ev: release=0
//!   wl_surface        req: destroy=0 attach=1 damage=2 set_input_region=5 commit=6
//!                          damage_buffer=9 (v4)                 ev: enter=0 leave=1 ...
//!   wl_region         req: destroy=0 add=1
//!   wl_seat           req: get_pointer=0                        ev: capabilities=0 name=1
//!   wl_pointer        ev: enter(serial, surface, x, y)=0 leave(serial, surface)=1
//!                         motion(time, x, y)=2 button(serial, time, button, state)=3 axis=4
//!                         frame=5 (v5) axis_source=6 ...
//!   wl_data_device_manager req: create_data_source=0 get_data_device(new_id, seat)=1
//!   wl_data_device    req: start_drag(source?, origin, icon?, serial)=0
//!                     ev: data_offer(new_id)=0 enter(serial, surface, x, y, offer?)=1 leave=2
//!                         motion(time, x, y)=3 drop=4 selection(offer?)=5
//!   wl_data_offer     req: accept(serial, mime?)=0 receive(mime, fd)=1 destroy=2 finish=3 (v3)
//!                          set_actions(actions, preferred)=4 (v3)
//!                     ev: offer(mime)=0 source_actions=1 (v3) action=2 (v3)
//!   wl_data_source    req: offer(mime)=0 destroy=1 set_actions=2 (v3)
//!                     ev: target(mime?)=0 send(mime, fd)=1 cancelled=2 dnd_drop_performed=3
//!                         dnd_finished=4 action=5
//!   dnd actions: none 0, copy 1, move 2, ask 4. Fixed point (x, y) = i32 / 256.
//! Layer shell (wlr-layer-shell-unstable-v1.xml, not on disk; from the spec):
//!   zwlr_layer_shell_v1   req: get_layer_surface(new_id, surface, output?, layer, namespace)=0
//!                              destroy=1 (v3)
//!   zwlr_layer_surface_v1 req: set_size(w, h)=0 set_anchor=1 set_exclusive_zone=2 set_margin=3
//!                              set_keyboard_interactivity=4 get_popup=5 ack_configure(serial)=6
//!                              destroy=7 set_layer=8 (v2)
//!                         ev: configure(serial, w, h)=0 closed=1
//!   layer: background 0, bottom 1, top 2, overlay 3. anchor bits: top 1, bottom 2, left 4,
//!   right 8. keyboard_interactivity: none 0.
//!
//! Surfaces: one at a time. Mapping = get_layer_surface + size/anchor/zone/keyboard + an empty
//! commit; on configure: ack_configure, a zeroed (transparent) ARGB8888 wl_shm buffer of the
//! configured size from a memfd (memfd_create + ftruncate, never mapped), attach, damage,
//! commit. The input region is the default (the whole surface). Unmapping destroys the layer
//! surface, the surface and the buffer (a later map starts over).

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const wl = @import("wayland_clip.zig");
const ipc = @import("ipc.zig");
const hoverguard = @import("hoverguard.zig");
const Env = @import("env.zig").Env;
const paths = @import("paths.zig");
const constants = @import("constants.zig");

const Wire = wl.Wire;
const Msg = wl.Msg;
const Reader = wl.Reader;
const sysErr = wl.sysErr;
const closeFd = wl.closeFd;

pub const namespace = "ugreen-link-dragprobe";
pub const uri_mime = "text/uri-list";
pub const placeholder_name = "ugreen-link probe.txt";
/// Most decoded paths logged per drag.
pub const max_logged_paths = 20;
/// Most bytes of a uri list read from an offer.
pub const max_uri_list = 1024 * 1024;
/// A uri list read that is not done after this is abandoned.
pub const read_deadline_ms: u64 = 5_000;
/// How often the daemon's mouse state is polled in `overlay --on-capture`.
pub const state_poll_ms: u64 = 20;
pub const default_drop_seconds: u32 = 30;
/// strip and overlay end after this long unless --seconds says otherwise (gate P3 r4 G4-D1).
pub const default_sender_seconds: u32 = 120;
pub const btn_left: u32 = 0x110;
const max_objs = 128;

pub const dnd_copy: u32 = 1;
pub const dnd_move: u32 = 2;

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
        pub const req_create_region = 1;
    };
    pub const shm = struct {
        pub const req_create_pool = 0;
        pub const ev_format = 0;
        pub const format_argb8888 = 0;
    };
    pub const pool = struct {
        pub const req_create_buffer = 0;
        pub const req_destroy = 1;
    };
    pub const buffer = struct {
        pub const req_destroy = 0;
        pub const ev_release = 0;
    };
    pub const surface = struct {
        pub const req_destroy = 0;
        pub const req_attach = 1;
        pub const req_damage = 2;
        pub const req_set_input_region = 5;
        pub const req_commit = 6;
        pub const req_damage_buffer = 9;
        pub const ev_enter = 0;
        pub const ev_leave = 1;
    };
    pub const region = struct {
        pub const req_destroy = 0;
        pub const req_add = 1;
    };
    pub const seat = struct {
        pub const req_get_pointer = 0;
        pub const ev_capabilities = 0;
        pub const ev_name = 1;
        pub const cap_pointer = 1;
    };
    pub const pointer = struct {
        pub const ev_enter = 0;
        pub const ev_leave = 1;
        pub const ev_motion = 2;
        pub const ev_button = 3;
        pub const ev_axis = 4;
        pub const ev_frame = 5;
    };
    pub const ddm = struct {
        pub const req_create_data_source = 0;
        pub const req_get_data_device = 1;
    };
    pub const device = struct {
        pub const req_start_drag = 0;
        pub const ev_data_offer = 0;
        pub const ev_enter = 1;
        pub const ev_leave = 2;
        pub const ev_motion = 3;
        pub const ev_drop = 4;
        pub const ev_selection = 5;
    };
    pub const offer = struct {
        pub const req_accept = 0;
        pub const req_receive = 1;
        pub const req_destroy = 2;
        pub const req_finish = 3;
        pub const req_set_actions = 4;
        pub const ev_offer = 0;
        pub const ev_source_actions = 1;
        pub const ev_action = 2;
    };
    pub const source = struct {
        pub const req_offer = 0;
        pub const req_destroy = 1;
        pub const req_set_actions = 2;
        pub const ev_target = 0;
        pub const ev_send = 1;
        pub const ev_cancelled = 2;
        pub const ev_dnd_drop_performed = 3;
        pub const ev_dnd_finished = 4;
        pub const ev_action = 5;
    };
    /// wlr-layer-shell-unstable-v1 (see the header comment).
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
    };
};

pub const Mode = enum { strip, overlay, drop };
pub const Edge = enum { left, right, top, bottom };

pub const Options = struct {
    mode: Mode,
    edge: Edge = .right,
    /// strip: `--edge` was given; else the daemon's configured exit edge is used (right without
    /// a daemon answer).
    edge_given: bool = false,
    width: u32 = 1,
    /// End after this many seconds (drop: default 30).
    seconds: ?u32 = null,
    /// overlay: map this many ms after start.
    after_ms: ?u32 = null,
    /// overlay: map while the daemon's mouse state is pending/crossing/forwarding.
    on_capture: bool = false,
    /// overlay --on-capture: the daemon's control socket.
    socket: ?[]const u8 = null,
    /// overlay --on-capture --hover-guard: run the KWin hover guard instead of the drag overlay.
    hover_guard: bool = false,
    /// --hover-guard --lock: the guard also locks the pointer.
    lock: bool = false,
    /// drop: staging root instead of $XDG_CACHE_HOME or ~/.cache (tests).
    cache_dir: ?[]const u8 = null,
    /// The environment (main reads it once): the control socket, the cache folder, Wayland.
    env: Env = .{},
};

pub const usage =
    \\usage: ugreen-link debug dragprobe <mode> [options]
    \\  strip [--edge left|right|top|bottom] [--width N] [--seconds N] [--socket PATH]
    \\        sender: a transparent N px (default 1) strip on that edge (default: the daemon's
    \\        exit edge, as `ugreen-link mouse` shows it; right without a daemon) reads
    \\        the drags that reach it (text/uri-list, accepted with COPY only)
    \\  overlay (--on-capture [--socket PATH] | --after-ms N) [--seconds N]
    \\        sender (Hyprland): a full-output overlay mapped while the daemon's mouse state is
    \\        pending/crossing/forwarding, or N ms after start
    \\  overlay --on-capture --hover-guard [--lock] [--socket PATH] [--seconds N]
    \\        KWin hover guard instead of the drag overlay: a transparent overlay that takes the
    \\        hidden pointer's hover (and with --lock also locks the pointer) while the daemon's
    \\        mouse state is pending/crossing/forwarding; logs pointer enter/leave and lock/unlock
    \\  drop [--seconds N]
    \\        receiver: a full-output overlay; the first left press on it drags a MOVE-only
    \\        placeholder file; at the end it reports where the placeholder went (default 30 s)
    \\Every event is logged with a millisecond timestamp. Ctrl+C ends a probe cleanly.
    \\
;

/// Parses the arguments after `dragprobe`. Writes the reason to `err` on error.Usage.
pub fn parseArgs(args: []const []const u8, err: *std.Io.Writer) error{ Usage, WriteFailed }!Options {
    if (args.len == 0) {
        try err.writeAll(usage);
        return error.Usage;
    }
    var o = Options{ .mode = std.meta.stringToEnum(Mode, args[0]) orelse {
        try err.print("dragprobe: unknown mode '{s}'\n{s}", .{ args[0], usage });
        return error.Usage;
    } };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const val: ?[]const u8 = if (i + 1 < args.len) args[i + 1] else null;
        const takes_value = std.mem.eql(u8, a, "--edge") or std.mem.eql(u8, a, "--width") or
            std.mem.eql(u8, a, "--seconds") or std.mem.eql(u8, a, "--after-ms") or std.mem.eql(u8, a, "--socket");
        if (std.mem.eql(u8, a, "--on-capture") and o.mode == .overlay) {
            o.on_capture = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--hover-guard") and o.mode == .overlay) {
            o.hover_guard = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--lock") and o.mode == .overlay) {
            o.lock = true;
            continue;
        }
        const allowed = takes_value and switch (o.mode) {
            .strip => std.mem.eql(u8, a, "--edge") or std.mem.eql(u8, a, "--width") or std.mem.eql(u8, a, "--seconds") or std.mem.eql(u8, a, "--socket"),
            .overlay => std.mem.eql(u8, a, "--after-ms") or std.mem.eql(u8, a, "--socket") or std.mem.eql(u8, a, "--seconds"),
            .drop => std.mem.eql(u8, a, "--seconds"),
        };
        if (!allowed or val == null) {
            try err.print("dragprobe {s}: unexpected argument '{s}'\n{s}", .{ @tagName(o.mode), a, usage });
            return error.Usage;
        }
        const v = val.?;
        i += 1;
        if (std.mem.eql(u8, a, "--edge")) {
            o.edge = std.meta.stringToEnum(Edge, v) orelse return badValue(err, a, v);
            o.edge_given = true;
        } else if (std.mem.eql(u8, a, "--width")) {
            o.width = std.fmt.parseInt(u32, v, 10) catch return badValue(err, a, v);
            if (o.width == 0 or o.width > 4096) return badValue(err, a, v);
        } else if (std.mem.eql(u8, a, "--seconds")) {
            o.seconds = std.fmt.parseInt(u32, v, 10) catch return badValue(err, a, v);
            if (o.seconds.? == 0) return badValue(err, a, v);
        } else if (std.mem.eql(u8, a, "--after-ms")) {
            o.after_ms = std.fmt.parseInt(u32, v, 10) catch return badValue(err, a, v);
        } else {
            o.socket = v;
        }
    }
    if (o.mode == .overlay and o.on_capture == (o.after_ms != null)) {
        try err.print("dragprobe overlay: give exactly one of --on-capture or --after-ms N\n{s}", .{usage});
        return error.Usage;
    }
    if (o.hover_guard and !o.on_capture) {
        try err.print("dragprobe overlay: --hover-guard goes with --on-capture\n{s}", .{usage});
        return error.Usage;
    }
    if (o.lock and !o.hover_guard) {
        try err.print("dragprobe overlay: --lock goes with --hover-guard\n{s}", .{usage});
        return error.Usage;
    }
    if (o.socket != null and !o.on_capture and o.mode != .strip) {
        try err.writeAll("dragprobe overlay: --socket goes with --on-capture\n");
        return error.Usage;
    }
    if (o.seconds == null) o.seconds = if (o.mode == .drop) default_drop_seconds else default_sender_seconds;
    return o;
}

fn badValue(err: *std.Io.Writer, flag: []const u8, v: []const u8) error{ Usage, WriteFailed } {
    try err.print("dragprobe: bad value '{s}' for {s}\n", .{ v, flag });
    return error.Usage;
}

// ---------------------------------------------------------------------------------------------
// URIs

fn unreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or c == '/';
}

/// `file://` + the percent-encoded absolute path (RFC 8089; everything but unreserved and '/'
/// is encoded).
pub fn fileUri(buf: []u8, path: []const u8) error{NoSpaceLeft}![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    w.writeAll("file://") catch return error.NoSpaceLeft;
    for (path) |c| {
        if (unreserved(c)) {
            w.writeByte(c) catch return error.NoSpaceLeft;
        } else {
            w.print("%{X:0>2}", .{c}) catch return error.NoSpaceLeft;
        }
    }
    return w.buffered();
}

/// The local path of a `file:` URI (host part dropped, percent-decoded), or null for other
/// schemes and malformed escapes.
pub fn decodeFileUri(buf: []u8, uri: []const u8) ?[]const u8 {
    const rest = if (std.ascii.startsWithIgnoreCase(uri, "file://"))
        uri[7..][(std.mem.indexOfScalar(u8, uri[7..], '/') orelse return null)..]
    else if (std.ascii.startsWithIgnoreCase(uri, "file:/"))
        uri[5..]
    else
        return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (n == buf.len) return null;
        if (rest[i] == '%') {
            if (rest.len - i < 3) return null;
            buf[n] = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch return null;
            i += 2;
        } else buf[n] = rest[i];
        n += 1;
    }
    return buf[0..n];
}

/// Iterates the URI lines of a text/uri-list (CRLF or LF, `#` comments and blanks skipped).
pub const UriLines = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    pub fn init(text: []const u8) UriLines {
        return .{ .it = std.mem.splitScalar(u8, text, '\n') };
    }
    pub fn next(self: *UriLines) ?[]const u8 {
        while (self.it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len == 0 or line[0] == '#') continue;
            return line;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------------------------
// Placeholder location (drop mode)

pub const Location = union(enum) {
    /// Renamed out of the staging folder (the path).
    moved: []const u8,
    /// The inode lost its last link: the target copied it and deleted the original.
    copied_then_deleted: []const u8,
    /// Still in the staging folder.
    not_moved: []const u8,
    /// readlink failed.
    unknown,
};

/// Where the file behind the O_PATH fd `fd` is now, relative to the staging folder `staging`.
pub fn placeholderLocation(fd: posix.fd_t, staging: []const u8, buf: []u8) Location {
    var pb: [64]u8 = undefined;
    const proc = std.fmt.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}) catch return .unknown;
    const rc = linux.readlink(proc.ptr, buf.ptr, buf.len);
    if (sysErr(rc) != .SUCCESS or rc == buf.len) return .unknown;
    const path = buf[0..rc];
    var st: linux.Stat = undefined;
    const nlink_zero = sysErr(linux.fstat(fd, &st)) == .SUCCESS and st.nlink == 0;
    if (nlink_zero or std.mem.endsWith(u8, path, " (deleted)")) return .{ .copied_then_deleted = path };
    const dir = std.fs.path.dirname(path) orelse return .{ .moved = path };
    if (std.mem.eql(u8, std.mem.trimRight(u8, dir, "/"), std.mem.trimRight(u8, staging, "/"))) return .{ .not_moved = path };
    return .{ .moved = path };
}

// ---------------------------------------------------------------------------------------------
// Mouse state source (overlay --on-capture)

/// Where the daemon's mouse state comes from (`poll` returns the state name, or null when it is
/// unknown, e.g. no daemon). Tests inject a fake.
pub const StateSource = struct {
    ctx: *anyopaque,
    poll_fn: *const fn (ctx: *anyopaque) ?[]const u8,

    pub fn poll(self: StateSource) ?[]const u8 {
        return self.poll_fn(self.ctx);
    }
};

/// The states in which the overlay is mapped (the capture is active).
pub fn stateActive(name: []const u8) bool {
    return std.mem.eql(u8, name, "pending") or std.mem.eql(u8, name, "crossing") or std.mem.eql(u8, name, "forwarding");
}

const protocol_key = std.fmt.comptimePrint("\"socket_protocol\":{d}", .{constants.socket_protocol});

/// The reply carries this build's control protocol (cli-spec section 1; the CLI's checkProtocol):
/// a daemon speaking another one, or none, is not understood.
pub fn replyProtocolOk(reply: []const u8) bool {
    const at = std.mem.lastIndexOf(u8, reply, protocol_key) orelse return false;
    const after = reply[at + protocol_key.len ..];
    return after.len == 0 or !std.ascii.isDigit(after[0]);
}

/// The `"edge"` of a `mouse` reply (the configured exit edge), or null.
pub fn replyEdge(reply: []const u8) ?Edge {
    if (std.mem.indexOf(u8, reply, "\"ok\":true") == null) return null;
    if (!replyProtocolOk(reply)) return null;
    const key = "\"edge\":\"";
    const at = std.mem.indexOf(u8, reply, key) orelse return null;
    const rest = reply[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return std.meta.stringToEnum(Edge, rest[0..end]);
}

/// The `"state"` string of the first object with one in a control socket reply.
pub fn replyState(reply: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, reply, "\"ok\":true") == null) return null;
    if (!replyProtocolOk(reply)) return null;
    const key = "\"state\":\"";
    const at = std.mem.indexOf(u8, reply, key) orelse return null;
    const rest = reply[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return rest[0..end];
}

/// Longest wait for one daemon answer; the main loop keeps running between polls.
pub const query_budget_ms: u64 = 100;

/// A non-blocking connect to the daemon's socket, as `ipc.connect` checks it (same user).
fn connectNonBlocking(path: []const u8) !posix.fd_t {
    var addr = posix.sockaddr.un{ .family = posix.AF.UNIX, .path = undefined };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
    errdefer posix.close(fd);
    try posix.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
    const peer = ipc.peerUid(fd) orelse return error.Unexpected;
    if (peer != linux.getuid()) return error.NotOurDaemon;
    return fd;
}

/// Polls `{"id":1,"cmd":"mouse"}` on the daemon's control socket (reconnects as needed).
pub const DaemonState = struct {
    path: []const u8,
    fd: ?posix.fd_t = null,
    lr: ipc.LineReader = undefined,
    name: [32]u8 = undefined,

    pub fn source(self: *DaemonState) StateSource {
        return .{ .ctx = self, .poll_fn = pollOpaque };
    }

    fn pollOpaque(ctx: *anyopaque) ?[]const u8 {
        const self: *DaemonState = @ptrCast(@alignCast(ctx));
        return self.poll() catch {
            self.close();
            return null;
        };
    }

    /// One `mouse` request: the configured exit edge.
    pub fn edge(self: *DaemonState) ?Edge {
        defer self.close();
        const line = self.query() catch return null;
        return replyEdge(line);
    }

    fn poll(self: *DaemonState) !?[]const u8 {
        const line = try self.query();
        const st = replyState(line) orelse return null;
        const n = @min(st.len, self.name.len);
        @memcpy(self.name[0..n], st[0..n]);
        return self.name[0..n];
    }

    /// One `mouse` request and its reply line. Never blocks longer than `query_budget_ms` (gate P3
    /// r4 G4-D1): a non-blocking connect (a full backlog fails at once instead of hanging) and
    /// bounded waits for the reply.
    fn query(self: *DaemonState) ![]const u8 {
        if (self.fd == null) {
            self.fd = try connectNonBlocking(self.path);
            self.lr = .{ .fd = self.fd.? };
        }
        const fd = self.fd.?;
        const req = "{\"id\":1,\"cmd\":\"mouse\"}\n";
        const w = posix.write(fd, req) catch return error.Busy;
        if (w != req.len) return error.Busy;
        const t0 = monoMs();
        while (true) {
            if (std.mem.indexOfScalar(u8, self.lr.buf[self.lr.start..self.lr.end], '\n') != null) break;
            const left = query_budget_ms -| (monoMs() - t0);
            if (left == 0) return error.Timeout;
            var pfd = [1]posix.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            if (try posix.poll(&pfd, @intCast(left)) == 0) return error.Timeout;
            if (self.lr.end == self.lr.buf.len) return error.LineTooLong;
            const k = posix.read(fd, self.lr.buf[self.lr.end..]) catch |e| switch (e) {
                error.WouldBlock => continue,
                else => return e,
            };
            if (k == 0) return error.Eof;
            self.lr.end += k;
        }
        return (try self.lr.next()) orelse error.Eof;
    }

    pub fn close(self: *DaemonState) void {
        if (self.fd) |f| posix.close(f);
        self.fd = null;
    }
};

// ---------------------------------------------------------------------------------------------
// The probe

pub const Kind = enum { registry, callback, compositor, shm, pool, buffer, surface, region, layer_shell, layer_surface, seat, pointer, ddm, device, offer, source };

const Obj = struct {
    live: bool = false,
    id: u32 = 0,
    kind: Kind = .registry,
    /// Destroyed by us, waiting for wl_display.delete_id (client ids only).
    zombie: bool = false,
    /// Offers: the mime types, ", "-joined.
    mimes: std.ArrayList(u8) = .empty,
    has_uri: bool = false,
    action: u32 = 0,
};

const Global = struct { name: u32 = 0, version: u32 = 0 };

fn monoMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn actionNames(buf: []u8, a: u32) []const u8 {
    if (a == 0) return "none";
    var w = std.Io.Writer.fixed(buf);
    const names = [_][]const u8{ "copy", "move", "ask" };
    var first = true;
    for (names, 0..) |n, i| if (a & (@as(u32, 1) << @intCast(i)) != 0) {
        w.print("{s}{s}", .{ if (first) "" else "|", n }) catch {};
        first = false;
    };
    if (a & ~@as(u32, 7) != 0) w.print("{s}0x{x}", .{ if (first) "" else "|", a & ~@as(u32, 7) }) catch {};
    return w.buffered();
}

/// One wl_fixed as "123.45".
const Fixed = struct {
    v: i32,
    pub fn format(self: Fixed, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const neg = self.v < 0;
        const a: u32 = @abs(self.v);
        try w.print("{s}{d}.{d:0>2}", .{ if (neg) "-" else "", a >> 8, (a & 0xff) * 100 / 256 });
    }
};

fn fx(v: u32) Fixed {
    return .{ .v = @bitCast(v) };
}

pub const Probe = struct {
    gpa: Allocator,
    out: *std.Io.Writer,
    opts: Options,
    wire: Wire = .{},
    clock: *const fn () u64 = monoMs,
    t0: u64 = 0,
    deadline: ?u64 = null,
    objs: [max_objs]Obj = [_]Obj{.{}} ** max_objs,
    next_id: u32 = 2,
    registry: u32 = 0,
    sync_cb: u32 = 0,
    ready: bool = false,
    /// The connection is unusable (no more requests).
    dead: bool = false,
    done: bool = false,
    exit_code: u8 = 0,

    g_compositor: Global = .{},
    g_shm: Global = .{},
    g_layer_shell: Global = .{},
    g_seat: Global = .{},
    g_ddm: Global = .{},
    compositor_version: u32 = 0,
    compositor: u32 = 0,
    shm: u32 = 0,
    layer_shell: u32 = 0,
    seat: u32 = 0,
    pointer: u32 = 0,
    ddm: u32 = 0,
    device: u32 = 0,

    // The (one) layer surface.
    surface: u32 = 0,
    layer_surface: u32 = 0,
    buffer: u32 = 0,
    buf_w: u32 = 0,
    buf_h: u32 = 0,
    mapped: bool = false,
    pointer_focus: u32 = 0,

    // An incoming drag (strip, overlay).
    offer: u32 = 0,
    accepted: bool = false,
    read_fd: posix.fd_t = -1,
    read_buf: std.ArrayList(u8) = .empty,
    read_started: u64 = 0,

    // overlay
    state_source: ?StateSource = null,
    last_poll: ?u64 = null,
    state_name: [32]u8 = undefined,
    state_len: ?usize = null,
    state_polled: bool = false,
    after_mapped: bool = false,

    // drop
    staging_buf: [std.fs.max_path_bytes]u8 = undefined,
    staging_len: usize = 0,
    placeholder_fd: posix.fd_t = -1,
    /// The probe folder, its parent (`drop`), the folder's name and the placeholder's dev/ino.
    staging_fd: posix.fd_t = -1,
    drop_fd: posix.fd_t = -1,
    leaf_buf: [32]u8 = undefined,
    leaf_len: usize = 0,
    placeholder_ino: ?[2]u64 = null,
    uri_buf: [3 * std.fs.max_path_bytes + 16]u8 = undefined,
    uri_len: usize = 0,
    source: u32 = 0,
    drag_started: bool = false,

    pub fn init(gpa: Allocator, out: *std.Io.Writer, opts: Options) Probe {
        return .{ .gpa = gpa, .out = out, .opts = opts };
    }

    /// Takes ownership of the connected socket `fd`: the instruction line, get_registry, sync.
    pub fn start(self: *Probe, fd: posix.fd_t) void {
        self.t0 = self.clock();
        if (self.opts.seconds) |s| self.deadline = self.t0 + @as(u64, s) * 1000;
        self.wire.fd = fd;
        self.instruction();
        wl.setNonBlockCloexec(fd) catch return self.fatal("cannot set up the Wayland socket", .{});
        self.registry = self.newObj(.registry);
        var m = Msg.init(wl.display_id, op.display.req_get_registry);
        m.putU32(self.registry);
        self.send(&m, null);
        self.sync_cb = self.newObj(.callback);
        m = Msg.init(wl.display_id, op.display.req_sync);
        m.putU32(self.sync_cb);
        self.send(&m, null);
        self.flush();
    }

    pub fn deinit(self: *Probe) void {
        self.wire.close();
        closeFd(self.read_fd);
        self.read_fd = -1;
        closeFd(self.placeholder_fd);
        self.placeholder_fd = -1;
        self.read_buf.deinit(self.gpa);
        for (&self.objs) |*o| o.mimes.deinit(self.gpa);
    }

    fn instruction(self: *Probe) void {
        switch (self.opts.mode) {
            .strip => self.log("dragprobe strip: a transparent {d} px strip on the {s} edge. Drag files from a file manager onto that edge (also with the daemon crossing armed); Ctrl+C ends.", .{ self.opts.width, @tagName(self.opts.edge) }),
            .overlay => if (self.opts.on_capture)
                self.log("dragprobe overlay: a full-screen transparent overlay is mapped while the daemon's mouse state is pending/crossing/forwarding. Drag files across the edge; Ctrl+C ends.", .{})
            else
                self.log("dragprobe overlay: a full-screen transparent overlay is mapped {d} ms after start. Hold a file drag where it will appear; Ctrl+C ends.", .{self.opts.after_ms orelse 0}),
            .drop => self.log("dragprobe drop: a full-screen transparent overlay. Open a folder in a file manager underneath, press the left button on the screen (or let the other PC press through the bridge), move onto the folder and release. Ends after the drop, Ctrl+C or {d} s.", .{self.opts.seconds orelse default_drop_seconds}),
        }
    }

    pub fn log(self: *Probe, comptime fmt: []const u8, args: anytype) void {
        const ms = self.clock() -| self.t0;
        self.out.print("+{d}.{d:0>3} ", .{ ms / 1000, ms % 1000 }) catch {};
        self.out.print(fmt ++ "\n", args) catch {};
        self.out.flush() catch {};
    }

    fn fatal(self: *Probe, comptime fmt: []const u8, args: anytype) void {
        self.log("error: " ++ fmt, args);
        self.end(1);
    }

    /// Ends the probe (drop mode: reports the placeholder first), destroys our objects.
    pub fn end(self: *Probe, code: u8) void {
        if (self.done) return;
        self.done = true;
        self.exit_code = code;
        if (self.opts.mode == .drop and self.placeholder_fd >= 0) self.reportPlaceholder();
        if (self.source != 0) self.destroy(self.source, op.source.req_destroy);
        self.source = 0;
        if (self.offer != 0) self.destroyOffer();
        self.unmapSurface();
        self.flush();
        self.cleanupStaging();
        self.log("end (exit {d})", .{code});
    }

    // --- objects and requests ---

    fn newObj(self: *Probe, kind: Kind) u32 {
        for (&self.objs) |*o| if (!o.live) {
            const id = self.next_id;
            self.next_id += 1;
            o.* = .{ .live = true, .id = id, .kind = kind };
            return id;
        };
        self.fatal("too many Wayland objects", .{});
        return 0;
    }

    fn find(self: *Probe, id: u32) ?*Obj {
        if (id == 0) return null;
        for (&self.objs) |*o| if (o.live and o.id == id) return o;
        return null;
    }

    fn freeObj(self: *Probe, o: *Obj) void {
        o.mimes.deinit(self.gpa);
        o.* = .{};
    }

    fn send(self: *Probe, m: *Msg, fd: ?posix.fd_t) void {
        if (self.dead) {
            if (fd) |f| closeFd(f);
            return;
        }
        const bytes = m.bytes() orelse {
            if (fd) |f| closeFd(f);
            return self.fatal("request too long", .{});
        };
        self.wire.queue(bytes, fd) catch {
            self.dead = true;
            return self.fatal("output buffer full", .{});
        };
    }

    fn flush(self: *Probe) void {
        if (self.dead) return;
        self.wire.flush() catch {
            self.dead = true;
            self.fatal("cannot write to the compositor", .{});
        };
    }

    fn req(self: *Probe, id: u32, opcode: u16, args: []const u32) void {
        var m = Msg.init(id, opcode);
        for (args) |a| m.putU32(a);
        self.send(&m, null);
    }

    /// A destructor request; the id stays reserved until delete_id.
    fn destroy(self: *Probe, id: u32, opcode: u16) void {
        if (id == 0) return;
        self.req(id, opcode, &.{});
        if (self.find(id)) |o| o.zombie = true;
    }

    fn bind(self: *Probe, g: Global, iface: []const u8, version: u32, kind: Kind) u32 {
        const id = self.newObj(kind);
        var m = Msg.init(self.registry, op.registry.req_bind);
        m.putU32(g.name);
        m.putString(iface);
        m.putU32(version);
        m.putU32(id);
        self.send(&m, null);
        return id;
    }

    // --- the loop ---

    /// The socket (POLLIN, POLLOUT while output is queued) and a uri list being read.
    pub fn pollFds(self: *Probe, out: []posix.pollfd) usize {
        var n: usize = 0;
        if (self.done or self.wire.fd < 0) return 0;
        out[n] = .{ .fd = self.wire.fd, .events = linux.POLL.IN | (if (self.wire.out_len > 0) @as(i16, linux.POLL.OUT) else 0), .revents = 0 };
        n += 1;
        if (self.read_fd >= 0 and n < out.len) {
            out[n] = .{ .fd = self.read_fd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
        }
        return n;
    }

    /// Non-blocking: timers, socket messages, the uri list pipe.
    pub fn pump(self: *Probe) void {
        if (self.done) return;
        self.tick();
        if (self.done) return;
        self.flush();
        self.readSocket();
        if (self.done) return;
        self.pumpRead();
        self.flush();
    }

    fn tick(self: *Probe) void {
        const now = self.clock();
        if (self.deadline) |d| if (now >= d) {
            self.log("time is up (--seconds {d})", .{self.opts.seconds.?});
            return self.end(0);
        };
        if (self.read_fd >= 0 and now -| self.read_started > read_deadline_ms) {
            self.log("uri list read not done after {d} ms; abandoned ({d} bytes)", .{ read_deadline_ms, self.read_buf.items.len });
            self.closeRead();
        }
        if (!self.ready or self.opts.mode != .overlay) return;
        if (self.opts.after_ms) |ms| if (!self.after_mapped and now -| self.t0 >= ms) {
            self.after_mapped = true;
            self.log("{d} ms passed: mapping the overlay", .{ms});
            self.mapSurface();
        };
        if (self.state_source) |src| if (self.last_poll == null or now -| self.last_poll.? >= state_poll_ms) {
            self.last_poll = now;
            self.onState(src.poll());
        };
    }

    fn onState(self: *Probe, st: ?[]const u8) void {
        const changed = if (!self.state_polled) true else if (st) |s|
            (self.state_len == null or !std.mem.eql(u8, s, self.state_name[0..self.state_len.?]))
        else
            self.state_len != null;
        self.state_polled = true;
        if (!changed) return;
        if (st) |s| {
            const n = @min(s.len, self.state_name.len);
            @memcpy(self.state_name[0..n], s[0..n]);
            self.state_len = n;
            self.log("daemon mouse state: {s}", .{s});
            if (stateActive(s) and self.surface == 0) {
                self.mapSurface();
            } else if (!stateActive(s) and self.surface != 0) {
                self.unmapSurface();
            }
        } else {
            self.state_len = null;
            self.log("daemon mouse state: unknown (no daemon answer, or crossing unavailable)", .{});
            // Never keep the overlay without a known capture (gate P3 r4 G4-D1).
            if (self.surface != 0) self.unmapSurface();
        }
    }

    fn readSocket(self: *Probe) void {
        while (!self.done) {
            self.parseBuffered();
            if (self.done) return;
            switch (self.wire.recv(wl.max_read_per_dispatch)) {
                .data => {},
                .again => return,
                .eof => {
                    self.dead = true;
                    return self.fatal("the compositor closed the connection", .{});
                },
                .err, .fds => {
                    self.dead = true;
                    return self.fatal("cannot read from the compositor", .{});
                },
            }
        }
    }

    fn parseBuffered(self: *Probe) void {
        var pos: usize = 0;
        defer if (!self.dead) self.wire.consume(pos);
        while (!self.done) {
            const h = (wl.peekHeader(self.wire.in_buf[pos..self.wire.in_len]) catch {
                self.dead = true;
                return self.fatal("malformed message from the compositor", .{});
            }) orelse return;
            if (self.wire.in_len - pos < h.size) return;
            var r = Reader{ .data = self.wire.in_buf[pos + 8 .. pos + h.size] };
            pos += h.size;
            self.handle(h.id, h.opcode, &r) catch {
                self.dead = true;
                return self.fatal("truncated event {d}.{d} from the compositor", .{ h.id, h.opcode });
            };
        }
    }

    fn handle(self: *Probe, id: u32, opcode: u16, r: *Reader) error{Truncated}!void {
        if (id == wl.display_id) return self.onDisplay(opcode, r);
        const o = self.find(id) orelse return;
        if (o.zombie) {
            // A destroyed source can still get send(fd): close the fd.
            if (o.kind == .source and opcode == op.source.ev_send) closeFd(self.wire.takeFd() orelse -1);
            return;
        }
        switch (o.kind) {
            .registry => if (opcode == op.registry.ev_global) {
                const name = try r.getU32();
                const iface = (try r.getString()) orelse "";
                const version = try r.getU32();
                self.onGlobal(name, iface, version);
            },
            .callback => if (opcode == op.callback.ev_done and id == self.sync_cb) {
                self.freeObj(o);
                self.onStartupDone();
            },
            .seat => if (opcode == op.seat.ev_capabilities) {
                const caps = try r.getU32();
                self.log("seat capabilities 0x{x}{s}", .{ caps, if (caps & op.seat.cap_pointer != 0) " (pointer)" else " (no pointer!)" });
                if (caps & op.seat.cap_pointer != 0 and self.pointer == 0) {
                    self.pointer = self.newObj(.pointer);
                    self.req(self.seat, op.seat.req_get_pointer, &.{self.pointer});
                }
            } else if (opcode == op.seat.ev_name) {
                self.log("seat name {s}", .{(try r.getString()) orelse ""});
            },
            .pointer => try self.onPointer(opcode, r),
            .layer_surface => try self.onLayerSurface(opcode, r),
            .buffer => {},
            .surface => if (opcode == op.surface.ev_enter or opcode == op.surface.ev_leave)
                self.log("surface {s} output {d}", .{ if (opcode == op.surface.ev_enter) "enter" else "leave", try r.getU32() }),
            .device => try self.onDevice(opcode, r),
            .offer => try self.onOffer(o, opcode, r),
            .source => try self.onSource(opcode, r),
            else => {},
        }
    }

    fn onDisplay(self: *Probe, opcode: u16, r: *Reader) error{Truncated}!void {
        switch (opcode) {
            op.display.ev_error => {
                const obj = try r.getU32();
                const code = try r.getU32();
                const msg = (try r.getString()) orelse "";
                const kind = if (self.find(obj)) |o| @tagName(o.kind) else "?";
                self.dead = true;
                self.fatal("protocol error on object {d} ({s}) code {d}: {s}", .{ obj, kind, code, msg });
            },
            op.display.ev_delete_id => {
                const id = try r.getU32();
                if (self.find(id)) |o| if (o.zombie) self.freeObj(o);
            },
            else => {},
        }
    }

    fn onGlobal(self: *Probe, name: u32, iface: []const u8, version: u32) void {
        const slots = .{
            .{ "wl_compositor", &self.g_compositor },
            .{ "wl_shm", &self.g_shm },
            .{ "zwlr_layer_shell_v1", &self.g_layer_shell },
            .{ "wl_seat", &self.g_seat },
            .{ "wl_data_device_manager", &self.g_ddm },
        };
        inline for (slots) |s| {
            if (std.mem.eql(u8, iface, s[0]) and s[1].name == 0) {
                s[1].* = .{ .name = name, .version = version };
                self.log("global {s} v{d}", .{ iface, version });
            }
        }
    }

    fn onStartupDone(self: *Probe) void {
        if (self.g_layer_shell.name == 0)
            return self.fatal("the compositor has no zwlr_layer_shell_v1 (layer shell); this probe needs it (KWin and Hyprland have it, GNOME does not)", .{});
        if (self.g_ddm.name == 0)
            return self.fatal("the compositor has no wl_data_device_manager (drag and drop)", .{});
        if (self.g_ddm.version < 3)
            return self.fatal("wl_data_device_manager is v{d}; drag-and-drop actions need v3", .{self.g_ddm.version});
        if (self.g_compositor.name == 0 or self.g_shm.name == 0 or self.g_seat.name == 0)
            return self.fatal("the compositor lacks wl_compositor, wl_shm or wl_seat", .{});
        self.compositor_version = @min(self.g_compositor.version, 4);
        self.compositor = self.bind(self.g_compositor, "wl_compositor", self.compositor_version, .compositor);
        self.shm = self.bind(self.g_shm, "wl_shm", 1, .shm);
        self.layer_shell = self.bind(self.g_layer_shell, "zwlr_layer_shell_v1", @min(self.g_layer_shell.version, 4), .layer_shell);
        self.seat = self.bind(self.g_seat, "wl_seat", @min(self.g_seat.version, 5), .seat);
        self.ddm = self.bind(self.g_ddm, "wl_data_device_manager", 3, .ddm);
        self.device = self.newObj(.device);
        self.req(self.ddm, op.ddm.req_get_data_device, &.{ self.device, self.seat });
        if (self.done) return;
        self.ready = true;
        switch (self.opts.mode) {
            .strip => self.mapSurface(),
            .drop => {
                self.setupStaging() catch |e| return self.fatal("cannot create the staging placeholder ({s})", .{@errorName(e)});
                self.mapSurface();
            },
            .overlay => self.log("waiting to map the overlay", .{}),
        }
    }

    // --- the layer surface ---

    fn mapSurface(self: *Probe) void {
        if (self.surface != 0 or self.done) return;
        const ls = op.layer_surface;
        var w: u32 = 0;
        var h: u32 = 0;
        var anchor: u32 = ls.anchor_top | ls.anchor_bottom | ls.anchor_left | ls.anchor_right;
        if (self.opts.mode == .strip) switch (self.opts.edge) {
            .left => {
                anchor = ls.anchor_left | ls.anchor_top | ls.anchor_bottom;
                w = self.opts.width;
            },
            .right => {
                anchor = ls.anchor_right | ls.anchor_top | ls.anchor_bottom;
                w = self.opts.width;
            },
            .top => {
                anchor = ls.anchor_top | ls.anchor_left | ls.anchor_right;
                h = self.opts.width;
            },
            .bottom => {
                anchor = ls.anchor_bottom | ls.anchor_left | ls.anchor_right;
                h = self.opts.width;
            },
        };
        self.surface = self.newObj(.surface);
        self.req(self.compositor, op.compositor.req_create_surface, &.{self.surface});
        self.layer_surface = self.newObj(.layer_surface);
        var m = Msg.init(self.layer_shell, op.layer_shell.req_get_layer_surface);
        m.putU32(self.layer_surface);
        m.putU32(self.surface);
        m.putU32(0); // output: the compositor picks
        m.putU32(op.layer_shell.layer_overlay);
        m.putString(namespace);
        self.send(&m, null);
        self.req(self.layer_surface, ls.req_set_size, &.{ w, h });
        self.req(self.layer_surface, ls.req_set_anchor, &.{anchor});
        // -1: the surface reaches the real screen edge, over panels (their exclusive zones are ignored).
        self.req(self.layer_surface, ls.req_set_exclusive_zone, &.{@as(u32, @bitCast(@as(i32, -1)))});
        self.req(self.layer_surface, ls.req_set_keyboard_interactivity, &.{0});
        self.req(self.surface, op.surface.req_commit, &.{});
        self.log("mapping a layer surface (overlay layer, anchor 0x{x}, size {d}x{d}, 0 = full)", .{ anchor, w, h });
    }

    fn unmapSurface(self: *Probe) void {
        if (self.surface == 0) return;
        self.destroy(self.layer_surface, op.layer_surface.req_destroy);
        self.destroy(self.surface, op.surface.req_destroy);
        self.destroy(self.buffer, op.buffer.req_destroy);
        if (self.pointer_focus == self.surface) self.pointer_focus = 0;
        self.layer_surface = 0;
        self.surface = 0;
        self.buffer = 0;
        self.buf_w = 0;
        self.buf_h = 0;
        self.mapped = false;
        self.log("surface unmapped (destroyed)", .{});
    }

    fn onLayerSurface(self: *Probe, opcode: u16, r: *Reader) error{Truncated}!void {
        switch (opcode) {
            op.layer_surface.ev_configure => {
                const serial = try r.getU32();
                const w = try r.getU32();
                const h = try r.getU32();
                self.req(self.layer_surface, op.layer_surface.req_ack_configure, &.{serial});
                if (w == 0 or h == 0 or w > 16384 or h > 16384)
                    return self.fatal("layer surface configured with size {d}x{d}", .{ w, h });
                if (self.buffer == 0 or w != self.buf_w or h != self.buf_h) {
                    self.destroy(self.buffer, op.buffer.req_destroy);
                    self.buffer = 0;
                    self.createBuffer(w, h) catch |e| return self.fatal("cannot create the {d}x{d} shm buffer ({s})", .{ w, h, @errorName(e) });
                }
                self.req(self.surface, op.surface.req_attach, &.{ self.buffer, 0, 0 });
                if (self.compositor_version >= 4) {
                    self.req(self.surface, op.surface.req_damage_buffer, &.{ 0, 0, w, h });
                } else {
                    self.req(self.surface, op.surface.req_damage, &.{ 0, 0, w, h });
                }
                self.req(self.surface, op.surface.req_commit, &.{});
                self.mapped = true;
                self.log("layer surface configure serial {d} size {d}x{d}: acked, transparent buffer attached, committed", .{ serial, w, h });
            },
            op.layer_surface.ev_closed => {
                self.log("layer surface closed by the compositor", .{});
                self.unmapSurface();
                if (self.opts.mode != .overlay) self.end(1);
            },
            else => self.log("layer surface event {d}", .{opcode}),
        }
    }

    fn createBuffer(self: *Probe, w: u32, h: u32) !void {
        const stride = w * 4;
        const size: u32 = stride * h;
        const rc = linux.memfd_create(namespace, linux.MFD.CLOEXEC);
        if (sysErr(rc) != .SUCCESS) return error.MemfdCreate;
        const fd: posix.fd_t = @intCast(rc);
        if (sysErr(linux.ftruncate(fd, size)) != .SUCCESS) {
            closeFd(fd);
            return error.Ftruncate;
        }
        const pool = self.newObj(.pool);
        var m = Msg.init(self.shm, op.shm.req_create_pool);
        m.putU32(pool);
        m.putU32(size);
        self.send(&m, fd);
        self.buffer = self.newObj(.buffer);
        self.req(pool, op.pool.req_create_buffer, &.{ self.buffer, 0, w, h, stride, op.shm.format_argb8888 });
        self.destroy(pool, op.pool.req_destroy);
        self.buf_w = w;
        self.buf_h = h;
    }

    // --- pointer ---

    fn whose(self: *Probe, surface: u32) []const u8 {
        return if (surface != 0 and surface == self.surface) "ours" else "other";
    }

    fn onPointer(self: *Probe, opcode: u16, r: *Reader) error{Truncated}!void {
        switch (opcode) {
            op.pointer.ev_enter => {
                const serial = try r.getU32();
                const surface = try r.getU32();
                const x = try r.getU32();
                const y = try r.getU32();
                self.pointer_focus = surface;
                self.log("pointer enter serial {d} surface {d} ({s}) at {f},{f}", .{ serial, surface, self.whose(surface), fx(x), fx(y) });
            },
            op.pointer.ev_leave => {
                const serial = try r.getU32();
                const surface = try r.getU32();
                if (self.pointer_focus == surface) self.pointer_focus = 0;
                self.log("pointer leave serial {d} surface {d} ({s})", .{ serial, surface, self.whose(surface) });
            },
            op.pointer.ev_motion => {
                const t = try r.getU32();
                const x = try r.getU32();
                const y = try r.getU32();
                self.log("pointer motion t={d} {f},{f}", .{ t, fx(x), fx(y) });
            },
            op.pointer.ev_button => {
                const serial = try r.getU32();
                const t = try r.getU32();
                const button = try r.getU32();
                const state = try r.getU32();
                self.log("pointer button 0x{x} {s} serial {d} t={d}", .{ button, if (state == 1) "pressed" else "released", serial, t });
                if (self.opts.mode == .drop and button == btn_left and state == 1) self.onPress(serial);
            },
            op.pointer.ev_frame => self.log("pointer frame", .{}),
            else => self.log("pointer event {d}", .{opcode}),
        }
    }

    // --- drop mode: the drag source ---

    fn onPress(self: *Probe, serial: u32) void {
        if (self.drag_started) return;
        if (!self.mapped or self.pointer_focus == 0 or self.pointer_focus != self.surface) {
            self.log("press is not on our overlay; no drag", .{});
            return;
        }
        self.drag_started = true;
        self.source = self.newObj(.source);
        self.req(self.ddm, op.ddm.req_create_data_source, &.{self.source});
        var m = Msg.init(self.source, op.source.req_offer);
        m.putString(uri_mime);
        self.send(&m, null);
        self.req(self.source, op.source.req_set_actions, &.{dnd_move});
        self.req(self.device, op.device.req_start_drag, &.{ self.source, self.surface, 0, serial });
        const region = self.newObj(.region);
        self.req(self.compositor, op.compositor.req_create_region, &.{region});
        self.req(self.surface, op.surface.req_set_input_region, &.{region});
        self.req(self.surface, op.surface.req_commit, &.{});
        self.destroy(region, op.region.req_destroy);
        self.flush();
        self.log("start_drag with serial {d}: source offers {s}, actions move only; overlay input region now empty", .{ serial, uri_mime });
    }

    fn onSource(self: *Probe, opcode: u16, r: *Reader) error{Truncated}!void {
        var ab: [32]u8 = undefined;
        switch (opcode) {
            op.source.ev_target => self.log("source target {s}", .{(try r.getString()) orelse "(null: not accepted)"}),
            op.source.ev_send => {
                const mime = (try r.getString()) orelse "";
                const fd = self.wire.takeFd() orelse return self.fatal("send event without an fd", .{});
                defer closeFd(fd);
                if (!std.mem.eql(u8, mime, uri_mime)) {
                    self.log("source send {s}: not ours, nothing written", .{mime});
                    return;
                }
                const data = self.uri_buf[0..self.uri_len];
                var off: usize = 0;
                while (off < data.len) {
                    const rc = linux.write(fd, data[off..].ptr, data.len - off);
                    switch (sysErr(rc)) {
                        .SUCCESS => off += rc,
                        .INTR => continue,
                        else => break,
                    }
                }
                self.log("source send {s}: wrote {d}/{d} bytes: {s}", .{ mime, off, data.len, std.mem.trimRight(u8, data, "\r\n") });
            },
            op.source.ev_cancelled => {
                self.log("source cancelled", .{});
                self.end(0);
            },
            op.source.ev_dnd_drop_performed => self.log("source dnd_drop_performed", .{}),
            op.source.ev_dnd_finished => {
                self.log("source dnd_finished", .{});
                self.end(0);
            },
            op.source.ev_action => self.log("source action {s}", .{actionNames(&ab, try r.getU32())}),
            else => self.log("source event {d}", .{opcode}),
        }
    }

    fn staging(self: *Probe) []const u8 {
        return self.staging_buf[0..self.staging_len];
    }

    fn setupStaging(self: *Probe) !void {
        var rb: [std.fs.max_path_bytes]u8 = undefined;
        const root_copy = if (self.opts.cache_dir) |c| c else blk: {
            const c = try paths.cacheHome(self.opts.env, &rb);
            if (c.under_home) try mkdirOk(c.path);
            break :blk c.path;
        };
        // Every level is opened without following a symlink; the probe folder must be new and the
        // placeholder is created exclusively (gate P3 r4 G4-D3).
        const nf: posix.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
        var parent = try posix.open(root_copy, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
        defer posix.close(parent);
        for ([_][]const u8{ "ugreen-link", "drop" }) |c| {
            posix.mkdirat(parent, c, 0o700) catch |e| if (e != error.PathAlreadyExists) return e;
            const next = try posix.openat(parent, c, nf, 0);
            posix.close(parent);
            parent = next;
        }
        var nb: [32]u8 = undefined;
        const leaf = try std.fmt.bufPrint(&nb, "probe-{d}", .{linux.getpid()});
        try posix.mkdirat(parent, leaf, 0o700); // EEXIST: refused
        self.drop_fd = try posix.dup(parent);
        @memcpy(self.leaf_buf[0..leaf.len], leaf);
        self.leaf_len = leaf.len;
        self.staging_fd = try posix.openat(parent, leaf, nf, 0);
        // The real path (a symlinked ~/.cache resolved), so the location report compares like with
        // like (G4-D8).
        var lb: [64]u8 = undefined;
        const proc = try std.fmt.bufPrintZ(&lb, "/proc/self/fd/{d}", .{self.staging_fd});
        const rc = linux.readlink(proc.ptr, &self.staging_buf, self.staging_buf.len);
        if (sysErr(rc) != .SUCCESS or rc == self.staging_buf.len) return error.NameTooLong;
        self.staging_len = rc;
        const p = self.staging();
        const f = try posix.openat(self.staging_fd, placeholder_name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644);
        posix.close(f);
        self.placeholder_fd = try posix.openat(self.staging_fd, placeholder_name, .{ .PATH = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
        var pst: linux.Stat = undefined;
        if (sysErr(linux.fstat(self.placeholder_fd, &pst)) == .SUCCESS) self.placeholder_ino = .{ @intCast(pst.dev), @intCast(pst.ino) };
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const full = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ p, placeholder_name });
        const uri = try fileUri(&self.uri_buf, full);
        self.uri_buf[uri.len] = '\r';
        self.uri_buf[uri.len + 1] = '\n';
        self.uri_len = uri.len + 2;
        self.log("placeholder {s} ({s})", .{ full, uri });
    }

    fn reportPlaceholder(self: *Probe) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (!self.drag_started) self.log("no drag was started", .{});
        switch (placeholderLocation(self.placeholder_fd, self.staging(), &buf)) {
            .moved => |p| self.log("placeholder MOVED to {s}", .{p}),
            .copied_then_deleted => |p| self.log("placeholder COPIED-THEN-DELETED ({s})", .{p}),
            .not_moved => |p| self.log("placeholder NOT MOVED ({s})", .{p}),
            .unknown => self.log("placeholder location unknown (readlink failed)", .{}),
        }
    }

    fn cleanupStaging(self: *Probe) void {
        closeFd(self.placeholder_fd);
        self.placeholder_fd = -1;
        if (self.staging_fd < 0) return;
        // Only our own placeholder (same inode) and our own empty folder are removed (G4-D3).
        if (self.placeholder_ino) |ino| {
            var st: linux.Stat = undefined;
            if (sysErr(linux.fstatat(self.staging_fd, placeholder_name, &st, linux.AT.SYMLINK_NOFOLLOW)) == .SUCCESS and
                st.ino == ino[1] and st.dev == ino[0])
            {
                posix.unlinkat(self.staging_fd, placeholder_name, 0) catch {};
            }
        }
        closeFd(self.staging_fd);
        self.staging_fd = -1;
        posix.unlinkat(self.drop_fd, self.leaf_buf[0..self.leaf_len], posix.AT.REMOVEDIR) catch |e| self.log("staging folder {s} not removed ({s})", .{ self.staging(), @errorName(e) });
        closeFd(self.drop_fd);
        self.drop_fd = -1;
        self.staging_len = 0;
    }

    // --- strip / overlay: an incoming drag ---

    fn onDevice(self: *Probe, opcode: u16, r: *Reader) error{Truncated}!void {
        switch (opcode) {
            op.device.ev_data_offer => {
                const id = try r.getU32();
                if (id < wl.server_id_start or self.find(id) != null) {
                    self.dead = true;
                    return self.fatal("bad data_offer id {d}", .{id});
                }
                const slot = for (&self.objs) |*o| {
                    if (!o.live) break o;
                } else return self.fatal("too many Wayland objects", .{});
                slot.* = .{ .live = true, .id = id, .kind = .offer };
                self.log("data_offer {d}", .{id});
            },
            op.device.ev_enter => {
                const serial = try r.getU32();
                const surface = try r.getU32();
                const x = try r.getU32();
                const y = try r.getU32();
                const id = try r.getU32();
                try self.onDragEnter(serial, surface, fx(x), fx(y), id);
            },
            op.device.ev_leave => {
                self.log("drag leave", .{});
                if (self.offer != 0) self.destroyOffer();
            },
            op.device.ev_motion => {
                const t = try r.getU32();
                const x = try r.getU32();
                const y = try r.getU32();
                self.log("drag motion t={d} {f},{f}", .{ t, fx(x), fx(y) });
            },
            op.device.ev_drop => self.onDrop(),
            op.device.ev_selection => {
                const id = try r.getU32();
                self.log("selection offer {d} (ignored)", .{id});
                if (id != 0 and id != self.offer) if (self.find(id)) |o| {
                    self.req(id, op.offer.req_destroy, &.{});
                    self.freeObj(o);
                };
            },
            else => self.log("data device event {d}", .{opcode}),
        }
    }

    fn onOffer(self: *Probe, o: *Obj, opcode: u16, r: *Reader) error{Truncated}!void {
        var ab: [32]u8 = undefined;
        switch (opcode) {
            op.offer.ev_offer => {
                const mime = (try r.getString()) orelse "";
                if (o.mimes.items.len < 4096) {
                    if (o.mimes.items.len > 0) o.mimes.appendSlice(self.gpa, ", ") catch {};
                    o.mimes.appendSlice(self.gpa, mime) catch {};
                }
                if (std.mem.eql(u8, mime, uri_mime)) o.has_uri = true;
                self.log("offer {d} mime {s}", .{ o.id, mime });
            },
            op.offer.ev_source_actions => self.log("offer {d} source_actions {s}", .{ o.id, actionNames(&ab, try r.getU32()) }),
            op.offer.ev_action => {
                o.action = try r.getU32();
                self.log("offer {d} action {s}", .{ o.id, actionNames(&ab, o.action) });
            },
            else => self.log("offer event {d}", .{opcode}),
        }
    }

    fn onDragEnter(self: *Probe, serial: u32, surface: u32, x: Fixed, y: Fixed, id: u32) error{Truncated}!void {
        const o = self.find(id);
        self.log("drag enter serial {d} surface {d} ({s}) at {f},{f} offer {d} mimes [{s}]", .{ serial, surface, self.whose(surface), x, y, id, if (o) |ob| ob.mimes.items else "" });
        if (self.offer != 0 and self.offer != id) self.destroyOffer();
        const ob = o orelse {
            self.log("no data offer with this drag", .{});
            return;
        };
        self.offer = id;
        self.accepted = false;
        // drop mode: this is our own drag over our own overlay; never become its target.
        const own = self.opts.mode == .drop;
        if (!ob.has_uri or own) {
            var m = Msg.init(id, op.offer.req_accept);
            m.putU32(serial);
            m.putString(null);
            self.send(&m, null);
            self.log("{s}: not accepting", .{if (own) "drop mode (our own drag)" else "no text/uri-list offered"});
            return;
        }
        var m = Msg.init(id, op.offer.req_accept);
        m.putU32(serial);
        m.putString(uri_mime);
        self.send(&m, null);
        self.req(id, op.offer.req_set_actions, &.{ dnd_copy, dnd_copy });
        self.accepted = true;
        self.startRead(id);
        self.log("accepted {s} with action copy only; reading the list", .{uri_mime});
    }

    fn startRead(self: *Probe, id: u32) void {
        self.closeRead();
        var fds: [2]i32 = undefined;
        if (sysErr(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) {
            self.log("pipe2 failed; not reading the list", .{});
            return;
        }
        var m = Msg.init(id, op.offer.req_receive);
        m.putString(uri_mime);
        self.send(&m, fds[1]);
        self.read_fd = fds[0];
        self.read_started = self.clock();
        self.read_buf.clearRetainingCapacity();
    }

    fn closeRead(self: *Probe) void {
        closeFd(self.read_fd);
        self.read_fd = -1;
        self.read_buf.clearRetainingCapacity();
    }

    fn pumpRead(self: *Probe) void {
        while (self.read_fd >= 0) {
            var buf: [16 * 1024]u8 = undefined;
            const rc = linux.read(self.read_fd, &buf, buf.len);
            switch (sysErr(rc)) {
                .SUCCESS => {
                    if (rc == 0) return self.readDone();
                    const take = @min(rc, max_uri_list - self.read_buf.items.len);
                    self.read_buf.appendSlice(self.gpa, buf[0..take]) catch return self.readDone();
                    if (self.read_buf.items.len >= max_uri_list) {
                        self.log("uri list longer than {d} bytes; cut", .{max_uri_list});
                        return self.readDone();
                    }
                },
                .INTR => continue,
                .AGAIN => return,
                else => return self.readDone(),
            }
        }
    }

    fn readDone(self: *Probe) void {
        const text = self.read_buf.items;
        var n: usize = 0;
        var it = UriLines.init(text);
        while (it.next()) |_| n += 1;
        self.log("uri list: {d} entries, {d} bytes", .{ n, text.len });
        it = UriLines.init(text);
        var i: usize = 0;
        while (it.next()) |uri| : (i += 1) {
            if (i == max_logged_paths) {
                self.log("  ... and {d} more", .{n - max_logged_paths});
                break;
            }
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            if (decodeFileUri(&pb, uri)) |p| {
                self.log("  path {s}", .{p});
            } else {
                self.log("  not a local file: {s}", .{uri});
            }
        }
        self.closeRead();
    }

    fn onDrop(self: *Probe) void {
        self.log("drag drop", .{});
        if (self.offer == 0) return;
        const o = self.find(self.offer) orelse return;
        // Finish only a copy: a move would tell the source to delete its files (gate P3 r4 G4-D2).
        if (self.accepted and o.action == dnd_copy) {
            self.req(self.offer, op.offer.req_finish, &.{});
            var ab: [32]u8 = undefined;
            self.log("finish (action {s})", .{actionNames(&ab, o.action)});
        } else {
            var ab2: [32]u8 = undefined;
            self.log("not calling finish (accepted {}, action {s}; only a copy is finished)", .{ self.accepted, actionNames(&ab2, o.action) });
        }
        self.destroyOffer();
    }

    fn destroyOffer(self: *Probe) void {
        const o = self.find(self.offer) orelse {
            self.offer = 0;
            return;
        };
        self.req(self.offer, op.offer.req_destroy, &.{});
        self.freeObj(o);
        self.offer = 0;
        self.accepted = false;
    }
};

/// `overlay --on-capture --hover-guard`: the daemon's KWin hover guard (hoverguard.zig) driven by
/// the daemon's mouse state: engaged while it is pending/crossing/forwarding, disengaged
/// otherwise (and while the state is unknown). Logs the guard's lines (overlay, lock/unlock,
/// pointer enter/leave) with timestamps.
pub const GuardProbe = struct {
    out: *std.Io.Writer,
    opts: Options,
    guard: hoverguard.HoverGuard,
    clock: *const fn () u64 = monoMs,
    t0: u64 = 0,
    deadline: ?u64 = null,
    state_source: ?StateSource = null,
    last_poll: ?u64 = null,
    state_name: [32]u8 = undefined,
    state_len: ?usize = null,
    state_polled: bool = false,
    done: bool = false,
    exit_code: u8 = 0,

    pub fn init(gpa: Allocator, out: *std.Io.Writer, opts: Options) GuardProbe {
        return .{ .out = out, .opts = opts, .guard = hoverguard.HoverGuard.init(gpa, .{ .lock = opts.lock, .verbose = true }) };
    }

    /// Takes ownership of the connected socket `fd`. The probe must not move afterwards.
    pub fn start(self: *GuardProbe, fd: posix.fd_t) void {
        self.t0 = self.clock();
        if (self.opts.seconds) |s| self.deadline = self.t0 + @as(u64, s) * 1000;
        self.log("dragprobe overlay --hover-guard: the hover guard overlay{s} is mapped while the daemon's mouse state is pending/crossing/forwarding. Cross to the other PC and move over local panels, task bars and titlebars: no previews or highlights should appear. Note: this probe is a separate process, so the daemon's Release can happen while the probe still holds the lock (the cursor may then not reappear where the daemon puts it); the daemon's own guard drops the lock first. Ctrl+C ends.", .{if (self.opts.lock) " with a pointer lock" else " (no lock; add --lock)"});
        self.guard.log_ctx = self;
        self.guard.log_fn = guardLog;
        self.guard.connectFd(fd);
    }

    pub fn deinit(self: *GuardProbe) void {
        self.guard.deinit();
    }

    fn guardLog(ctx: ?*anyopaque, msg: []const u8) void {
        const self: *GuardProbe = @ptrCast(@alignCast(ctx.?));
        self.log("{s}", .{msg});
    }

    pub fn log(self: *GuardProbe, comptime fmt: []const u8, args: anytype) void {
        const ms = self.clock() -| self.t0;
        self.out.print("+{d}.{d:0>3} ", .{ ms / 1000, ms % 1000 }) catch {};
        self.out.print(fmt ++ "\n", args) catch {};
        self.out.flush() catch {};
    }

    pub fn pollFds(self: *GuardProbe, out: []posix.pollfd) usize {
        if (self.done) return 0;
        return self.guard.pollFds(out);
    }

    pub fn end(self: *GuardProbe, code: u8) void {
        if (self.done) return;
        self.done = true;
        self.exit_code = code;
        self.guard.disengage();
        self.log("end (exit {d}; overlays {d}, locked {d}, unlocked {d}, lock never granted {d})", .{ code, self.guard.counters.engaged, self.guard.counters.locked, self.guard.counters.unlocked, self.guard.counters.lock_refused });
    }

    /// Non-blocking: the deadline, the daemon's state, the guard's socket.
    pub fn pump(self: *GuardProbe) void {
        if (self.done) return;
        const now = self.clock();
        if (self.deadline) |d| if (now >= d) {
            self.log("time is up (--seconds {d})", .{self.opts.seconds.?});
            return self.end(0);
        };
        self.guard.dispatch();
        if (self.guard.state == .failed) return self.end(1);
        if (self.state_source) |src| if (self.last_poll == null or now -| self.last_poll.? >= state_poll_ms) {
            self.last_poll = now;
            self.onState(src.poll());
        };
        // Level-triggered: a state that turned active while the guard was busy is picked up later.
        const active = if (self.state_len) |n| stateActive(self.state_name[0..n]) else false;
        if (active and self.guard.state == .ready) self.guard.engage();
        if (!active and self.guard.engaged()) self.guard.disengage();
    }

    fn onState(self: *GuardProbe, st: ?[]const u8) void {
        const changed = if (!self.state_polled) true else if (st) |s|
            (self.state_len == null or !std.mem.eql(u8, s, self.state_name[0..self.state_len.?]))
        else
            self.state_len != null;
        self.state_polled = true;
        if (!changed) return;
        if (st) |s| {
            const n = @min(s.len, self.state_name.len);
            @memcpy(self.state_name[0..n], s[0..n]);
            self.state_len = n;
            self.log("daemon mouse state: {s}", .{s});
        } else {
            self.state_len = null;
            self.log("daemon mouse state: unknown (no daemon answer, or crossing unavailable)", .{});
        }
    }
};

/// The signals that end a probe cleanly.
pub fn probeSignals() linux.sigset_t {
    var set = linux.sigemptyset();
    linux.sigaddset(&set, linux.SIG.INT);
    linux.sigaddset(&set, linux.SIG.TERM);
    linux.sigaddset(&set, linux.SIG.HUP);
    return set;
}

/// A signalfd for `set`, or -1 (the signals then keep their default action).
fn signalFd(set: *const linux.sigset_t) posix.fd_t {
    const rc = linux.signalfd(-1, set, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);
    return if (sysErr(rc) == .SUCCESS) @intCast(rc) else -1;
}

fn mkdirOk(path: []const u8) !void {
    posix.mkdir(path, 0o700) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
}

/// Connects to the compositor ($WAYLAND_DISPLAY in $XDG_RUNTIME_DIR, or WAYLAND_SOCKET; from `e`).
fn connectWayland(e: Env) !posix.fd_t {
    if (e.wayland_socket) |s| return std.fmt.parseInt(i32, s, 10) catch error.BadWaylandSocket;
    var path_buf: [108]u8 = undefined;
    _ = try wl.socketPath(&path_buf, e.wayland_display, e.xdg_runtime_dir);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (sysErr(rc) != .SUCCESS) return error.Socket;
    const fd: posix.fd_t = @intCast(rc);
    var addr = linux.sockaddr.un{ .path = path_buf };
    while (true) switch (sysErr(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un)))) {
        .SUCCESS => return fd,
        .INTR => continue,
        else => {
            closeFd(fd);
            return error.NoCompositor;
        },
    };
}

/// `ugreen-link debug dragprobe ...`: 0 on a clean end, 1 on errors, 2 on usage errors. `env`:
/// the process environment (read once by main).
pub fn run(gpa: Allocator, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer, env: Env) error{WriteFailed}!u8 {
    const opts_in = parseArgs(args, err) catch |e| return switch (e) {
        error.Usage => 2,
        error.WriteFailed => error.WriteFailed,
    };
    var opts = opts_in;
    opts.env = env;
    if (opts.mode == .strip and !opts.edge_given) {
        var eb: [std.fs.max_path_bytes]u8 = undefined;
        if (ipc.socketPath(&eb, opts.socket, opts.env)) |path| {
            var q = DaemonState{ .path = path };
            if (q.edge()) |e| {
                opts.edge = e;
                try out.print("dragprobe: using the daemon's exit edge: {s}\n", .{@tagName(e)});
            } else try out.writeAll("dragprobe: no daemon answer; using the right edge (pass --edge)\n");
        } else |_| {}
    }
    const fd = connectWayland(opts.env) catch |e| {
        try err.print("dragprobe: cannot connect to the Wayland compositor ({s}; check WAYLAND_DISPLAY and XDG_RUNTIME_DIR)\n", .{@errorName(e)});
        return 1;
    };
    // Ctrl+C, SIGTERM and SIGHUP (terminal closed) end the probe cleanly through a signalfd. They
    // are blocked only once the signalfd exists: without it, their default action still ends the
    // probe (gate P3 r4 G4-D4).
    const set = probeSignals();
    const sfd = signalFd(&set);
    defer closeFd(sfd);
    var old: linux.sigset_t = undefined;
    if (sfd >= 0) _ = linux.sigprocmask(linux.SIG.BLOCK, &set, &old);
    defer if (sfd >= 0) {
        _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
    };

    if (opts.hover_guard) return runGuard(gpa, opts, fd, sfd, out, err);
    const p = gpa.create(Probe) catch {
        closeFd(fd);
        try err.writeAll("dragprobe: out of memory\n");
        return 1;
    };
    defer gpa.destroy(p);
    p.* = Probe.init(gpa, out, opts);
    defer p.deinit();
    var sock_buf: [std.fs.max_path_bytes]u8 = undefined;
    var ds: DaemonState = undefined;
    if (opts.on_capture) {
        ds = .{ .path = ipc.socketPath(&sock_buf, opts.socket, opts.env) catch {
            try err.writeAll("dragprobe: socket path too long\n");
            return 2;
        } };
        p.state_source = ds.source();
    }
    defer if (opts.on_capture) ds.close();
    p.start(fd);
    while (!p.done) {
        var fds: [4]posix.pollfd = undefined;
        var n = p.pollFds(fds[0..3]);
        if (sfd >= 0) {
            fds[n] = .{ .fd = sfd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
        }
        _ = linux.poll(&fds, n, @intCast(state_poll_ms));
        if (sfd >= 0 and fds[n - 1].revents != 0) {
            var si: linux.signalfd_siginfo = undefined;
            _ = linux.read(sfd, @ptrCast(&si), @sizeOf(linux.signalfd_siginfo));
            p.log("signal {d}: ending", .{si.signo});
            p.end(0);
            break;
        }
        p.pump();
    }
    if (p.exit_code != 0) try err.writeAll("dragprobe: ended with an error (see the log)\n");
    return p.exit_code;
}

fn runGuard(gpa: Allocator, opts: Options, fd: posix.fd_t, sfd: posix.fd_t, out: *std.Io.Writer, err: *std.Io.Writer) error{WriteFailed}!u8 {
    const p = gpa.create(GuardProbe) catch {
        closeFd(fd);
        try err.writeAll("dragprobe: out of memory\n");
        return 1;
    };
    defer gpa.destroy(p);
    p.* = GuardProbe.init(gpa, out, opts);
    defer p.deinit();
    var sock_buf: [std.fs.max_path_bytes]u8 = undefined;
    var ds = DaemonState{ .path = ipc.socketPath(&sock_buf, opts.socket, opts.env) catch {
        closeFd(fd);
        try err.writeAll("dragprobe: socket path too long\n");
        return 2;
    } };
    defer ds.close();
    p.state_source = ds.source();
    p.start(fd);
    while (!p.done) {
        var fds: [2]posix.pollfd = undefined;
        var n = p.pollFds(fds[0..1]);
        if (sfd >= 0) {
            fds[n] = .{ .fd = sfd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
        }
        _ = linux.poll(&fds, n, @intCast(state_poll_ms));
        if (sfd >= 0 and fds[n - 1].revents != 0) {
            var si: linux.signalfd_siginfo = undefined;
            _ = linux.read(sfd, @ptrCast(&si), @sizeOf(linux.signalfd_siginfo));
            p.log("signal {d}: ending", .{si.signo});
            p.end(0);
            break;
        }
        p.pump();
    }
    if (p.exit_code != 0) try err.writeAll("dragprobe: ended with an error (see the log)\n");
    return p.exit_code;
}

// ---------------------------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "analysis" {
    _ = &run;
    _ = &Probe.pump;
}

var test_now: u64 = 0;
fn testClock() u64 {
    return test_now;
}

/// One request the fake understands: name and argument signature (u = uint/object/new_id,
/// s = string, ? = nullable string, h = fd).
const ReqSig = struct { kind: Kind, opcode: u16, name: []const u8, sig: []const u8 };
const req_sigs = [_]ReqSig{
    .{ .kind = .registry, .opcode = 0, .name = "bind", .sig = "usuu" },
    .{ .kind = .compositor, .opcode = 0, .name = "create_surface", .sig = "u" },
    .{ .kind = .compositor, .opcode = 1, .name = "create_region", .sig = "u" },
    .{ .kind = .shm, .opcode = 0, .name = "create_pool", .sig = "uhu" },
    .{ .kind = .pool, .opcode = 0, .name = "create_buffer", .sig = "uuuuuu" },
    .{ .kind = .pool, .opcode = 1, .name = "destroy", .sig = "" },
    .{ .kind = .buffer, .opcode = 0, .name = "destroy", .sig = "" },
    .{ .kind = .surface, .opcode = 0, .name = "destroy", .sig = "" },
    .{ .kind = .surface, .opcode = 1, .name = "attach", .sig = "uuu" },
    .{ .kind = .surface, .opcode = 2, .name = "damage", .sig = "uuuu" },
    .{ .kind = .surface, .opcode = 5, .name = "set_input_region", .sig = "u" },
    .{ .kind = .surface, .opcode = 6, .name = "commit", .sig = "" },
    .{ .kind = .surface, .opcode = 9, .name = "damage_buffer", .sig = "uuuu" },
    .{ .kind = .region, .opcode = 0, .name = "destroy", .sig = "" },
    .{ .kind = .region, .opcode = 1, .name = "add", .sig = "uuuu" },
    .{ .kind = .layer_shell, .opcode = 0, .name = "get_layer_surface", .sig = "uuuus" },
    .{ .kind = .layer_surface, .opcode = 0, .name = "set_size", .sig = "uu" },
    .{ .kind = .layer_surface, .opcode = 1, .name = "set_anchor", .sig = "u" },
    .{ .kind = .layer_surface, .opcode = 2, .name = "set_exclusive_zone", .sig = "u" },
    .{ .kind = .layer_surface, .opcode = 4, .name = "set_keyboard_interactivity", .sig = "u" },
    .{ .kind = .layer_surface, .opcode = 6, .name = "ack_configure", .sig = "u" },
    .{ .kind = .layer_surface, .opcode = 7, .name = "destroy", .sig = "" },
    .{ .kind = .seat, .opcode = 0, .name = "get_pointer", .sig = "u" },
    .{ .kind = .ddm, .opcode = 0, .name = "create_data_source", .sig = "u" },
    .{ .kind = .ddm, .opcode = 1, .name = "get_data_device", .sig = "uu" },
    .{ .kind = .source, .opcode = 0, .name = "offer", .sig = "s" },
    .{ .kind = .source, .opcode = 1, .name = "destroy", .sig = "" },
    .{ .kind = .source, .opcode = 2, .name = "set_actions", .sig = "u" },
    .{ .kind = .device, .opcode = 0, .name = "start_drag", .sig = "uuuu" },
    .{ .kind = .offer, .opcode = 0, .name = "accept", .sig = "u?" },
    .{ .kind = .offer, .opcode = 1, .name = "receive", .sig = "sh" },
    .{ .kind = .offer, .opcode = 2, .name = "destroy", .sig = "" },
    .{ .kind = .offer, .opcode = 3, .name = "finish", .sig = "" },
    .{ .kind = .offer, .opcode = 4, .name = "set_actions", .sig = "uu" },
};

/// The compositor side of a socket pair for the probe: globals 1 wl_compositor v6, 2 wl_shm,
/// 3 zwlr_layer_shell_v1 v4 (if `layer_shell`), 4 wl_seat v7, 5 wl_data_device_manager v3 (if
/// `ddm`), 6 wl_output. Every request is appended to `trace` as "kind.name args\n" (fds as
/// "fd"). A layer surface gets configure(serial, set size or 1920x1080) on its first commit;
/// offers write `offer_content` into `receive` pipes and answer set_actions with action(pref).
const DragFake = struct {
    gpa: Allocator,
    wire: Wire = .{},
    layer_shell: bool = true,
    ddm: bool = true,
    objs: [max_objs]struct { live: bool = false, id: u32 = 0, kind: Kind = .registry } = @splat(.{}),
    trace: std.ArrayList(u8) = .empty,
    serial: u32 = 1000,
    next_server_id: u32 = wl.server_id_start,
    /// The surface with the layer role, its layer surface, and their state.
    surface: u32 = 0,
    layer_surface: u32 = 0,
    size: [2]u32 = .{ 0, 0 },
    configured: bool = false,
    device: u32 = 0,
    pointer: u32 = 0,
    source: u32 = 0,
    memfd_size: i64 = -1,
    offer_content: []const u8 = "",
    violation: ?[]const u8 = null,

    fn init(gpa: Allocator, sock: posix.fd_t) DragFake {
        return .{ .gpa = gpa, .wire = .{ .fd = sock } };
    }

    fn deinit(self: *DragFake) void {
        self.wire.close();
        self.trace.deinit(self.gpa);
    }

    fn violate(self: *DragFake, what: []const u8) error{ClientViolation} {
        self.violation = what;
        return error.ClientViolation;
    }

    fn kindOf(self: *DragFake, id: u32) ?Kind {
        if (id == 0) return null;
        for (&self.objs) |*o| if (o.live and o.id == id) return o.kind;
        return null;
    }

    fn add(self: *DragFake, id: u32, kind: Kind) !void {
        if (self.kindOf(id) != null) return self.violate("id in use");
        for (&self.objs) |*o| if (!o.live) {
            o.* = .{ .live = true, .id = id, .kind = kind };
            return;
        };
        return self.violate("too many objects");
    }

    fn remove(self: *DragFake, id: u32) void {
        for (&self.objs) |*o| if (o.live and o.id == id) {
            o.* = .{};
        };
    }

    fn emit(self: *DragFake, m: *Msg, fd: ?posix.fd_t) !void {
        try self.wire.queue(m.bytes() orelse return error.Io, fd);
    }

    fn ev(self: *DragFake, id: u32, opcode: u16, args: []const u32) !void {
        var m = Msg.init(id, opcode);
        for (args) |a| m.putU32(a);
        try self.emit(&m, null);
    }

    fn serve(self: *DragFake) !void {
        while (true) {
            switch (self.wire.recv(8192)) {
                .data => {},
                .again, .eof => break,
                .err, .fds => return error.Io,
            }
            var pos: usize = 0;
            while (true) {
                const h = (wl.peekHeader(self.wire.in_buf[pos..self.wire.in_len]) catch return self.violate("bad header")) orelse break;
                if (self.wire.in_len - pos < h.size) break;
                var r = Reader{ .data = self.wire.in_buf[pos + 8 .. pos + h.size] };
                pos += h.size;
                self.handle(h.id, h.opcode, &r) catch |e| switch (e) {
                    error.Truncated => return self.violate("truncated request"),
                    else => |x| return x,
                };
            }
            self.wire.consume(pos);
        }
        try self.wire.flush();
    }

    fn handle(self: *DragFake, id: u32, opcode: u16, r: *Reader) !void {
        if (id == wl.display_id) {
            const new_id = try r.getU32();
            if (opcode == op.display.req_sync) {
                try self.ev(new_id, op.callback.ev_done, &.{self.serial});
                try self.ev(wl.display_id, op.display.ev_delete_id, &.{new_id});
            } else {
                try self.add(new_id, .registry);
                const globals = [_]struct { []const u8, u32, bool }{
                    .{ "wl_compositor", 6, true }, .{ "wl_shm", 2, true },                     .{ "zwlr_layer_shell_v1", 4, self.layer_shell },
                    .{ "wl_seat", 7, true },       .{ "wl_data_device_manager", 3, self.ddm }, .{ "wl_output", 4, true },
                };
                for (globals, 1..) |g, name| if (g[2]) {
                    var m = Msg.init(new_id, op.registry.ev_global);
                    m.putU32(@intCast(name));
                    m.putString(g[0]);
                    m.putU32(g[1]);
                    try self.emit(&m, null);
                };
            }
            return;
        }
        const kind = self.kindOf(id) orelse return self.violate("request on an unknown object");
        const sig = for (req_sigs) |s| {
            if (s.kind == kind and s.opcode == opcode) break s;
        } else return self.violate("unknown request");
        var u: [6]u32 = undefined;
        var nu: usize = 0;
        var s: [2]?[]const u8 = .{ null, null };
        var ns: usize = 0;
        var fd: posix.fd_t = -1;
        defer closeFd(fd);
        try self.trace.print(self.gpa, "{s}.{s}", .{ @tagName(kind), sig.name });
        for (sig.sig) |c| switch (c) {
            'u' => {
                u[nu] = try r.getU32();
                try self.trace.print(self.gpa, " {d}", .{u[nu]});
                nu += 1;
            },
            's', '?' => {
                s[ns] = try r.getString();
                if (c == 's' and s[ns] == null) return self.violate("null string");
                try self.trace.print(self.gpa, " {s}", .{s[ns] orelse "null"});
                ns += 1;
            },
            else => {
                fd = self.wire.takeFd() orelse return self.violate("missing fd");
                try self.trace.appendSlice(self.gpa, " fd");
            },
        };
        try self.trace.append(self.gpa, '\n');
        if (std.mem.eql(u8, sig.name, "destroy")) {
            self.remove(id);
            if (id < wl.server_id_start) try self.ev(wl.display_id, op.display.ev_delete_id, &.{id});
            if (id == self.layer_surface) {
                self.layer_surface = 0;
                self.configured = false;
            }
            if (id == self.surface) self.surface = 0;
            return;
        }
        switch (kind) {
            .registry => {
                const k: Kind = switch (u[0]) {
                    1 => .compositor,
                    2 => .shm,
                    3 => .layer_shell,
                    4 => .seat,
                    5 => .ddm,
                    else => return self.violate("bind of an unknown global"),
                };
                try self.add(u[2], k);
                if (k == .seat) try self.ev(u[2], op.seat.ev_capabilities, &.{3});
            },
            .compositor => try self.add(u[0], if (opcode == 0) .surface else .region),
            .shm => {
                try self.add(u[0], .pool);
                var st: linux.Stat = undefined;
                if (sysErr(linux.fstat(fd, &st)) != .SUCCESS) return self.violate("bad pool fd");
                self.memfd_size = st.size;
                if (st.size < u[1]) return self.violate("pool larger than the fd");
            },
            .pool => try self.add(u[0], .buffer),
            .layer_shell => {
                if (self.kindOf(u[1]) != .surface) return self.violate("layer surface on a non-surface");
                try self.add(u[0], .layer_surface);
                self.layer_surface = u[0];
                self.surface = u[1];
                self.size = .{ 0, 0 };
                self.configured = false;
            },
            .layer_surface => if (opcode == op.layer_surface.req_set_size) {
                self.size = .{ u[0], u[1] };
            },
            .surface => if (opcode == op.surface.req_commit and id == self.surface and self.layer_surface != 0 and !self.configured) {
                self.configured = true;
                self.serial += 1;
                try self.ev(self.layer_surface, op.layer_surface.ev_configure, &.{ self.serial, if (self.size[0] == 0) 1920 else self.size[0], if (self.size[1] == 0) 1080 else self.size[1] });
            },
            .seat => {
                try self.add(u[0], .pointer);
                self.pointer = u[0];
            },
            .ddm => if (opcode == op.ddm.req_create_data_source) {
                try self.add(u[0], .source);
                self.source = u[0];
            } else {
                try self.add(u[0], .device);
                self.device = u[0];
            },
            .offer => if (opcode == op.offer.req_receive) {
                _ = linux.write(fd, self.offer_content.ptr, self.offer_content.len);
            } else if (opcode == op.offer.req_set_actions) {
                try self.ev(id, op.offer.ev_action, &.{u[1]});
            },
            else => {},
        }
    }

    fn pointerEnter(self: *DragFake, surface: u32) !void {
        self.serial += 1;
        try self.ev(self.pointer, op.pointer.ev_enter, &.{ self.serial, surface, 10 << 8, 20 << 8 });
        try self.ev(self.pointer, op.pointer.ev_frame, &.{});
    }

    fn button(self: *DragFake, serial: u32, b: u32, pressed: bool) !void {
        try self.ev(self.pointer, op.pointer.ev_button, &.{ serial, 77, b, @intFromBool(pressed) });
        try self.ev(self.pointer, op.pointer.ev_frame, &.{});
    }

    /// data_offer + offer(mime)... + source_actions + enter on the layer surface; the offer id.
    fn dragEnter(self: *DragFake, mimes: []const []const u8, src_actions: u32) !u32 {
        const id = self.next_server_id;
        self.next_server_id += 1;
        try self.add(id, .offer);
        try self.ev(self.device, op.device.ev_data_offer, &.{id});
        for (mimes) |mt| {
            var m = Msg.init(id, op.offer.ev_offer);
            m.putString(mt);
            try self.emit(&m, null);
        }
        try self.ev(id, op.offer.ev_source_actions, &.{src_actions});
        self.serial += 1;
        try self.ev(self.device, op.device.ev_enter, &.{ self.serial, self.surface, 5 << 8, 6 << 8, id });
        return id;
    }

    /// source.send(mime, write end); returns the read end.
    fn requestSend(self: *DragFake, mime: []const u8) !posix.fd_t {
        var fds: [2]i32 = undefined;
        if (sysErr(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
        var m = Msg.init(self.source, op.source.ev_send);
        m.putString(mime);
        try self.emit(&m, fds[1]);
        return fds[0];
    }

    fn traceHas(self: *DragFake, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.trace.items, needle) != null;
    }
};

const Harness = struct {
    fake: DragFake,
    probe: Probe,
    log: std.Io.Writer.Allocating,

    fn init(self: *Harness, opts: Options, layer_shell: bool, ddm: bool) !void {
        const sp = try wl.FakeCompositor.socketPair();
        test_now = 5000;
        self.log = std.Io.Writer.Allocating.init(testing.allocator);
        self.fake = DragFake.init(testing.allocator, sp[1]);
        self.fake.layer_shell = layer_shell;
        self.fake.ddm = ddm;
        self.probe = Probe.init(testing.allocator, &self.log.writer, opts);
        self.probe.clock = testClock;
        self.probe.start(sp[0]);
    }

    fn deinit(self: *Harness) void {
        self.probe.deinit();
        self.fake.deinit();
        self.log.deinit();
    }

    fn pump(self: *Harness) !void {
        for (0..20) |_| {
            try self.fake.serve();
            self.probe.pump();
        }
    }

    fn logged(self: *Harness, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.log.written(), needle) != null;
    }

    fn expectLogged(self: *Harness, needle: []const u8) !void {
        if (!self.logged(needle)) {
            std.debug.print("missing in the log: '{s}'\n--- log ---\n{s}\n", .{ needle, self.log.written() });
            return error.TestExpectedLogLine;
        }
    }

    fn expectTrace(self: *Harness, needle: []const u8) !void {
        if (!self.fake.traceHas(needle)) {
            std.debug.print("missing in the request trace: '{s}'\n--- trace ---\n{s}\n", .{ needle, self.fake.trace.items });
            return error.TestExpectedRequest;
        }
    }
};

test "strip: binds, maps a 1 px right-edge strip with a transparent shm buffer of the configured size" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .strip }, true, true);
    defer h.deinit();
    try h.pump();
    try testing.expect(!h.probe.done);
    try h.expectLogged("global zwlr_layer_shell_v1 v4");
    try h.expectLogged("global wl_data_device_manager v3");
    try h.expectTrace("registry.bind 1 wl_compositor 4 ");
    try h.expectTrace("registry.bind 3 zwlr_layer_shell_v1 4 ");
    try h.expectTrace("registry.bind 4 wl_seat 5 ");
    try h.expectTrace("registry.bind 5 wl_data_device_manager 3 ");
    try h.expectTrace("seat.get_pointer");
    try h.expectTrace("ddm.get_data_device");
    // namespace, null output, overlay layer; right|top|bottom, 1 x full height, zone 0, no keyboard.
    try h.expectTrace(" 0 3 ugreen-link-dragprobe\nlayer_surface.set_size 1 0\nlayer_surface.set_anchor 11\nlayer_surface.set_exclusive_zone 4294967295\nlayer_surface.set_keyboard_interactivity 0\nsurface.commit\n");
    try h.expectTrace("layer_surface.ack_configure 1001\n");
    try testing.expectEqual(@as(i64, 1 * 1080 * 4), h.fake.memfd_size);
    try h.expectTrace("pool.create_buffer ");
    try h.expectTrace(" 0 1 1080 4 0\npool.destroy\n");
    try h.expectTrace("surface.attach ");
    try h.expectTrace("surface.damage_buffer 0 0 1 1080\nsurface.commit\n");
    try testing.expect(h.probe.mapped);
    try h.expectLogged("size 1x1080: acked");
}

test "strip: a drag with text/uri-list is accepted with COPY only, the list read and decoded; drop finishes" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .strip, .edge = .left, .width = 3 }, true, true);
    defer h.deinit();
    try h.pump();
    try h.expectTrace("layer_surface.set_size 3 0\nlayer_surface.set_anchor 7\n");
    h.fake.offer_content = "# comment\r\nfile:///home/u/My%20File.txt\r\nfile://localhost/tmp/a%C3%A9\r\nhttps://x/y\r\n";
    const offer = try h.fake.dragEnter(&.{ "text/plain", uri_mime, "application/x-kde-cutselection" }, dnd_copy | dnd_move);
    try h.pump();
    try h.expectLogged("mimes [text/plain, text/uri-list, application/x-kde-cutselection]");
    try h.expectLogged("source_actions copy|move");
    var b: [128]u8 = undefined;
    try h.expectTrace(try std.fmt.bufPrint(&b, "offer.accept {d} text/uri-list\noffer.set_actions 1 1\noffer.receive text/uri-list fd\n", .{h.fake.serial}));
    try h.expectLogged("offer 4278190080 action copy");
    try h.expectLogged("uri list: 3 entries");
    try h.expectLogged("  path /home/u/My File.txt\n");
    try h.expectLogged("  path /tmp/a\xc3\xa9\n");
    try h.expectLogged("  not a local file: https://x/y\n");
    try testing.expect(!h.fake.traceHas("offer.set_actions 2") and !h.fake.traceHas("offer.set_actions 3"));
    try h.fake.ev(h.fake.device, op.device.ev_drop, &.{});
    try h.fake.ev(h.fake.device, op.device.ev_leave, &.{});
    try h.pump();
    try h.expectTrace("offer.finish\noffer.destroy\n");
    try h.expectLogged("finish (action copy)");
    try testing.expectEqual(@as(?Kind, null), h.fake.kindOf(offer));
    try testing.expect(!h.probe.done);
}

test "strip: top/bottom edges; a drag without text/uri-list is not accepted, not read, not finished" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .strip, .edge = .top, .width = 2 }, true, true);
    defer h.deinit();
    try h.pump();
    try h.expectTrace("layer_surface.set_size 0 2\nlayer_surface.set_anchor 13\n");
    try testing.expectEqual(@as(i64, 1920 * 2 * 4), h.fake.memfd_size);
    const plain = try h.fake.dragEnter(&.{"text/plain"}, dnd_copy);
    try h.pump();
    var b: [128]u8 = undefined;
    try h.expectTrace(try std.fmt.bufPrint(&b, "offer.accept {d} null\n", .{h.fake.serial}));
    try testing.expect(!h.fake.traceHas("offer.receive") and !h.fake.traceHas("offer.set_actions"));
    try h.expectLogged("no text/uri-list offered: not accepting");
    // Even with an action from the compositor, a drop that was not accepted is not finished.
    try h.fake.ev(plain, op.offer.ev_action, &.{dnd_copy});
    try h.fake.ev(h.fake.device, op.device.ev_drop, &.{});
    try h.pump();
    try testing.expect(!h.fake.traceHas("offer.finish"));
    try h.expectTrace("offer.destroy\n");
    try h.expectLogged("not calling finish");

    var h2: Harness = undefined;
    try h2.init(.{ .mode = .strip, .edge = .bottom }, true, true);
    defer h2.deinit();
    try h2.pump();
    try h2.expectTrace("layer_surface.set_size 0 1\nlayer_surface.set_anchor 14\n");
}

test "strip: at most 20 paths are logged; leave destroys the offer; a later drag is read again" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .strip }, true, true);
    defer h.deinit();
    try h.pump();
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    for (0..25) |i| try content.print(testing.allocator, "file:///f/{d}\n", .{i});
    h.fake.offer_content = content.items;
    _ = try h.fake.dragEnter(&.{uri_mime}, dnd_copy);
    try h.pump();
    try h.expectLogged("uri list: 25 entries");
    try h.expectLogged("  path /f/19\n");
    try testing.expect(!h.logged("  path /f/20\n"));
    try h.expectLogged("  ... and 5 more\n");
    try h.fake.ev(h.fake.device, op.device.ev_leave, &.{});
    try h.pump();
    try h.expectTrace("offer.destroy\n");
    try testing.expectEqual(@as(u32, 0), h.probe.offer);
    h.fake.offer_content = "file:///again\n";
    _ = try h.fake.dragEnter(&.{uri_mime}, dnd_copy);
    try h.pump();
    try h.expectLogged("  path /again\n");
}

test "missing layer shell or data device manager: a clear error, exit 1, nothing mapped" {
    inline for (.{ .{ false, true, "no zwlr_layer_shell_v1" }, .{ true, false, "no wl_data_device_manager" } }) |c| {
        var h: Harness = undefined;
        try h.init(.{ .mode = .strip }, c[0], c[1]);
        defer h.deinit();
        try h.pump();
        try testing.expect(h.probe.done);
        try testing.expectEqual(@as(u8, 1), h.probe.exit_code);
        try h.expectLogged("error: the compositor has " ++ c[2]);
        try testing.expect(!h.fake.traceHas("get_layer_surface") and !h.fake.traceHas("registry.bind"));
    }
}

const FakeState = struct {
    state: ?[]const u8 = null,
    polls: usize = 0,
    fn poll(ctx: *anyopaque) ?[]const u8 {
        const self: *FakeState = @ptrCast(@alignCast(ctx));
        self.polls += 1;
        return self.state;
    }
    fn source(self: *FakeState) StateSource {
        return .{ .ctx = self, .poll_fn = poll };
    }
};

test "overlay --on-capture: maps a full-output overlay on pending/crossing/forwarding, unmaps on armed/idle" {
    var fs = FakeState{ .state = "armed" };
    var h: Harness = undefined;
    try h.init(.{ .mode = .overlay, .on_capture = true }, true, true);
    defer h.deinit();
    h.probe.state_source = fs.source();
    try h.pump();
    try h.expectLogged("daemon mouse state: armed");
    try testing.expect(!h.fake.traceHas("get_layer_surface"));
    // Polled every 20 ms, not on every pump.
    const polls = fs.polls;
    fs.state = "pending";
    try h.pump();
    try testing.expectEqual(polls, fs.polls);
    test_now += state_poll_ms;
    try h.pump();
    try h.expectLogged("daemon mouse state: pending");
    try h.expectTrace("layer_surface.set_size 0 0\nlayer_surface.set_anchor 15\n");
    try testing.expect(h.probe.mapped);
    try testing.expectEqual(@as(i64, 1920 * 1080 * 4), h.fake.memfd_size);
    // An incoming drag is handled as in strip.
    h.fake.offer_content = "file:///x/y\n";
    _ = try h.fake.dragEnter(&.{uri_mime}, dnd_move | dnd_copy);
    try h.pump();
    try h.expectLogged("  path /x/y\n");
    try h.expectTrace("offer.set_actions 1 1\n");
    fs.state = "forwarding";
    test_now += state_poll_ms;
    try h.pump();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.fake.trace.items, "get_layer_surface"));
    fs.state = "armed";
    test_now += state_poll_ms;
    try h.pump();
    try h.expectTrace("layer_surface.destroy\nsurface.destroy\nbuffer.destroy\n");
    try testing.expect(!h.probe.mapped and h.probe.surface == 0);
    fs.state = "crossing";
    test_now += state_poll_ms;
    try h.pump();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, h.fake.trace.items, "get_layer_surface"));
    try testing.expect(h.probe.mapped);
    fs.state = "idle";
    test_now += state_poll_ms;
    try h.pump();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, h.fake.trace.items, "layer_surface.destroy"));
    fs.state = null;
    test_now += state_poll_ms;
    try h.pump();
    try h.expectLogged("daemon mouse state: unknown");
    try testing.expect(!h.probe.done);
    // G4-D1: mapped while forwarding, then the daemon disappears: unmapped at once.
    fs.state = "forwarding";
    test_now += state_poll_ms;
    try h.pump();
    try testing.expect(h.probe.mapped);
    fs.state = null;
    test_now += state_poll_ms;
    try h.pump();
    try testing.expect(!h.probe.mapped and h.probe.surface == 0);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, h.fake.trace.items, "layer_surface.destroy"));
}

test "overlay --after-ms: maps once the time has passed; --seconds ends cleanly" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .overlay, .after_ms = 300, .seconds = 2 }, true, true);
    defer h.deinit();
    try h.pump();
    test_now += 299;
    try h.pump();
    try testing.expect(!h.fake.traceHas("get_layer_surface"));
    test_now += 1;
    try h.pump();
    try h.expectLogged("+0.300 300 ms passed: mapping the overlay");
    try h.expectTrace("layer_surface.set_anchor 15\n");
    try testing.expect(h.probe.mapped);
    test_now += 1699;
    try h.pump();
    try testing.expect(!h.probe.done);
    test_now += 1;
    try h.pump();
    try testing.expect(h.probe.done);
    try testing.expectEqual(@as(u8, 0), h.probe.exit_code);
    try h.expectLogged("+2.000 time is up");
    try h.expectTrace("layer_surface.destroy\n");
}

fn readAllFd(fd: posix.fd_t, buf: []u8) ![]u8 {
    defer closeFd(fd);
    var n: usize = 0;
    while (true) {
        const rc = linux.read(fd, buf[n..].ptr, buf.len - n);
        if (sysErr(rc) != .SUCCESS) return error.Read;
        if (rc == 0) return buf[0..n];
        n += rc;
    }
}

const DropEnv = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    staging_buf: [std.fs.max_path_bytes]u8 = undefined,
    staging: []const u8 = "",

    fn init(self: *DropEnv) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}) };
        self.root = try self.tmp.dir.realpath(".", &self.root_buf);
        self.staging = try std.fmt.bufPrint(&self.staging_buf, "{s}/cache/ugreen-link/drop/probe-{d}", .{ self.root, linux.getpid() });
        try self.tmp.dir.makePath("cache");
    }
    fn cache(self: *DropEnv, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/cache", .{self.root});
    }
    fn stagingExists(self: *DropEnv) bool {
        std.fs.accessAbsolute(self.staging, .{}) catch return false;
        return true;
    }
};

test "drop: a press on the overlay starts a MOVE-only drag with its serial, then an empty input region; send serves the URI; a move is reported" {
    var env: DropEnv = undefined;
    try env.init();
    defer env.tmp.cleanup();
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var h: Harness = undefined;
    try h.init(.{ .mode = .drop, .seconds = 30, .cache_dir = try env.cache(&cb) }, true, true);
    defer h.deinit();
    try h.pump();
    try testing.expect(h.probe.mapped);
    try h.expectTrace("layer_surface.set_size 0 0\nlayer_surface.set_anchor 15\n");
    // The placeholder: empty, 0644, in the staging folder.
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const placeholder = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ env.staging, placeholder_name });
    const st = try std.fs.cwd().statFile(placeholder);
    try testing.expectEqual(@as(u64, 0), st.size);
    try testing.expectEqual(@as(std.fs.File.Mode, 0o644), st.mode & 0o777);

    // A press elsewhere (no pointer focus on the overlay) starts nothing.
    try h.fake.button(4000, btn_left, true);
    try h.pump();
    try h.expectLogged("press is not on our overlay");
    try testing.expect(!h.fake.traceHas("start_drag"));
    try h.fake.pointerEnter(h.fake.surface);
    try h.fake.button(4001, 0x111, true); // right button: nothing
    try h.fake.button(4242, btn_left, true);
    try h.fake.button(4243, btn_left, true); // only the first press drags
    try h.pump();
    try h.expectLogged("pointer button 0x110 pressed serial 4242");
    var tb: [512]u8 = undefined;
    const src = h.probe.source;
    const region = h.probe.next_id - 1;
    try h.expectTrace(try std.fmt.bufPrint(&tb, "ddm.create_data_source {d}\nsource.offer text/uri-list\nsource.set_actions 2\n" ++
        "device.start_drag {d} {d} 0 4242\ncompositor.create_region {d}\nsurface.set_input_region {d}\nsurface.commit\nregion.destroy\n", .{ src, src, h.fake.surface, region, region }));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.fake.trace.items, "start_drag"));
    try testing.expect(!h.fake.traceHas("region.add"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.fake.trace.items, "source.offer"));
    // Our own drag entering our own overlay is not accepted.
    _ = try h.fake.dragEnter(&.{uri_mime}, dnd_move);
    try h.pump();
    try h.expectTrace(try std.fmt.bufPrint(&tb, "offer.accept {d} null\n", .{h.fake.serial}));
    try testing.expect(!h.fake.traceHas("offer.receive") and !h.fake.traceHas("offer.set_actions"));
    try h.expectLogged("drop mode (our own drag): not accepting");
    try h.fake.ev(h.fake.device, op.device.ev_leave, &.{});

    // send: the percent-encoded URI of the placeholder.
    var ub: [std.fs.max_path_bytes * 3]u8 = undefined;
    const uri = try fileUri(&ub, placeholder);
    try testing.expect(std.mem.endsWith(u8, uri, "/ugreen-link%20probe.txt"));
    const rfd = try h.fake.requestSend(uri_mime);
    try h.pump();
    var rb: [8192]u8 = undefined;
    const got = try readAllFd(rfd, &rb);
    try testing.expectEqualStrings(uri, std.mem.trimRight(u8, got, "\r\n"));
    try testing.expect(std.mem.endsWith(u8, got, "\r\n"));
    const rfd2 = try h.fake.requestSend("text/plain");
    try h.pump();
    try testing.expectEqual(@as(usize, 0), (try readAllFd(rfd2, &rb)).len);

    // The "file manager" moves the placeholder into another folder.
    try env.tmp.dir.makePath("dest dir");
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dest = try std.fmt.bufPrint(&db, "{s}/dest dir/moved.txt", .{env.root});
    try std.fs.renameAbsolute(placeholder, dest);
    try h.fake.ev(h.fake.source, op.source.ev_target, &.{0});
    try h.fake.ev(h.fake.source, op.source.ev_action, &.{dnd_move});
    try h.fake.ev(h.fake.source, op.source.ev_dnd_drop_performed, &.{});
    try h.fake.ev(h.fake.source, op.source.ev_dnd_finished, &.{});
    try h.pump();
    try testing.expect(h.probe.done);
    try testing.expectEqual(@as(u8, 0), h.probe.exit_code);
    try h.expectLogged("source action move");
    try h.expectLogged("source dnd_drop_performed");
    try h.expectLogged("source dnd_finished");
    var lb: [std.fs.max_path_bytes + 64]u8 = undefined;
    try h.expectLogged(try std.fmt.bufPrint(&lb, "placeholder MOVED to {s}\n", .{dest}));
    try h.expectTrace("source.destroy\n");
    try h.expectTrace("layer_surface.destroy\nsurface.destroy\n");
    try testing.expect(!env.stagingExists());
    // The moved file is left alone.
    try std.fs.accessAbsolute(dest, .{});
}

test "drop: cancelled -> NOT MOVED and the staging folder is removed; a deleted placeholder -> COPIED-THEN-DELETED" {
    inline for (.{ false, true }) |delete| {
        var env: DropEnv = undefined;
        try env.init();
        defer env.tmp.cleanup();
        var cb: [std.fs.max_path_bytes]u8 = undefined;
        var h: Harness = undefined;
        try h.init(.{ .mode = .drop, .seconds = 30, .cache_dir = try env.cache(&cb) }, true, true);
        defer h.deinit();
        try h.pump();
        try h.fake.pointerEnter(h.fake.surface);
        try h.fake.button(77, btn_left, true);
        try h.pump();
        try h.expectTrace("start_drag");
        if (delete) {
            var dir = try std.fs.openDirAbsolute(env.staging, .{});
            defer dir.close();
            try dir.deleteFile(placeholder_name);
        }
        try h.fake.ev(h.fake.source, op.source.ev_cancelled, &.{});
        try h.pump();
        try testing.expect(h.probe.done);
        try testing.expectEqual(@as(u8, 0), h.probe.exit_code);
        try h.expectLogged("source cancelled");
        try h.expectLogged(if (delete) "placeholder COPIED-THEN-DELETED" else "placeholder NOT MOVED");
        try testing.expect(!env.stagingExists());
    }
}

test "drop: --seconds without a drag reports NOT MOVED and cleans up" {
    var env: DropEnv = undefined;
    try env.init();
    defer env.tmp.cleanup();
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var h: Harness = undefined;
    try h.init(.{ .mode = .drop, .seconds = 3, .cache_dir = try env.cache(&cb) }, true, true);
    defer h.deinit();
    try h.pump();
    try testing.expect(env.stagingExists());
    test_now += 3000;
    try h.pump();
    try testing.expect(h.probe.done);
    try h.expectLogged("no drag was started");
    try h.expectLogged("placeholder NOT MOVED");
    try testing.expect(!env.stagingExists());
}

test "fileUri / decodeFileUri: percent-encoding round trip; host part; other schemes" {
    var b: [256]u8 = undefined;
    var d: [256]u8 = undefined;
    const p = "/home/u/.cache/ugreen-link/drop/probe-1/ugreen-link probe.txt";
    const u = try fileUri(&b, p);
    try testing.expectEqualStrings("file:///home/u/.cache/ugreen-link/drop/probe-1/ugreen-link%20probe.txt", u);
    try testing.expectEqualStrings(p, decodeFileUri(&d, u).?);
    try testing.expectEqualStrings("file:///a%23b%25c%C3%A9%3F", try fileUri(&b, "/a#b%c\xc3\xa9?"));
    try testing.expectEqualStrings("/a#b%c\xc3\xa9?", decodeFileUri(&d, "file:///a%23b%25c%C3%A9%3F").?);
    try testing.expectEqualStrings("/x y", decodeFileUri(&d, "file://host/x%20y").?);
    try testing.expectEqualStrings("/x", decodeFileUri(&d, "file:/x").?);
    try testing.expectEqual(@as(?[]const u8, null), decodeFileUri(&d, "https://h/x"));
    try testing.expectEqual(@as(?[]const u8, null), decodeFileUri(&d, "file:///bad%2"));
    try testing.expectEqual(@as(?[]const u8, null), decodeFileUri(&d, "file:///bad%zz"));
    try testing.expectError(error.NoSpaceLeft, fileUri(b[0..10], p));
    var it = UriLines.init("#c\r\n\r\nfile:///a\r\n  file:///b \n");
    try testing.expectEqualStrings("file:///a", it.next().?);
    try testing.expectEqualStrings("file:///b", it.next().?);
    try testing.expectEqual(@as(?[]const u8, null), it.next());
}

test "parseArgs: modes, options, defaults and refusals" {
    var eb: [4096]u8 = undefined;
    var ew = std.Io.Writer.fixed(&eb);
    const s = try parseArgs(&.{ "strip", "--edge", "top", "--width", "4", "--seconds", "9" }, &ew);
    try testing.expectEqual(Mode.strip, s.mode);
    try testing.expectEqual(Edge.top, s.edge);
    try testing.expectEqual(@as(u32, 4), s.width);
    try testing.expectEqual(@as(?u32, 9), s.seconds);
    const d = try parseArgs(&.{"strip"}, &ew);
    try testing.expectEqual(Edge.right, d.edge);
    try testing.expectEqual(@as(u32, 1), d.width);
    try testing.expectEqual(@as(?u32, default_sender_seconds), d.seconds); // G4-D1: every mode ends on its own
    try testing.expectEqual(@as(?u32, default_drop_seconds), (try parseArgs(&.{"drop"}, &ew)).seconds);
    try testing.expectEqual(@as(?u32, 5), (try parseArgs(&.{ "drop", "--seconds", "5" }, &ew)).seconds);
    const o = try parseArgs(&.{ "overlay", "--on-capture", "--socket", "/x.sock" }, &ew);
    try testing.expect(o.on_capture);
    try testing.expectEqualStrings("/x.sock", o.socket.?);
    try testing.expectEqual(@as(?u32, 250), (try parseArgs(&.{ "overlay", "--after-ms", "250" }, &ew)).after_ms);
    const bad = [_][]const []const u8{
        &.{},                           &.{"nope"},                                         &.{ "strip", "--edge", "middle" },
        &.{ "strip", "--width", "0" },  &.{ "strip", "--width" },                           &.{ "strip", "--after-ms", "3" },
        &.{"overlay"},                  &.{ "overlay", "--on-capture", "--after-ms", "1" }, &.{ "overlay", "--after-ms", "1", "--socket", "/s" },
        &.{ "drop", "--edge", "left" }, &.{ "drop", "--seconds", "0" },                     &.{ "strip", "--on-capture" },
    };
    for (bad) |a| {
        ew.end = 0;
        try testing.expectError(error.Usage, parseArgs(a, &ew));
        try testing.expect(ew.end > 0);
    }
}

test "parseArgs: overlay --on-capture --hover-guard [--lock]; refusals" {
    var eb: [4096]u8 = undefined;
    var ew = std.Io.Writer.fixed(&eb);
    const g = try parseArgs(&.{ "overlay", "--on-capture", "--hover-guard", "--seconds", "7" }, &ew);
    try testing.expect(g.hover_guard and g.on_capture and !g.lock);
    try testing.expectEqual(@as(?u32, 7), g.seconds);
    const l = try parseArgs(&.{ "overlay", "--lock", "--hover-guard", "--on-capture", "--socket", "/s" }, &ew);
    try testing.expect(l.hover_guard and l.lock);
    try testing.expectEqualStrings("/s", l.socket.?);
    try testing.expect(!(try parseArgs(&.{ "overlay", "--on-capture" }, &ew)).hover_guard);
    const bad = [_][]const []const u8{
        &.{ "overlay", "--hover-guard", "--after-ms", "5" }, &.{ "overlay", "--on-capture", "--lock" },
        &.{ "strip", "--hover-guard" },                      &.{ "drop", "--lock" },
    };
    for (bad) |a| {
        ew.end = 0;
        try testing.expectError(error.Usage, parseArgs(a, &ew));
        try testing.expect(ew.end > 0);
    }
    try testing.expect(std.mem.indexOf(u8, usage, "--hover-guard [--lock]") != null);
}

test "overlay --hover-guard: engaged while the daemon's state is active, disengaged otherwise and when unknown; lock and pointer logged" {
    const sp = try wl.FakeCompositor.socketPair();
    var fake = hoverguard.TestCompositor.init(testing.allocator, sp[1]);
    defer fake.deinit();
    var log = std.Io.Writer.Allocating.init(testing.allocator);
    defer log.deinit();
    test_now = 1000;
    var fs = FakeState{ .state = "armed" };
    var p = GuardProbe.init(testing.allocator, &log.writer, .{ .mode = .overlay, .on_capture = true, .hover_guard = true, .lock = true, .seconds = 5 });
    defer p.deinit();
    p.clock = testClock;
    p.state_source = fs.source();
    p.start(sp[0]);
    const Pump = struct {
        fn run(f: *hoverguard.TestCompositor, gp: *GuardProbe) !void {
            for (0..10) |_| {
                try f.serve();
                gp.pump();
            }
        }
    };
    try Pump.run(&fake, &p);
    const L = struct {
        fn has(l: *std.Io.Writer.Allocating, needle: []const u8) bool {
            if (std.mem.indexOf(u8, l.written(), needle) != null) return true;
            std.debug.print("missing in the log: '{s}'\n--- log ---\n{s}\n", .{ needle, l.written() });
            return false;
        }
    };
    try testing.expect(L.has(&log, "Release can happen while the probe still holds the lock"));
    try testing.expect(L.has(&log, "hover guard: ready (layer shell v4, pointer constraints)"));
    try testing.expect(L.has(&log, "daemon mouse state: armed"));
    try testing.expect(!fake.traceHas("get_layer_surface"));
    fs.state = "pending";
    test_now += state_poll_ms;
    try Pump.run(&fake, &p);
    try testing.expect(p.guard.state == .mapped and p.guard.locked());
    try testing.expect(fake.traceHas("layer_surface.set_keyboard_interactivity 2\nsurface.commit\nconstraints.lock_pointer "));
    try testing.expect(L.has(&log, "hover guard: pointer locked"));
    try fake.pointerEnter(fake.surface);
    try fake.pointerLeave(fake.surface);
    fs.state = "forwarding";
    test_now += state_poll_ms;
    try Pump.run(&fake, &p);
    try testing.expect(L.has(&log, "hover guard: pointer enter overlay at 10.00,20.00"));
    try testing.expect(L.has(&log, "hover guard: pointer leave overlay"));
    try testing.expectEqual(@as(usize, 1), fake.traceCount("get_layer_surface"));
    fs.state = "armed";
    test_now += state_poll_ms;
    try Pump.run(&fake, &p);
    try testing.expect(fake.traceHas("locked_pointer.destroy\nlayer_surface.destroy\n"));
    try testing.expectEqual(hoverguard.State.ready, p.guard.state);
    fs.state = "crossing";
    test_now += state_poll_ms;
    try Pump.run(&fake, &p);
    try testing.expectEqual(hoverguard.State.mapped, p.guard.state);
    // The daemon disappears: the overlay goes at once.
    fs.state = null;
    test_now += state_poll_ms;
    try Pump.run(&fake, &p);
    try testing.expect(L.has(&log, "daemon mouse state: unknown"));
    try testing.expectEqual(hoverguard.State.ready, p.guard.state);
    try testing.expectEqual(@as(usize, 2), fake.traceCount("layer_surface.destroy"));
    try testing.expect(!p.done);
    test_now = 1000 + 5000;
    try Pump.run(&fake, &p);
    try testing.expect(p.done);
    try testing.expectEqual(@as(u8, 0), p.exit_code);
    try testing.expect(L.has(&log, "end (exit 0; overlays 2, locked 2, unlocked 0, lock never granted 0)"));
}

test "overlay --hover-guard: no layer shell ends with exit 1" {
    const sp = try wl.FakeCompositor.socketPair();
    var fake = hoverguard.TestCompositor.init(testing.allocator, sp[1]);
    defer fake.deinit();
    fake.layer_shell_version = 0;
    var log = std.Io.Writer.Allocating.init(testing.allocator);
    defer log.deinit();
    test_now = 1000;
    var p = GuardProbe.init(testing.allocator, &log.writer, .{ .mode = .overlay, .on_capture = true, .hover_guard = true, .seconds = 5 });
    defer p.deinit();
    p.clock = testClock;
    p.start(sp[0]);
    for (0..6) |_| {
        try fake.serve();
        p.pump();
    }
    try testing.expect(p.done);
    try testing.expectEqual(@as(u8, 1), p.exit_code);
    try testing.expect(std.mem.indexOf(u8, log.written(), "no zwlr_layer_shell_v1") != null);
}

test "replyState, stateActive, actionNames" {
    try testing.expectEqualStrings("pending", replyState("{\"id\":1,\"ok\":true,\"result\":{\"state\":\"pending\",\"reason\":\"none\"},\"socket_protocol\":1}").?);
    // HR-5: another control protocol, or none, is not understood.
    try testing.expectEqual(@as(?[]const u8, null), replyState("{\"id\":1,\"ok\":true,\"result\":{\"state\":\"pending\",\"reason\":\"none\"}}"));
    try testing.expectEqual(@as(?[]const u8, null), replyState("{\"id\":1,\"ok\":true,\"result\":{\"state\":\"pending\"},\"socket_protocol\":12}"));
    try testing.expectEqual(@as(?[]const u8, null), replyState("{\"id\":1,\"ok\":true,\"result\":{\"state\":\"pending\"},\"socket_protocol\":2}"));
    try testing.expectEqual(@as(?[]const u8, null), replyState("{\"id\":1,\"ok\":false,\"error\":{\"code\":\"refused\",\"state\":\"x\"}}"));
    try testing.expectEqual(@as(?[]const u8, null), replyState("{\"id\":1,\"ok\":true,\"result\":null}"));
    for ([_][]const u8{ "pending", "crossing", "forwarding" }) |s| try testing.expect(stateActive(s));
    for ([_][]const u8{ "armed", "idle", "off", "starting" }) |s| try testing.expect(!stateActive(s));
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("none", actionNames(&b, 0));
    try testing.expectEqualStrings("copy|move", actionNames(&b, 3));
    try testing.expectEqualStrings("move|ask", actionNames(&b, 6));
}

test "errors: protocol error, compositor gone and layer surface closed end with exit 1" {
    {
        var h: Harness = undefined;
        try h.init(.{ .mode = .strip }, true, true);
        defer h.deinit();
        try h.pump();
        var m = Msg.init(wl.display_id, op.display.ev_error);
        m.putU32(h.fake.surface);
        m.putU32(3);
        m.putString("bad things");
        try h.fake.emit(&m, null);
        try h.pump();
        try testing.expect(h.probe.done);
        try testing.expectEqual(@as(u8, 1), h.probe.exit_code);
        try h.expectLogged("error: protocol error on object");
        try h.expectLogged("(surface) code 3: bad things");
    }
    {
        var h: Harness = undefined;
        try h.init(.{ .mode = .strip }, true, true);
        defer h.deinit();
        try h.pump();
        h.fake.wire.close();
        h.probe.pump();
        try testing.expect(h.probe.done);
        try testing.expectEqual(@as(u8, 1), h.probe.exit_code);
        try h.expectLogged("the compositor closed the connection");
    }
    {
        var h: Harness = undefined;
        try h.init(.{ .mode = .strip }, true, true);
        defer h.deinit();
        try h.pump();
        try h.fake.ev(h.fake.layer_surface, op.layer_surface.ev_closed, &.{});
        try h.pump();
        try testing.expect(h.probe.done);
        try testing.expectEqual(@as(u8, 1), h.probe.exit_code);
        try h.expectLogged("layer surface closed by the compositor");
    }
}

test "run: usage errors exit 2 before connecting" {
    var ob: [64]u8 = undefined;
    var ow = std.Io.Writer.fixed(&ob);
    var eb: [4096]u8 = undefined;
    var ew = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(@as(u8, 2), try run(testing.allocator, &.{"bogus"}, &ow, &ew, .{}));
    try testing.expect(std.mem.indexOf(u8, ew.buffered(), "unknown mode 'bogus'") != null);
    try testing.expectEqual(@as(usize, 0), ow.end);
}

fn countFds() !usize {
    var dir = try std.fs.openDirAbsolute("/proc/self/fd", .{ .iterate = true });
    defer dir.close();
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next()) |_| n += 1;
    return n;
}

test "fds: no leaks across a strip drag (pipe, memfd) and a drop (O_PATH fd, send fds)" {
    const before = try countFds();
    {
        var h: Harness = undefined;
        try h.init(.{ .mode = .strip }, true, true);
        defer h.deinit();
        try h.pump();
        h.fake.offer_content = "file:///a\n";
        _ = try h.fake.dragEnter(&.{uri_mime}, dnd_copy);
        try h.pump();
        try h.expectLogged("  path /a\n");
        // A second drag while nothing was read yet replaces the first read.
        h.fake.offer_content = "";
        _ = try h.fake.dragEnter(&.{uri_mime}, dnd_copy);
        h.probe.pump();
        try h.pump();
    }
    {
        var env: DropEnv = undefined;
        try env.init();
        defer env.tmp.cleanup();
        var cb: [std.fs.max_path_bytes]u8 = undefined;
        var h: Harness = undefined;
        try h.init(.{ .mode = .drop, .cache_dir = try env.cache(&cb) }, true, true);
        defer h.deinit();
        try h.pump();
        try h.fake.pointerEnter(h.fake.surface);
        try h.fake.button(9, btn_left, true);
        try h.pump();
        closeFd(try h.fake.requestSend(uri_mime));
        try h.pump();
        try h.fake.ev(h.fake.source, op.source.ev_dnd_finished, &.{});
        try h.pump();
        try testing.expect(h.probe.done);
        try testing.expectEqual(@as(posix.fd_t, -1), h.probe.placeholder_fd);
    }
    try testing.expectEqual(before, try countFds());
}

/// Accept on the non-blocking socket of `ipc.listen`, waiting up to 5 s for the client (a plain
/// accept fails with WouldBlock when the server thread runs before the client connects).
fn acceptWait(fd: posix.fd_t) !posix.fd_t {
    var pfd = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&pfd, 5000) == 0) return error.Timeout;
    return posix.accept(fd, null, null, posix.SOCK.CLOEXEC);
}

test "DaemonState: sends {\"id\":1,\"cmd\":\"mouse\"} lines on the control socket and returns the state; no daemon -> null" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &rb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sb, "{s}/d/control.sock", .{root});
    var ds = DaemonState{ .path = sock };
    defer ds.close();
    try testing.expectEqual(@as(?[]const u8, null), ds.source().poll());

    const lfd = try ipc.listen(sock);
    defer posix.close(lfd);
    const Server = struct {
        fn serve(l: posix.fd_t, got: *[2][64]u8, lens: *[2]usize) void {
            const c = acceptWait(l) catch return;
            defer posix.close(c);
            var lr = ipc.LineReader{ .fd = c };
            const states = [_][]const u8{ "pending", "armed" };
            for (states, 0..) |s, i| {
                const line = (lr.next() catch return) orelse return;
                const n = @min(line.len, 64);
                @memcpy(got[i][0..n], line[0..n]);
                lens[i] = n;
                var ob: [128]u8 = undefined;
                const reply = std.fmt.bufPrint(&ob, "{{\"id\":1,\"ok\":true,\"result\":{{\"state\":\"{s}\",\"reason\":\"none\"}},\"socket_protocol\":1}}\n", .{s}) catch return;
                ipc.writeAll(c, reply) catch return;
            }
        }
    };
    var got: [2][64]u8 = undefined;
    var lens: [2]usize = .{ 0, 0 };
    const t = try std.Thread.spawn(.{}, Server.serve, .{ lfd, &got, &lens });
    try testing.expectEqualStrings("pending", ds.source().poll().?);
    try testing.expectEqualStrings("armed", ds.source().poll().?);
    t.join();
    for (0..2) |i| try testing.expectEqualStrings("{\"id\":1,\"cmd\":\"mouse\"}", got[i][0..lens[i]]);
    // The daemon went away: unknown, and the connection is dropped.
    try testing.expectEqual(@as(?[]const u8, null), ds.source().poll());
    try testing.expectEqual(@as(?posix.fd_t, null), ds.fd);
}

test "strip uses the daemon's exit edge unless --edge is given (fix round 3)" {
    var eb: [256]u8 = undefined;
    var ew = std.Io.Writer.fixed(&eb);
    const a = try parseArgs(&.{"strip"}, &ew);
    try testing.expect(!a.edge_given);
    const b = try parseArgs(&.{ "strip", "--edge", "left", "--socket", "/x" }, &ew);
    try testing.expect(b.edge_given);
    try testing.expectEqual(Edge.left, b.edge);
    try testing.expectEqual(Edge.left, replyEdge("{\"id\":1,\"ok\":true,\"result\":{\"state\":\"armed\",\"edge\":\"left\"},\"socket_protocol\":1}").?);
    try testing.expect(replyEdge("{\"id\":1,\"ok\":true,\"result\":{\"state\":\"armed\",\"edge\":\"left\"}}") == null);
    try testing.expect(replyEdge("{\"id\":1,\"ok\":false,\"edge\":\"left\"}") == null);
    try testing.expect(replyEdge("{\"id\":1,\"ok\":true,\"edge\":\"middle\"}") == null);
}

test "DaemonState (gate P3 r4 G4-D1): a daemon that never accepts or never answers costs at most the query budget per poll" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &rb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sb, "{s}/control.sock", .{root});
    // A listener with backlog 1 that never accepts.
    const lfd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(lfd);
    var addr = posix.sockaddr.un{ .family = posix.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..sock.len], sock);
    try posix.bind(lfd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
    try posix.listen(lfd, 1);
    var ds = DaemonState{ .path = sock };
    defer ds.close();
    // One poll on a connection nobody answers: about 100 ms, never more than 150.
    const t1 = monoMs();
    try testing.expectEqual(@as(?[]const u8, null), ds.source().poll());
    try testing.expect(monoMs() - t1 <= 150);
    const t0 = monoMs();
    for (0..30) |_| try testing.expectEqual(@as(?[]const u8, null), ds.source().poll());
    // 30 polls, each bounded (a blocking connect would hang here once the backlog is full).
    try testing.expect(monoMs() - t0 < 30 * 150);
    try testing.expect(ds.edge() == null);
}

test "strip (gate P3 r4 G4-D2): a drop the compositor calls a move is not finished" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .strip }, true, true);
    defer h.deinit();
    try h.pump();
    h.fake.offer_content = "file:///x/y\n";
    const offer = try h.fake.dragEnter(&.{uri_mime}, dnd_copy | dnd_move);
    try h.pump();
    try h.fake.ev(offer, op.offer.ev_action, &.{dnd_move});
    try h.pump();
    try h.fake.ev(h.fake.device, op.device.ev_drop, &.{});
    try h.pump();
    try testing.expect(!h.fake.traceHas("offer.finish"));
    try h.expectLogged("not calling finish (accepted true, action move");
    try h.expectTrace("offer.destroy\n");
}

test "drop (gate P3 r4 G4-D3, G4-D8): a symlinked level or an existing probe folder is refused; a symlinked cache root reports NOT MOVED" {
    var logb: [4096]u8 = undefined;
    var logw = std.Io.Writer.fixed(&logb);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &rb);
    try tmp.dir.makeDir("real");
    try tmp.dir.makeDir("victim");
    // ugreen-link -> ../victim: refused (no file appears in victim).
    try tmp.dir.makeDir("c1");
    try tmp.dir.symLink("../victim", "c1/ugreen-link", .{ .is_directory = true });
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var p = Probe.init(testing.allocator, &logw, .{ .mode = .drop, .cache_dir = try std.fmt.bufPrint(&cb, "{s}/c1", .{root}) });
    try testing.expectError(error.NotDir, p.setupStaging()); // O_DIRECTORY|O_NOFOLLOW on a symlink
    p.cleanupStaging();
    var vd = try tmp.dir.openDir("victim", .{ .iterate = true });
    defer vd.close();
    var it = vd.iterate();
    try testing.expect((try it.next()) == null);
    // An existing probe-<pid> folder: refused.
    var nb: [64]u8 = undefined;
    try tmp.dir.makePath(try std.fmt.bufPrint(&nb, "c2/ugreen-link/drop/probe-{d}", .{linux.getpid()}));
    var p2 = Probe.init(testing.allocator, &logw, .{ .mode = .drop, .cache_dir = try std.fmt.bufPrint(&cb, "{s}/c2", .{root}) });
    try testing.expectError(error.PathAlreadyExists, p2.setupStaging());
    p2.cleanupStaging();
    // A cache root reached through a symlink: the staging path is the real one, so an unmoved
    // placeholder is NOT MOVED; cleanup removes our folder.
    try tmp.dir.symLink("real", "link", .{ .is_directory = true });
    logw.end = 0;
    var p3 = Probe.init(testing.allocator, &logw, .{ .mode = .drop, .cache_dir = try std.fmt.bufPrint(&cb, "{s}/link", .{root}) });
    try p3.setupStaging();
    try testing.expect(std.mem.indexOf(u8, p3.staging(), "/real/") != null);
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(placeholderLocation(p3.placeholder_fd, p3.staging(), &lb) == .not_moved);
    // A file swapped in under the placeholder's name is not deleted.
    try tmp.dir.deleteFile(try std.fmt.bufPrint(&nb, "real/ugreen-link/drop/probe-{d}/" ++ placeholder_name, .{linux.getpid()}));
    try tmp.dir.writeFile(.{ .sub_path = try std.fmt.bufPrint(&nb, "real/ugreen-link/drop/probe-{d}/" ++ placeholder_name, .{linux.getpid()}), .data = "keep" });
    p3.cleanupStaging();
    try testing.expectEqualStrings("keep", try tmp.dir.readFile(try std.fmt.bufPrint(&nb, "real/ugreen-link/drop/probe-{d}/" ++ placeholder_name, .{linux.getpid()}), &lb));
}

test "signals (gate P3 r4 G4-D4): Ctrl+C, SIGTERM and SIGHUP end a probe" {
    const set = probeSignals();
    for ([_]u6{ linux.SIG.INT, linux.SIG.TERM, linux.SIG.HUP }) |s| try testing.expect(linux.sigismember(&set, s));
    try testing.expect(!linux.sigismember(&set, linux.SIG.QUIT));
}
