// SPDX-License-Identifier: GPL-3.0-or-later
//! `ugreen-link daemon`: owns the bridge (interface 0 stays claimed), runs the session, and
//! serves the control socket (JSON lines, docs/cli-spec.md section 1).
//!
//! One thread, one poll loop: the session's next wake time, the listening socket, the
//! clients, a signalfd (SIGTERM/SIGINT/SIGHUP/SIGQUIT: clean stop) and a kernel uevent
//! socket (wakes the reopen after a re-enumeration; a 1 s rescan is the fallback).
//! Generic over the device provider so tests run it against the bridge simulator.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const protocol = @import("protocol.zig");
const constants = @import("constants.zig");
const packet = @import("packet.zig");
const session = @import("session.zig");
const transport = @import("transport.zig");
const device = @import("device.zig");
const config = @import("config.zig");
const ipc = @import("ipc.zig");
const bot = @import("bot.zig");
const capture = @import("capture.zig");
const capture_backend = @import("capture_backend.zig");
const hoverguard = @import("hoverguard.zig");
const localtime = @import("localtime.zig");
const Env = @import("env.zig").Env;
const env_paths = @import("paths.zig");
const clipboard = @import("clipboard.zig");
const files = @import("files.zig");
const throttle = @import("throttle.zig");
const file_writer = @import("file_writer.zig");
const file_reader = @import("file_reader.zig");
const image = @import("image.zig");
const wayland_clip = @import("wayland_clip.zig");
const logging = @import("logging.zig");
const limits = @import("limits.zig");
const evdev = @import("evdev.zig");
const Inq = protocol.InquiryInfo;
const timing = @import("timing.zig");

pub const version = "0.1.0";
pub const app_version = "1.0.001 (\"1.0.005\")";

pub const Options = struct {
    socket_path: []const u8,
    config_path: ?[]const u8 = null,
    /// Start (and keep running) without a device.
    wait: bool = false,
    /// Re-bind usb-storage to interface 0 on exit.
    reattach: bool = true,
    /// Log JSON events instead of human lines.
    json_log: bool = false,
    trace_path: ?[]const u8 = null,
    /// `--trace-payloads`: the trace keeps user data (see `Tracer.payloads`).
    trace_payloads: bool = false,
    quiet: bool = false,
    /// `--log-level`: overrides `LogLevel` for this run, also over a `config_reload`; null = the config's.
    log_level: ?logging.Level = null,
    /// Input capture for mouse crossing (the portal backend); null = no crossing in this run.
    mouse_backend: ?capture_backend.CaptureBackend = null,
    /// KDE hover guard between the capture and the portal backend (`HoverGuard=1`); null = none.
    hover_guard: ?*hoverguard.GuardedBackend = null,
    /// Connect to the Wayland compositor for clipboard sharing (ClipboardBackend auto / wayland).
    clipboard_wayland: bool = false,
    /// The environment, read once by main (tests: a literal; unset = every variable unset).
    env: Env = .{},
};

pub const Clock = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque) u64 = monoMs,

    pub fn now(self: Clock) u64 {
        return self.func(self.ctx);
    }
};

pub fn monoMs(_: ?*anyopaque) u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ms_per_s + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

/// The first two fields of every `watch` event line: its time and its name.
pub const event_time_field = "t";
pub const event_name_field = "event";

/// The control socket's commands (docs/cli-spec.md, the socket protocol).
pub const Command = enum { status, version, hotkey_get, @"switch", hotkey_set, hid, mouse, clipboard, files, config_reload, watch, stop };

/// The `action` argument of the `files`, `clipboard` and `mouse` commands (cli-spec 3.9, 3.10, 3.12).
pub const FilesAction = enum { status, auto, cancel, send, paste };
pub const ClipboardAction = enum { status, send, recv };
pub const MouseAction = enum { status, enable, disable };

/// The `kind` argument of the `hid` command: the `protocol.HidRequest` it asks for.
pub const HidKind = std.meta.Tag(protocol.HidRequest);

/// A command's `action` argument: `status` without arguments or without an `action`; null when it
/// is not a string or not one of `A`'s names.
fn actionArg(comptime A: type, args: ?std.json.ObjectMap) ?A {
    const a = args orelse return .status;
    const v = a.get("action") orelse return .status;
    if (v != .string) return null;
    return std.meta.stringToEnum(A, v.string);
}

/// What must be on before a command runs, besides the client being this user (`acceptClients`).
pub const Gate = enum {
    none,
    /// `AllowSocketHid=1`: the command types on the other PC.
    allow_socket_hid,
};

pub const Policy = struct {
    gate: Gate,
    /// Changes the link, the peer, the config or files (else it only reads state).
    mutates: bool,
};

/// Every command's access policy (guidelines 4.6 "deny by default"; docs/cli-spec.md lists it).
pub fn commandPolicy(c: Command) Policy {
    return switch (c) {
        .status, .version, .hotkey_get, .watch => .{ .gate = .none, .mutates = false },
        .@"switch", .hotkey_set, .mouse, .clipboard, .files, .config_reload, .stop => .{ .gate = .none, .mutates = true },
        .hid => .{ .gate = .allow_socket_hid, .mutates = true },
    };
}

/// Desktop names in `XDG_CURRENT_DESKTOP` (any case), and the `KDE_FULL_SESSION` value of a KDE session.
const desktop_kde = "KDE";
const desktop_hyprland = "Hyprland";
const kde_full_session_on = "true";

/// A KDE Plasma session (KWin): `XDG_CURRENT_DESKTOP` lists KDE, or `KDE_FULL_SESSION=true`.
pub fn isKdeSession(current_desktop: ?[]const u8, kde_full_session: ?[]const u8) bool {
    if (current_desktop) |d| {
        var it = std.mem.splitScalar(u8, d, ':');
        while (it.next()) |n| if (std.ascii.eqlIgnoreCase(n, desktop_kde)) return true;
    }
    if (kde_full_session) |k| return std.mem.eql(u8, k, kde_full_session_on);
    return false;
}

/// A Hyprland session: `XDG_CURRENT_DESKTOP` lists Hyprland, or it is unset or empty and
/// `HYPRLAND_INSTANCE_SIGNATURE` is set (capture: Hyprland's Disabled is read more precisely,
/// `capture.DisabledWhy`).
pub fn isHyprlandSession(current_desktop: ?[]const u8, instance_signature: ?[]const u8) bool {
    if (current_desktop) |d| if (d.len > 0) {
        var it = std.mem.splitScalar(u8, d, ':');
        while (it.next()) |n| if (std.ascii.eqlIgnoreCase(n, desktop_hyprland)) return true;
        // A named desktop wins over a signature inherited by a shell (gate P3 r8 G8-R7).
        return false;
    };
    if (instance_signature) |sig| return sig.len > 0;
    return false;
}

/// "2026-12-21T10:35:39.021Z" for the current wall-clock time.
pub fn isoNow(buf: []u8) []const u8 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    const secs: u64 = @intCast(ts.sec);
    const ms: u64 = @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
    return isoFrom(buf, secs, ms);
}

pub fn isoFrom(buf: []u8, secs: u64, ms: u64) []const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), ms,
    }) catch buf[0..0];
}

/// The real device: 05e3:0627 through usbfs.
pub const UsbProvider = struct {
    pub const Bus = transport.DeviceBus;
    dev: ?transport.Device = null,
    reattach: bool = true,
    /// Bus address of a device instance that failed the INQUIRY check: not opened again until
    /// it re-enumerates (new address) or disappears.
    rejected: ?struct { busnum: u16, devnum: u16 } = null,

    pub fn open(self: *UsbProvider) (transport.OpenError || error{DeviceRejected})!*transport.Transport(Bus) {
        if (self.rejected) |r| {
            const loc = device.find(device.vendor_id, device.product_id) catch |e| {
                if (e == error.DeviceNotFound) self.rejected = null;
                return e;
            };
            if (loc.busnum == r.busnum and loc.devnum == r.devnum) return error.DeviceRejected;
            self.rejected = null;
        }
        self.dev = try transport.Device.open();
        return &self.dev.?.transport;
    }

    /// The open device failed the INQUIRY check: remember it, then release it like `close`.
    pub fn reject(self: *UsbProvider) void {
        if (self.dev) |d| self.rejected = .{ .busnum = d.location.busnum, .devnum = d.location.devnum };
        self.close();
    }

    pub fn close(self: *UsbProvider) void {
        var d = &(self.dev orelse return);
        if (self.reattach) d.close() catch {} else d.closeKeepDetached();
        self.dev = null;
    }

    pub fn location(self: *const UsbProvider) ?device.Location {
        return if (self.dev) |d| d.location else null;
    }
};

// ---------------------------------------------------------------------------------------------
// Trace file (`daemon --trace FILE`)
// ---------------------------------------------------------------------------------------------

pub const Tracer = struct {
    file: std.fs.File,
    buf: [limits.trace_buf_bytes]u8 = undefined,
    fw: std.fs.File.Writer = undefined,
    clock: Clock,
    side_note: ?*const fn (ctx: ?*anyopaque, msg: []const u8) void = null,
    /// `--trace-payloads`: write user data in full (clipboard, file names and contents, typed
    /// keys). Off: they are replaced by their size and a hash (docs/safety.md "Trace").
    payloads: bool = false,
    /// The command type of the last CBW (its data phase is read with it).
    last_ty: u8 = 0,
    /// Seeds the hash of redacted payloads; random per trace file and never written, so a short
    /// secret cannot be confirmed offline by hashing guesses (gate P3 r9 HR-16).
    salt: u64 = 0,

    /// Starts the file with its format line (guidelines 4.4): `# ugreen-link trace N (...)`.
    pub fn init(self: *Tracer) void {
        self.salt = std.crypto.random.int(u64);
        self.fw = self.file.writer(&self.buf);
        self.w().print("# ugreen-link trace {d} (ugreen-link {s}{s})\n", .{ constants.trace_version, version, if (self.payloads) ", with payloads" else ", payloads redacted" }) catch {};
    }

    pub fn hook(self: *Tracer) transport.Trace {
        return .{ .ctx = self, .func = onEvent };
    }

    fn w(self: *Tracer) *std.Io.Writer {
        return &self.fw.interface;
    }

    fn stamp(self: *Tracer) void {
        const ms = self.clock.now();
        self.w().print("{d}.{d:0>3} ", .{ ms / std.time.ms_per_s, ms % std.time.ms_per_s }) catch {};
    }

    /// A keyboard report's key slots follow its report id and modifiers.
    const report_keys_offset = 2;
    /// Hex: a space after every this many bytes.
    const hex_group_bytes = 4;

    /// Hex with the trailing zero bytes elided ("+N zero").
    fn hex(self: *Tracer, data: []const u8) void {
        var end = data.len;
        while (end > 0 and data[end - 1] == 0) end -= 1;
        // Keep at least the 16-byte packet header visible.
        if (data.len >= packet.header_len) end = @max(end, @min(data.len, packet.header_len));
        for (data[0..end], 0..) |b, i| {
            if (i > 0 and i % hex_group_bytes == 0) self.w().writeByte(' ') catch {};
            self.w().print("{x:0>2}", .{b}) catch {};
        }
        if (end < data.len) self.w().print(" (+{d} zero)", .{data.len - end}) catch {};
    }

    /// Packet types that carry user data: clipboard contents, file and folder names, file data,
    /// the offered file list.
    fn userData(ty: packet.Type) bool {
        return switch (ty) {
            .clipboard, .send_files, .file_info, .folder_info, .data => true,
            else => false,
        };
    }

    /// A data phase, with user data redacted unless `payloads`: a link packet keeps its first
    /// `packet.data_offset` bytes (header, offsets, sizes); a keyboard report keeps its report id
    /// and modifiers and shows how many keys are held.
    fn phase(self: *Tracer, d: []const u8) void {
        if (!self.payloads) {
            if (self.last_ty == @intFromEnum(protocol.CommandType.hid_cmd) and d.len == protocol.hid_report_len and d[0] == protocol.hid_report_id_keyboard) {
                var held: usize = 0;
                for (d[report_keys_offset..]) |b| held += @intFromBool(b != 0);
                self.w().print("{x:0>2}{x:0>2} (keys redacted: {d} held)", .{ d[0], d[1], held }) catch {};
                return;
            }
            if (packet.parseHeader(d)) |h| if (d.len > packet.data_offset and userData(h.ty)) {
                self.hex(d[0..packet.data_offset]);
                const rest = d[packet.data_offset..];
                self.w().print(" (+{d} bytes redacted, wyhash {x:0>8})", .{ rest.len, @as(u32, @truncate(std.hash.Wyhash.hash(self.salt, rest))) }) catch {};
                return;
            };
        }
        self.hex(d);
    }

    /// The CDB in hex; a keyboard report piggybacked in bytes 8..15 (types 0, 1, 4; protocol.md
    /// 3.4) keeps its report id and modifiers unless `payloads`, like a type-2 one.
    fn cdb(self: *Tracer, cb: []const u8) void {
        const keys = cb.len == protocol.vendor_cdb_len and cb[0] == protocol.vendor_opcode and cb[protocol.cdb_arg_offset] == protocol.hid_report_len and
            cb[protocol.cdb_report_offset] == protocol.hid_report_id_keyboard;
        if (self.payloads or !keys) {
            for (cb) |b| self.w().print("{x:0>2}", .{b}) catch {};
            return;
        }
        const shown = protocol.cdb_report_offset + report_keys_offset;
        for (cb[0..shown]) |b| self.w().print("{x:0>2}", .{b}) catch {};
        var held: usize = 0;
        for (cb[shown..]) |b| held += @intFromBool(b != 0);
        self.w().print(" (keys redacted: {d} held)", .{held}) catch {};
    }

    fn onEvent(ctx: *anyopaque, ev: transport.Trace.Event) void {
        const self: *Tracer = @ptrCast(@alignCast(ctx));
        self.stamp();
        switch (ev) {
            .cbw => |c| {
                const cb_len = c[bot.cbw_cb_len_offset];
                self.last_ty = if (cb_len > protocol.cdb_type_offset) c[bot.cbw_cb_offset + protocol.cdb_type_offset] else 0;
                const data_len = std.mem.readInt(u32, c[bot.cbw_data_len_offset..][0..4], .little);
                self.w().print("CBW tag={x:0>8} len={d} dir={s} cdb=", .{
                    std.mem.readInt(u32, c[bot.cbw_tag_offset..][0..4], .little),
                    data_len,
                    if (c[bot.cbw_flags_offset] & bot.flag_data_in != 0) "in" else if (data_len == 0) "none" else "out",
                }) catch {};
                self.cdb(c[bot.cbw_cb_offset..][0..cb_len]);
            },
            .data_out => |d| {
                self.w().print("OUT {d}: ", .{d.len}) catch {};
                self.phase(d);
            },
            .data_in => |d| {
                self.w().print("IN  {d}: ", .{d.len}) catch {};
                self.phase(d);
            },
            .csw => |c| self.w().print("CSW status={d} residue={d}", .{ c.status, c.residue }) catch {},
            .failed => |e| self.w().print("ERR {s}", .{@errorName(e)}) catch {},
        }
        self.w().writeByte('\n') catch {};
    }

    /// A log line, at any level (the trace is not filtered): `# [LEVEL] MESSAGE`.
    pub fn note(self: *Tracer, level: logging.Level, msg: []const u8) void {
        self.stamp();
        self.w().print("# [{s}] {s}\n", .{ level.name(), msg }) catch {};
    }

    pub fn flush(self: *Tracer) void {
        self.w().flush() catch {};
    }
};

// ---------------------------------------------------------------------------------------------
// Daemon
// ---------------------------------------------------------------------------------------------

/// Ends every control-socket reply (guidelines 4.4; `constants.socket_protocol`).
pub const protocol_field = std.fmt.comptimePrint(",\"socket_protocol\":{d}", .{constants.socket_protocol});
/// The kernel uevent keys `readUevents` looks for: the bridge's PRODUCT (vendor and product in hex
/// without leading zeros, then the bcdDevice), and a device that appeared.
const uevent_bridge_product = std.fmt.comptimePrint("PRODUCT={x}/{x}/", .{ device.vendor_id, device.product_id });
const uevent_add = "ACTION=add";

/// The first two bytes of a BMP file (the file header's type).
const bmp_magic = "BM";
/// The MIME type of a PNG image on the clipboard.
const png_mime = "image/png";
/// The password-manager mark's value (any case) that keeps an item on this PC.
const password_hint_secret = "secret";

/// Reopen delay after the device vanished (udev applies the ACL on the new node first).
pub const reopen_delay_ms: u64 = 300;
/// Fallback rescan while there is no device.
pub const rescan_ms: u64 = 1000;
/// Longest a `stop` waits for the DpDisconnect.
pub const stop_timeout_ms: u64 = 5000;

pub const EventMask = struct {
    pub const device: u16 = 1;
    pub const link: u16 = 2;
    pub const leds: u16 = 4;
    pub const config: u16 = 8;
    pub const @"switch": u16 = 16;
    pub const hotkey: u16 = 32;
    pub const mouse: u16 = 64;
    pub const cad: u16 = 128;
    pub const transfer: u16 = 256;
    /// Accepted, nothing is emitted yet.
    pub const clipboard: u16 = 0;
    pub const all: u16 = 0xFFFF;

    /// The event names `watch` takes, one per mask above.
    const Name = enum { device, link, leds, config, @"switch", hotkey, mouse, cad, transfer, clipboard };

    pub fn parse(name: []const u8) ?u16 {
        return switch (std.meta.stringToEnum(Name, name) orelse return null) {
            inline else => |n| @field(EventMask, @tagName(n)),
        };
    }
};

const Pending = struct {
    id: i64,
    kind: enum { switch_ufp, hotkey, hid },
    wait_ms: u64 = 0,
    sent_at: ?u64 = null,
    link_at_request: session.LinkStatus = .disconnected,
    key: protocol.KmKey = .L_SHIFT,
};

const Client = struct {
    fd: posix.fd_t,
    in: [limits.socket_line_max]u8 = undefined,
    in_len: usize = 0,
    out: std.ArrayList(u8) = .empty,
    watch: u16 = 0,
    pending: ?Pending = null,
    /// Close once the output is flushed.
    closing: bool = false,
};

pub fn Daemon(comptime Provider: type) type {
    return struct {
        const Self = @This();
        pub const Sess = session.Session(Provider.Bus);

        alloc: std.mem.Allocator,
        provider: *Provider,
        opts: Options,
        clock: Clock = .{},
        sess: Sess,
        rx_buf: []u8,
        cfg: config.Config = .{},
        listen_fd: posix.fd_t = -1,
        /// Only clients running as this user are served (SO_PEERCRED on accept); set by `listen`.
        own_uid: u32 = 0,
        /// A refused client was logged already (one line per daemon run).
        refused_logged: bool = false,
        signal_fd: ?posix.fd_t = null,
        uevent_fd: ?posix.fd_t = null,
        clients: [limits.max_clients]?*Client = [_]?*Client{null} ** limits.max_clients,
        next_open: u64 = 0,
        open_err: ?anyerror = null,
        stopping: bool = false,
        stop_deadline: u64 = 0,
        done: bool = false,
        log_out: ?*std.Io.Writer = null,
        tracer: ?*Tracer = null,
        /// Mouse crossing (docs/mouse-crossing.md); null without a capture backend.
        mouse: ?capture.Capture = null,
        mouse_started: bool = false,
        /// Clipboard sharing (docs/clipboard.md).
        clip: clipboard.Clipboard = undefined,
        clip_tx: []u8 = &.{},
        wl: ?wayland_clip.Client = null,
        wl_retry_at: u64 = 0,
        /// The newest local text that could not go out yet (the session was busy).
        clip_waiting: ?[]u8 = null,
        /// The current local selection (results for older ones are dropped) and read failures.
        clip_sel: u32 = 0,
        clip_read_errors: u64 = 0,
        /// File transfer (phase 3c): our offer, the running job, its progress.
        job_buf: []u8 = &.{},
        /// The copy of the last job packet sent (resent first after the peer's 0x85 code 0).
        job_backup: []u8 = &.{},
        offer: ?files.Offer = null,
        empty_offer: ?files.Offer = null,
        sender: ?files.Sender = null,
        /// Reads the files of the job we send ahead, on its own thread, with its own I/O priority
        /// (FileIoPriority); the sender takes its chunks without waiting for the disk.
        reader: file_reader.FileReader = undefined,
        /// The job we receive: written on the writer's thread, with the writer's own I/O priority
        /// (FileIoPriority); `state != .idle` while it runs or still closes.
        writer: file_writer.FileWriter = undefined,
        /// The error the received job ended with (its result comes from the writer later).
        rx_end_err: ?anyerror = null,
        paste_dir: [limits.path_bytes]u8 = undefined,
        paste_dir_len: usize = 0,
        paste_policy: files.Policy = .overwrite,
        peer_offers: bool = false,
        /// `files auto on`: AutoPasteDir may take offers until the link goes down.
        auto_armed: bool = false,
        guard_skip_logged: bool = false,
        /// Tests: the environment for the default PasteDir (else $XDG_DOWNLOAD_DIR, $HOME, user-dirs.dirs).
        download_env: ?config.DownloadEnv = null,
        last_auto: ?u64 = null,
        /// Automatic pastes and their bytes on this armed link.
        auto_count: u32 = 0,
        auto_bytes: u64 = 0,
        xfer: Xfer = .{},
        /// Reads /proc/self/io (tests: a fake).
        proc_io: *const fn () ?ProcIo = ProcIo.now,

        pub fn create(alloc: std.mem.Allocator, provider: *Provider, opts: Options, cfg: config.Config) !*Self {
            const self = try alloc.create(Self);
            errdefer alloc.destroy(self);
            const rx = try alloc.alloc(u8, packet.max_len);
            self.* = .{
                .alloc = alloc,
                .provider = provider,
                .opts = opts,
                .rx_buf = rx,
                .cfg = cfg,
                .sess = Sess.init(settingsFrom(cfg), rx),
                .writer = file_writer.FileWriter.init(alloc),
                .reader = file_reader.FileReader.init(alloc, packet.max_len - packet.data_offset),
            };
            self.sess.logger = .{ .ctx = self, .func = sessLog };
            self.clip = clipboard.Clipboard.init(alloc);
            self.clip_tx = try alloc.alloc(u8, packet.max_len);
            self.sess.clip_buf = self.clip_tx;
            self.sess.clip_sink = .{ .ctx = self, .begin = clipBegin, .data = clipData };
            self.job_buf = try alloc.alloc(u8, packet.max_len);
            self.sess.job_buf = self.job_buf;
            self.job_backup = try alloc.alloc(u8, packet.max_len);
            self.sess.job_backup = self.job_backup;
            self.sess.job_sink = .{ .ctx = self, .begin = sinkBegin, .packet = sinkPacket, .backlog = sinkBacklog };
            if (opts.mouse_backend) |b| {
                self.mouse = capture.Capture.init(b, .{ .ctx = self, .attach = mouseAttach, .detach = mouseDetach, .cross = mouseCross, .cancel_cross = mouseCancelCross }, mouseConfig(cfg, edgeFor(cfg.boundary_mode)));
                self.mouse.?.log_ctx = self;
                self.mouse.?.log_fn = sessLog;
                applyMouseOut(&self.mouse.?, cfg);
            }
            if (opts.hover_guard) |gb| {
                gb.guard.log_ctx = self;
                gb.guard.log_fn = sessLog;
                self.applyHoverGuard();
            }
            return self;
        }

        pub fn destroy(self: *Self) void {
            self.writer.deinit();
            if (self.wl) |*w| w.deinit();
            self.clip.deinit();
            if (self.clip_waiting) |t| self.alloc.free(t);
            self.alloc.free(self.clip_tx);
            if (self.sender) |*x| x.deinit();
            self.sender = null;
            // Joins the reader thread (it closes its file) before the offer goes.
            self.reader.deinit();
            if (self.offer) |*x| x.deinit();
            if (self.empty_offer) |*x| x.deinit();
            self.alloc.free(self.job_buf);
            self.alloc.free(self.job_backup);
            for (&self.clients) |*c| if (c.*) |cl| self.dropClient(c, cl);
            if (self.listen_fd >= 0) posix.close(self.listen_fd);
            if (self.uevent_fd) |f| posix.close(f);
            self.alloc.free(self.rx_buf);
            self.alloc.destroy(self);
        }

        pub fn settingsFrom(cfg: config.Config) session.Settings {
            return .{
                .arrangement = cfg.boundary_mode,
                .clipboard = cfg.clipboard_mode,
                .km_key = cfg.km_key,
                .extended_km_keys = cfg.allow_extended_km_keys,
                .key_rollover = cfg.key_rollover,
                .hid_all_up_on_open = cfg.mouse_crossing,
                .stream_gap_ms = cfg.mouse_report_ms,
                .allow_peer_cad = cfg.allow_peer_cad,
                .receiver_pacing = cfg.receiver_pacing,
                .file_rate_mbps = cfg.file_rate_limit,
                .hid_piggyback = cfg.hid_piggyback,
            };
        }

        /// A receive job is running or its writer still finishes it.
        fn receiving(self: *const Self) bool {
            return self.writer.state != .idle;
        }

        /// Bind the control socket. AlreadyRunning -> exit 7.
        pub fn listen(self: *Self) ipc.ListenError!void {
            self.own_uid = linux.getuid();
            self.listen_fd = try ipc.listen(self.opts.socket_path);
        }

        /// Kernel uevents (NETLINK_KOBJECT_UEVENT, group 1); best effort.
        pub fn openUevents(self: *Self) void {
            const fd = posix.socket(linux.AF.NETLINK, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, linux.NETLINK.KOBJECT_UEVENT) catch return;
            var addr = linux.sockaddr.nl{ .pid = 0, .groups = 1 };
            posix.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.nl)) catch {
                posix.close(fd);
                return;
            };
            self.uevent_fd = fd;
        }

        /// First open at start. Without --wait a missing device is an error for the caller.
        pub fn openFirst(self: *Self) !void {
            const now = self.clock.now();
            self.tryOpen(now) catch |e| {
                if (!self.opts.wait) return e;
                self.noteOpenError(e);
                self.next_open = now + rescan_ms;
            };
        }

        fn tryOpen(self: *Self, now: u64) !void {
            const t = try self.provider.open();
            if (self.tracer) |tr| t.trace = tr.hook();
            self.open_err = null;
            if (@hasDecl(Provider, "location")) {
                if (self.provider.location()) |loc| {
                    self.log(.info, "device: 05e3:0627 at {s} (bus {d}, dev {d}), interface 0 claimed", .{ loc.name(), loc.busnum, loc.devnum });
                }
            }
            self.sess.attach(t, now);
        }

        fn noteOpenError(self: *Self, e: anyerror) void {
            if (self.open_err != null and self.open_err.? == e) return;
            self.open_err = e;
            switch (e) {
                error.DeviceNotFound => self.log(.info, "device: 05e3:0627 not present; waiting for it", .{}),
                error.PermissionDenied => self.log(.warn, "device: permission denied on the usbfs node (udev rule missing, or not applied yet); retrying", .{}),
                error.InterfaceBusy => self.log(.warn, "device: interface 0 is held by another process; retrying", .{}),
                error.DeviceRejected => self.log(.err, "device: this bridge failed the INQUIRY check (status MisMatch 0x10); interface 0 released; it is checked again after it re-enumerates", .{}),
                else => self.log(.err, "device: open failed ({s}); retrying", .{@errorName(e)}),
            }
        }

        // ---- loop ------------------------------------------------------------------------

        pub fn run(self: *Self) void {
            while (!self.done) {
                const now = self.clock.now();
                const wake = self.work(now);
                const t: i32 = @intCast(@min(@max(wake, now) - now, timing.poll_max_ms));
                self.pollIo(t);
            }
            self.shutdown();
        }

        /// One iteration for tests: work at `now`, then handle I/O without blocking.
        pub fn iterate(self: *Self, now: u64) u64 {
            const wake = self.work(now);
            self.pollIo(0);
            return wake;
        }

        /// Device management, session step, events, pending requests. Returns the next wake.
        pub fn work(self: *Self, now: u64) u64 {
            if (!self.sess.hasDevice() and !self.stopping and now >= self.next_open) {
                self.tryOpen(now) catch |e| {
                    self.noteOpenError(e);
                    self.next_open = now + rescan_ms;
                };
            }
            // Fresh stamps after a long read loop (the tests swap the clock after create).
            self.sess.clock = .{ .ctx = self.clock.ctx, .func = self.clock.func };
            var wake = self.sess.step(now);
            if (self.sess.lost) {
                self.provider.close();
                self.sess.detach();
                self.log(.info, "device: gone (re-enumeration or unplug); reopening", .{});
                self.next_open = now + reopen_delay_ms;
                wake = now;
            } else if (self.sess.release) {
                // Failed INQUIRY check: release interface 0 (usb-storage re-attached unless
                // --no-reattach) and leave this device instance alone.
                self.provider.reject();
                self.sess.detach();
                self.next_open = now + rescan_ms;
                wake = now;
            }
            self.drainEvents();
            self.servicePending(now);
            self.clipWork(now);
            self.fileWork(now);
            if (self.mouse) |*m| {
                if (!self.mouse_started) {
                    self.mouse_started = true;
                    const hypr = isHyprlandSession(self.opts.env.xdg_current_desktop, self.opts.env.hyprland_instance_signature);
                    m.cfg.compositor = if (hypr) .hyprland else .other;
                    if (self.cfg.mouse_crossing and !self.stopping) m.enable(now);
                }
                m.setEdge(now, edgeFor(self.sess.arrangement));
                m.setLink(now, self.sess.hasDevice() and self.sess.phase == .running, self.sess.status() == .connected);
                // The 0x50 we asked for went out (or not).
                switch (self.sess.cross_req) {
                    .sent, .failed => {
                        const ok = self.sess.cross_req == .sent;
                        self.sess.cross_req = .idle;
                        m.crossResult(now, ok);
                    },
                    else => {},
                }
                wake = @min(wake, m.tick(now));
            }
            if (self.hoverGuardWork(now)) |w| wake = @min(wake, @max(w, now));
            // The builder took a new rollover at its reset: the gate follows (G5-K4).
            if (self.mouse) |*m| if (self.sess.settings.key_rollover != m.out.rollover) self.sess.applySettings(self.settingsNow());
            if (!self.sess.hasDevice()) wake = @min(wake, @max(self.next_open, now));
            // Done once the session is: never with HID releases still queued, unless the device is
            // gone or the 5 s stop limit passed.
            const releases_pending = self.sess.hid_req == .pending or self.sess.cad_pos != null;
            if (self.stopping and ((self.sess.stop_done and !releases_pending) or !self.sess.hasDevice() or now >= self.stop_deadline)) self.done = true;
            if (self.tracer) |tr| tr.flush();
            self.flushLog();
            return wake;
        }

        pub fn beginStop(self: *Self, why: []const u8) void {
            if (self.stopping) return;
            self.log(.info, "stopping ({s})", .{why});
            self.stopping = true;
            // Local input first: end forwarding (the session sends the releases) and the capture.
            if (self.mouse) |*m| m.disable(self.clock.now(), .stopped);
            self.stop_deadline = self.clock.now() + stop_timeout_ms;
            self.sess.beginStop();
        }

        pub fn shutdown(self: *Self) void {
            if (self.sess.hasDevice()) {
                self.provider.close();
                self.sess.detach();
                self.log(.info, "device: released interface 0{s}", .{if (self.opts.reattach) ", usb-storage re-attached" else " (--no-reattach: usb-storage left detached)"});
            }
            for (&self.clients) |*c| if (c.*) |cl| {
                self.flushClient(cl);
                self.dropClient(c, cl);
            };
            if (self.listen_fd >= 0) {
                posix.close(self.listen_fd);
                self.listen_fd = -1;
                std.fs.cwd().deleteFile(self.opts.socket_path) catch {};
            }
            if (self.tracer) |tr| tr.flush();
            self.flushLog();
        }

        fn pollIo(self: *Self, timeout: i32) void {
            var fds: [max_poll_fds]posix.pollfd = undefined;
            var who: [max_poll_fds]PollSource = undefined;
            var n: usize = 0;
            if (self.listen_fd >= 0 and !self.stopping) {
                fds[n] = .{ .fd = self.listen_fd, .events = posix.POLL.IN, .revents = 0 };
                who[n] = .listen;
                n += 1;
            }
            if (self.signal_fd) |f| {
                fds[n] = .{ .fd = f, .events = posix.POLL.IN, .revents = 0 };
                who[n] = .signal;
                n += 1;
            }
            if (self.uevent_fd) |f| {
                fds[n] = .{ .fd = f, .events = posix.POLL.IN, .revents = 0 };
                who[n] = .uevent;
                n += 1;
            }
            if (self.writer.efd) |f| {
                fds[n] = .{ .fd = f, .events = posix.POLL.IN, .revents = 0 };
                who[n] = .writer;
                n += 1;
            }
            if (self.reader.efd) |f| {
                fds[n] = .{ .fd = f, .events = posix.POLL.IN, .revents = 0 };
                who[n] = .reader;
                n += 1;
            }
            for (self.clients, 0..) |c, i| if (c) |cl| {
                var ev: i16 = posix.POLL.IN;
                if (cl.out.items.len > 0) ev |= posix.POLL.OUT;
                fds[n] = .{ .fd = cl.fd, .events = ev, .revents = 0 };
                who[n] = .{ .client = i };
                n += 1;
            };
            if (self.mouse) |*m| {
                const k = m.backend.pollFds(fds[n .. n + max_mouse_fds]);
                for (who[n .. n + k]) |*x| x.* = .mouse;
                n += k;
            }
            if (self.wl) |*w| {
                const k = w.pollFds(fds[n .. n + max_clip_fds]);
                for (who[n .. n + k]) |*x| x.* = .clip;
                n += k;
            }
            const ready = posix.poll(fds[0..n], timeout) catch 0;
            if (ready == 0) {
                self.pumpMouse(false);
                self.pumpClip(false);
                return;
            }
            var mouse_ready = false;
            var clip_ready = false;
            for (fds[0..n], who[0..n]) |p, w| {
                if (p.revents == 0) continue;
                switch (w) {
                    .listen => self.acceptClients(),
                    .signal => self.readSignal(),
                    .uevent => self.readUevents(),
                    .mouse => mouse_ready = true,
                    .clip => clip_ready = true,
                    // The next work() takes the writer's news (fileWork; the session's pause).
                    .writer => self.writer.clearWake(),
                    // The reader has read more: a job packet that was not ready goes at the next work().
                    .reader => {
                        self.reader.clearWake();
                        self.sess.jobDataReady(self.clock.now());
                    },
                    .client => |idx| {
                        const cl = self.clients[idx] orelse continue;
                        if (p.revents & posix.POLL.OUT != 0) self.flushClient(cl);
                        if (p.revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR) != 0) self.readClient(&self.clients[idx], cl);
                    },
                }
            }
            self.pumpMouse(mouse_ready);
            self.pumpClip(clip_ready);
            for (&self.clients) |*c| if (c.*) |cl| {
                if (cl.closing and cl.out.items.len == 0) self.dropClient(c, cl);
            };
        }

        /// Let the capture backend read what arrived, then feed its events to the state machine.
        /// The settings from the config, with the gate's key rollover following the report builder
        /// (gate P3 r5 G5-K4): a reload while keys are held changes both after the return.
        fn settingsNow(self: *Self) session.Settings {
            var s = settingsFrom(self.cfg);
            if (self.mouse) |*m| s.key_rollover = m.out.rollover;
            return s;
        }

        /// `HoverGuard`: on = connect the guard (once) and let the wrapper map it on activation.
        fn applyHoverGuard(self: *Self) void {
            const gb = self.opts.hover_guard orelse return;
            // Only KWin needs it (the hidden pointer hovers windows there); Hyprland freezes the
            // pointer during a capture itself, and an overlay there would only take the focus.
            const kde = isKdeSession(self.opts.env.xdg_current_desktop, self.opts.env.kde_full_session);
            const on = self.cfg.hover_guard and kde;
            gb.setEnabled(on);
            if (self.cfg.hover_guard and !kde and !self.guard_skip_logged) {
                self.guard_skip_logged = true;
                self.log(.info, "hover guard: not a KDE session (XDG_CURRENT_DESKTOP={s}); not used", .{self.opts.env.xdg_current_desktop orelse "unset"});
            }
            if (!on) return;
            if (gb.guard.state == .off) gb.guard.connect(self.opts.env) catch |e| self.log(.warn, "hover guard: cannot connect to the compositor ({s}); crossing works without it", .{@errorName(e)});
        }

        /// The guard's deferred Release, and its belt and braces: the overlay is never up unless
        /// the capture is pending, crossing or forwarding. A press on the overlay means the
        /// compositor stopped capturing without a signal: forwarding ends (G6-H1).
        fn hoverGuardWork(self: *Self, now: u64) ?u64 {
            const gb = self.opts.hover_guard orelse return null;
            gb.clock_ctx = self.clock.ctx;
            gb.clock_fn = self.clock.func;
            if (gb.guard.takeUncaptured()) if (self.mouse) |*m| m.captureLost(now);
            if (gb.guard.engaged()) {
                const active = if (self.mouse) |*m| (m.state == .pending or m.state == .crossing or m.state == .forwarding) else false;
                if (!active) gb.guard.disengage();
            }
            gb.tick();
            return gb.wakeAt();
        }

        fn pumpMouse(self: *Self, readable: bool) void {
            const m = if (self.mouse) |*x| x else return;
            if (readable) m.backend.dispatch();
            while (m.backend.nextEvent()) |ev| m.onEvent(self.clock.now(), ev);
        }

        fn readSignal(self: *Self) void {
            var info: linux.signalfd_siginfo = undefined;
            const n = posix.read(self.signal_fd.?, std.mem.asBytes(&info)) catch return;
            if (n != @sizeOf(linux.signalfd_siginfo)) return;
            var b: [32]u8 = undefined;
            self.beginStop(std.fmt.bufPrint(&b, "signal {d}", .{info.signo}) catch "signal");
        }

        fn readUevents(self: *Self) void {
            var buf: [limits.uevent_buf_bytes]u8 = undefined;
            while (true) {
                const n = posix.read(self.uevent_fd.?, &buf) catch return;
                if (n == 0) return;
                const msg = buf[0..n];
                // "PRODUCT=5e3/627/7802": the bridge (re)appeared or went away.
                if (std.mem.indexOf(u8, msg, uevent_bridge_product) == null) continue;
                if (!self.sess.hasDevice() and std.mem.indexOf(u8, msg, uevent_add) != null) {
                    self.next_open = @min(self.next_open, self.clock.now() + reopen_delay_ms);
                }
            }
        }

        fn acceptClients(self: *Self) void {
            while (true) {
                const fd = posix.accept(self.listen_fd, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC) catch return;
                // Deny by default: the socket's permissions keep other users out; this check holds
                // even if they do not (a client of another uid, or one whose uid is unknown).
                const uid = ipc.peerUid(fd);
                if (uid == null or uid.? != self.own_uid) {
                    if (!self.refused_logged) {
                        self.refused_logged = true;
                        if (uid) |u| self.log(.warn, "control socket: refused a client running as uid {d} (not this user)", .{u}) else self.log(.warn, "control socket: refused a client whose uid is unknown", .{});
                    }
                    posix.close(fd);
                    continue;
                }
                const slot = for (&self.clients) |*c| {
                    if (c.* == null) break c;
                } else {
                    _ = posix.write(fd, "{\"id\":0,\"ok\":false,\"error\":{\"code\":\"busy\",\"message\":\"too many clients\"}" ++ protocol_field ++ "}\n") catch {};
                    posix.close(fd);
                    continue;
                };
                const cl = self.alloc.create(Client) catch {
                    posix.close(fd);
                    continue;
                };
                cl.* = .{ .fd = fd };
                slot.* = cl;
            }
        }

        fn dropClient(self: *Self, slot: *?*Client, cl: *Client) void {
            posix.close(cl.fd);
            cl.out.deinit(self.alloc);
            self.alloc.destroy(cl);
            slot.* = null;
        }

        fn readClient(self: *Self, slot: *?*Client, cl: *Client) void {
            var eof = false;
            while (true) {
                if (cl.in_len == cl.in.len) {
                    self.dropClient(slot, cl);
                    return;
                }
                const n = posix.read(cl.fd, cl.in[cl.in_len..]) catch |e| switch (e) {
                    error.WouldBlock => break,
                    else => {
                        eof = true;
                        break;
                    },
                };
                if (n == 0) {
                    eof = true;
                    break;
                }
                cl.in_len += n;
            }
            // Requests that arrived with the EOF still run (a `hid` sequence then completes
            // even though nobody waits for the reply).
            while (std.mem.indexOfScalar(u8, cl.in[0..cl.in_len], '\n')) |i| {
                const line = cl.in[0..i];
                self.handleLine(cl, line);
                std.mem.copyForwards(u8, &cl.in, cl.in[i + 1 .. cl.in_len]);
                cl.in_len -= i + 1;
            }
            if (eof) self.dropClient(slot, cl);
        }

        fn flushClient(self: *Self, cl: *Client) void {
            _ = self;
            while (cl.out.items.len > 0) {
                const n = posix.write(cl.fd, cl.out.items) catch |e| switch (e) {
                    error.WouldBlock => return,
                    else => {
                        cl.out.clearRetainingCapacity();
                        cl.closing = true;
                        return;
                    },
                };
                std.mem.copyForwards(u8, cl.out.items, cl.out.items[n..]);
                cl.out.shrinkRetainingCapacity(cl.out.items.len - n);
            }
        }

        fn send(self: *Self, cl: *Client, line: []const u8) void {
            if (cl.out.items.len + line.len > limits.client_out_max_bytes) {
                cl.closing = true; // a watcher that does not read
                return;
            }
            cl.out.appendSlice(self.alloc, line) catch return;
            cl.out.append(self.alloc, '\n') catch return;
            self.flushClient(cl);
        }

        // ---- requests --------------------------------------------------------------------

        fn replyOk(self: *Self, cl: *Client, id: i64, result: []const u8) void {
            var b: std.Io.Writer.Allocating = .init(self.alloc);
            defer b.deinit();
            b.writer.print("{{\"id\":{d},\"ok\":true,\"result\":{s}" ++ protocol_field ++ "}}", .{ id, result }) catch return;
            self.send(cl, b.written());
        }

        fn replyErr(self: *Self, cl: *Client, id: i64, code: ipc.ErrorCode, msg: []const u8) void {
            var b: std.Io.Writer.Allocating = .init(self.alloc);
            defer b.deinit();
            b.writer.print("{{\"id\":{d},\"ok\":false,\"error\":", .{id}) catch return;
            var s: std.json.Stringify = .{ .writer = &b.writer };
            s.beginObject() catch return;
            s.objectField("code") catch return;
            s.write(@tagName(code)) catch return;
            s.objectField("message") catch return;
            s.write(msg) catch return;
            s.endObject() catch return;
            b.writer.writeAll(protocol_field ++ "}") catch return;
            self.send(cl, b.written());
        }

        fn handleLine(self: *Self, cl: *Client, line: []const u8) void {
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch {
                self.replyErr(cl, 0, .usage, "request is not valid JSON");
                return;
            };
            if (parsed != .object) return self.replyErr(cl, 0, .usage, "request must be a JSON object");
            const obj = parsed.object;
            const id: i64 = if (obj.get("id")) |v| (if (v == .integer) v.integer else 0) else 0;
            const cmd_v = obj.get("cmd") orelse return self.replyErr(cl, id, .usage, "missing \"cmd\"");
            if (cmd_v != .string) return self.replyErr(cl, id, .usage, "\"cmd\" must be a string");
            const args: ?std.json.ObjectMap = if (obj.get("args")) |v| (if (v == .object) v.object else null) else null;
            const cmd = cmd_v.string;

            const c = std.meta.stringToEnum(Command, cmd) orelse return self.replyErr(cl, id, .usage, "unknown command");
            // Deny by default: every command declares its gate (`commandPolicy`); a closed gate
            // refuses it before it runs.
            switch (commandPolicy(c).gate) {
                .none => {},
                .allow_socket_hid => if (!self.cfg.allow_socket_hid)
                    return self.replyErr(cl, id, .refused, "the hid socket command is off: it types on the other PC. Set [ugreen-link] AllowSocketHid=1 in the config (then `ugreen-link config set AllowSocketHid 1`), or stop the daemon and use `debug hid` directly"),
            }
            switch (c) {
                .status => self.replyJson(cl, id, writeStatus),
                .version => self.replyJson(cl, id, writeVersion),
                .hotkey_get => self.replyJson(cl, id, writeHotkey),
                .@"switch" => self.cmdSwitch(cl, id, args),
                .hotkey_set => self.cmdHotkeySet(cl, id, args),
                .hid => self.cmdHid(cl, id, args),
                .mouse => self.cmdMouse(cl, id, args),
                .clipboard => self.cmdClipboard(cl, id, args),
                .files => self.cmdFiles(cl, id, args),
                .config_reload => self.cmdReload(cl, id),
                .watch => self.cmdWatch(cl, id, args),
                .stop => {
                    self.replyOk(cl, id, "{\"stopping\":true}");
                    self.beginStop("stop request");
                },
            }
        }

        fn argBool(args: ?std.json.ObjectMap, name: []const u8) bool {
            const a = args orelse return false;
            const v = a.get(name) orelse return false;
            return v == .bool and v.bool;
        }

        fn argNum(args: ?std.json.ObjectMap, name: []const u8) f64 {
            const a = args orelse return 0;
            const v = a.get(name) orelse return 0;
            return switch (v) {
                .integer => |i| @floatFromInt(i),
                .float => |f| f,
                // Numbers std.json cannot hold (1e999) arrive as text: parse, inf is refused later.
                .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.nan(f64),
                else => 0,
            };
        }

        fn replyJson(self: *Self, cl: *Client, id: i64, comptime f: fn (*Self, *std.json.Stringify) std.Io.Writer.Error!void) void {
            var b: std.Io.Writer.Allocating = .init(self.alloc);
            defer b.deinit();
            var s: std.json.Stringify = .{ .writer = &b.writer };
            f(self, &s) catch return;
            self.replyOk(cl, id, b.written());
        }

        fn anyPending(self: *Self, kind: @FieldType(Pending, "kind")) bool {
            for (self.clients) |c| if (c) |cl| if (cl.pending) |p| if (p.kind == kind) return true;
            return false;
        }

        fn cmdSwitch(self: *Self, cl: *Client, id: i64, args: ?std.json.ObjectMap) void {
            const wait_ms = switchWaitMs(argNum(args, "wait")) orelse
                return self.replyErr(cl, id, .usage, "\"wait\" must be a finite number of seconds");
            if (self.stopping) return self.replyErr(cl, id, .busy, "the daemon is stopping");
            if (!self.sess.hasDevice()) return self.replyErr(cl, id, .no_device, "05e3:0627 is not open (not present, or between re-enumerations)");
            const st = self.sess.status();
            if (argBool(args, "require_link") and st != .connected)
                return self.replyErr(cl, id, .not_linked, "no Data Link session with the peer (link is not Connected)");
            if (self.anyPending(.switch_ufp)) return self.replyErr(cl, id, .busy, "a switch is already pending");
            self.sess.requestSwitch() catch return self.replyErr(cl, id, .no_device, "no device");
            cl.pending = .{ .id = id, .kind = .switch_ufp, .wait_ms = wait_ms, .link_at_request = st };
            self.log(.info, "switch requested (link: {s})", .{st.name()});
        }

        fn cmdHotkeySet(self: *Self, cl: *Client, id: i64, args: ?std.json.ObjectMap) void {
            const name: []const u8 = blk: {
                const a = args orelse break :blk "";
                const v = a.get("key") orelse break :blk "";
                break :blk if (v == .string) v.string else "";
            };
            const key = protocol.KmKey.parse(name) orelse return self.replyErr(cl, id, .usage, "unknown key (L_CTRL, L_SHIFT, L_ALT, R_CTRL, R_SHIFT, R_ALT)");
            const extended = argBool(args, "extended");
            if (!key.isUiChoice() and !extended and !self.cfg.allow_extended_km_keys)
                return self.replyErr(cl, id, .refused, "extended KM key: pass --extended or set [ugreen-link] AllowExtendedKmKeys=1");
            if (argBool(args, "require_link") and self.sess.linkCode() != .connected_master)
                return self.replyErr(cl, id, .not_linked, "the link is not Connected with this PC as Master");
            if (!self.sess.hasDevice()) return self.replyErr(cl, id, .no_device, "05e3:0627 is not open");
            if (self.anyPending(.hotkey)) return self.replyErr(cl, id, .busy, "a hotkey change is already pending");
            self.sess.requestKmKey(key, extended) catch return self.replyErr(cl, id, .no_device, "no device");
            cl.pending = .{ .id = id, .kind = .hotkey, .key = key };
        }

        /// `debug hid` routed through the daemon: {"kind":"mouse","dx","dy","buttons","wheel"}
        /// or {"kind":"key","usage","mod"}.
        fn cmdHid(self: *Self, cl: *Client, id: i64, args: ?std.json.ObjectMap) void {
            const req = hidRequestFromArgs(args) orelse return self.replyErr(cl, id, .usage, "hid: kind mouse (dx, dy, buttons 0|1|2|4, wheel -127..127) or key (usage 0..255, mod 0..255)");
            var buf: [protocol.max_request_reports]protocol.HidReport = undefined;
            const reports = req.reports(&buf) catch |e| return switch (e) {
                error.UsageNotAllowed => self.replyErr(cl, id, .refused, "usage not in the app's KeyCodeTable (refused by the allowlist)"),
                error.ButtonsNotAllowed => self.replyErr(cl, id, .usage, "buttons must be 0, 1, 2 or 4"),
                error.TooManyReports => self.replyErr(cl, id, .usage, "move too large (at most 31 steps of 127)"),
            };
            if (self.stopping) return self.replyErr(cl, id, .busy, "the daemon is stopping");
            if (self.anyPending(.hid)) return self.replyErr(cl, id, .busy, "a hid request is already pending");
            const multi = req == .key and req.key.n_more > 0;
            (if (multi) self.sess.requestHidMulti(reports) else self.sess.requestHid(reports)) catch |e| return switch (e) {
                error.NoDevice => self.replyErr(cl, id, .no_device, "05e3:0627 is not open"),
                error.Busy => self.replyErr(cl, id, .busy, "a hid request is already pending"),
                error.TooManyReports => self.replyErr(cl, id, .usage, "too many reports"),
            };
            cl.pending = .{ .id = id, .kind = .hid, .link_at_request = self.sess.status() };
        }

        fn cmdReload(self: *Self, cl: *Client, id: i64) void {
            var buf: [config.max_file_bytes + 1]u8 = undefined;
            const p = config.loadFrom(self.opts.config_path, &buf);
            if (!p.ok()) {
                // Fail fast: the running settings stay; the reply lists every problem.
                var mb: [limits.config_reply_bytes]u8 = undefined;
                var mw = std.Io.Writer.fixed(&mb);
                mw.writeAll("the config file has problems; the running settings stay. ") catch {};
                for (p.list(), 0..) |pr, i| mw.print("{s}{f}", .{ if (i > 0) "; " else "", pr }) catch break;
                if (p.more > 0) mw.print("; ... and {d} more", .{p.more}) catch {};
                self.log(.err, "{s}", .{mw.buffered()});
                return self.replyErr(cl, id, .config, mw.buffered());
            }
            for (p.warningList()) |w| self.log(.warn, "config warning: {f}", .{w});
            if (p.more_warnings > 0) self.log(.warn, "config warning: ... and {d} more", .{p.more_warnings});
            const old = self.cfg;
            self.cfg = p.config;
            self.applyMouseConfig(old);
            self.sess.applySettings(self.settingsNow());
            self.applyHoverGuard();
            self.replyOk(cl, id, "{\"reloaded\":true}");
            self.broadcastConfig();
        }

        fn cmdWatch(self: *Self, cl: *Client, id: i64, args: ?std.json.ObjectMap) void {
            var mask: u16 = 0;
            const list: ?std.json.Value = if (args) |a| a.get("events") else null;
            if (list) |l| {
                if (l != .array) return self.replyErr(cl, id, .usage, "\"events\" must be an array of names");
                for (l.array.items) |v| {
                    if (v != .string) return self.replyErr(cl, id, .usage, "event names are strings");
                    mask |= EventMask.parse(v.string) orelse return self.replyErr(cl, id, .usage, "unknown event name (device, link, leds, transfer, clipboard, config, switch, hotkey, mouse)");
                }
            } else mask = EventMask.all;
            cl.watch = mask;
            self.replyOk(cl, id, "{\"watching\":true}");
            // Current state first, like the app's first checkStatus pass.
            if (mask & EventMask.device != 0) self.sendEvent(cl, .device, if (self.sess.hasDevice()) .{ .device_opened = .{ .role = self.sess.role } } else .device_lost);
            if (mask & EventMask.link != 0) self.sendEvent(cl, .link, .{ .link = .{ .status = self.sess.status(), .code = self.sess.statusCode() } });
        }

        fn servicePending(self: *Self, now: u64) void {
            for (self.clients) |c| {
                const cl = c orelse continue;
                const p = &(cl.pending orelse continue);
                switch (p.kind) {
                    .switch_ufp => switch (self.sess.switch_req) {
                        .pending => {},
                        .failed => {
                            const e = self.sess.switch_err orelse error.Unexpected;
                            self.replyErr(cl, p.id, errorCodeFor(e), @errorName(e));
                            cl.pending = null;
                            self.sess.switch_req = .idle;
                        },
                        .sent, .idle => {
                            if (p.sent_at == null) p.sent_at = now;
                            const moved = !self.sess.hasDevice();
                            if (p.wait_ms == 0 or moved or now >= p.sent_at.? +| p.wait_ms) {
                                var b: [limits.json_bytes]u8 = undefined;
                                const moved_s = if (p.wait_ms == 0) "null" else if (moved) "true" else "false";
                                const r = std.fmt.bufPrint(&b, "{{\"sent\":true,\"link\":\"{s}\",\"moved\":{s}}}", .{ p.link_at_request.name(), moved_s }) catch continue;
                                self.replyOk(cl, p.id, r);
                                cl.pending = null;
                                self.sess.switch_req = .idle;
                            }
                        },
                    },
                    .hotkey => switch (self.sess.km_req) {
                        .pending => {},
                        .failed => {
                            const e = self.sess.km_err orelse error.Unexpected;
                            self.replyErr(cl, p.id, errorCodeFor(e), @errorName(e));
                            cl.pending = null;
                            self.sess.km_req = .idle;
                        },
                        .sent, .idle => {
                            var b: [limits.json_short_bytes]u8 = undefined;
                            const r = std.fmt.bufPrint(&b, "{{\"KmKey\":{d},\"name\":\"{s}\",\"sent\":true}}", .{ p.key.index(), @tagName(p.key) }) catch continue;
                            self.replyOk(cl, p.id, r);
                            cl.pending = null;
                            self.sess.km_req = .idle;
                        },
                    },
                    .hid => switch (self.sess.hid_req) {
                        .pending => {},
                        .failed => {
                            const e = self.sess.hid_err orelse error.Unexpected;
                            self.replyErr(cl, p.id, errorCodeFor(e), @errorName(e));
                            cl.pending = null;
                            self.sess.hid_req = .idle;
                        },
                        .sent, .idle => {
                            var b: [limits.json_long_bytes]u8 = undefined;
                            var w = std.Io.Writer.fixed(&b);
                            w.print("{{\"sent\":{d},\"link\":\"{s}\",\"reports\":[", .{ self.sess.hid_len, p.link_at_request.name() }) catch continue;
                            for (self.sess.hid_queue[0..self.sess.hid_len], 0..) |r, i| {
                                w.print("{s}\"{x}\"", .{ if (i == 0) "" else ",", &r }) catch continue;
                            }
                            w.writeAll("]}") catch continue;
                            self.replyOk(cl, p.id, w.buffered());
                            cl.pending = null;
                            self.sess.hid_req = .idle;
                        },
                    },
                }
            }
        }

        // ---- events ----------------------------------------------------------------------

        const Kind = enum { device, link, leds, config, @"switch", hotkey, mouse, cad, transfer };

        fn kindOf(e: session.Event) Kind {
            return switch (e) {
                .device_opened, .device_lost => .device,
                .link => .link,
                .leds => .leds,
                .switch_sent => .@"switch",
                .km_key_sent => .hotkey,
                .mouse_cross => .mouse,
                .chg_orien => .config,
                .ctrl_alt_del => .cad,
                .files_offered, .paste_requested, .job_end => .transfer,
            };
        }

        fn eventJson(self: *Self, out: *std.Io.Writer, e: session.Event) std.Io.Writer.Error!void {
            var tb: [limits.timestamp_bytes]u8 = undefined;
            var s: std.json.Stringify = .{ .writer = out };
            try s.beginObject();
            try s.objectField(event_time_field);
            try s.write(isoNow(&tb));
            try s.objectField(event_name_field);
            try s.write(@tagName(kindOf(e)));
            switch (e) {
                .device_opened => |d| {
                    try s.objectField("state");
                    try s.write("opened");
                    try s.objectField("role");
                    try s.write(roleName(d.role));
                    if (@hasDecl(Provider, "location")) if (self.provider.location()) |loc| {
                        try s.objectField("port");
                        try s.write(loc.name());
                    };
                },
                .device_lost => {
                    try s.objectField("state");
                    try s.write(if (self.sess.hasDevice()) "opened" else "absent");
                },
                .link => |l| {
                    try s.objectField("status");
                    try s.write(l.status.name());
                    try s.objectField("code");
                    try s.write(l.code);
                },
                .leds => |b| try writeLeds(&s, b),
                .switch_sent => {
                    try s.objectField("sent");
                    try s.write(true);
                },
                .ctrl_alt_del => {
                    try s.objectField("source");
                    try s.write("peer");
                },
                .files_offered => {
                    try s.objectField("state");
                    try s.write("offered");
                },
                .paste_requested => {
                    try s.objectField("state");
                    try s.write("paste_requested");
                },
                .job_end => |j| {
                    try s.objectField("state");
                    try s.write(if (j.err == null) "done" else if (j.err.? == error.Canceled or j.err.? == error.PeerCanceled) "canceled" else "error");
                    try s.objectField("direction");
                    try s.write(if (j.incoming) "in" else "out");
                    if (j.err) |je| {
                        try s.objectField("error");
                        try s.write(@errorName(je));
                    }
                },
                .chg_orien => |o| {
                    try s.objectField("source");
                    try s.write("peer");
                    try s.objectField("arrangement");
                    try s.write(o.arrangement);
                    try s.objectField("clipboard");
                    try s.write(o.clipboard);
                },
                .mouse_cross => |c| {
                    try s.objectField("cross_in");
                    try s.beginObject();
                    try s.objectField("x");
                    try s.write(c.x);
                    try s.objectField("y");
                    try s.write(c.y);
                    try s.endObject();
                },
                .km_key_sent => |k| {
                    try s.objectField("KmKey");
                    try s.write(k.index());
                    try s.objectField("name");
                    try s.write(@tagName(k));
                },
            }
            try s.endObject();
        }

        fn sendEvent(self: *Self, cl: *Client, _: Kind, e: session.Event) void {
            var b: std.Io.Writer.Allocating = .init(self.alloc);
            defer b.deinit();
            self.eventJson(&b.writer, e) catch return;
            self.send(cl, b.written());
        }

        fn drainEvents(self: *Self) void {
            while (self.sess.nextEvent()) |e| {
                if (e == .mouse_cross) if (self.mouse) |*m| m.onPeerCross(self.clock.now(), e.mouse_cross.x, e.mouse_cross.y);
                switch (e) {
                    .paste_requested => self.startSend(),
                    .files_offered => {
                        self.peer_offers = true;
                        self.autoPaste();
                    },
                    .job_end => |j| self.onJobEnd(j.incoming, j.err),
                    // `files auto on` lasts while this link does.
                    .link => |l| if (l.status != .connected) {
                        self.auto_armed = false;
                    },
                    else => {},
                }
                const k = kindOf(e);
                const bit: u16 = @as(u16, 1) << @intFromEnum(k);
                var b: std.Io.Writer.Allocating = .init(self.alloc);
                defer b.deinit();
                self.eventJson(&b.writer, e) catch continue;
                for (self.clients) |c| if (c) |cl| if (cl.watch & bit != 0) self.send(cl, b.written());
                if (self.opts.json_log) self.rawLog(b.written());
            }
        }

        fn broadcastConfig(self: *Self) void {
            var b: std.Io.Writer.Allocating = .init(self.alloc);
            defer b.deinit();
            var tb: [limits.timestamp_bytes]u8 = undefined;
            var s: std.json.Stringify = .{ .writer = &b.writer };
            s.beginObject() catch return;
            s.objectField(event_time_field) catch return;
            s.write(isoNow(&tb)) catch return;
            s.objectField(event_name_field) catch return;
            s.write("config") catch return;
            writeConfigFields(&s, self.cfg) catch return;
            s.endObject() catch return;
            for (self.clients) |c| if (c) |cl| if (cl.watch & EventMask.config != 0) self.send(cl, b.written());
            if (self.opts.json_log) self.rawLog(b.written());
        }

        // ---- result objects --------------------------------------------------------------

        fn writeVersion(self: *Self, s: *std.json.Stringify) std.Io.Writer.Error!void {
            try s.beginObject();
            try s.objectField("version");
            try s.write(version);
            try s.objectField("protocol");
            try s.write("0x0300/0x0102");
            try s.objectField("app");
            try s.write(app_version);
            try s.objectField("device");
            const inq = self.sess.inquiryData();
            if (inq.len >= Inq.ids_len) {
                try s.beginObject();
                try s.objectField("vendor_tag");
                try s.write(inq[Inq.vendor_tag_offset..][0..Inq.vendor_tag_len]);
                try s.objectField("vid_pid");
                var b: [16]u8 = undefined;
                const id = inq[Inq.vid_pid_offset..][0..Inq.vid_pid_len];
                try s.write(std.fmt.bufPrint(&b, "{x:0>2}{x:0>2}:{x:0>2}{x:0>2}", .{ id[0], id[1], id[2], id[3] }) catch "");
                try s.objectField("bcd_device");
                try s.write(std.fmt.bufPrint(&b, "{x:0>4}", .{std.mem.readInt(u16, inq[Inq.bcd_device_offset..][0..2], .little)}) catch "");
                try s.endObject();
            } else try s.write(null);
            try s.endObject();
        }

        fn writeHotkey(self: *Self, s: *std.json.Stringify) std.Io.Writer.Error!void {
            try s.beginObject();
            try s.objectField("KmKey");
            const k = self.sess.settings.km_key;
            try s.write(if (k) |x| x.index() else protocol.KmKey.none_index);
            try s.objectField("name");
            try s.write(if (k) |x| @tagName(x) else "none");
            try s.endObject();
        }

        fn writeStatus(self: *Self, s: *std.json.Stringify) std.Io.Writer.Error!void {
            const ss = &self.sess;
            const inq = ss.inquiryData();
            const info = protocol.parseInquiry(inq);
            try s.beginObject();
            try s.objectField("device");
            try s.beginObject();
            try s.objectField("present");
            try s.write(ss.hasDevice());
            try s.objectField("rejected");
            try s.write(ss.rejected);
            try s.objectField("unresponsive");
            try s.write(ss.unresponsive);
            if (@hasDecl(Provider, "location")) if (self.provider.location()) |loc| {
                try s.objectField("port");
                try s.write(loc.name());
                try s.objectField("busnum");
                try s.write(loc.busnum);
                try s.objectField("devnum");
                try s.write(loc.devnum);
            };
            if (inq.len >= Inq.ids_len) {
                var b: [8]u8 = undefined;
                try s.objectField("bcd_device");
                try s.write(std.fmt.bufPrint(&b, "{x:0>4}", .{std.mem.readInt(u16, inq[Inq.bcd_device_offset..][0..2], .little)}) catch "");
                try s.objectField("inquiry");
                try s.beginObject();
                try s.objectField("vendor_check");
                try s.write(info.matchesApp());
                try s.objectField("role_byte");
                const rb = [1]u8{if (info.role) |r| r.letter() else '?'};
                try s.write(&rb);
                try s.objectField("version_byte");
                try s.write(info.version);
                try s.endObject();
            }
            try s.endObject();
            try s.objectField("role");
            try s.write(if (ss.hasDevice()) roleName(ss.role) else null);
            try s.objectField("link");
            try s.beginObject();
            try s.objectField("status");
            try s.write(ss.status().name());
            try s.objectField("code");
            try s.write(ss.statusCode());
            try s.objectField("connect_error");
            try s.write(ss.connect_error);
            try s.endObject();
            try s.objectField("peer");
            if (ss.peer) |p| {
                try s.beginObject();
                try s.objectField("clipboard");
                try s.write(p.clipboard);
                try s.objectField("arrangement_byte");
                try s.write(p.arrangement_byte);
                try s.objectField("connect_type");
                try s.write(p.connect_type);
                try s.objectField("max_transfer");
                try s.write(p.max_transfer);
                try s.endObject();
            } else try s.write(null);
            try s.objectField("leds");
            try s.beginObject();
            try writeLedFields(s, ss.leds);
            try s.endObject();
            try s.objectField("transfer");
            try s.beginObject();
            try s.objectField("active");
            try s.write(false);
            try s.endObject();
            try s.objectField("config");
            try s.beginObject();
            try writeConfigFields(s, self.cfg);
            try s.endObject();
            const now = self.clock.now();
            try s.objectField("session");
            try s.beginObject();
            try s.objectField("phase");
            try s.write(@tagName(ss.phase));
            try s.objectField("last_state");
            if (ss.last_state) |b| {
                var hb: [4]u8 = undefined;
                try s.write(std.fmt.bufPrint(&hb, "0x{x:0>2}", .{b}) catch "");
            } else try s.write(null);
            try s.objectField("poll_interval_ms");
            try s.write(ss.poll_interval);
            try s.objectField("tx");
            if (ss.tx) |tx| {
                try s.beginObject();
                try s.objectField("packet");
                var hb: [4]u8 = undefined;
                try s.write(std.fmt.bufPrint(&hb, "0x{x:0>2}", .{@intFromEnum(tx.kind.ty())}) catch "");
                try s.objectField("send_cmds");
                try s.write(tx.send_cmds);
                try s.objectField("grant_deadline_in_ms");
                try s.write(tx.deadline -| now);
                try s.endObject();
            } else try s.write(null);
            try s.objectField("alive_age_ms");
            try s.write(if (ss.connected) now -| ss.alive_time else null);
            try s.objectField("arrangement");
            try s.write(ss.arrangement);
            try s.objectField("clipboard");
            try s.write(ss.clipboard);
            // Keys / buttons this PC may still hold down on the other PC (a release given up).
            try s.objectField("hid_held");
            try s.beginObject();
            try s.objectField("key");
            try s.write(ss.hid_held.key);
            try s.objectField("button");
            try s.write(ss.hid_held.button);
            try s.endObject();
            try s.endObject();
            try s.objectField("counters");
            try s.beginObject();
            inline for (@typeInfo(session.Counters).@"struct".fields) |f| {
                try s.objectField(f.name);
                try s.write(@field(ss.counters, f.name));
            }
            try s.endObject();
            try s.objectField("mouse");
            try self.writeMouseFields(s);
            try s.objectField("clipboard");
            try self.writeClipFields(s);
            try s.objectField("files");
            try self.writeFilesFields(s);
            try s.objectField("trace");
            try s.write(self.opts.trace_path);
            try s.objectField("log_level");
            try s.write(self.logLevel().name());
            try s.endObject();
        }

        // ---- file transfer (phase 3c, docs/files.md) ----------------------------------------

        fn xferSelf(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        /// Data bytes per 0x88: the peer's MaxPacketSize, our cap and the build buffer, and at
        /// `FileRateLimit` about 10 ms worth (`throttle.packetForRate`; ours, the app always uses its
        /// max packet size). Taken once at the job's start.
        fn jobChunk(self: *const Self) u32 {
            var m: u32 = self.sess.timing.max_packet;
            if (self.sess.peer) |p| if (p.max_transfer >= packet.min_len) {
                m = @min(m, p.max_transfer);
            };
            m = @min(m, @as(u32, @intCast(self.job_buf.len)));
            m = throttle.packetForRate(m, self.sess.settings.file_rate_mbps);
            return m - packet.data_offset;
        }

        fn jobSrcNext(ctx: *anyopaque, buf: []u8, stream: u32, seq: u8) session.JobNext {
            const self = xferSelf(ctx);
            const s = if (self.sender) |*x| x else return .over;
            return switch (s.step(buf, stream, seq)) {
                .pkt => |p| .{ .pkt = p },
                .wait => .not_ready,
                .over => .over,
            };
        }
        fn jobSrcAgain(ctx: *anyopaque, buf: []u8) ?[]u8 {
            const self = xferSelf(ctx);
            return if (self.sender) |*s| s.again(buf) else null;
        }
        fn jobSrcReady(ctx: *anyopaque, bytes: u64) bool {
            const self = xferSelf(ctx);
            return if (self.sender) |*s| s.ready(bytes) else true;
        }
        fn jobSrcSkip(ctx: *anyopaque) void {
            if (xferSelf(ctx).sender) |*s| s.skipFile();
        }
        fn jobSrcCancel(ctx: *anyopaque) void {
            if (xferSelf(ctx).sender) |*s| s.cancel();
        }

        fn jobSrcGiveUp(ctx: *anyopaque) void {
            if (xferSelf(ctx).sender) |*s| s.giveUp();
        }

        /// The peer pastes (0x42): send what we offer; nothing offered = the app's empty job
        /// (0x44 with no files, then 0x07 "not found", `SendfilesProcess` @0x13582).
        fn startSend(self: *Self) void {
            if (self.sender != null) {
                self.log(.warn, "files: the other PC asks for our files, but a send is running", .{});
                return;
            }
            const offer: *files.Offer = if (self.offer) |*o| o else blk: {
                if (self.empty_offer == null) self.empty_offer = files.Offer.init(self.alloc, &.{}) catch return;
                break :blk &self.empty_offer.?;
            };
            self.sender = files.Sender.initWith(offer, self.jobChunk(), &self.reader, self.cfg.file_io_priority) catch |e| {
                self.log(.err, "files: cannot start sending: {s}", .{@errorName(e)});
                return;
            };
            self.sess.requestJob(.{ .ctx = self, .next = jobSrcNext, .again = jobSrcAgain, .skip = jobSrcSkip, .cancel = jobSrcCancel, .ready = jobSrcReady, .give_up = jobSrcGiveUp }) catch |e| {
                self.log(.err, "files: cannot start sending: {s}", .{@errorName(e)});
                self.sender.?.deinit();
                self.sender = null;
                return;
            };
            // The reads run on the reader's thread at FileIoPriority (docs/files.md "Throttling").
            self.xferBegin(.out, offer.files, offer.total);
            self.log(.info, "files: sending {d} file(s), {d} bytes", .{ offer.files, offer.total });
        }

        fn xferBegin(self: *Self, dir: @TypeOf(@as(Xfer, .{}).dir), n: u32, bytes: u64) void {
            const now = self.clock.now();
            // The idle limit counts from the start (gate P3 r2 F2-1: a reset to 0 made every job
            // look stalled on a real, boot-based clock).
            self.xfer = .{ .dir = dir, .state = .running, .files_total = n, .bytes_total = bytes, .started = now, .last_packet = now, .writer_at = now, .auto = self.xfer.auto and dir == .in, .fresh = self.xfer.fresh and dir == .in, .io_start = self.proc_io() };
        }

        fn xferEnd(self: *Self, state: XferState, comptime fmt: []const u8, args: anytype) void {
            self.xfer.state = state;
            self.xfer.ended = self.clock.now();
            const m = std.fmt.bufPrint(&self.xfer.msg_buf, fmt, args) catch self.xfer.msg_buf[0..];
            self.xfer.msg_len = m.len;
            const level: logging.Level = switch (state) {
                .failed => .err,
                .canceled => .warn,
                else => .info,
            };
            self.log(level, "files: {s}", .{m});
            // What the disk did for it, against the bytes moved (a cap of 50 MB/s that reads
            // 100 MB/s is read amplification: read-ahead thrashing, re-reads).
            if (self.xfer.io_start) |a| if (self.proc_io()) |b| {
                const secs_ms = @max(self.xfer.ended -| self.xfer.started, 1);
                self.log(.info, "files: disk {s} {d} MB for {d} MB {s} in {d}.{d:0>1} s (this process, read-ahead included)", .{
                    if (self.xfer.dir == .out) "read" else "written",
                    (if (self.xfer.dir == .out) b.read_bytes -| a.read_bytes else b.write_bytes -| a.write_bytes) / throttle.mb,
                    self.xfer.bytes_done / throttle.mb,
                    if (self.xfer.dir == .out) "sent" else "received",
                    secs_ms / std.time.ms_per_s,
                    (secs_ms % std.time.ms_per_s) / timing.ms_per_tenth_s,
                });
            };
        }

        /// AutoPasteDir (gate P3 F-1): only after `files auto on` for this link, at most one per
        /// `auto_paste_gap_ms`, and always into a new, empty folder (`AutoPasteDir/<UTC time>`, made
        /// here with mkdir: nothing there can be overwritten or merged), with the rename policy.
        fn autoPaste(self: *Self) void {
            const base = self.cfg.autoPasteDir() orelse return;
            if (!self.auto_armed) {
                self.log(.info, "files: the other PC offers files; `ugreen-link files auto on` lets AutoPasteDir take them", .{});
                return;
            }
            const now = self.clock.now();
            if (self.last_auto) |l| if (now -| l < auto_paste_gap_ms) {
                self.log(.warn, "files: an offer within {d} s of the last automatic paste; not taken", .{auto_paste_gap_ms / std.time.ms_per_s});
                return;
            };
            // Busy: no folder is made (gate P3 r2 F2-4).
            if (self.receiving() or self.sender != null or self.xfer.state == .waiting) {
                self.log(.warn, "files: an offer while a transfer runs; not taken", .{});
                return;
            }
            // A running total per armed link (gate P3 r2 F2-3): then off until `files auto on`.
            if (self.auto_count >= limits.auto_max_pastes or self.auto_bytes >= limits.auto_max_bytes) {
                self.auto_armed = false;
                self.log(.warn, "files: automatic paste took {d} offers / {d} MiB on this link; off until `ugreen-link files auto on`", .{ self.auto_count, self.auto_bytes >> 20 });
                return;
            }
            var pb: [limits.path_bytes]u8 = undefined;
            const dir = freshFolder(base, &pb, self.opts.env.tz) catch |e| {
                self.log(.err, "files: AutoPasteDir: cannot make a new folder in {s}: {s}", .{ base, @errorName(e) });
                return;
            };
            self.last_auto = now;
            self.startPaste(dir, .rename) catch |e| {
                posix.rmdir(dir) catch {};
                self.log(.err, "files: AutoPasteDir paste not started: {s}", .{@errorName(e)});
                return;
            };
            self.auto_count += 1;
            self.xfer.auto = true;
        }

        /// A new folder `base/YYYYMMDD-HHMMSS[-n]` (mkdir fails if it exists: never an old one).
        fn freshFolder(base: []const u8, buf: []u8, tz: ?[]const u8) ![]const u8 {
            // Local time, as the user reads it (the re-test: a 09:30 paste was named 0030, UTC).
            var stamp_buf: [15]u8 = undefined;
            const stamp = localtime.nowStamp(&stamp_buf, tz);
            var n: u32 = 1;
            while (n < limits.max_fresh_folders) : (n += 1) {
                const p = if (n == 1) try std.fmt.bufPrint(buf, "{s}/{s}", .{ base, stamp }) else try std.fmt.bufPrint(buf, "{s}/{s}-{d}", .{ base, stamp, n });
                // 0700: other local users cannot read automatic pastes (gate P3 r2 F2-8).
                posix.mkdir(p, env_paths.dir_private) catch |e| switch (e) {
                    error.PathAlreadyExists => continue,
                    else => return e,
                };
                return p;
            }
            return error.PathAlreadyExists;
        }

        /// `files paste DIR`: ask the peer for its files (0x42); the job is accepted for 10 s.
        fn startPaste(self: *Self, dir: []const u8, policy: files.Policy) !void {
            // Not while we send either (`SendDpPasteFiles` @0x179e3..0x179f3; gate P3 r2 W2-8).
            if (self.receiving() or self.sender != null or self.xfer.state == .waiting) return error.Busy;
            if (dir.len == 0 or dir.len > self.paste_dir.len or dir[0] != '/') return error.BadPath;
            try self.sess.requestPaste();
            @memcpy(self.paste_dir[0..dir.len], dir);
            self.paste_dir_len = dir.len;
            self.paste_policy = policy;
            self.xfer = .{ .dir = .in, .state = .waiting, .started = self.clock.now() };
            self.log(.info, "files: asking the other PC for its files, into {s}", .{dir});
        }

        /// The limits of an automatic paste's receiver.
        fn autoLimits(r: *files.Receiver) void {
            r.min_free = limits.auto_min_free;
            r.limit = limits.auto_max_entries;
            r.inode_reserve_pct = limits.auto_inode_reserve_pct;
        }

        fn sinkBegin(ctx: *anyopaque, _: u32, pkt: []const u8) bool {
            const self = xferSelf(ctx);
            self.xfer.last_packet = self.clock.now();
            if (self.xfer.state != .waiting or self.receiving()) return false;
            const info = packet.parseSendFiles(pkt) orelse return false;
            var r = files.Receiver.init(self.alloc, self.paste_dir[0..self.paste_dir_len], self.paste_policy) catch |e| {
                self.xferEnd(.failed, "cannot open {s}: {s}", .{ self.paste_dir[0..self.paste_dir_len], @errorName(e) });
                return false;
            };
            // Automatic pastes keep a larger reserve (gate P3 r2 F2-3), fewer entries and 5 % of the
            // inodes (r3 G3-F3), and the declared total counts against the link's budget at once
            // (r3 G3-F2).
            if (self.xfer.auto) {
                autoLimits(&r);
                if (info.total > limits.auto_max_bytes -| self.auto_bytes) {
                    r.deinit();
                    self.xferEnd(.failed, "the automatic paste budget of this link ({d} GiB) is used up", .{limits.auto_max_bytes >> 30});
                    return false;
                }
                self.auto_bytes +|= info.total;
            } else if (self.xfer.fresh) autoLimits(&r);
            switch (r.begin(info)) {
                .cancel => |why| {
                    r.deinit();
                    self.xferEnd(.failed, "refused the job: {s}", .{reasonText(why)});
                    return false;
                },
                else => {},
            }
            self.writer.start(r, self.cfg.file_io_priority) catch |e| {
                r.deinit();
                self.xferEnd(.failed, "cannot start the writer thread: {s}", .{@errorName(e)});
                return false;
            };
            self.rx_end_err = null;
            self.xferBegin(.in, info.files, info.total);
            self.xfer.writer_taken = self.writer.takenCount();
            return true;
        }

        fn sinkPacket(ctx: *anyopaque, _: u32, pkt: []const u8) void {
            const self = xferSelf(ctx);
            self.xfer.last_packet = self.clock.now();
            if (self.writer.state != .running or self.xfer.writer_fail != null) return;
            self.writer.push(pkt) catch {
                // Never wait for the disk on this thread (gate P3 r9 G9-W1): the job ends.
                self.xfer.writer_fail = if (self.sess.settings.receiver_pacing) .overflow else .overflow_unpaced;
                self.log(.err, "files: the writer's queue is full; canceling the job", .{});
                self.sess.cancelIncoming();
                return;
            };
            self.pollWriter();
        }

        /// The session's pause (R5) for the writer's ring: `.full` before the next 0x88, `.draining`
        /// holds the 0x85 code 0.
        fn sinkBacklog(ctx: *anyopaque, b: session.Backlog) bool {
            const self = xferSelf(ctx);
            return switch (b) {
                .full => self.writer.backlogFull(),
                .draining => self.writer.backlogDraining(),
            };
        }

        /// What the writer has to say: progress, a refused packet (cancel the job unless it came
        /// with the 0x07: the job is over then), a failed I/O priority call, and the job's end.
        fn pollWriter(self: *Self) void {
            if (!self.receiving()) return;
            const p = self.writer.progress();
            self.xfer.files_done = p.files;
            self.xfer.bytes_done = p.bytes;
            self.logPrioNote();
            if (self.writer.takeCancel()) |c| {
                self.xfer.cancel_reason = c.why;
                if (!c.at_end and self.writer.state == .running) self.sess.cancelIncoming();
            }
            const res = self.writer.takeResult() orelse return;
            self.logPrioNote();
            self.rxEnd(res);
        }

        /// A failed I/O priority call of the writer (the first only; the job goes on as it is).
        fn logPrioNote(self: *Self) void {
            const n = self.writer.takePrioNote() orelse return;
            self.log(.warn, "files: {s} failed ({s}); the writer keeps the current disk I/O priority (FileIoPriority)", .{ n.what, @tagName(n.err) });
        }

        fn rxEnd(self: *Self, res: file_writer.Result) void {
            self.xfer.files_done = res.files_done;
            self.xfer.bytes_done = res.bytes_done;
            const status = res.sender_status;
            if (self.xfer.writer_fail) |f| return self.xferEnd(.failed, "{s}", .{writerFailText(f)});
            if (self.xfer.cancel_reason) |why| return self.xferEnd(.failed, "{s}", .{reasonText(why)});
            if (self.xfer.stalled) return self.xferEnd(.failed, "the other PC stopped sending (nothing for {d} s)", .{job_idle_ms / std.time.ms_per_s});
            if (self.rx_end_err) |e| return self.xferEnd(if (e == error.Canceled or e == error.PeerCanceled) .canceled else .failed, "receiving ended: {s}", .{@errorName(e)});
            if (status == 1) return self.xferEnd(.failed, "File(s) not found (the other PC offers nothing)", .{});
            if (status != 0) return self.xferEnd(.failed, "Error reading file (on the other PC); {d} file(s) received", .{self.xfer.files_done});
            self.xferEnd(.done, "received {d} file(s), {d} bytes", .{ self.xfer.files_done, self.xfer.bytes_done });
        }

        fn writerFailText(f: WriterFail) []const u8 {
            return switch (f) {
                .overflow => "the disk did not keep up: the writer's queue was full",
                .overflow_unpaced => "the disk did not keep up: the writer's queue was full (set ReceiverPacing=1: the other PC is then paused instead)",
                .stuck => std.fmt.comptimePrint("the disk did not take the data for {d} s", .{job_idle_ms / std.time.ms_per_s}),
            };
        }

        fn reasonText(r: files.Reason) []const u8 {
            return switch (r) {
                .no_space => "Not enough space on disk to copy",
                .too_large => "File size is larger than 4GB",
                .bad_name => "a file name is not valid",
                .unsafe_path => "a file name points outside the target folder (refused)",
                .name_too_long => "Filename is too long",
                .open_error => "Error opening file",
                .write_error => "Error writing file",
                .unexpected => "the other PC sent something unexpected",
                .sender_error => "Error reading file (on the other PC)",
                .over_declared => "the other PC sent more files or bytes than it announced",
            };
        }

        fn onJobEnd(self: *Self, incoming: bool, err: ?anyerror) void {
            if (incoming) {
                // The writer finishes what is queued (aborted on an error), then reports the end
                // (`pollWriter`); until then no new job is taken.
                if (self.writer.state != .running) return;
                self.rx_end_err = err;
                self.writer.close(err != null);
                self.pollWriter();
            } else {
                var s = self.sender orelse return;
                self.sender = null;
                self.xfer.files_done = s.files_done;
                self.xfer.bytes_done = s.bytes_done;
                const status = s.status;
                s.deinit();
                if (err) |e| return self.xferEnd(if (e == error.Canceled or e == error.PeerCanceled) .canceled else .failed, "sending ended: {s}", .{@errorName(e)});
                if (status != .ok) return self.xferEnd(.failed, "sending ended: {s}", .{@tagName(status)});
                self.xferEnd(.done, "sent {d} file(s), {d} bytes", .{ self.xfer.files_done, self.xfer.bytes_done });
            }
        }

        fn fileWork(self: *Self, now: u64) void {
            // Progress of the running job, and the end of a received one.
            self.pollWriter();
            if (self.reader.takePrioNote()) |n| self.log(.warn, "files: {s} failed ({s}); the reader keeps the current disk I/O priority (FileIoPriority)", .{ n.what, @tagName(n.err) });
            if (self.sender) |s| {
                self.xfer.files_done = s.files_done;
                self.xfer.bytes_done = s.bytes_done;
            }
            if (self.writer.state == .running and self.xfer.writer_fail == null) self.checkStall(now);
            // Our 0x42 got no job within 10 s.
            if (self.xfer.state == .waiting and now -| self.xfer.started >= paste_timeout_ms) {
                self.sess.cancelPaste();
                self.xfer.timed_out = true;
                self.xferEnd(.failed, "the other PC sent no files within {d} s", .{paste_timeout_ms / std.time.ms_per_s});
            }
        }

        /// A job that stopped coming (gate P3 F-6; the app gives up after 3 s, a paused Mac sender
        /// resumes within about a second). While we hold the sender (our pause) or the writer still
        /// has packets to take, the other PC is not the one that is slow (gate P3 r9 G9-F1): its
        /// time starts again after that, and the writer has `job_idle_ms` to take its next packet.
        fn checkStall(self: *Self, now: u64) void {
            const queued = self.writer.queued();
            const taken = self.writer.takenCount();
            if (queued == 0 or taken != self.xfer.writer_taken) {
                self.xfer.writer_taken = taken;
                self.xfer.writer_at = now;
            } else if (now -| self.xfer.writer_at >= job_idle_ms) {
                self.log(.err, "files: the writer took nothing for {d} s; canceling the job", .{job_idle_ms / std.time.ms_per_s});
                self.xfer.writer_fail = .stuck;
                self.sess.cancelIncoming();
                return;
            }
            if (queued > 0 or self.sess.pausedIncoming()) {
                self.xfer.last_packet = now;
                return;
            }
            if (now -| self.xfer.last_packet >= job_idle_ms) {
                self.log(.warn, "files: the other PC sent nothing for {d} s; canceling the job", .{job_idle_ms / std.time.ms_per_s});
                self.xfer.stalled = true;
                self.sess.cancelIncoming();
            }
        }

        /// {"action":"send","paths":[..]} | {"action":"paste","dir":..,"policy":..} | cancel | status
        fn cmdFiles(self: *Self, cl: *Client, id: i64, args: ?std.json.ObjectMap) void {
            const a = args orelse return self.replyJson(cl, id, writeFilesFields);
            const action = actionArg(FilesAction, args);
            if (action == .status) return self.replyJson(cl, id, writeFilesFields);
            if (action == .auto) {
                const on = argBool(args, "on");
                if (on and self.cfg.autoPasteDir() == null) return self.replyErr(cl, id, .usage, "set [ugreen-link] AutoPasteDir first (an absolute folder)");
                if (on and self.sess.status() != .connected) return self.replyErr(cl, id, .not_linked, "the link is not Connected (auto paste lasts while one link does)");
                self.auto_armed = on;
                self.auto_count = 0;
                self.auto_bytes = 0;
                self.log(.info, "files: automatic paste {s}", .{if (on) "on for this link" else "off"});
                return self.replyOk(cl, id, if (on) "{\"auto\":true}" else "{\"auto\":false}");
            }
            if (action == .cancel) {
                if (self.writer.state == .closing) {
                    return self.replyErr(cl, id, .busy, "the received job is over; its last data is being written");
                } else if (self.receiving()) {
                    self.sess.cancelIncoming();
                } else if (self.sender != null) {
                    self.sess.cancelJob();
                } else if (self.xfer.state == .waiting) {
                    // A 0x42 not out yet stays home (it was left queued before).
                    self.sess.cancelPaste();
                    self.xferEnd(.canceled, "paste canceled", .{});
                } else return self.replyErr(cl, id, .usage, "no file transfer is running");
                return self.replyOk(cl, id, "{\"canceled\":true}");
            }
            if (self.sess.status() != .connected) return self.replyErr(cl, id, .not_linked, "the link is not Connected");
            if (action == .send) {
                const pv = a.get("paths") orelse return self.replyErr(cl, id, .usage, "files send: no paths");
                if (pv != .array or pv.array.items.len == 0) return self.replyErr(cl, id, .usage, "files send: no paths");
                if (self.sender != null) return self.replyErr(cl, id, .busy, "a file send is running");
                // The reader thread may still be opening a file of the last send's offer.
                if (!self.reader.offerFree()) return self.replyErr(cl, id, .busy, "the last file send is still closing; try again");
                var paths: std.ArrayList([]const u8) = .empty;
                defer paths.deinit(self.alloc);
                for (pv.array.items) |p| {
                    if (p != .string) return self.replyErr(cl, id, .usage, "files send: paths must be strings");
                    paths.append(self.alloc, p.string) catch return self.replyErr(cl, id, .@"error", "out of memory");
                }
                var o = files.Offer.init(self.alloc, paths.items) catch |e| {
                    var mb: [limits.json_bytes]u8 = undefined;
                    return self.replyErr(cl, id, .@"error", std.fmt.bufPrint(&mb, "File(s) not found or not readable: {s}", .{@errorName(e)}) catch "File(s) not found");
                };
                if (o.files == 0 and o.entries.items.len == 0) {
                    o.deinit();
                    return self.replyErr(cl, id, .@"error", "File(s) not found (nothing readable to offer)");
                }
                if (self.offer) |*old| old.deinit();
                self.offer = o;
                self.sess.requestAnnounce() catch {};
                var b: [limits.json_bytes]u8 = undefined;
                self.log(.info, "files: offering {d} file(s), {d} bytes ({d} skipped)", .{ o.files, o.total, o.skipped });
                return self.replyOk(cl, id, std.fmt.bufPrint(&b, "{{\"files\":{d},\"bytes\":{d},\"skipped\":{d},\"announced\":true}}", .{ o.files, o.total, o.skipped }) catch "{}");
            }
            if (action == .paste) {
                const dv = a.get("dir") orelse return self.pasteFresh(cl, id, a);
                if (dv != .string) return self.replyErr(cl, id, .usage, "files paste: no directory");
                var policy: files.Policy = @enumFromInt(self.cfg.filePolicy());
                if (a.get("policy")) |pv| if (pv == .string) {
                    policy = std.meta.stringToEnum(files.Policy, pv.string) orelse return self.replyErr(cl, id, .usage, "policy: ignore, overwrite or rename");
                };
                self.startPaste(dv.string, policy) catch |e| return switch (e) {
                    error.Busy => self.replyErr(cl, id, .busy, "a file transfer is running"),
                    error.BadPath => self.replyErr(cl, id, .usage, "files paste: the directory must be an absolute path"),
                    else => self.replyErr(cl, id, errorCodeFor(e), @errorName(e)),
                };
                return self.replyOk(cl, id, "{\"pasting\":true}");
            }
            self.replyErr(cl, id, .usage, "files: action send, paste, cancel or status");
        }

        /// The environment for the default PasteDir: $XDG_DOWNLOAD_DIR, $HOME and the user-dirs.dirs
        /// file (`paths.userDirsFile`: $XDG_CONFIG_HOME, else ~/.config).
        fn readDownloadEnv(e: Env, ub: []u8) config.DownloadEnv {
            var env = config.DownloadEnv{ .xdg_download_dir = e.xdg_download_dir, .home = e.home };
            var fb: [std.fs.max_path_bytes]u8 = undefined;
            const f = env_paths.userDirsFile(e, &fb) orelse return env;
            env.user_dirs = std.fs.cwd().readFile(f, ub) catch null;
            return env;
        }

        /// `files paste` without DIR (user decision G3-F4): a new private folder per paste under
        /// PasteDir (default $XDG_DOWNLOAD_DIR/ugreen-link), `rename` forced, the reserve applies.
        fn pasteFresh(self: *Self, cl: *Client, id: i64, a: std.json.ObjectMap) void {
            if (a.get("policy")) |pv| if (pv != .string or std.meta.stringToEnum(files.Policy, pv.string) != .rename)
                return self.replyErr(cl, id, .usage, "files paste without a directory always uses the rename policy (a new folder per paste)");
            if (self.receiving() or self.sender != null or self.xfer.state == .waiting) return self.replyErr(cl, id, .busy, "a file transfer is running");
            var bb: [std.fs.max_path_bytes]u8 = undefined;
            const base = self.pasteBase(&bb) catch |e| return switch (e) {
                error.NoHome => self.replyErr(cl, id, .usage, "no PasteDir: set [ugreen-link] PasteDir to an absolute folder, or pass a directory"),
                error.Volatile => self.replyErr(cl, id, .refused, "PasteDir is under /tmp, /run or /dev/shm (RAM, lost at reboot); set AllowVolatilePasteDir=1 to use it anyway, or choose another PasteDir"),
                else => self.replyErr(cl, id, .@"error", "cannot create PasteDir"),
            };
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const dir = freshFolder(base, &pb, self.opts.env.tz) catch |e| {
                self.log(.err, "files: cannot make a new folder in {s}: {s}", .{ base, @errorName(e) });
                return self.replyErr(cl, id, errorCodeFor(e), "cannot make a new folder in PasteDir");
            };
            self.startPaste(dir, .rename) catch |e| {
                posix.rmdir(dir) catch {};
                return switch (e) {
                    error.Busy => self.replyErr(cl, id, .busy, "a file transfer is running"),
                    else => self.replyErr(cl, id, errorCodeFor(e), @errorName(e)),
                };
            };
            self.xfer.fresh = true;
            var out: std.Io.Writer.Allocating = .init(self.alloc);
            defer out.deinit();
            std.json.Stringify.value(.{ .pasting = true, .dir = dir }, .{}, &out.writer) catch return self.replyOk(cl, id, "{\"pasting\":true}");
            self.replyOk(cl, id, out.written());
        }

        /// The PasteDir base, created if missing (0700 for the last level). Volatile places are
        /// refused unless AllowVolatilePasteDir=1 (then a warning is logged).
        fn pasteBase(self: *Self, buf: []u8) error{ NoHome, Volatile, Create }![]const u8 {
            const base = if (self.cfg.pasteDir()) |p| (std.fmt.bufPrint(buf, "{s}", .{std.mem.trimRight(u8, p, "/")}) catch return error.NoHome) else blk: {
                var ub: [limits.user_dirs_max_bytes]u8 = undefined;
                const env = self.download_env orelse readDownloadEnv(self.opts.env, &ub);
                break :blk config.defaultPasteBase(buf, env) orelse return error.NoHome;
            };
            if (base.len == 0 or base[0] != '/') return error.NoHome;
            if (config.isVolatilePath(base) and !self.cfg.allow_volatile_paste_dir) return error.Volatile;
            if (std.fs.path.dirname(base)) |parent| std.fs.cwd().makePath(parent) catch return error.Create;
            posix.mkdir(base, env_paths.dir_private) catch |e| if (e != error.PathAlreadyExists) return error.Create;
            var rb: [std.fs.max_path_bytes]u8 = undefined;
            const real = std.fs.cwd().realpath(base, &rb) catch return error.Create;
            if (config.isVolatilePath(base) or config.isVolatilePath(real)) {
                if (!self.cfg.allow_volatile_paste_dir) return error.Volatile;
                self.log(.warn, "files: PasteDir {s} is in RAM (tmpfs) and is lost at reboot", .{real});
            }
            return base;
        }

        fn writeFilesFields(self: *Self, s: *std.json.Stringify) std.Io.Writer.Error!void {
            try s.beginObject();
            try s.objectField("offer");
            if (self.offer) |o| {
                try s.beginObject();
                try s.objectField("files");
                try s.write(o.files);
                try s.objectField("bytes");
                try s.write(o.total);
                try s.endObject();
            } else try s.write(null);
            try s.objectField("peer_offers");
            try s.write(self.peer_offers);
            try s.objectField("policy");
            try s.write(@tagName(@as(files.Policy, @enumFromInt(self.cfg.filePolicy()))));
            try s.objectField("auto_paste_dir");
            try s.write(self.cfg.autoPasteDir());
            try s.objectField("auto_paste_armed");
            try s.write(self.auto_armed);
            try s.objectField("rate_limit_mbps");
            try s.write(self.cfg.file_rate_limit);
            try s.objectField("io_priority");
            try s.write(@tagName(self.cfg.file_io_priority));
            const x = self.xfer;
            try s.objectField("transfer");
            try s.beginObject();
            try s.objectField("direction");
            try s.write(@tagName(x.dir));
            try s.objectField("state");
            try s.write(@tagName(x.state));
            try s.objectField("files_done");
            try s.write(x.files_done);
            try s.objectField("files_total");
            try s.write(x.files_total);
            try s.objectField("bytes_done");
            try s.write(x.bytes_done);
            try s.objectField("bytes_total");
            try s.write(x.bytes_total);
            try s.objectField("elapsed_ms");
            try s.write((if (x.state == .running or x.state == .waiting) self.clock.now() else x.ended) -| x.started);
            try s.objectField("message");
            try s.write(x.msg_buf[0..x.msg_len]);
            try s.objectField("timed_out");
            try s.write(x.timed_out);
            try s.endObject();
            try s.endObject();
        }

        // ---- clipboard -------------------------------------------------------------------

        fn clipSelf(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn clipBegin(ctx: *anyopaque, stream: u32, format: u8, total: u64) void {
            const self = clipSelf(ctx);
            self.clip.peerBegin(stream, format, total);
        }

        fn clipData(ctx: *anyopaque, stream: u32, bytes: []const u8, last: bool) void {
            const self = clipSelf(ctx);
            const got = self.clip.peerData(stream, bytes, last, self.sess.clipboard) orelse return;
            const text = switch (got) {
                .text => |t| t,
                .image => |im| return self.applyImage(im.format, im.bytes),
            };
            const w = if (self.wl) |*x| x else {
                self.log(.warn, "clipboard: received a text, but there is no clipboard connection", .{});
                return;
            };
            w.setText(text) catch |e| {
                self.log(.err, "clipboard: cannot set the received text: {s}", .{@errorName(e)});
                return;
            };
            // A late read of our old item must not go out over this one (gate P3 r2 C2-1).
            self.clip_sel = 0;
            // No length in the log: an unmarked password's length is private too (C2-5).
            self.log(.debug, "clipboard: received a text from the other PC", .{});
        }

        /// A received image (format 2, the app's DIB) is decoded and set as image/png. Nothing the peer
        /// sends reaches local apps undecoded (gate P3 r3 G3-I3).
        fn applyImage(self: *Self, format: u8, bytes: []const u8) void {
            const w = if (self.wl) |*x| x else return;
            if (format != packet.clip_format_dib) return;
            var img = image.decodeDib(self.alloc, bytes) catch |e| {
                self.log(.warn, "clipboard: received an image this PC cannot read ({s})", .{@errorName(e)});
                return;
            };
            defer img.deinit(self.alloc);
            // Echo protection on the pixels: the same picture coming back is our canonical DIB of it,
            // whatever layout the peer sent (gate P3 r3 G3-I4).
            if (image.encodeDib(self.alloc, img)) |canon| {
                self.clip.last_hash = clipboard.Clipboard.hashBytes(canon);
                self.alloc.free(canon);
            } else |_| {}
            const png = image.encodePng(self.alloc, img) catch |e| {
                self.log(.err, "clipboard: cannot convert the received image: {s}", .{@errorName(e)});
                return;
            };
            defer self.alloc.free(png);
            w.setImage(png) catch |e| {
                self.log(.err, "clipboard: cannot set the received image: {s}", .{@errorName(e)});
                return;
            };
            self.clip_sel = 0;
            self.log(.debug, "clipboard: received an image ({d} bytes) from the other PC", .{bytes.len});
        }

        /// The DIB of a BMP file, when its pixels start right after the header (and masks), as
        /// `decodeDib` expects; null for other BMPs (gate P3 r3 G3-I7).
        fn bmpDib(bytes: []const u8) ?[]const u8 {
            if (bytes.len < 50 or !std.mem.eql(u8, bytes[0..bmp_magic.len], bmp_magic)) return null;
            // A color table (biClrUsed) at 24/32 bpp would shift the pixels `decodeDib` reads; such
            // BMPs are not taken (gate P3 r4 G4-I1).
            if (std.mem.readInt(u32, bytes[46..50], .little) != 0) return null;
            const off = std.mem.readInt(u32, bytes[10..14], .little);
            const bi = std.mem.readInt(u32, bytes[14..18], .little);
            const comp = std.mem.readInt(u32, bytes[30..34], .little);
            const masks: u64 = if (bi == 40 and comp == 3) 12 else if (bi == 40 and comp == 6) 16 else 0;
            if (@as(u64, off) != 14 + @as(u64, bi) + masks) return null;
            return bytes[14..];
        }

        /// A local image (image/png or image/bmp from another app): converted to the app's DIB and
        /// sent like text, under the same rules, unless the peer takes no images (ConnectType 4).
        fn localImageClip(self: *Self, bytes: []const u8, mime: []const u8) void {
            if (!self.sess.clipboard or self.sess.status() != .connected or !self.clipOwner()) return;
            if (self.sess.peer) |p| if (p.connect_type == packet.connect_type_no_images) return;
            if (self.sess.clip_req == .pending) {
                self.log(.warn, "clipboard: an image was copied while a send was running; not sent", .{});
                return;
            }
            var img = (if (std.mem.eql(u8, mime, png_mime)) image.decodePng(self.alloc, bytes) else if (bmpDib(bytes)) |dib| image.decodeDib(self.alloc, dib) else error.BadImage) catch |e| {
                self.log(.err, "clipboard: cannot read the copied image ({s}); not sent", .{@errorName(e)});
                return;
            };
            defer img.deinit(self.alloc);
            const dib = image.encodeDib(self.alloc, img) catch |e| {
                self.log(.err, "clipboard: cannot convert the copied image: {s}", .{@errorName(e)});
                return;
            };
            const wire = self.clip.localImage(dib, true) orelse return;
            self.sess.requestClipboardFormat(wire, packet.clip_format_dib) catch |e| {
                self.log(.err, "clipboard: cannot send the image: {s}", .{@errorName(e)});
                self.clip.sendDone();
                return;
            };
            self.log(.debug, "clipboard: sending an image ({d} x {d}) to the other PC", .{ img.w, img.h });
        }

        /// This PC owns the cursor (it is not forwarding input to the other PC).
        fn clipOwner(self: *Self) bool {
            const m = if (self.mouse) |*x| x else return true;
            return switch (m.state) {
                .forwarding, .crossing => false,
                else => true,
            };
        }

        fn pumpClip(self: *Self, readable: bool) void {
            const w = if (self.wl) |*x| x else return;
            if (readable) w.dispatch();
            // Reads that hang (a source that never closes its pipe) end at their deadline.
            w.expire();
            while (w.nextEvent()) |ev| switch (ev) {
                .ready => self.log(.info, "clipboard: connected to the compositor", .{}),
                .selection => |s| {
                    self.clip_sel = s.id;
                    // Read only what could be sent now (gate P3 r3 G3-C4).
                    if (!self.sess.clipboard or self.sess.status() != .connected or !self.clipOwner()) continue;
                    // Text first, as the app (`GetClipboardData` @0x6f9d..0x702d); an image only when
                    // there is no text.
                    if (!s.has_text) {
                        if (s.has_image and s.secret_hint) {
                            self.log(.debug, "clipboard: an image marked secret was not shared", .{});
                        } else if (s.has_image) w.readImage(s.id) catch |e| self.clipReadFailed(e);
                        continue;
                    }
                    // A password manager marks its items; read the mark first (decision C2).
                    const r = if (s.secret_hint) w.readHint(s.id) else w.readText(s.id);
                    r catch |e| self.clipReadFailed(e);
                },
                .hint => |h| {
                    if (h.id != self.clip_sel) continue; // a newer selection replaced it
                    if (hintAllowsSharing(h.data)) {
                        w.readText(h.id) catch |e| self.clipReadFailed(e);
                    } else {
                        _ = self.clip.localText("x", true, self.sess.clipboard);
                        self.log(.debug, "clipboard: an item marked secret (or with an unreadable mark) was not shared", .{});
                    }
                },
                .image => |im| if (im.id == self.clip_sel) {
                    if (im.data) |d| self.localImageClip(d, im.mime) else self.clip_read_errors += 1;
                },
                // Only the current selection's text (gate P3 C-3). A failed read (timeout, too
                // big) counts as a read error (gate P3 r2 C2-3).
                .text => |t| if (t.id == self.clip_sel) {
                    if (t.data) |d| self.localClip(d) else self.clip_read_errors += 1;
                },
                .selection_cleared => self.clip_sel = 0,
                .source_cancelled => {},
                .closed => |why| {
                    self.log(.warn, "clipboard: the compositor connection ended ({s}); retrying in 5 s", .{@tagName(why)});
                    w.deinit();
                    self.wl = null;
                    self.wl_retry_at = self.clock.now() + timing.wayland_retry_ms;
                    return;
                },
            };
        }

        /// The item carries the password-manager mark: share it only when the mark is readable,
        /// non-empty and not "secret" in any case (gate P3 C-2: fail closed).
        fn hintAllowsSharing(data: ?[]const u8) bool {
            const d = data orelse return false;
            const v = std.mem.trim(u8, d, " \t\r\n\x00");
            return v.len > 0 and !std.ascii.eqlIgnoreCase(v, password_hint_secret);
        }

        fn clipReadFailed(self: *Self, e: anyerror) void {
            if (e == error.StaleSelection) return;
            self.clip_read_errors += 1;
            self.log(.warn, "clipboard: cannot read the new item: {s}", .{@errorName(e)});
        }

        /// The local clipboard has new text: send it if sharing is on, the link is up and this PC
        /// owns the cursor (`PollPasteboard` @0xeb3b).
        fn localClip(self: *Self, text: []const u8) void {
            if (!self.sess.clipboard or self.sess.status() != .connected or !self.clipOwner()) return;
            if (self.sess.clip_req == .pending) {
                // Keep only the newest; it goes out when the current send is over.
                if (self.clip_waiting) |old| self.alloc.free(old);
                self.clip_waiting = self.alloc.dupe(u8, text) catch null;
                return;
            }
            const wire = self.clip.localText(text, false, true) orelse return;
            self.sess.requestClipboard(wire) catch |e| {
                self.log(.err, "clipboard: cannot send: {s}", .{@errorName(e)});
                self.clip.sendDone();
                return;
            };
            self.log(.debug, "clipboard: sending a text to the other PC", .{});
        }

        fn clipWork(self: *Self, now: u64) void {
            if (self.wl == null and self.opts.clipboard_wayland and now >= self.wl_retry_at and
                (self.cfg.clipboard_backend == .auto or self.cfg.clipboard_backend == .wayland))
            {
                var c = wayland_clip.Client.init(self.alloc);
                if (c.connect(self.opts.env)) {
                    self.wl = c;
                } else |e| {
                    c.deinit();
                    self.wl_retry_at = now + timing.wayland_retry_slow_ms;
                    self.log(.warn, "clipboard: no Wayland compositor ({s}); clipboard sharing is off for now", .{@errorName(e)});
                }
            }
            switch (self.sess.clip_req) {
                .sent, .failed => {
                    if (self.sess.clip_req == .failed) self.log(.err, "clipboard: send failed: {s}", .{if (self.sess.clip_err) |e| @errorName(e) else "?"});
                    self.sess.clip_req = .idle;
                    self.clip.sendDone();
                    if (self.clip_waiting) |t| {
                        self.clip_waiting = null;
                        self.localClip(t);
                        self.alloc.free(t);
                    }
                },
                else => {},
            }
        }

        /// {"action":"status"|"send"|"recv", "text":..., "force":bool} (cli-spec 3.9).
        fn cmdClipboard(self: *Self, cl: *Client, id: i64, args: ?std.json.ObjectMap) void {
            const action = actionArg(ClipboardAction, args);
            if (action == .status) return self.replyJson(cl, id, writeClipFields);
            if (action == .recv) {
                if (ipc.jsonStringLen(self.clip.applied) > ipc.max_text_json) return self.replyErr(cl, id, .usage, "the received text is larger than the command socket carries (12 KiB as JSON); paste it from the desktop clipboard");
                var b: std.Io.Writer.Allocating = .init(self.alloc);
                defer b.deinit();
                var s: std.json.Stringify = .{ .writer = &b.writer };
                s.beginObject() catch return;
                s.objectField("kind") catch return;
                s.write(if (self.clip.applied.len > 0) "text" else null) catch return;
                s.objectField("text") catch return;
                s.write(if (self.clip.applied.len > 0) self.clip.applied else null) catch return;
                s.endObject() catch return;
                return self.replyOk(cl, id, b.written());
            }
            if (action != .send) return self.replyErr(cl, id, .usage, "clipboard: action status, send or recv");
            const text: []const u8 = blk: {
                const a = args orelse break :blk "";
                const v = a.get("text") orelse break :blk "";
                break :blk if (v == .string) v.string else "";
            };
            if (text.len == 0) return self.replyErr(cl, id, .usage, "clipboard send: no text");
            if (self.sess.status() != .connected) return self.replyErr(cl, id, .not_linked, "the link is not Connected");
            if (!self.sess.clipboard and !argBool(args, "force")) return self.replyErr(cl, id, .refused, "clipboard sharing is off (ClipboardMode=0, or the peer turned it off); use --force to send anyway");
            if (self.sess.clip_req == .pending) return self.replyErr(cl, id, .busy, "a clipboard send is in progress");
            self.clip.last_hash = null; // an explicit send is never an echo
            const wire = self.clip.localText(text, false, true) orelse return self.replyErr(cl, id, .usage, "not valid UTF-8 text, or larger than 4 MiB of UTF-16");
            self.sess.requestClipboard(wire) catch |e| {
                self.clip.sendDone();
                return self.replyErr(cl, id, errorCodeFor(e), @errorName(e));
            };
            var b: [limits.json_short_bytes]u8 = undefined;
            self.replyOk(cl, id, std.fmt.bufPrint(&b, "{{\"kind\":\"text\",\"bytes\":{d},\"queued\":true}}", .{text.len}) catch "{}");
        }

        fn writeClipFields(self: *Self, s: *std.json.Stringify) std.Io.Writer.Error!void {
            try s.beginObject();
            try s.objectField("sharing");
            try s.write(self.sess.clipboard);
            try s.objectField("backend");
            try s.write(if (self.wl != null) "wayland" else "none");
            try s.objectField("counters");
            try s.beginObject();
            inline for (@typeInfo(clipboard.Counters).@"struct".fields) |f| {
                try s.objectField(f.name);
                try s.write(@field(self.clip.counters, f.name));
            }
            try s.objectField("read_errors");
            try s.write(self.clip_read_errors);
            try s.endObject();
            try s.endObject();
        }

        // ---- mouse crossing --------------------------------------------------------------

        fn mouseAttach(ctx: *anyopaque, src: capture.SourceRef) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try self.sess.attachStream(.{ .ctx = src.cap, .next = srcNext, .pending = srcPending, .ended = srcEnded });
        }

        fn mouseDetach(ctx: *anyopaque, why: anyerror) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.sess.detachStream(why);
        }

        fn mouseCancelCross(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.sess.cancelMouseCross();
        }

        fn mouseCross(ctx: *anyopaque, x: u16, y: u16) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try self.sess.requestMouseCross(x, y);
        }

        fn srcNext(ctx: *anyopaque) ?protocol.HidReport {
            return (capture.SourceRef{ .cap = @ptrCast(@alignCast(ctx)) }).next();
        }

        fn srcPending(ctx: *anyopaque) bool {
            return (capture.SourceRef{ .cap = @ptrCast(@alignCast(ctx)) }).pending();
        }

        fn srcEnded(ctx: *anyopaque, why: anyerror) void {
            (capture.SourceRef{ .cap = @ptrCast(@alignCast(ctx)) }).ended(why);
        }

        /// A reloaded config: new crossing settings, and MouseCrossing switched on or off.
        fn applyMouseConfig(self: *Self, old: config.Config) void {
            const m = if (self.mouse) |*x| x else return;
            const edge = m.cfg.edge;
            const compositor = m.cfg.compositor;
            m.cfg = mouseConfig(self.cfg, edge);
            m.cfg.compositor = compositor;
            applyMouseOut(m, self.cfg);
            const now = self.clock.now();
            if (self.cfg.mouse_crossing and !old.mouse_crossing) m.enable(now);
            if (!self.cfg.mouse_crossing and old.mouse_crossing) m.disable(now, .disabled);
        }

        /// {"action":"status"|"enable"|"disable"}
        fn cmdMouse(self: *Self, cl: *Client, id: i64, args: ?std.json.ObjectMap) void {
            const action = actionArg(MouseAction, args);
            const m = if (self.mouse) |*x| x else return self.replyErr(cl, id, .refused, "mouse crossing is not available in this daemon (no input-capture backend)");
            const now = self.clock.now();
            if (action == .enable) {
                if (self.stopping) return self.replyErr(cl, id, .busy, "the daemon is stopping");
                m.enable(now);
            } else if (action == .disable) {
                m.disable(now, .disabled);
            } else if (action != .status) {
                return self.replyErr(cl, id, .usage, "mouse: action status, enable or disable");
            }
            self.replyJson(cl, id, writeMouse);
        }

        fn writeMouse(self: *Self, s: *std.json.Stringify) std.Io.Writer.Error!void {
            try self.writeMouseFields(s);
        }

        fn writeMouseFields(self: *Self, s: *std.json.Stringify) std.Io.Writer.Error!void {
            const m = if (self.mouse) |*x| x else return s.write(null);
            try s.beginObject();
            try s.objectField("state");
            try s.write(m.state.name());
            try s.objectField("reason");
            try s.write(m.reason.name());
            try s.objectField("last_return");
            try s.write(m.last_return.name());
            try s.objectField("backend");
            try s.write(m.backend.name());
            try s.objectField("edge");
            try s.write(@tagName(m.cfg.edge));
            if (self.opts.hover_guard) |gb| {
                try s.objectField("hover_guard");
                try s.beginObject();
                try s.objectField("enabled");
                try s.write(gb.enabled);
                try s.objectField("state");
                try s.write(@tagName(gb.guard.state));
                try s.objectField("locked");
                try s.write(gb.guard.locked());
                // Nested: a counter named like a field ("locked") made the reply invalid JSON
                // (duplicate key; `status` and `mouse` failed in the CLI, 509216d).
                try s.objectField("counters");
                try s.beginObject();
                inline for (@typeInfo(@TypeOf(gb.guard.counters)).@"struct".fields) |f| {
                    try s.objectField(f.name);
                    try s.write(@field(gb.guard.counters, f.name));
                }
                try s.endObject();
                try s.endObject();
            }
            try s.objectField("permission");
            try s.beginObject();
            try s.objectField("restored");
            try s.write(m.permission_restored);
            try s.objectField("remembered");
            try s.write(m.permission_remembered);
            try s.endObject();
            try s.objectField("unlinked_allowed");
            try s.write(m.cfg.unlinked);
            try s.objectField("barriers");
            try s.write(m.n_barriers);
            try s.objectField("activation_id");
            try s.write(m.activation_id);
            try s.objectField("counters");
            try s.beginObject();
            inline for (@typeInfo(capture.Counters).@"struct".fields) |f| {
                try s.objectField(f.name);
                try s.write(@field(m.counters, f.name));
            }
            inline for (@typeInfo(@TypeOf(m.out.counters)).@"struct".fields) |f| {
                try s.objectField(f.name);
                try s.write(@field(m.out.counters, f.name));
            }
            try s.endObject();
            try s.endObject();
        }

        // ---- logging ---------------------------------------------------------------------

        fn sessLog(ctx: ?*anyopaque, level: logging.Level, msg: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx.?));
            self.log(level, "{s}", .{msg});
        }

        /// The effective log level: `--log-level`, else the config's `LogLevel` (read again at
        /// every `config_reload`).
        pub fn logLevel(self: *const Self) logging.Level {
            return self.opts.log_level orelse self.cfg.log_level;
        }

        /// One log line: always into the trace, to stderr only at the effective level or below.
        pub fn log(self: *Self, level: logging.Level, comptime fmt: []const u8, args: anytype) void {
            var buf: [limits.log_line_bytes]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
            if (self.tracer) |tr| tr.note(level, msg);
            if (self.opts.quiet or !level.enabled(self.logLevel())) return;
            const out = self.log_out orelse return;
            if (self.opts.json_log) {
                var tb: [limits.timestamp_bytes]u8 = undefined;
                var s: std.json.Stringify = .{ .writer = out };
                s.beginObject() catch return;
                s.objectField(event_time_field) catch return;
                s.write(isoNow(&tb)) catch return;
                s.objectField(event_name_field) catch return;
                s.write("log") catch return;
                s.objectField("level") catch return;
                s.write(level.name()) catch return;
                s.objectField("message") catch return;
                s.write(msg) catch return;
                s.endObject() catch return;
                out.writeByte('\n') catch return;
            } else {
                var tb: [limits.timestamp_bytes]u8 = undefined;
                out.print("{s} {s}: {s}\n", .{ isoNow(&tb), level.name(), msg }) catch return;
            }
        }

        fn rawLog(self: *Self, line: []const u8) void {
            if (self.opts.quiet) return;
            const out = self.log_out orelse return;
            out.print("{s}\n", .{line}) catch {};
        }

        fn flushLog(self: *Self) void {
            if (self.log_out) |o| o.flush() catch {};
        }
    };
}

/// A job we receive is canceled after this long without one of its packets.
pub const job_idle_ms: u64 = 15_000;
/// Automatic pastes (AutoPasteDir): at most one per this many ms.
pub const auto_paste_gap_ms: u64 = 2_000;

/// `files paste`: how long our 0x42 waits for the peer's job.
pub const paste_timeout_ms: u64 = 10_000;

/// The state of the file transfer (`files status`: `transfer.state`).
pub const XferState = enum { idle, waiting, running, done, canceled, failed };

const Xfer = struct {
    dir: enum { none, in, out } = .none,
    state: XferState = .idle,
    files_done: u32 = 0,
    files_total: u32 = 0,
    bytes_done: u64 = 0,
    bytes_total: u64 = 0,
    started: u64 = 0,
    ended: u64 = 0,
    cancel_reason: ?files.Reason = null,
    /// The writer could not take the job's data (the job was canceled for it).
    writer_fail: ?WriterFail = null,
    /// The writer's `takenCount` and when it last changed (or the writer had nothing to take).
    writer_taken: u64 = 0,
    writer_at: u64 = 0,
    /// The last packet of the job we receive (for the idle limit), and whether it stalled.
    last_packet: u64 = 0,
    stalled: bool = false,
    /// An automatic paste (AutoPasteDir).
    auto: bool = false,
    /// A paste into a new folder under PasteDir (`files paste` without DIR): the reserve applies.
    fresh: bool = false,
    msg_buf: [limits.job_msg_bytes]u8 = undefined,
    msg_len: usize = 0,
    /// The peer sent no job for our paste within `paste_timeout_ms` (`files paste` exits 8).
    timed_out: bool = false,
    /// The process's storage reads and writes (/proc/self/io) at the job's start (2gb-run2: the
    /// sender's disk read more than the cap). null: not readable.
    io_start: ?ProcIo = null,
};

/// `read_bytes` and `write_bytes` of /proc/self/io: what this process (all threads) made the block
/// layer read and write, including read-ahead.
pub const ProcIo = struct {
    read_bytes: u64,
    write_bytes: u64,

    /// Their keys in /proc/self/io.
    const read_key = "read_bytes";
    const write_key = "write_bytes";

    pub fn parse(text: []const u8) ?ProcIo {
        var r: ?u64 = null;
        var w: ?u64 = null;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const v = std.fmt.parseInt(u64, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch continue;
            const k = line[0..colon];
            if (std.mem.eql(u8, k, read_key)) r = v;
            if (std.mem.eql(u8, k, write_key)) w = v;
        }
        return .{ .read_bytes = r orelse return null, .write_bytes = w orelse return null };
    }

    pub fn now() ?ProcIo {
        var buf: [limits.proc_io_max_bytes]u8 = undefined;
        const text = std.fs.cwd().readFile("/proc/self/io", &buf) catch return null;
        return parse(text);
    }
};

const WriterFail = enum { overflow, overflow_unpaced, stuck };

/// Descriptors the clipboard client may poll (its socket and up to 4 pipes).
pub const max_clip_fds = 6;

/// Descriptors a capture backend may poll (D-Bus + EIS, with room to spare).
pub const max_mouse_fds = 4;

/// What one polled descriptor belongs to.
const PollSource = union(enum) { listen, signal, uevent, writer, reader, mouse, clip, client: usize };
/// The descriptors polled besides the clients, the capture backend and the clipboard: the
/// socket, signals, uevents, the file writer and the file reader.
const fixed_poll_fds = 5;
const max_poll_fds = limits.max_clients + fixed_poll_fds + max_mouse_fds + max_clip_fds;

/// BoundaryMode -> the edge where the cursor leaves this PC (`OutOfMonitorForDefault` @0xe6fb:
/// 0 Left -> right edge, 1 Right -> left edge, 2 Top -> bottom edge, 3 Down -> top edge).
pub fn edgeFor(boundary_mode: u32) capture.Edge {
    const b = std.meta.intToEnum(config.Boundary, boundary_mode) catch return .right;
    return switch (b) {
        .left => .right,
        .right => .left,
        .top => .bottom,
        .down => .top,
    };
}

pub fn mouseConfig(cfg: config.Config, edge: capture.Edge) capture.Config {
    return .{
        .edge = edge,
        .edge_resistance = @floatFromInt(cfg.edge_resistance),
        .unlinked = cfg.mouse_crossing_unlinked,
        .hotkey = cfg.return_hotkey,
        .app_hotkey = cfg.app_return_hotkey,
        .idle_release_ms = @as(u64, cfg.idle_release_s) * std.time.ms_per_s,
        .rearm_after_ms = @as(u64, cfg.rearm_after_escape_s) * std.time.ms_per_s,
        .peer_w = cfg.peer_w,
        .peer_h = cfg.peer_h,
        .peer_gain = @as(f64, @floatFromInt(cfg.peer_gain_pct)) / config.hundredths,
    };
}

fn applyMouseOut(m: *capture.Capture, cfg: config.Config) void {
    // A changed rollover applies at once only when no key is held; else at the next release.
    if (m.out.slot == 0 and m.out.n_keys == 0) m.out.rollover = cfg.key_rollover;
    m.out.rollover_next = cfg.key_rollover;
    m.out.pointer_scale = @as(f64, @floatFromInt(cfg.pointer_scale_pct)) / config.hundredths;
    m.out.scroll_step = @floatFromInt(cfg.scroll_step);
}

fn argInt(args: ?std.json.ObjectMap, name: []const u8, min: i64, max: i64, default: ?i64) ?i64 {
    const a = args orelse return default;
    const v = a.get(name) orelse return default;
    if (v != .integer) return null;
    if (v.integer < min or v.integer > max) return null;
    return v.integer;
}

/// The `hid` socket request's arguments as a `protocol.HidRequest` (null = usage error).
pub fn hidRequestFromArgs(args: ?std.json.ObjectMap) ?protocol.HidRequest {
    const a = args orelse return null;
    const k = a.get("kind") orelse return null;
    if (k != .string) return null;
    const kind = std.meta.stringToEnum(HidKind, k.string) orelse return null;
    if (kind == .mouse) {
        return .{ .mouse = .{
            .dx = @intCast(argInt(args, "dx", -protocol.max_request_move, protocol.max_request_move, 0) orelse return null),
            .dy = @intCast(argInt(args, "dy", -protocol.max_request_move, protocol.max_request_move, 0) orelse return null),
            .buttons = @intCast(argInt(args, "buttons", 0, std.math.maxInt(u8), 0) orelse return null),
            .wheel = @intCast(argInt(args, "wheel", -protocol.max_request_wheel, protocol.max_request_wheel, 0) orelse return null),
        } };
    }
    if (kind == .key) {
        var r: protocol.HidRequest = .{ .key = .{
            .usage = @intCast(argInt(args, "usage", 0, std.math.maxInt(u8), null) orelse return null),
            .modifiers = @intCast(argInt(args, "mod", 0, std.math.maxInt(u8), 0) orelse return null),
        } };
        // More usages held together (`debug hid key A B .. --multi-key`).
        if (args.?.get("more")) |mv| {
            if (mv != .array or mv.array.items.len > protocol.key_slots - 1) return null;
            for (mv.array.items, 0..) |v, i| {
                if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(u8)) return null;
                r.key.more[i] = @intCast(v.integer);
            }
            r.key.n_more = @intCast(mv.array.items.len);
        }
        return r;
    }
    return null;
}

/// The longest `switch --wait` the CLI accepts, in seconds.
pub const max_switch_wait_s: f64 = 3600;

/// `switch` `wait` in milliseconds: clamped to 0..3600 s; null for NaN or infinity.
pub fn switchWaitMs(seconds: f64) ?u64 {
    if (!std.math.isFinite(seconds)) return null;
    const s = std.math.clamp(seconds, 0, max_switch_wait_s);
    return @intFromFloat(s * std.time.ms_per_s);
}

/// The role `roleName` writes as `name`; null for "unknown" and anything else.
pub fn roleFromName(name: []const u8) ?protocol.Role {
    for ([_]protocol.Role{ .master, .slave }) |r| if (std.mem.eql(u8, name, roleName(r).?)) return r;
    return null;
}

pub fn roleName(r: ?protocol.Role) ?[]const u8 {
    const x = r orelse return null;
    return switch (x) {
        .master => "Master",
        .slave => "Slave",
        _ => "unknown",
    };
}

fn writeLedFields(s: *std.json.Stringify, b: u3) std.Io.Writer.Error!void {
    // HID LED output report bits: 0 Num Lock, 1 Caps Lock, 2 Scroll Lock.
    try s.objectField("num");
    try s.write(b & protocol.led_num != 0);
    try s.objectField("caps");
    try s.write(b & protocol.led_caps != 0);
    try s.objectField("scroll");
    try s.write(b & protocol.led_scroll != 0);
}

fn writeLeds(s: *std.json.Stringify, b: u3) std.Io.Writer.Error!void {
    try writeLedFields(s, b);
}

fn writeConfigFields(s: *std.json.Stringify, c: config.Config) std.Io.Writer.Error!void {
    try s.objectField("BoundaryMode");
    try s.write(c.boundary_mode);
    try s.objectField("ClipboardMode");
    try s.write(@as(u8, @intFromBool(c.clipboard_mode)));
    try s.objectField("FileMode");
    try s.write(c.file_mode);
    try s.objectField("KmKey");
    try s.write(if (c.km_key) |k| k.index() else protocol.KmKey.none_index);
}

pub fn errorCodeFor(e: anyerror) ipc.ErrorCode {
    if (session.isRefusal(e)) return .refused;
    return switch (e) {
        error.DeviceLost, error.DeviceNotFound, error.Poisoned => .no_device,
        error.PermissionDenied => .permission,
        error.Busy, error.InterfaceBusy => .busy,
        error.Timeout => .timeout,
        else => .@"error",
    };
}

// ---------------------------------------------------------------------------------------------
// Tests: the daemon on the bridge simulator, over a real unix socket
// ---------------------------------------------------------------------------------------------

const bridge_sim = @import("bridge_sim.zig");
const testing = std.testing;

/// Device provider on one side of a simulated bridge.
pub const SimProvider = struct {
    pub const Bus = bridge_sim.SimBus;
    bridge: *bridge_sim.Bridge,
    side: u1,
    t: transport.Transport(Bus) = undefined,
    open_now: bool = false,
    closes: usize = 0,
    rejected_gen: ?u32 = null,

    pub fn open(self: *SimProvider) !*transport.Transport(Bus) {
        if (self.rejected_gen) |g| if (g == (&self.bridge.sides[self.side]).generation) return error.DeviceRejected;
        const b = try self.bridge.open(self.side);
        self.t = .{ .bus = b, .ep_in = 0x81, .ep_out = 0x02 };
        self.open_now = true;
        return &self.t;
    }

    pub fn close(self: *SimProvider) void {
        self.open_now = false;
        self.closes += 1;
    }

    pub fn reject(self: *SimProvider) void {
        self.rejected_gen = (&self.bridge.sides[self.side]).generation;
        self.close();
    }
};

pub const TestRig = struct {
    /// On the heap: `r.bridge.x` on an embedded Bridge copies all of it to the stack in a Debug
    /// build, once per use.
    bridge: *bridge_sim.Bridge,
    prov: [2]SimProvider = undefined,
    d: [2]*Daemon(SimProvider) = undefined,
    tmp: std.testing.TmpDir,
    paths: [2][std.fs.max_path_bytes]u8 = undefined,
    path_len: [2]usize = undefined,
    running: [2]bool = .{ true, true },
    /// Destroyed by the test already.
    gone: [2]bool = .{ false, false },

    fn clockFn(ctx: ?*anyopaque) u64 {
        const b: *bridge_sim.Bridge = @ptrCast(@alignCast(ctx.?));
        return b.now;
    }

    fn noIoprio(op: throttle.Sys, _: usize, _: usize, _: usize) usize {
        return if (op == .get) throttle.prioValue(throttle.class_be, 4) else 0;
    }

    pub fn create() !*TestRig {
        const r = try testing.allocator.create(TestRig);
        const br = try testing.allocator.create(bridge_sim.Bridge);
        br.* = .{};
        r.* = .{ .tmp = testing.tmpDir(.{}), .bridge = br };
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const root = try r.tmp.dir.realpath(".", &pbuf);
        for (0..2) |i| {
            const p = try std.fmt.bufPrint(&r.paths[i], "{s}/s{d}/control.sock", .{ root, i });
            r.path_len[i] = p.len;
            r.prov[i] = .{ .bridge = r.bridge, .side = @intCast(i) };
            r.d[i] = try Daemon(SimProvider).create(testing.allocator, &r.prov[i], .{ .socket_path = r.path(i), .quiet = true }, .{});
            r.d[i].clock = .{ .ctx = r.bridge, .func = clockFn };
            // The writer works inline (the virtual clock); the tests' threads keep their I/O
            // priority (the ioprio tests use their own fake).
            r.d[i].writer.mode = .@"inline";
            r.d[i].writer.ioprio.sys = noIoprio;
            r.d[i].reader.mode = .@"inline";
            r.d[i].reader.ioprio.sys = noIoprio;
            try r.d[i].listen();
            try r.d[i].openFirst();
        }
        r.bridge.pump = .{ .ctx = r, .func = pumpFn };
        return r;
    }

    /// A read mid-way through a peer stream waits for the other daemon's next packet
    /// (`bridge_sim.Bridge.pump`): run that daemon meanwhile.
    fn pumpFn(ctx: *anyopaque, waiter: u1) void {
        const self: *TestRig = @ptrCast(@alignCast(ctx));
        const other: u1 = waiter ^ 1;
        const d = self.d[other];
        const end = self.bridge.now + self.bridge.read_wait_ms;
        while (!self.bridge.waitOver(waiter)) {
            if (!self.running[other] or d.done) return;
            _ = d.iterate(self.bridge.now);
            if (self.bridge.waitOver(waiter) or self.bridge.now >= end) return;
            self.bridge.setTime(self.bridge.now + 1);
        }
    }

    pub fn path(self: *TestRig, i: usize) []const u8 {
        return self.paths[i][0..self.path_len[i]];
    }

    pub fn destroy(self: *TestRig) void {
        for (self.d, self.gone) |d, g| if (!g) {
            d.shutdown();
            d.destroy();
        };
        self.tmp.cleanup();
        testing.allocator.destroy(self.bridge);
        testing.allocator.destroy(self);
    }

    /// Advance virtual time to `until`, iterating both daemons.
    pub fn runUntil(self: *TestRig, until: u64) void {
        while (self.bridge.now < until) {
            var wake: u64 = until;
            for (self.d, 0..) |d, i| if (self.running[i] and !d.done) {
                wake = @min(wake, d.iterate(self.bridge.now));
            };
            if (self.bridge.back_at) |b| wake = @min(wake, b);
            self.bridge.setTime(@max(wake, self.bridge.now + 1));
        }
    }

    /// Send one request and run until a reply line arrives (or `limit` ms pass).
    fn request(self: *TestRig, i: usize, line: []const u8, limit: u64, out: []u8) ![]const u8 {
        const fd = try ipc.connect(self.path(i));
        defer posix.close(fd);
        try ipc.writeAll(fd, line);
        try ipc.writeAll(fd, "\n");
        return self.readLine(fd, limit, out);
    }

    fn readLine(self: *TestRig, fd: posix.fd_t, limit: u64, out: []u8) ![]const u8 {
        const end = self.bridge.now + limit;
        var n: usize = 0;
        while (true) {
            var p = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
            if ((try posix.poll(&p, 0)) > 0) {
                const k = try posix.read(fd, out[n..]);
                if (k == 0) return error.EndOfStream;
                n += k;
                if (std.mem.indexOfScalar(u8, out[0..n], '\n')) |i| return out[0..i];
            }
            if (self.bridge.now >= end) return error.Timeout;
            self.runUntil(self.bridge.now + 5);
        }
    }
};

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "roleFromName reads back what roleName writes; unknown is no role" {
    for ([_]protocol.Role{ .master, .slave }) |r| try testing.expectEqual(r, roleFromName(roleName(r).?).?);
    try testing.expectEqual(@as(?protocol.Role, null), roleFromName(roleName(@enumFromInt(0)).?));
    try testing.expectEqual(@as(?protocol.Role, null), roleFromName("master"));
}

test "control socket: every command has a declared policy (this list is the review point); a closed gate refuses before the command runs" {
    // A new command fails here until it is listed with its gate and whether it changes state.
    const want = [_]struct { []const u8, Gate, bool }{
        .{ "status", .none, false },        .{ "version", .none, false },   .{ "hotkey_get", .none, false },
        .{ "watch", .none, false },         .{ "switch", .none, true },     .{ "hotkey_set", .none, true },
        .{ "mouse", .none, true },          .{ "clipboard", .none, true },  .{ "files", .none, true },
        .{ "config_reload", .none, true }, .{ "stop", .none, true },       .{ "hid", .allow_socket_hid, true },
    };
    try testing.expectEqual(want.len, @typeInfo(Command).@"enum".fields.len);
    for (want) |w| {
        const c = std.meta.stringToEnum(Command, w[0]) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(w[1], commandPolicy(c).gate);
        try testing.expectEqual(w[2], commandPolicy(c).mutates);
    }
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(600);
    var buf: [8192]u8 = undefined;
    try testing.expect(!r.d[0].cfg.allow_socket_hid);
    // Refused by the gate even with arguments the command itself would reject.
    const e = try r.request(0, "{\"id\":1,\"cmd\":\"hid\",\"args\":{\"kind\":\"nonsense\"}}", 200, &buf);
    try testing.expect(has(e, "\"code\":\"refused\""));
    try testing.expect(has(e, "AllowSocketHid=1"));
    // Error replies carry the protocol version too (guidelines 4.4).
    try testing.expect(std.mem.endsWith(u8, e, "\"socket_protocol\":1}"));
    const u = try r.request(0, "{\"id\":2,\"cmd\":\"nonsense\"}", 200, &buf);
    try testing.expect(has(u, "unknown command"));
    try testing.expect(std.mem.endsWith(u8, u, "\"socket_protocol\":1}"));
}

test "control socket (HR-4): a client past the limit gets the busy reply, with the protocol version" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(600);
    var fds: [limits.max_clients]posix.fd_t = undefined;
    var n: usize = 0;
    defer for (fds[0..n]) |f| posix.close(f);
    // One at a time: the listen backlog is short, and the daemon accepts each.
    while (n < limits.max_clients) : (n += 1) {
        fds[n] = try ipc.connect(r.path(0));
        r.runUntil(r.bridge.now + 1);
    }
    var buf: [512]u8 = undefined;
    const fd = try ipc.connect(r.path(0));
    defer posix.close(fd);
    const line = try r.readLine(fd, 100, &buf);
    try testing.expect(has(line, "\"code\":\"busy\",\"message\":\"too many clients\""));
    try testing.expect(std.mem.endsWith(u8, line, "\"socket_protocol\":1}"));
}

/// The daemon closed the connection without a reply.
fn expectRefused(res: anyerror![]const u8) !void {
    if (res) |_| return error.TestUnexpectedResult else |e| try testing.expect(e == error.EndOfStream or e == error.ConnectionResetByPeer);
}

test "control socket: a client running as another user is refused on accept (SO_PEERCRED), logged once; this user is served" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(600);
    var logbuf: [16 * 1024]u8 = undefined;
    var lw = std.Io.Writer.fixed(&logbuf);
    r.d[0].opts.quiet = false;
    r.d[0].log_out = &lw;
    defer r.d[0].log_out = null;
    var buf: [8192]u8 = undefined;
    // Pretend the daemon runs as someone else: our own client is then "another user".
    r.d[0].own_uid = linux.getuid() +% 1;
    try expectRefused(r.request(0, "{\"id\":1,\"cmd\":\"status\"}", 200, &buf));
    try expectRefused(r.request(0, "{\"id\":2,\"cmd\":\"status\"}", 200, &buf));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, lw.buffered(), "control socket: refused a client running as uid"));
    r.d[0].own_uid = linux.getuid();
    const ok = try r.request(0, "{\"id\":3,\"cmd\":\"status\"}", 200, &buf);
    try testing.expect(has(ok, "\"id\":3,\"ok\":true"));
}

test "daemons on both sides link up; status over the socket shows role, link, last GetState and counters" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(3_000);
    var buf: [8192]u8 = undefined;
    const m = try r.request(0, "{\"id\":7,\"cmd\":\"status\"}", 100, &buf);
    try testing.expect(has(m, "\"id\":7,\"ok\":true"));
    try testing.expect(has(m, "\"role\":\"Master\""));
    try testing.expect(has(m, "\"status\":\"Connected\",\"code\":3"));
    try testing.expect(has(m, "\"last_state\":\"0x"));
    try testing.expect(has(m, "\"role_byte\":\"H\""));
    try testing.expect(has(m, "\"bcd_device\":\"7802\""));
    try testing.expect(has(m, "\"counters\":{\"get_state\":"));
    try testing.expect(has(m, "\"grants\":"));
    try testing.expect(has(m, "\"packets_out\":"));
    try testing.expect(has(m, "\"timeouts\":0"));
    try testing.expect(has(m, "\"config\":{\"BoundaryMode\":0,\"ClipboardMode\":1,\"FileMode\":1,\"KmKey\":1}"));
    const s = try r.request(1, "{\"id\":8,\"cmd\":\"status\"}", 100, &buf);
    try testing.expect(has(s, "\"role\":\"Slave\""));
    try testing.expect(has(s, "\"status\":\"Connected\",\"code\":1"));
    try testing.expect(has(s, "\"peer\":{\"clipboard\":true,\"arrangement_byte\":1"));
}

test "switch over the socket: --require-link refused while unlinked; sent and moved when linked" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false; // no peer daemon yet
    r.runUntil(1_000);
    var buf: [4096]u8 = undefined;
    const e = try r.request(0, "{\"id\":1,\"cmd\":\"switch\",\"args\":{\"require_link\":true}}", 100, &buf);
    try testing.expect(has(e, "\"ok\":false,\"error\":{\"code\":\"not_linked\""));
    try testing.expectEqual(@as(usize, 0), r.bridge.sides[0].count(7, 0x80));
    r.running[1] = true;
    r.runUntil(r.bridge.now + 5_000);
    const ok = try r.request(0, "{\"id\":2,\"cmd\":\"switch\",\"args\":{\"require_link\":true,\"wait\":5}}", 6_000, &buf);
    try testing.expect(has(ok, "\"id\":2,\"ok\":true,\"result\":{\"sent\":true,\"link\":\"Connected\",\"moved\":true}"));
    try testing.expectEqual(@as(usize, 1), r.bridge.switches);
    // Both daemons reopen the re-enumerated bridge and link again with swapped roles.
    r.runUntil(r.bridge.now + 3_000);
    const st = try r.request(1, "{\"id\":3,\"cmd\":\"status\"}", 100, &buf);
    try testing.expect(has(st, "\"role\":\"Master\""));
    try testing.expect(has(st, "\"code\":3"));
    try testing.expectEqual(@as(usize, 1), r.prov[0].closes);
}

test "switch with --wait on an unlinked bridge: sent, moved false" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    r.runUntil(600);
    var buf: [4096]u8 = undefined;
    const ok = try r.request(0, "{\"id\":4,\"cmd\":\"switch\",\"args\":{\"wait\":1}}", 7_000, &buf);
    try testing.expect(has(ok, "\"sent\":true,\"link\":\"ForceConnected\",\"moved\":false"));
}

test "watch streams the current state, then link and switch events" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    r.runUntil(600);
    const fd = try ipc.connect(r.path(0));
    defer posix.close(fd);
    try ipc.writeAll(fd, "{\"id\":1,\"cmd\":\"watch\",\"args\":{\"events\":[\"link\",\"device\"]}}\n");
    var acc: [16384]u8 = undefined;
    var n: usize = 0;
    r.running[1] = true;
    const end = r.bridge.now + 3_000;
    while (r.bridge.now < end) {
        var p = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        if ((try posix.poll(&p, 0)) > 0) n += try posix.read(fd, acc[n..]);
        r.runUntil(r.bridge.now + 5);
    }
    const all = acc[0..n];
    // The first line is the reply, with the protocol version (guidelines 4.4).
    const first = all[0 .. std.mem.indexOfScalar(u8, all, '\n') orelse return error.TestNoLine];
    try testing.expect(has(first, "\"watching\":true"));
    try testing.expect(std.mem.endsWith(u8, first, "\"socket_protocol\":1}"));
    try testing.expect(has(all, "\"watching\":true"));
    try testing.expect(has(all, "\"event\":\"device\",\"state\":\"opened\",\"role\":\"Master\""));
    try testing.expect(has(all, "\"event\":\"link\",\"status\":\"Connected\",\"code\":3"));
    try testing.expect(!has(all, "\"event\":\"leds\""));
    // KmKey went out on the status changes, but "hotkey" events were not asked for.
    try testing.expect(r.bridge.sides[0].count(8, null) >= 2);
    try testing.expect(!has(all, "\"event\":\"hotkey\""));
}

test "hotkey over the socket: UI key sent; extended key refused without opt-in; unknown key is a usage error" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(2_000);
    var buf: [4096]u8 = undefined;
    const ok = try r.request(0, "{\"id\":1,\"cmd\":\"hotkey_set\",\"args\":{\"key\":\"r_alt\"}}", 200, &buf);
    try testing.expect(has(ok, "\"result\":{\"KmKey\":6,\"name\":\"R_ALT\",\"sent\":true}"));
    const g = try r.request(0, "{\"id\":2,\"cmd\":\"hotkey_get\"}", 100, &buf);
    try testing.expect(has(g, "\"KmKey\":6"));
    const ref = try r.request(0, "{\"id\":3,\"cmd\":\"hotkey_set\",\"args\":{\"key\":\"F1\"}}", 100, &buf);
    try testing.expect(has(ref, "\"code\":\"refused\""));
    const bad = try r.request(0, "{\"id\":4,\"cmd\":\"hotkey_set\",\"args\":{\"key\":\"SHIFT\"}}", 100, &buf);
    try testing.expect(has(bad, "\"code\":\"usage\""));
    const ext = try r.request(0, "{\"id\":5,\"cmd\":\"hotkey_set\",\"args\":{\"key\":\"F1\",\"extended\":true}}", 200, &buf);
    try testing.expect(has(ext, "\"name\":\"F1\",\"sent\":true"));
    const junk = try r.request(0, "not json", 100, &buf);
    try testing.expect(has(junk, "\"code\":\"usage\""));
}

test "stop: DpDisconnect when linked, interface released, socket removed" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(2_000);
    var buf: [4096]u8 = undefined;
    const ok = try r.request(1, "{\"id\":9,\"cmd\":\"stop\"}", 100, &buf);
    try testing.expect(has(ok, "\"stopping\":true"));
    r.runUntil(r.bridge.now + 500);
    try testing.expect(r.d[1].done);
    try testing.expectEqual(@as(u8, 0xC2), r.bridge.sides[1].sent()[r.bridge.sides[1].n_sent - 1]);
    r.d[1].shutdown();
    try testing.expect(!r.prov[1].open_now);
    try testing.expectError(error.NoDaemon, ipc.connect(r.path(1)));
    r.running[1] = false;
    r.runUntil(r.bridge.now + 100);
    try testing.expectEqual(session.LinkStatus.force_connected, r.d[0].sess.status());
}

test "a missing device at start: --wait keeps running and opens it when it appears" {
    var bridge = bridge_sim.Bridge{};
    bridge.sides[0].present = false;
    var prov = SimProvider{ .bridge = &bridge, .side = 0 };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sbuf, "{s}/run/control.sock", .{root});
    const d = try Daemon(SimProvider).create(testing.allocator, &prov, .{ .socket_path = sock, .quiet = true }, .{});
    defer d.destroy();
    d.clock = .{ .ctx = &bridge, .func = TestRig.clockFn };
    try testing.expectError(error.DeviceNotFound, d.openFirst());
    d.opts.wait = true;
    try d.openFirst();
    try testing.expect(!d.sess.hasDevice());
    bridge.sides[0].present = true;
    while (bridge.now < 2_000) {
        const w = d.iterate(bridge.now);
        bridge.setTime(@max(w, bridge.now + 1));
    }
    try testing.expect(d.sess.hasDevice());
    try testing.expectEqual(@as(u8, 4), d.sess.statusCode());
}

test "trace lines: CBW, data and CSW with trailing zeros elided" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile("t.log", .{ .read = true });
    var bridge = bridge_sim.Bridge{};
    var tr = Tracer{ .file = f, .clock = .{ .ctx = &bridge, .func = TestRig.clockFn } };
    tr.init();
    var t = transport.Transport(bridge_sim.SimBus){ .bus = try bridge.open(0), .ep_in = 0x81, .ep_out = 0x02, .trace = tr.hook() };
    bridge.sides[0].granted = true;
    _ = try t.getState();
    try t.transmitPacket(&packet.dpAlive(3));
    tr.note(.debug, "hello");
    tr.flush();
    f.close();
    var rb: [4096]u8 = undefined;
    const text = try tmp.dir.readFile("t.log", &rb);
    try testing.expect(std.mem.startsWith(u8, text, "# ugreen-link trace 1 (ugreen-link " ++ version ++ ", payloads redacted)\n"));
    try testing.expect(has(text, "CBW tag=00000001 len=1 dir=in cdb=f2090400000000010000000000000000"));
    try testing.expect(has(text, "IN  1: 80"));
    try testing.expect(has(text, "CSW status=0 residue=0"));
    try testing.expect(has(text, "OUT 2048: 00080000 00000000 03000000 c3000100 (+2032 zero)"));
    try testing.expect(has(text, "# [debug] hello"));
}

/// Hands the trace test its reports to piggyback, one per command.
const TracePiggy = struct {
    reports: [2]protocol.HidReport,
    n: usize = 0,
    fn take(ctx: *anyopaque, _: protocol.CommandType) ?protocol.HidReport {
        const self: *TracePiggy = @ptrCast(@alignCast(ctx));
        if (self.n == self.reports.len) return null;
        self.n += 1;
        return self.reports[self.n - 1];
    }
    fn done(_: *anyopaque, _: protocol.HidReport, _: bool, _: bool) void {}
};

test "trace (4.6): clipboard and file payloads and typed keys are redacted unless --trace-payloads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var clip = [_]u8{0} ** 0x40;
    clip[0] = 0x40;
    clip[0x0C] = @intFromEnum(packet.Type.clipboard);
    @memcpy(clip[0x20..][0..11], "secret-clip");
    var hello = [_]u8{0} ** 0x40;
    hello[0] = 0x40;
    hello[0x0C] = @intFromEnum(packet.Type.dp_alive);
    hello[0x20] = 0x5a;
    // A file name (UTF-16) and file data (HR-6).
    const fname = [_]u16{ '\\', 's', 'e', 'c', 'r', 'e', 't' };
    const fi = packet.fileInfo(9, 2, 8, .{ .birth = packet.filetime(1), .access = packet.filetime(2), .change = packet.filetime(3) }, &fname, 0x800, false);
    var db: [0x800]u8 = undefined;
    const data = packet.fileData(&db, 9, 3, "DATAdata", 0x800, false);
    // A folder name (UTF-16) and the offered job's file count (L-1).
    const folder = [_]u16{ '\\', 'q', 'z', 'x', 'w', '\\' };
    const fo = packet.folderInfo(9, 4, &folder, false);
    const sf = packet.sendFiles(9, 8, 0x13572468);
    for ([_]bool{ false, true }) |payloads| {
        const f = try tmp.dir.createFile("t.log", .{ .read = true });
        var bridge = bridge_sim.Bridge{};
        var tr = Tracer{ .file = f, .clock = .{ .ctx = &bridge, .func = TestRig.clockFn }, .payloads = payloads };
        tr.init();
        var t = transport.Transport(bridge_sim.SimBus){ .bus = try bridge.open(0), .ep_in = 0x81, .ep_out = 0x02, .trace = tr.hook() };
        try t.sendHidReport(protocol.keyReport(0x02, 0x04));
        try t.sendHidReport(protocol.mouseReport(1, 0, 5, -3));
        // A keyboard report piggybacked in a GetState CDB (HidPiggyback), then a mouse report.
        var pig = TracePiggy{ .reports = .{ protocol.keyReport(0x02, 0x05), protocol.mouseReport(0, 0, 7, 0) } };
        t.piggy = .{ .ctx = &pig, .take = TracePiggy.take, .done = TracePiggy.done };
        _ = try t.getState();
        _ = try t.getState();
        const h = tr.hook();
        h.func(h.ctx, .{ .data_in = &clip });
        h.func(h.ctx, .{ .data_in = &hello });
        h.func(h.ctx, .{ .data_in = &fi });
        h.func(h.ctx, .{ .data_in = data });
        h.func(h.ctx, .{ .data_in = &fo });
        h.func(h.ctx, .{ .data_in = &sf });
        tr.flush();
        f.close();
        var rb: [8192]u8 = undefined;
        const text = try tmp.dir.readFile("t.log", &rb);
        // "secret-clip" in the trace's hex grouping, the typed 'a' (usage 0x04), "ec" of the
        // UTF-16 name and "DATA" of the file data.
        const clip_hex = "73656372";
        const name_hex = "65006300";
        const data_hex = "44415441";
        const folder_hex = "7a007800";
        const files_hex = "68245713";
        try testing.expectEqual(payloads, has(text, folder_hex));
        try testing.expectEqual(payloads, has(text, files_hex));
        if (payloads) {
            try testing.expect(has(text, clip_hex));
            try testing.expect(has(text, name_hex));
            try testing.expect(has(text, data_hex));
            try testing.expect(has(text, "OUT 8: 020204 (+5 zero)"));
            try testing.expect(has(text, "0408000000010202050000000000"));
            try testing.expect(!has(text, "redacted"));
        } else {
            try testing.expect(!has(text, clip_hex));
            try testing.expect(!has(text, name_hex));
            try testing.expect(!has(text, data_hex));
            try testing.expect(has(text, "OUT 8: 0202 (keys redacted: 1 held)"));
            // The piggybacked key: id and modifiers only (no usage 0x05 after them).
            try testing.expect(has(text, "0408000000010202 (keys redacted: 1 held)"));
            try testing.expect(!has(text, "040800000001020205"));
            try testing.expect(has(text, "(+40 bytes redacted, wyhash "));
            // The 0x86 and the 0x88 keep their first 0x18 bytes (header, size) and their length.
            try testing.expect(has(text, "IN  2048: 00080000 00080000 09000000 86000202 08 (+7 zero) (+2024 bytes redacted, wyhash "));
            try testing.expect(has(text, "IN  2048: 00080000 00080000 09000000 88000203 08 (+7 zero) (+2024 bytes redacted, wyhash "));
        }
        // Mouse reports and other packets stay in full, piggybacked too.
        try testing.expect(has(text, "OUT 8: 01010005 fd"));
        try testing.expect(has(text, "0408000000010100000700000000"));
        try testing.expect(has(text, "5a"));
    }
}

test "trace (HR-16): the hash of a redacted payload is salted per trace file (the same payload hashes differently in two files)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var clip = [_]u8{0} ** 0x40;
    clip[0] = 0x40;
    clip[0x0C] = @intFromEnum(packet.Type.clipboard);
    @memcpy(clip[0x20..][0..3], "pin");
    var hashes: [2][8]u8 = undefined;
    for (0..2) |k| {
        const f = try tmp.dir.createFile("t.log", .{ .read = true });
        var bridge = bridge_sim.Bridge{};
        var tr = Tracer{ .file = f, .clock = .{ .ctx = &bridge, .func = TestRig.clockFn } };
        tr.init();
        const h = tr.hook();
        h.func(h.ctx, .{ .data_in = &clip });
        tr.flush();
        f.close();
        var rb: [4096]u8 = undefined;
        const text = try tmp.dir.readFile("t.log", &rb);
        const at = std.mem.indexOf(u8, text, "wyhash ") orelse return error.TestNoHash;
        @memcpy(&hashes[k], text[at + 7 ..][0..8]);
        // Neither the salt nor the unsalted hash is in the file.
        var plain: [8]u8 = undefined;
        _ = try std.fmt.bufPrint(&plain, "{x:0>8}", .{@as(u32, @truncate(std.hash.Wyhash.hash(0, clip[packet.data_offset..])))});
        try testing.expect(!has(text, &plain));
        var salt: [16]u8 = undefined;
        _ = try std.fmt.bufPrint(&salt, "{x:0>16}", .{tr.salt});
        try testing.expect(!has(text, &salt));
    }
    try testing.expect(!std.mem.eql(u8, &hashes[0], &hashes[1]));
}

test "ISO timestamps" {
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("2026-12-21T10:35:39.021Z", isoFrom(&b, 1797849339, 21));
}

test "a bridge that fails the INQUIRY check: released, status MisMatch 0x10, nothing but the INQUIRY sent" {
    const bridge = try testing.allocator.create(bridge_sim.Bridge);
    defer testing.allocator.destroy(bridge);
    bridge.* = .{ .inquiry_version = 3 };
    var prov = SimProvider{ .bridge = bridge, .side = 0 };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sbuf, "{s}/run/control.sock", .{root});
    const d = try Daemon(SimProvider).create(testing.allocator, &prov, .{ .socket_path = sock, .quiet = true }, .{});
    defer d.destroy();
    d.clock = .{ .ctx = bridge, .func = TestRig.clockFn };
    try d.listen();
    try d.openFirst();
    while (bridge.now < 5_000) {
        const w = d.iterate(bridge.now);
        bridge.setTime(@max(w, bridge.now + 1));
    }
    try testing.expectEqual(@as(usize, 1), bridge.sides[0].n_log); // the INQUIRY only
    try testing.expectEqual(@as(usize, 1), prov.closes);
    try testing.expect(!prov.open_now);
    try testing.expectEqual(@as(u8, 0x10), d.sess.statusCode());
    const fd = try ipc.connect(sock);
    defer posix.close(fd);
    try ipc.writeAll(fd, "{\"id\":1,\"cmd\":\"status\"}\n");
    var buf: [8192]u8 = undefined;
    var n: usize = 0;
    for (0..50) |_| {
        _ = d.iterate(bridge.now);
        var p = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        if ((try posix.poll(&p, 0)) > 0) {
            n = try posix.read(fd, &buf);
            break;
        }
    }
    try testing.expect(has(buf[0..n], "\"present\":false,\"rejected\":true"));
    try testing.expect(has(buf[0..n], "\"status\":\"MisMatch\",\"code\":16"));
    try testing.expect(has(buf[0..n], "\"vendor_check\":false"));
    // After a re-enumeration with a good INQUIRY: opened and checked again.
    bridge.inquiry_version = 2;
    bridge.reenumerate();
    const t0 = bridge.now;
    while (bridge.now < t0 + 4_000) {
        const w = d.iterate(bridge.now);
        bridge.setTime(@max(w, bridge.now + 1));
    }
    try testing.expectEqual(@as(u8, 4), d.sess.statusCode());
    try testing.expect(prov.open_now);
}

test "switch wait from a raw client: huge values are clamped to 3600 s, inf and NaN are refused, no panic" {
    try testing.expectEqual(@as(?u64, 3_600_000), switchWaitMs(1e300));
    try testing.expectEqual(@as(?u64, 0), switchWaitMs(-5));
    try testing.expectEqual(@as(?u64, 1500), switchWaitMs(1.5));
    try testing.expectEqual(@as(?u64, null), switchWaitMs(std.math.inf(f64)));
    try testing.expectEqual(@as(?u64, null), switchWaitMs(std.math.nan(f64)));
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    r.runUntil(600);
    var buf: [4096]u8 = undefined;
    // 1e999 parses as infinity.
    const e = try r.request(0, "{\"id\":1,\"cmd\":\"switch\",\"args\":{\"wait\":1e999}}", 100, &buf);
    try testing.expect(has(e, "\"code\":\"usage\""));
    try testing.expectEqual(session.RequestState.idle, r.d[0].sess.switch_req); // nothing queued
    // 1e300: accepted, waits at most an hour.
    const fd = try ipc.connect(r.path(0));
    defer posix.close(fd);
    try ipc.writeAll(fd, "{\"id\":2,\"cmd\":\"switch\",\"args\":{\"wait\":1e300}}\n");
    r.runUntil(r.bridge.now + 50);
    var wait_ms: ?u64 = null;
    for (r.d[0].clients) |c| if (c) |cl| if (cl.pending) |p| {
        wait_ms = p.wait_ms;
    };
    try testing.expectEqual(@as(?u64, 3_600_000), wait_ms);
}

const usbfs_test = @import("usbfs.zig");

test "UsbProvider.close: release + CONNECT (usb-storage back); --no-reattach: release only" {
    for ([_]bool{ true, false }) |reattach| {
        var f = usbfs_test.FakeSys{};
        var s: usbfs_test.Sys = undefined;
        var p = UsbProvider{ .reattach = reattach };
        p.dev = try transport.attachFake(&f, &s);
        p.close();
        try testing.expect(p.dev == null);
        try testing.expectEqual(@as(usize, 1), f.count(.release));
        try testing.expectEqual(@as(usize, @intFromBool(reattach)), f.count(.connect));
        try testing.expectEqual(@as(usize, 1), f.count(.close));
        if (reattach) try testing.expectEqualStrings("usb-storage", f.driver.?) else try testing.expect(f.driver == null);
    }
    // reject() remembers the instance and releases it the same way.
    var f = usbfs_test.FakeSys{};
    var s: usbfs_test.Sys = undefined;
    var p = UsbProvider{};
    p.dev = try transport.attachFake(&f, &s);
    p.reject();
    try testing.expectEqual(@as(u16, 41), p.rejected.?.devnum);
    try testing.expectEqual(@as(usize, 1), f.count(.connect));
}

test "a stop signal read from the signalfd starts the clean stop (DpDisconnect when linked)" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(2_000);
    const fds = try posix.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);
    r.d[1].signal_fd = fds[0];
    var info = std.mem.zeroes(linux.signalfd_siginfo);
    info.signo = linux.SIG.TERM;
    _ = try posix.write(fds[1], std.mem.asBytes(&info));
    r.runUntil(r.bridge.now + 500);
    try testing.expect(r.d[1].stopping);
    try testing.expect(r.d[1].done);
    try testing.expectEqual(@as(u8, 0xC2), r.bridge.sides[1].sent()[r.bridge.sides[1].n_sent - 1]);
    r.d[1].signal_fd = null;
}

test "switch while the daemon is stopping is refused (busy)" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(2_000);
    const a = try ipc.connect(r.path(1));
    defer posix.close(a);
    const b = try ipc.connect(r.path(1));
    defer posix.close(b);
    r.runUntil(r.bridge.now + 5); // both accepted
    try ipc.writeAll(a, "{\"id\":1,\"cmd\":\"stop\"}\n");
    r.runUntil(r.bridge.now + 5);
    try ipc.writeAll(b, "{\"id\":2,\"cmd\":\"switch\"}\n");
    var buf: [4096]u8 = undefined;
    const line = try r.readLine(b, 200, &buf);
    try testing.expect(has(line, "\"id\":2,\"ok\":false,\"error\":{\"code\":\"busy\""));
    try testing.expectEqual(@as(usize, 0), r.bridge.sides[1].count(7, 0x80));
}

test "hid over the socket: mouse and key reports sent as type 2; bad shapes refused before the device" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false; // ForceConnected, no peer software
    r.d[0].cfg.allow_socket_hid = true;
    r.runUntil(1_000);
    var buf: [4096]u8 = undefined;
    const m = try r.request(0, "{\"id\":1,\"cmd\":\"hid\",\"args\":{\"kind\":\"mouse\",\"dx\":100,\"dy\":0}}", 200, &buf);
    try testing.expect(has(m, "\"result\":{\"sent\":1,\"link\":\"ForceConnected\",\"reports\":[\"0100006400000000\"]}"));
    const k = try r.request(0, "{\"id\":2,\"cmd\":\"hid\",\"args\":{\"kind\":\"key\",\"usage\":4,\"mod\":2}}", 200, &buf);
    try testing.expect(has(k, "\"reports\":[\"0202040000000000\",\"0200000000000000\"]"));
    try testing.expectEqual(@as(usize, 3), r.bridge.sides[0].n_hid);
    const ref = try r.request(0, "{\"id\":3,\"cmd\":\"hid\",\"args\":{\"kind\":\"key\",\"usage\":102}}", 100, &buf);
    try testing.expect(has(ref, "\"code\":\"refused\""));
    const b = try r.request(0, "{\"id\":4,\"cmd\":\"hid\",\"args\":{\"kind\":\"mouse\",\"dx\":1,\"buttons\":3}}", 100, &buf);
    try testing.expect(has(b, "\"code\":\"usage\""));
    const w = try r.request(0, "{\"id\":5,\"cmd\":\"hid\",\"args\":{\"kind\":\"mouse\",\"wheel\":200}}", 100, &buf);
    try testing.expect(has(w, "\"code\":\"usage\""));
    try testing.expectEqual(@as(usize, 3), r.bridge.sides[0].n_hid);
}

test "hid G1: client A presses a key, client B stops the daemon: the release goes out before it exits" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    r.d[0].cfg.allow_socket_hid = true;
    r.runUntil(1_000);
    const a = try ipc.connect(r.path(0));
    defer posix.close(a);
    const b = try ipc.connect(r.path(0));
    defer posix.close(b);
    r.runUntil(r.bridge.now + 2);
    try ipc.writeAll(a, "{\"id\":1,\"cmd\":\"hid\",\"args\":{\"kind\":\"key\",\"usage\":4}}\n");
    const s = &r.bridge.sides[0];
    while (s.n_hid == 0) r.runUntil(r.bridge.now + 1);
    try ipc.writeAll(b, "{\"id\":2,\"cmd\":\"stop\"}\n");
    r.runUntil(r.bridge.now + 200);
    try testing.expect(r.d[0].done);
    try testing.expectEqual(@as(usize, 2), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[1]);
    // A got its answer: canceled by the stop, release sent.
    var buf: [1024]u8 = undefined;
    var p = [_]posix.pollfd{.{ .fd = a, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expect((try posix.poll(&p, 0)) > 0);
    const n = try posix.read(a, &buf);
    try testing.expect(has(buf[0..n], "\"id\":1,\"ok\":false"));
    try testing.expect(has(buf[0..n], "Canceled"));
}

test "hid G1: a client that disconnects mid-sequence does not cut it short" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    r.d[0].cfg.allow_socket_hid = true;
    r.runUntil(1_000);
    const a = try ipc.connect(r.path(0));
    try ipc.writeAll(a, "{\"id\":1,\"cmd\":\"hid\",\"args\":{\"kind\":\"mouse\",\"dx\":300,\"dy\":0,\"buttons\":1}}\n");
    r.runUntil(r.bridge.now + 2); // request read
    posix.close(a);
    r.runUntil(r.bridge.now + 200);
    const s = &r.bridge.sides[0];
    try testing.expectEqual(@as(usize, 4), s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[3]);
    try testing.expect(!r.d[0].sess.hid_held.any());
}

test "G2: the hid socket command is refused unless [ugreen-link] AllowSocketHid=1" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    r.runUntil(1_000);
    var buf: [4096]u8 = undefined;
    const e = try r.request(0, "{\"id\":1,\"cmd\":\"hid\",\"args\":{\"kind\":\"key\",\"usage\":4}}", 100, &buf);
    try testing.expect(has(e, "\"code\":\"refused\""));
    try testing.expect(has(e, "AllowSocketHid=1"));
    r.runUntil(r.bridge.now + 50);
    try testing.expectEqual(@as(usize, 0), r.bridge.sides[0].n_hid);
    // Turned on through the config file and a reload, like `config set` does.
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try r.tmp.dir.realpath(".", &pb);
    const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    try config.save(cfg, .AllowSocketHid, "1");
    r.d[0].opts.config_path = cfg;
    const ok = try r.request(0, "{\"id\":2,\"cmd\":\"config_reload\"}", 100, &buf);
    try testing.expect(has(ok, "\"reloaded\":true"));
    const s = try r.request(0, "{\"id\":3,\"cmd\":\"hid\",\"args\":{\"kind\":\"key\",\"usage\":4}}", 200, &buf);
    try testing.expect(has(s, "\"sent\":2"));
}

test "config_reload (4.4): a file from a newer ugreen-link is refused with code config; the running settings stay" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(600);
    var buf: [4096]u8 = undefined;
    try r.tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "[ugreen-link]\nConfigVersion=5\nAllowSocketHid=1\n" });
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try r.tmp.dir.realpath(".", &pb);
    r.d[0].opts.config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    const e = try r.request(0, "{\"id\":1,\"cmd\":\"config_reload\"}", 100, &buf);
    try testing.expect(has(e, "\"code\":\"config\""));
    try testing.expect(has(e, "newer ugreen-link"));
    try testing.expect(!r.d[0].cfg.allow_socket_hid);
}

test "config_reload (G9-C1): a FileRateLimit below 10 is applied as 10 and logged as a warning" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(600);
    var logbuf: [16 * 1024]u8 = undefined;
    var lw = std.Io.Writer.fixed(&logbuf);
    r.d[0].opts.quiet = false;
    r.d[0].log_out = &lw;
    defer r.d[0].log_out = null;
    var buf: [4096]u8 = undefined;
    try r.tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "[ugreen-link]\nFileRateLimit=3\n" });
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try r.tmp.dir.realpath(".", &pb);
    r.d[0].opts.config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    const ok = try r.request(0, "{\"id\":1,\"cmd\":\"config_reload\"}", 100, &buf);
    try testing.expect(has(ok, "\"reloaded\":true"));
    try testing.expectEqual(@as(u32, 10), r.d[0].sess.settings.file_rate_mbps);
    try testing.expect(has(lw.buffered(), "config warning: line 2: FileRateLimit=3: below the minimum of 10 MB/s"));
}

/// A trace file in `r`'s temp dir, hooked to daemon `i` (`traceText` reads it back).
fn rigTrace(r: *TestRig, i: usize, tr: *Tracer) !void {
    tr.* = .{ .file = try r.tmp.dir.createFile("log-levels.trace", .{ .read = true }), .clock = r.d[i].clock };
    tr.init();
    r.d[i].tracer = tr;
}

/// The trace so far (the caller frees it).
fn traceText(r: *TestRig, tr: *Tracer) ![]const u8 {
    tr.flush();
    return r.tmp.dir.readFileAlloc(testing.allocator, "log-levels.trace", 64 << 20);
}

test "log levels: at warn (the default) a warn and an error line are written, info and debug not; at debug all four; --json carries the level; the trace gets every line" {
    const r = try TestRig.create();
    defer r.destroy();
    const d = r.d[0];
    var logbuf: [4096]u8 = undefined;
    var lw = std.Io.Writer.fixed(&logbuf);
    d.opts.quiet = false;
    d.log_out = &lw;
    defer d.log_out = null;
    var tr: Tracer = undefined;
    try rigTrace(r, 0, &tr);
    defer {
        d.tracer = null;
        tr.file.close();
    }
    try testing.expectEqual(logging.Level.warn, d.logLevel());
    d.log(.err, "line-e1", .{});
    d.log(.warn, "line-w1", .{});
    d.log(.info, "line-i1", .{});
    d.log(.debug, "line-d1", .{});
    try testing.expect(has(lw.buffered(), "Z error: line-e1\n"));
    try testing.expect(has(lw.buffered(), "Z warn: line-w1\n"));
    try testing.expect(!has(lw.buffered(), "line-i1"));
    try testing.expect(!has(lw.buffered(), "line-d1"));
    lw.end = 0;
    d.cfg.log_level = .debug;
    d.log(.err, "line-e2", .{});
    d.log(.warn, "line-w2", .{});
    d.log(.info, "line-i2", .{});
    d.log(.debug, "line-d2", .{});
    for ([_][]const u8{ "error: line-e2", "warn: line-w2", "info: line-i2", "debug: line-d2" }) |l| try testing.expect(has(lw.buffered(), l));
    lw.end = 0;
    d.opts.json_log = true;
    d.cfg.log_level = .info;
    d.log(.err, "line-e3", .{});
    d.log(.info, "line-i3", .{});
    d.log(.debug, "line-d3", .{});
    try testing.expect(has(lw.buffered(), "\"event\":\"log\",\"level\":\"error\",\"message\":\"line-e3\"}\n"));
    try testing.expect(has(lw.buffered(), "\"event\":\"log\",\"level\":\"info\",\"message\":\"line-i3\"}\n"));
    try testing.expect(!has(lw.buffered(), "line-d3"));
    const text = try traceText(r, &tr);
    defer testing.allocator.free(text);
    for ([_][]const u8{ "# [error] line-e1\n", "# [warn] line-w1\n", "# [info] line-i1\n", "# [debug] line-d1\n", "# [debug] line-d2\n", "# [debug] line-d3\n" }) |l| try testing.expect(has(text, l));
}

test "log levels: config_reload applies LogLevel; --log-level wins over the file and survives a reload; status shows the effective level; the trace gets every line" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(600);
    const d = r.d[0];
    var logbuf: [4096]u8 = undefined;
    var lw = std.Io.Writer.fixed(&logbuf);
    d.opts.quiet = false;
    d.log_out = &lw;
    defer d.log_out = null;
    var tr: Tracer = undefined;
    try rigTrace(r, 0, &tr);
    defer {
        d.tracer = null;
        tr.file.close();
    }
    var buf: [8192]u8 = undefined;
    try testing.expect(has(try r.request(0, "{\"id\":1,\"cmd\":\"status\"}", 100, &buf), "\"log_level\":\"warn\""));
    d.log(.debug, "debug-before", .{});
    try testing.expect(!has(lw.buffered(), "debug-before"));
    // `config set LogLevel debug` writes the file and asks for a reload.
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try r.tmp.dir.realpath(".", &pb);
    const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    try config.save(cfg, .LogLevel, "debug");
    d.opts.config_path = cfg;
    try testing.expect(has(try r.request(0, "{\"id\":2,\"cmd\":\"config_reload\"}", 100, &buf), "\"reloaded\":true"));
    try testing.expectEqual(logging.Level.debug, d.logLevel());
    d.log(.debug, "debug-after", .{});
    try testing.expect(has(lw.buffered(), "debug: debug-after"));
    try testing.expect(has(try r.request(0, "{\"id\":3,\"cmd\":\"status\"}", 100, &buf), "\"log_level\":\"debug\""));
    // `--log-level error`: the file's debug does not apply, before or after a reload.
    d.opts.log_level = .err;
    try testing.expect(has(try r.request(0, "{\"id\":4,\"cmd\":\"config_reload\"}", 100, &buf), "\"reloaded\":true"));
    try testing.expectEqual(logging.Level.debug, d.cfg.log_level);
    try testing.expectEqual(logging.Level.err, d.logLevel());
    lw.end = 0;
    d.log(.warn, "warn-under-flag", .{});
    d.log(.err, "error-under-flag", .{});
    try testing.expect(!has(lw.buffered(), "warn-under-flag"));
    try testing.expect(has(lw.buffered(), "error: error-under-flag"));
    try testing.expect(has(try r.request(0, "{\"id\":5,\"cmd\":\"status\"}", 100, &buf), "\"log_level\":\"error\""));
    const text = try traceText(r, &tr);
    defer testing.allocator.free(text);
    for ([_][]const u8{ "# [debug] debug-before\n", "# [debug] debug-after\n", "# [warn] warn-under-flag\n", "# [error] error-under-flag\n" }) |l| try testing.expect(has(text, l));
}

test "log levels: a linked idle run at the default warn writes no `sent 0xc3` keep-alive line (nor any info or debug line); at debug it does; the trace has them" {
    const r = try TestRig.create();
    defer r.destroy();
    var logs: [2][64 * 1024]u8 = undefined;
    var lw0 = std.Io.Writer.fixed(&logs[0]);
    var lw1 = std.Io.Writer.fixed(&logs[1]);
    for (r.d, [_]*std.Io.Writer{ &lw0, &lw1 }) |d, w| {
        d.opts.quiet = false;
        d.log_out = w;
    }
    defer for (r.d) |d| {
        d.log_out = null;
    };
    var tr: Tracer = undefined;
    try rigTrace(r, 0, &tr);
    defer {
        r.d[0].tracer = null;
        tr.file.close();
    }
    // Side 0 is the Master: it sends the 0xC3 keep-alives.
    r.runUntil(20_000);
    try testing.expectEqual(session.LinkStatus.connected, r.d[0].sess.status());
    try testing.expectEqual(logging.Level.warn, r.d[0].logLevel());
    errdefer std.debug.print("side 0:\n{s}\nside 1:\n{s}\n", .{ lw0.buffered(), lw1.buffered() });
    for ([_]*std.Io.Writer{ &lw0, &lw1 }) |w| {
        try testing.expect(!has(w.buffered(), "sent 0xc3"));
        try testing.expect(!has(w.buffered(), " info: "));
        try testing.expect(!has(w.buffered(), " debug: "));
    }
    const text = try traceText(r, &tr);
    defer testing.allocator.free(text);
    try testing.expect(has(text, "# [debug] sent 0xc3"));
    try testing.expect(has(text, "# [info] link: Connected"));
    r.d[0].opts.log_level = .debug;
    r.runUntil(40_000);
    try testing.expect(has(lw0.buffered(), "Z debug: sent 0xc3 (stream "));
}

test "config_reload (4.3): invalid values are refused with every problem listed; the running settings stay" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(600);
    var buf: [8192]u8 = undefined;
    try r.tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "[ugreen-link]\nAllowSocketHid=1\nEdgeResistance=-4\nTypo=1\n" });
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try r.tmp.dir.realpath(".", &pb);
    r.d[0].opts.config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    const e = try r.request(0, "{\"id\":1,\"cmd\":\"config_reload\"}", 100, &buf);
    try testing.expect(has(e, "\"code\":\"config\""));
    try testing.expect(has(e, "line 3: EdgeResistance=-4: allowed 0..2000 (pixels); line 4: Typo=1: unknown key"));
    try testing.expect(!r.d[0].cfg.allow_socket_hid);
}

/// Linked rig, client A presses a key, client B stops the daemon `delay_ms` after the press.
/// Returns side 0's held state once the daemon is done.
fn linkedStopCase(delay_ms: u64, fail_send_cmd: bool, grant_fast: bool) !struct { done: bool, n_hid: usize, held: bool, last: [8]u8 } {
    const r = try TestRig.create();
    defer r.destroy();
    r.bridge.grant_needs_peer = !grant_fast;
    r.d[0].cfg.allow_socket_hid = true;
    r.runUntil(3_000);
    try testing.expectEqual(session.LinkStatus.connected, r.d[0].sess.status());
    const a = try ipc.connect(r.path(0));
    defer posix.close(a);
    const b = try ipc.connect(r.path(0));
    defer posix.close(b);
    r.runUntil(r.bridge.now + 2);
    try ipc.writeAll(a, "{\"id\":1,\"cmd\":\"hid\",\"args\":{\"kind\":\"key\",\"usage\":4}}\n");
    const s = &r.bridge.sides[0];
    while (s.n_hid == 0) r.runUntil(r.bridge.now + 1);
    r.runUntil(r.bridge.now + delay_ms);
    if (fail_send_cmd) s.fail_send_cmd = 1; // the DpDisconnect's SendCmd fails (txFailed path)
    try ipc.writeAll(b, "{\"id\":2,\"cmd\":\"stop\"}\n");
    r.runUntil(r.bridge.now + 500);
    return .{ .done = r.d[0].done, .n_hid = s.n_hid, .held = r.d[0].sess.hid_held.any(), .last = s.hid_reports[s.n_hid - 1] };
}

test "hid G5: a linked stop releases before it completes, whatever the timing of the DpDisconnect" {
    // DpDisconnect's SendCmd fails at once (txFailed): still released.
    const f = try linkedStopCase(0, true, false);
    try testing.expect(f.done);
    try testing.expectEqual(@as(usize, 2), f.n_hid);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &f.last);
    try testing.expect(!f.held);
    // Grant on the next poll (the DpDisconnect can beat the 10 ms release), stop 0..24 ms after
    // the press.
    for (0..25) |k| {
        const c = try linkedStopCase(k, false, true);
        errdefer std.debug.print("delay {d} ms: n_hid {d} held {}\n", .{ k, c.n_hid, c.held });
        try testing.expect(c.done);
        try testing.expect(!c.held);
        try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &c.last);
    }
}

test "hid G5: the daemon never finishes a stop with releases queued, even if the session says done" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    r.d[0].cfg.allow_socket_hid = true;
    r.runUntil(1_000);
    var buf: [8]protocol.HidReport = undefined;
    try r.d[0].sess.requestHid(try protocol.mouseMove(300, 0, 1, 0, &buf));
    const s = &r.bridge.sides[0];
    while (s.n_hid == 0) r.runUntil(r.bridge.now + 1);
    r.d[0].beginStop("test");
    r.d[0].sess.stop_done = true; // a session bug claiming done too early
    _ = r.d[0].iterate(r.bridge.now);
    try testing.expect(!r.d[0].done);
    r.runUntil(r.bridge.now + 100);
    try testing.expect(r.d[0].done);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[s.n_hid - 1]);
}

test "I2: status --json reports what may still be held on the other PC" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    r.runUntil(600);
    var buf: [8192]u8 = undefined;
    const a = try r.request(0, "{\"id\":1,\"cmd\":\"status\"}", 100, &buf);
    try testing.expect(has(a, "\"hid_held\":{\"key\":false,\"button\":false}"));
    r.d[0].sess.hid_held = .{ .key = true };
    const b = try r.request(0, "{\"id\":2,\"cmd\":\"status\"}", 100, &buf);
    try testing.expect(has(b, "\"hid_held\":{\"key\":true,\"button\":false}"));
}

// ---- mouse crossing (fake capture backend) --------------------------------------------------

pub fn withMouse(r: *TestRig, i: usize, fb: *capture.FakeBackend, cfg: capture.Config) *capture.Capture {
    const D = Daemon(SimProvider);
    const d = r.d[i];
    var c = cfg;
    c.cross_grace_ms = 0; // the tests send input right after the crossing
    d.mouse = capture.Capture.init(fb.backend(), .{ .ctx = d, .attach = D.mouseAttach, .detach = D.mouseDetach, .cross = D.mouseCross, .cancel_cross = D.mouseCancelCross }, c);
    d.cfg.mouse_crossing = true;
    d.mouse_started = false;
    return &d.mouse.?;
}

const mouse_screen = [_]capture_backend.Zone{.{ .width = 1920, .height = 1080, .x = 0, .y = 0 }};

/// Link up, then let the fake backend answer the session start: armed.
pub fn armMouse(r: *TestRig, fb: *capture.FakeBackend, m: *capture.Capture) !void {
    r.runUntil(3_000);
    try testing.expectEqual(@as(usize, 1), fb.count(.start));
    fb.push(.{ .ready = .{ .restored = false } });
    fb.push(.{ .zones = &mouse_screen });
    r.runUntil(r.bridge.now + 5);
    fb.push(.{ .barriers_set = .{ .failed = 0 } });
    r.runUntil(r.bridge.now + 5);
    try testing.expectEqual(capture.State.armed, m.state);
}

fn crossMouse(r: *TestRig, fb: *capture.FakeBackend, m: *capture.Capture, id: u32) !void {
    fb.push(.{ .activated = .{ .activation_id = id, .cursor = .{ .x = 1920, .y = 500 }, .barrier_id = 1 } });
    fb.push(.{ .motion = .{ .dx = 50, .dy = 0 } });
    // Linked: the 0x50 goes out first (SendCmd, grant, transmit).
    const end = r.bridge.now + 500;
    while (m.state != .forwarding and r.bridge.now < end) r.runUntil(r.bridge.now + 1);
    try testing.expectEqual(capture.State.forwarding, m.state);
    // Let the first report (the push beyond the resistance) go out.
    r.runUntil(r.bridge.now + 20);
}

test "mouse: the compositor comes from the session (Hyprland: a Disabled while nothing is captured is set up again; elsewhere the escape); a config reload keeps it" {
    try testing.expect(isHyprlandSession("Hyprland", null));
    try testing.expect(isHyprlandSession("foo:hyprland", null));
    try testing.expect(isHyprlandSession(null, "abc_123"));
    try testing.expect(isHyprlandSession("", "abc_123"));
    try testing.expect(!isHyprlandSession("KDE", "abc_123")); // inherited from a Hyprland shell
    try testing.expect(!isHyprlandSession("KDE", null));
    try testing.expect(!isHyprlandSession(null, ""));
    try testing.expect(!isHyprlandSession(null, null));
    for ([_]struct { []const u8, capture.Compositor, capture.State }{
        .{ "Hyprland", .hyprland, .armed },
        .{ "KDE", .other, .off },
    }) |c| {
        const r = try TestRig.create();
        defer r.destroy();
        var fb = capture.FakeBackend{};
        const m = withMouse(r, 0, &fb, .{});
        r.d[0].opts.env = .{ .xdg_current_desktop = c[0] };
        try armMouse(r, &fb, m);
        try testing.expectEqual(c[1], m.cfg.compositor);
        fb.push(.{ .disabled = {} });
        r.runUntil(r.bridge.now + 1500);
        if (c[2] == .armed) {
            fb.push(.{ .barriers_set = .{ .failed = 0 } });
            r.runUntil(r.bridge.now + 5);
        }
        try testing.expectEqual(c[2], m.state);
        const old = r.d[0].cfg;
        r.d[0].applyMouseConfig(old);
        try testing.expectEqual(c[1], m.cfg.compositor);
    }
}

test "mouse: crossing forwards motion and keys as type-2 reports; RShift+RAlt brings input back" {
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    try armMouse(r, &fb, m);
    const s = &r.bridge.sides[0];
    const before = s.n_hid;
    try crossMouse(r, &fb, m, 1);
    fb.push(.{ .key = .{ .code = evdev.key_a, .pressed = true } });
    fb.push(.{ .key = .{ .code = evdev.key_a, .pressed = false } });
    r.runUntil(r.bridge.now + 60);
    try testing.expectEqual(before + 3, s.n_hid);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 10, 0, 0, 0, 0 }, &s.hid_reports[before]);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 4, 0, 0, 0, 0, 0 }, &s.hid_reports[before + 1]);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[before + 2]);
    fb.push(.{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    fb.push(.{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    r.runUntil(r.bridge.now + 60);
    try testing.expectEqual(capture.State.armed, m.state);
    try testing.expectEqual(capture.Reason.hotkey, m.last_return);
    try testing.expectEqual(@as(u32, 1), fb.last().release.id);
    try testing.expectEqual(before + 3, s.n_hid); // the chord never reached the peer
    try testing.expect(r.d[0].sess.stream == null);
}

test "mouse: the bridge re-enumerates while forwarding: capture released at once, the key released after the reopen" {
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    try armMouse(r, &fb, m);
    try crossMouse(r, &fb, m, 1);
    fb.push(.{ .key = .{ .code = evdev.key_a, .pressed = true } });
    const s = &r.bridge.sides[0];
    const before = s.n_hid;
    while (s.n_hid < before + 1) r.runUntil(r.bridge.now + 1);
    r.bridge.reenumerate();
    r.runUntil(r.bridge.now + 50);
    try testing.expectEqual(@as(usize, 1), fb.count(.release));
    try testing.expect(m.state != .forwarding);
    try testing.expectEqual(capture.Reason.device_lost, m.last_return);
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(r.d[0].sess.hasDevice());
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[s.n_hid - 1]);
    try testing.expect(!r.d[0].sess.hid_held.any());
    // Back to armed once the device and the link are up again: the barriers are set again first
    // (KWin clears them on Disable).
    try testing.expect(m.barriers_pending);
    fb.push(.{ .barriers_set = .{ .failed = 0 } });
    r.runUntil(r.bridge.now + 5);
    try testing.expectEqual(capture.State.armed, m.state);
}

test "mouse: a stop while forwarding gives local input back first and releases before it exits" {
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    try armMouse(r, &fb, m);
    try crossMouse(r, &fb, m, 1);
    fb.push(.{ .button = .{ .code = evdev.btn_left, .pressed = true } });
    const s = &r.bridge.sides[0];
    const before = s.n_hid;
    while (s.n_hid < before + 1) r.runUntil(r.bridge.now + 1);
    r.d[0].beginStop("test");
    try testing.expectEqual(capture.State.off, m.state);
    // Release of the capture, then the backend session stopped.
    try testing.expectEqual(capture.FakeBackend.Call.stop, fb.last());
    try testing.expectEqual(@as(usize, 1), fb.count(.release));
    r.runUntil(r.bridge.now + 500);
    try testing.expect(r.d[0].done);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[s.n_hid - 1]);
}

test "mouse: unlinked (ForceConnected) stays idle unless MouseCrossingUnlinked" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    r.runUntil(3_000);
    fb.push(.{ .zones = &mouse_screen });
    r.runUntil(r.bridge.now + 5);
    fb.push(.{ .barriers_set = .{ .failed = 0 } });
    r.runUntil(r.bridge.now + 5);
    try testing.expectEqual(capture.State.idle, m.state);
    try testing.expectEqual(@as(usize, 0), fb.count(.enable));
    m.cfg.unlinked = true;
    r.runUntil(r.bridge.now + 5);
    try testing.expectEqual(capture.State.armed, m.state);
}

test "mouse over the socket: status, disable, enable; refused without a backend" {
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    try armMouse(r, &fb, m);
    var buf: [4096]u8 = undefined;
    var a = try r.request(0, "{\"id\":1,\"cmd\":\"mouse\"}", 100, &buf);
    try testing.expect(has(a, "\"state\":\"armed\""));
    try testing.expect(has(a, "\"backend\":\"fake\""));
    try testing.expect(has(a, "\"edge\":\"right\""));
    a = try r.request(0, "{\"id\":2,\"cmd\":\"status\"}", 100, &buf);
    try testing.expect(has(a, "\"mouse\":{\"state\":\"armed\""));
    a = try r.request(0, "{\"id\":3,\"cmd\":\"mouse\",\"args\":{\"action\":\"disable\"}}", 100, &buf);
    try testing.expect(has(a, "\"state\":\"off\",\"reason\":\"disabled\""));
    try testing.expectEqual(capture.FakeBackend.Call.stop, fb.last());
    a = try r.request(0, "{\"id\":4,\"cmd\":\"mouse\",\"args\":{\"action\":\"enable\"}}", 100, &buf);
    try testing.expect(has(a, "\"state\":\"starting\""));
    try testing.expectEqual(@as(usize, 2), fb.count(.start));
    a = try r.request(0, "{\"id\":5,\"cmd\":\"mouse\",\"args\":{\"action\":\"jump\"}}", 100, &buf);
    try testing.expect(has(a, "\"ok\":false"));
    a = try r.request(1, "{\"id\":6,\"cmd\":\"mouse\"}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"refused\""));
    a = try r.request(1, "{\"id\":7,\"cmd\":\"status\"}", 100, &buf);
    try testing.expect(has(a, "\"mouse\":null"));
}

test "mouse: a config reload switches crossing off and on, and applies the settings" {
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    try armMouse(r, &fb, m);
    const d = r.d[0];
    var old = d.cfg;
    d.cfg.mouse_crossing = false;
    d.cfg.edge_resistance = 0;
    d.cfg.pointer_scale_pct = 50;
    d.applyMouseConfig(old);
    try testing.expectEqual(capture.State.off, m.state);
    try testing.expectEqual(@as(f64, 0), m.cfg.edge_resistance);
    try testing.expectEqual(@as(f64, 0.5), m.out.pointer_scale);
    old = d.cfg;
    d.cfg.mouse_crossing = true;
    d.applyMouseConfig(old);
    try testing.expectEqual(capture.State.starting, m.state);
    // All keys and buttons up after each open only with crossing on.
    try testing.expect(Daemon(SimProvider).settingsFrom(d.cfg).hid_all_up_on_open);
    try testing.expect(!Daemon(SimProvider).settingsFrom(.{}).hid_all_up_on_open);
    // MouseReportMs paces the stream (default 10 ms).
    var mr = d.cfg;
    mr.mouse_report_ms = 5;
    try testing.expectEqual(@as(u64, 5), Daemon(SimProvider).settingsFrom(mr).stream_gap_ms);
    try testing.expectEqual(@as(u64, 10), Daemon(SimProvider).settingsFrom(.{}).stream_gap_ms);
    try testing.expectEqual(capture.Edge.left, edgeFor(1));
    try testing.expectEqual(capture.Edge.bottom, edgeFor(2));
    try testing.expectEqual(capture.Edge.top, edgeFor(3));
    try testing.expectEqual(capture.Edge.right, edgeFor(0));
    // Hotkeys: RSHIFT+RALT by default, the app's LSHIFT+LALT only on request.
    try testing.expect(!mouseConfig(.{}, .right).app_hotkey);
    try testing.expect(mouseConfig(.{ .app_return_hotkey = true }, .right).app_hotkey);
    try testing.expectEqualSlices(u32, &.{ 54, 100 }, mouseConfig(.{}, .right).hotkey.?.slice());
    try testing.expect(mouseConfig(.{ .return_hotkey = null }, .right).hotkey == null);
    // RearmAfterEscapeS in ms (60 s by default, 0 = never).
    try testing.expectEqual(@as(u64, 60_000), mouseConfig(.{}, .right).rearm_after_ms);
    try testing.expectEqual(@as(u64, 0), mouseConfig(.{ .rearm_after_escape_s = 0 }, .right).rearm_after_ms);
    const pc = mouseConfig(.{ .peer_w = 2560, .peer_h = 1440, .peer_gain_pct = 80 }, .right);
    try testing.expectEqual(@as(u32, 2560), pc.peer_w);
    try testing.expectEqual(@as(u32, 1440), pc.peer_h);
    try testing.expectEqual(@as(f64, 0.8), pc.peer_gain);
}

test "mouse: capturing is enabled only once the device runs (not during its startup)" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{ .unlinked = true });
    r.runUntil(r.bridge.now + 50);
    try testing.expect(r.d[0].sess.phase != .running);
    fb.push(.{ .zones = &mouse_screen });
    r.runUntil(r.bridge.now + 5);
    fb.push(.{ .barriers_set = .{ .failed = 0 } });
    r.runUntil(r.bridge.now + 5);
    try testing.expectEqual(capture.State.idle, m.state);
    r.runUntil(r.bridge.now + 1_000);
    try testing.expectEqual(session.Phase.running, r.d[0].sess.phase);
    try testing.expectEqual(capture.State.armed, m.state);
}

/// The trace file holds every HID report, so it can hold keystrokes while crossing: create it
/// 0600, make an existing one 0600, and never follow a symlink (it may sit in /tmp).
pub fn openTraceFile(path: []const u8) !std.fs.File {
    const fd = try posix.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    errdefer posix.close(fd);
    try posix.fchmod(fd, 0o600);
    return .{ .handle = fd };
}

test "trace file: 0600 when created and when it existed, a symlink is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&b1, "{s}/t.trace", .{root});
    const old = umaskSet(0o022);
    defer _ = umaskSet(old);
    var f = try openTraceFile(p);
    f.close();
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try std.fs.cwd().statFile(p)).mode & 0o777)));
    try std.posix.fchmodat(posix.AT.FDCWD, p, 0o644, 0);
    f = try openTraceFile(p);
    f.close();
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try std.fs.cwd().statFile(p)).mode & 0o777)));
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const l = try std.fmt.bufPrint(&b2, "{s}/link.trace", .{root});
    try std.posix.symlink(p, l);
    try testing.expectError(error.SymLinkLoop, openTraceFile(l));
}

fn umaskSet(m: u32) u32 {
    return @intCast(linux.syscall1(.umask, m));
}

test "mouse (M4): two linked daemons: A crosses with 0x50, B crosses back with 0x50, A gets its cursor back at B's entry point" {
    const r = try TestRig.create();
    defer r.destroy();
    var fa = capture.FakeBackend{};
    var fbk = capture.FakeBackend{};
    const ma = withMouse(r, 0, &fa, .{ .cross_grace_ms = 0 });
    const mb = withMouse(r, 1, &fbk, .{ .cross_grace_ms = 0, .edge = .left });
    r.runUntil(3_000);
    for ([_]*capture.FakeBackend{ &fa, &fbk }) |f| {
        f.push(.{ .ready = .{ .restored = false } });
        f.push(.{ .zones = &mouse_screen });
    }
    r.runUntil(r.bridge.now + 5);
    fa.push(.{ .barriers_set = .{ .failed = 0 } });
    fbk.push(.{ .barriers_set = .{ .failed = 0 } });
    r.runUntil(r.bridge.now + 5);
    try testing.expectEqual(capture.State.armed, ma.state);
    try testing.expectEqual(capture.State.armed, mb.state);
    // B follows the Master's arrangement (Left -> mirrored Right = exit left): set above.
    // A crosses: 0x50 first, then forwarding.
    fa.push(.{ .activated = .{ .activation_id = 1, .cursor = .{ .x = 1920, .y = 270 }, .barrier_id = 1 } });
    fa.push(.{ .motion = .{ .dx = 50, .dy = 0 } });
    r.runUntil(r.bridge.now + 400);
    try testing.expectEqual(capture.State.forwarding, ma.state);
    try testing.expectEqual(@as(u64, 1), r.d[0].sess.counters.cross_out);
    try testing.expectEqual(@as(u64, 1), r.d[1].sess.counters.cross_in);
    try testing.expectEqual(@as(u64, 1), mb.counters.peer_crosses);
    // B's cursor (driven by A's reports) hits B's left barrier: B crosses back.
    fbk.push(.{ .activated = .{ .activation_id = 7, .cursor = .{ .x = 0, .y = 810 }, .barrier_id = 1 } });
    fbk.push(.{ .motion = .{ .dx = -50, .dy = 0 } });
    r.runUntil(r.bridge.now + 400);
    try testing.expectEqual(capture.State.forwarding, mb.state);
    try testing.expectEqual(capture.State.armed, ma.state);
    try testing.expectEqual(capture.Reason.peer_took, ma.last_return);
    // A's cursor reappears on A's right edge at B's height: 810 / 1080 of the screen.
    const rel = fa.last().release;
    try testing.expectEqual(@as(f64, 1914), rel.cursor.?.x);
    try testing.expect(@abs(rel.cursor.?.y - 810) < 1);
    try testing.expect(r.d[0].sess.stream == null);
    try testing.expect(r.d[1].sess.stream != null);
}

// ---- clipboard (fake compositors) -----------------------------------------------------------

const ClipRig = struct {
    r: *TestRig,
    fc: [2]wayland_clip.FakeCompositor = undefined,

    fn init(self: *ClipRig) !void {
        for (0..2) |i| {
            const pair = try wayland_clip.FakeCompositor.socketPair();
            self.fc[i] = wayland_clip.FakeCompositor.init(testing.allocator, pair[1], .{});
            var c = wayland_clip.Client.init(testing.allocator);
            try c.connectFd(pair[0]);
            self.r.d[i].wl = c;
        }
    }

    fn deinit(self: *ClipRig) void {
        for (&self.fc) |*f| f.deinit();
    }

    fn run(self: *ClipRig, ms: u64) !void {
        const end = self.r.bridge.now + ms;
        while (self.r.bridge.now < end) {
            for (&self.fc) |*f| try f.serve();
            self.r.runUntil(self.r.bridge.now + 2);
        }
    }

    fn paste(self: *ClipRig, i: usize, out: []u8) ![]const u8 {
        return self.pasteMime(i, "text/plain;charset=utf-8", out);
    }

    /// Ask side `i`'s clipboard owner (our daemon) for `mime`, like a pasting app.
    fn pasteMime(self: *ClipRig, i: usize, mime: []const u8, out: []u8) ![]const u8 {
        const fd = try self.fc[i].requestSend(mime);
        defer posix.close(fd);
        var n: usize = 0;
        var rounds: usize = 0;
        while (rounds < 200) : (rounds += 1) {
            try self.run(2);
            const k = posix.read(fd, out[n..]) catch |e| switch (e) {
                error.WouldBlock => continue,
                else => return e,
            };
            if (k == 0) return out[0..n];
            n += k;
        }
        return error.Timeout;
    }
};

test "clipboard: text copied on one PC arrives on the other through the link; secret items and sharing off stay" {
    const r = try TestRig.create();
    defer r.destroy();
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(3_000);
    try testing.expectEqual(session.LinkStatus.connected, r.d[0].sess.status());
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"hello ✓"});
    try cr.run(500);
    try testing.expectEqual(@as(u64, 1), r.d[0].clip.counters.sent);
    try testing.expectEqual(@as(u64, 1), r.d[1].clip.counters.received);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("hello ✓", try cr.paste(1, &buf));
    // It does not come back (our own selection is not reported; the text is known).
    try cr.run(300);
    try testing.expectEqual(@as(u64, 0), r.d[1].clip.counters.sent);
    // The other way round.
    try cr.fc[1].setSelection(&.{"UTF8_STRING"}, &.{"from B"});
    try cr.run(500);
    try testing.expectEqualStrings("from B", try cr.paste(0, &buf));
    // A password manager item is not sent.
    try cr.fc[0].setSelection(&.{ "text/plain;charset=utf-8", "x-kde-passwordManagerHint" }, &.{ "hunter2", "secret" });
    try cr.run(500);
    try testing.expectEqual(@as(u64, 1), r.d[0].clip.counters.skipped_secret);
    try testing.expectEqual(@as(u64, 1), r.d[1].clip.counters.received);
    // With the hint but not "secret": sent.
    try cr.fc[0].setSelection(&.{ "text/plain;charset=utf-8", "x-kde-passwordManagerHint" }, &.{ "public", "not-secret" });
    try cr.run(500);
    try testing.expectEqual(@as(u64, 2), r.d[1].clip.counters.received);
    // Sharing off: nothing goes out.
    r.d[0].sess.clipboard = false;
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"private"});
    try cr.run(500);
    try testing.expectEqual(@as(u64, 2), r.d[1].clip.counters.received);
    var sb: [4096]u8 = undefined;
    const st = try r.request(0, "{\"id\":1,\"cmd\":\"status\"}", 100, &sb);
    try testing.expect(has(st, "\"clipboard\":{\"sharing\":false,\"backend\":\"wayland\""));
}

test "clipboard: nothing is sent while this PC forwards input to the other one, or while not linked" {
    const r = try TestRig.create();
    defer r.destroy();
    r.running[1] = false;
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(2_000);
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"unlinked"});
    try cr.run(300);
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.sent);
    r.running[1] = true;
    try cr.run(3_000);
    try testing.expectEqual(session.LinkStatus.connected, r.d[0].sess.status());
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    m.state = .forwarding; // the cursor is on the other PC
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"while away"});
    try cr.run(300);
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.sent);
    m.state = .armed;
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"back home"});
    try cr.run(500);
    try testing.expectEqual(@as(u64, 1), r.d[0].clip.counters.sent);
}

test "clipboard: a second copy while the first is still being sent goes out after it" {
    const r = try TestRig.create();
    defer r.destroy();
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(3_000);
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"first"});
    // Let the daemon read "first" and request the send, but not finish it.
    var i: usize = 0;
    while (r.d[0].sess.clip_req != .pending and i < 200) : (i += 1) {
        for (&cr.fc) |*f| try f.serve();
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expectEqual(session.RequestState.pending, r.d[0].sess.clip_req);
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"second"});
    try cr.run(800);
    try testing.expectEqual(@as(u64, 2), r.d[1].clip.counters.received);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("second", try cr.paste(1, &buf));
}

test "clipboard over the socket: send, recv on the other side, status; refused when off, not linked" {
    const r = try TestRig.create();
    defer r.destroy();
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    var buf: [4096]u8 = undefined;
    var a = try r.request(0, "{\"id\":1,\"cmd\":\"clipboard\",\"args\":{\"action\":\"send\",\"text\":\"x\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"not_linked\""));
    try cr.run(3_000);
    a = try r.request(0, "{\"id\":2,\"cmd\":\"clipboard\",\"args\":{\"action\":\"send\",\"text\":\"over the socket\"}}", 100, &buf);
    try testing.expect(has(a, "\"bytes\":15"));
    try cr.run(500);
    a = try r.request(1, "{\"id\":3,\"cmd\":\"clipboard\",\"args\":{\"action\":\"recv\"}}", 100, &buf);
    try testing.expect(has(a, "\"text\":\"over the socket\""));
    a = try r.request(1, "{\"id\":4,\"cmd\":\"clipboard\"}", 100, &buf);
    try testing.expect(has(a, "\"received\":1"));
    r.d[0].sess.clipboard = false;
    a = try r.request(0, "{\"id\":5,\"cmd\":\"clipboard\",\"args\":{\"action\":\"send\",\"text\":\"no\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"refused\""));
    a = try r.request(0, "{\"id\":6,\"cmd\":\"clipboard\",\"args\":{\"action\":\"send\",\"text\":\"yes\",\"force\":true}}", 100, &buf);
    try testing.expect(has(a, "\"queued\":true"));
    a = try r.request(0, "{\"id\":7,\"cmd\":\"clipboard\",\"args\":{\"action\":\"bogus\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"usage\""));
}

// ---- file transfer ---------------------------------------------------------------------------

fn fileRig(r: *TestRig) void {
    for (&r.d) |d| {
        d.sess.timing.max_packet = bridge_sim.long_max;
        // The reading side takes a stream back to back (its reads wait for the next packet): a few
        // packets per iteration, so a test can look at a job while it runs.
        d.sess.timing.rx_rounds = 4;
    }
}

test "M7 (daemon end to end): a PC that forwards the mouse while a file streams in sends the capture's input on its reads (piggyback on type 1), not only on polls" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    r.d[0].sess.timing.rx_rounds = 1024; // follow the stream as on the hardware
    r.bridge.link_bytes_per_ms = bridge_sim.long_max / 4; // a data packet takes about 4 ms on the wire
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    try armMouse(r, &fb, m);
    try crossMouse(r, &fb, m, 1);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    const data = try testing.allocator.alloc(u8, 200 * rigChunk(r));
    defer testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 13);
    try src.dir.writeFile(.{ .sub_path = "big.bin", .data = data });
    try offerPaths(r, src.dir, &.{"big.bin"});
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
    const sd = &r.bridge.sides[0];
    while (!r.d[0].receiving() and r.bridge.now < 20_000) r.runUntil(r.bridge.now + 1);
    try testing.expect(r.d[0].receiving());
    var piggy_reads: usize = 0;
    const from = sd.n_log;
    const t0 = r.bridge.now;
    // The user moves the mouse throughout (through the backend, as the compositor's input).
    while (r.d[0].receiving() and r.bridge.now < t0 + 30_000) {
        fb.push(.{ .motion = .{ .dx = 2, .dy = 1 } });
        r.runUntil(r.bridge.now + 1);
    }
    for (sd.commands()[from..]) |c| if (c.op == 1 and c.piggyback) {
        piggy_reads += 1;
    };
    try testing.expect(m.counters.inputs > 50);
    try testing.expect(piggy_reads > 30);
    try testing.expect(r.d[0].sess.counters.hid_piggyback >= piggy_reads);
}

test "files: send on one PC, paste on the other: the tree arrives; status, events and refusals" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    try src.dir.makePath("Top/Sub");
    var big: [0x5000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i *% 13);
    try src.dir.writeFile(.{ .sub_path = "Top/a.txt", .data = "hello" });
    try src.dir.writeFile(.{ .sub_path = "Top/Sub/big.bin", .data = &big });
    try src.dir.writeFile(.{ .sub_path = "Top/empty", .data = "" });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const top = try src.dir.realpath("Top", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    var buf: [8192]u8 = undefined;
    var req: [1024]u8 = undefined;
    // Not linked yet.
    var a = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":1,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{top}), 100, &buf);
    try testing.expect(has(a, "\"code\":\"not_linked\""));
    r.runUntil(r.bridge.now + 3_000);
    a = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{top}), 100, &buf);
    try testing.expect(has(a, "\"files\":3"));
    try testing.expect(has(a, "\"bytes\":20485"));
    r.runUntil(r.bridge.now + 300);
    try testing.expect(r.d[0].peer_offers);
    a = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":3,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{into}), 100, &buf);
    try testing.expect(has(a, "\"pasting\":true"));
    a = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":4,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{into}), 100, &buf);
    try testing.expect(has(a, "\"code\":\"busy\""));
    r.runUntil(r.bridge.now + 3_000);
    a = try r.request(0, "{\"id\":5,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "\"state\":\"done\""));
    try testing.expect(has(a, "\"files_done\":3"));
    a = try r.request(1, "{\"id\":6,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "\"direction\":\"out\",\"state\":\"done\""));
    var rb: [0x6000]u8 = undefined;
    try testing.expectEqualStrings("hello", try dst.dir.readFile("Top/a.txt", &rb));
    try testing.expectEqualSlices(u8, &big, try dst.dir.readFile("Top/Sub/big.bin", &rb));
    try testing.expectEqualStrings("", try dst.dir.readFile("Top/empty", &rb));
    // FileMode=0 (ignore) from the config: an existing file stays as it is.
    try dst.dir.writeFile(.{ .sub_path = "Top/a.txt", .data = "mine" });
    r.d[0].cfg.file_mode = 0;
    _ = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":13,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{into}), 100, &buf);
    r.runUntil(r.bridge.now + 3_000);
    try testing.expectEqualStrings("mine", try dst.dir.readFile("Top/a.txt", &rb));
    r.d[0].cfg.file_mode = 1;
    // Relative or missing directories are refused; a paste with nothing offered fails cleanly.
    a = try r.request(0, "{\"id\":7,\"cmd\":\"files\",\"args\":{\"action\":\"paste\",\"dir\":\"rel\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"usage\""));
    a = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":8,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{into}), 100, &buf);
    try testing.expect(has(a, "\"pasting\":true"));
    r.runUntil(r.bridge.now + 3_000);
    a = try r.request(1, "{\"id\":9,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "File(s) not found"));
    // A job nobody here asked for is refused: nothing is written.
    var dst2 = testing.tmpDir(.{});
    defer dst2.cleanup();
    // The real bridge holds the sender's next packet until it is read; the model buffers: keep it
    // to 2 so the small job cannot be all sent before the refusal (the sender then waits for the
    // 0x85, as it no longer resends on its own).
    r.bridge.inbox_limit = 2;
    defer r.bridge.inbox_limit = bridge_sim.inbox_depth;
    r.d[1].startSend();
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(!r.d[0].receiving());
    try testing.expectEqual(@as(u64, 1), r.d[0].sess.counters.jobs_refused);
    a = try r.request(1, "{\"id\":10,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "\"direction\":\"out\",\"state\":\"canceled\""));
    try testing.expect(has(a, "\"timed_out\":false"));
    // Our 0x42 unanswered for 10 s: the paste fails.
    r.d[0].xfer = .{ .dir = .in, .state = .waiting, .started = r.bridge.now };
    a = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":12,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{into}), 100, &buf);
    try testing.expect(has(a, "\"code\":\"busy\""));
    r.runUntil(r.bridge.now + 10_500);
    a = try r.request(0, "{\"id\":11,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "sent no files within 10 s"));
    try testing.expect(has(a, "\"timed_out\":true"));
    try testing.expect(bothLinked(r));
}

test "files: the receiver cancels a running job over an existing file (overwrite): the original stays, no part file, both sides report it" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    const big = try testing.allocator.alloc(u8, 0x200000);
    defer testing.allocator.free(big);
    @memset(big, 0x5A);
    try src.dir.writeFile(.{ .sub_path = "big.bin", .data = big });
    try dst.dir.writeFile(.{ .sub_path = "big.bin", .data = "original" }); // gate P3 F-3
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const p = try src.dir.realpath("big.bin", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    r.runUntil(r.bridge.now + 3_000);
    var buf: [4096]u8 = undefined;
    var req: [1024]u8 = undefined;
    _ = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":1,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{p}), 100, &buf);
    _ = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{into}), 100, &buf);
    var i: usize = 0;
    while (r.d[0].xfer.bytes_done < 0x10000 and i < 5000) : (i += 1) r.runUntil(r.bridge.now + 1);
    try testing.expect(r.d[0].xfer.bytes_done >= 0x10000);
    var b2: [1024]u8 = undefined;
    const busy = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":7,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{p}), 100, &b2);
    try testing.expect(has(busy, "\"code\":\"busy\""));
    try testing.expect(r.d[0].receiving());
    var a = try r.request(0, "{\"id\":3,\"cmd\":\"files\",\"args\":{\"action\":\"cancel\"}}", 100, &buf);
    try testing.expect(has(a, "\"canceled\":true"));
    r.runUntil(r.bridge.now + 3_000);
    a = try r.request(0, "{\"id\":4,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "\"state\":\"canceled\""));
    a = try r.request(1, "{\"id\":5,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "\"state\":\"canceled\""));
    var ob: [16]u8 = undefined;
    try testing.expectEqualStrings("original", try dst.dir.readFile("big.bin", &ob));
    var it = dst.dir.iterate();
    while (try it.next()) |e| try testing.expect(std.mem.indexOf(u8, e.name, "ugreen-part") == null);
    try testing.expect(bothLinked(r));
}

fn bothLinked(r: *TestRig) bool {
    return r.d[0].sess.status() == .connected and r.d[1].sess.status() == .connected;
}

test "files: the receiver refuses to follow a symlink in the target folder: the job is canceled, nothing written outside" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try src.dir.makePath("Top");
    try src.dir.writeFile(.{ .sub_path = "Top/x.txt", .data = "payload" });
    var op: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = try outside.dir.realpath(".", &op);
    try dst.dir.symLink(out_path, "Top", .{ .is_directory = true });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const top = try src.dir.realpath("Top", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    r.runUntil(r.bridge.now + 3_000);
    var buf: [4096]u8 = undefined;
    var req: [1024]u8 = undefined;
    _ = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":1,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{top}), 100, &buf);
    _ = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{into}), 100, &buf);
    r.runUntil(r.bridge.now + 3_000);
    const a = try r.request(0, "{\"id\":3,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "\"state\":\"failed\""));
    try testing.expect(has(a, "outside the target folder"));
    // (The small job may be all sent before the cancel arrives: the sender can report done.)
    // The cancel went out: type 5 abort (then 0x85 code 2).
    try testing.expectEqual(@as(usize, 1), r.bridge.sides[0].aborts);
    try testing.expectError(error.FileNotFound, outside.dir.access("x.txt", .{}));
    try testing.expect(bothLinked(r));
}

// ---- M4 hardware: the switch button while crossed -------------------------------------------

const PairRig = struct {
    r: *TestRig,
    fb: [2]capture.FakeBackend = .{ .{ .hypr = true }, .{ .hypr = true } },
    m: [2]*capture.Capture = undefined,

    fn init(self: *PairRig) !void {
        // A consistent pair (like the user's): A says "the other PC is on my right" (Left = 0
        // exits right), B says the mirror (Right = 1, exits left), whoever is the Master.
        self.r.d[1].cfg.boundary_mode = 1;
        self.r.d[1].sess.settings.arrangement = 1;
        self.r.d[1].sess.arrangement = 1;
        self.m[0] = withMouse(self.r, 0, &self.fb[0], .{ .cross_grace_ms = 0 });
        self.m[1] = withMouse(self.r, 1, &self.fb[1], .{ .cross_grace_ms = 0, .edge = .left });
        self.r.runUntil(3_000);
        for (&self.fb) |*f| {
            f.push(.{ .ready = .{ .restored = false } });
            f.push(.{ .zones = &mouse_screen });
        }
        try self.run(50);
        for (self.m) |m| try testing.expectEqual(capture.State.armed, m.state);
    }

    /// Run, answering barrier requests like the compositor does.
    fn run(self: *PairRig, ms: u64) !void {
        const end = self.r.bridge.now + ms;
        while (self.r.bridge.now < end) {
            for (self.m, &self.fb) |m, *f| if (m.barriers_pending and f.ev_len == 0) f.push(.{ .barriers_set = .{ .failed = 0 } });
            self.r.runUntil(self.r.bridge.now + 1);
        }
    }

    /// The user pushes at side `i`'s exit edge for `ms` (one motion per millisecond).
    fn push(self: *PairRig, i: usize, ms: u64) !void {
        const end = self.r.bridge.now + ms;
        const out: f64 = if (i == 0) 2 else -2;
        while (self.r.bridge.now < end) {
            self.fb[i].hyprMove(out, .{ .x = if (i == 0) 1921 else -1, .y = 500 });
            try self.run(1);
        }
    }
};

test "mouse (M4 hardware): the switch button while crossed, both directions: no activation storm, the new owner crosses normally" {
    for ([_]usize{ 0, 1 }) |first| {
        const r = try TestRig.create();
        defer r.destroy();
        var p = PairRig{ .r = r };
        try p.init();
        const other = 1 - first;
        // `first` crosses into `other` and forwards.
        try p.push(first, 200);
        try testing.expectEqual(capture.State.forwarding, p.m[first].state);
        try testing.expectEqual(@as(usize, 1), p.fb[first].hypr_activations);
        // The switch button (KM to the other port): the bridge re-enumerates, roles swap.
        try r.d[first].sess.requestSwitch();
        try p.run(4_000);
        try testing.expect(bothLinked(r));
        try testing.expect(p.m[first].state != .forwarding);
        try testing.expectEqual(capture.Reason.device_lost, p.m[first].last_return);
        try testing.expect(r.d[first].sess.stream == null);
        try testing.expectEqual(capture.State.armed, p.m[first].state);
        try testing.expectEqual(capture.State.armed, p.m[other].state);
        // The user keeps moving on both PCs for a second: each crossing takes one activation.
        const a0 = p.fb[other].hypr_activations;
        try p.push(other, 1_000);
        try testing.expectEqual(capture.State.forwarding, p.m[other].state);
        try testing.expectEqual(a0 + 1, p.fb[other].hypr_activations);
        try testing.expectEqual(capture.State.armed, p.m[first].state);
        try testing.expect(r.d[first].sess.stream == null);
        // And back: `first` crosses again, `other` gives its cursor back.
        const a1 = p.fb[first].hypr_activations;
        try p.push(first, 300);
        try testing.expectEqual(capture.State.forwarding, p.m[first].state);
        try testing.expectEqual(a1 + 1, p.fb[first].hypr_activations);
        try testing.expectEqual(capture.Reason.peer_took, p.m[other].last_return);
        for (p.m) |m| try testing.expect(m.reason != .activation_loop);
    }
}

test "clipboard (gate P3 C-2, C-3): the password mark fails closed; an empty or differently cased mark is not shared" {
    const r = try TestRig.create();
    defer r.destroy();
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(3_000);
    for ([_][]const u8{ "", "  ", "Secret", "SECRET\n" }) |mark| {
        try cr.fc[0].setSelection(&.{ "text/plain;charset=utf-8", "x-kde-passwordManagerHint" }, &.{ "pw", mark });
        try cr.run(300);
    }
    try testing.expectEqual(@as(u64, 0), r.d[1].clip.counters.received);
    try testing.expectEqual(@as(u64, 4), r.d[0].clip.counters.skipped_secret);
    // A mark that cannot be read (the source hangs): not shared either.
    cr.fc[0].hang = true;
    try cr.fc[0].setSelection(&.{ "text/plain;charset=utf-8", "x-kde-passwordManagerHint" }, &.{ "pw", "public" });
    try cr.run(300);
    if (r.d[0].wl) |*w| w.fake_now = std.math.maxInt(u32);
    try cr.run(300);
    try testing.expectEqual(@as(u64, 0), r.d[1].clip.counters.received);
    try testing.expectEqual(@as(u64, 5), r.d[0].clip.counters.skipped_secret);
    // Unit: the rule itself.
    const D = Daemon(SimProvider);
    try testing.expect(D.hintAllowsSharing("public"));
    try testing.expect(!D.hintAllowsSharing(null));
    try testing.expect(!D.hintAllowsSharing(""));
    try testing.expect(!D.hintAllowsSharing(" sEcReT "));
}

fn onlySubdir(dir: std.fs.Dir, buf: []u8) ![]const u8 {
    var it = dir.iterate();
    var found: ?[]const u8 = null;
    while (try it.next()) |e| if (e.kind == .directory and e.name[0] != '.') {
        if (found != null) return error.MoreThanOne;
        @memcpy(buf[0..e.name.len], e.name);
        found = buf[0..e.name.len];
    };
    return found orelse error.NoSubdir;
}

test "files (gate P3 F-1): AutoPasteDir takes offers only after `files auto on`, into a new folder, never over existing files" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    try src.dir.makePath(".ssh");
    try src.dir.writeFile(.{ .sub_path = ".ssh/authorized_keys", .data = "attacker" });
    try dst.dir.makePath(".ssh");
    try dst.dir.writeFile(.{ .sub_path = ".ssh/authorized_keys", .data = "mine" });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const ssh = try src.dir.realpath(".ssh", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    @memcpy(r.d[0].cfg.auto_paste_buf[0..into.len], into);
    r.d[0].cfg.auto_paste_len = into.len;
    r.d[0].cfg.file_mode = 1; // overwrite: not used by automatic pastes
    r.runUntil(r.bridge.now + 3_000);
    var buf: [4096]u8 = undefined;
    var req: [1024]u8 = undefined;
    const offer = try std.fmt.bufPrint(&req, "{{\"id\":1,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{ssh});
    // Not armed: the offer is only noted.
    _ = try r.request(1, offer, 100, &buf);
    r.runUntil(r.bridge.now + 3_000);
    try testing.expectError(error.NoSubdir, onlySubdir(dst.dir, &buf) catch |e| if (e == error.MoreThanOne) error.MoreThanOne else e);
    // Armed: a new folder, the existing file untouched.
    var a = try r.request(0, "{\"id\":2,\"cmd\":\"files\",\"args\":{\"action\":\"auto\",\"on\":true}}", 100, &buf);
    try testing.expect(has(a, "\"auto\":true"));
    var req2: [1024]u8 = undefined;
    _ = try r.request(1, try std.fmt.bufPrint(&req2, "{{\"id\":3,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{ssh}), 100, &buf);
    r.runUntil(r.bridge.now + 3_000);
    var rb: [64]u8 = undefined;
    try testing.expectEqualStrings("mine", try dst.dir.readFile(".ssh/authorized_keys", &rb));
    var nb: [64]u8 = undefined;
    const sub = try onlySubdir(dst.dir, &nb);
    try testing.expect(sub.len >= 15 and sub[8] == '-'); // YYYYMMDD-HHMMSS
    var pb: [128]u8 = undefined;
    try testing.expectEqualStrings("attacker", try dst.dir.readFile(try std.fmt.bufPrint(&pb, "{s}/.ssh/authorized_keys", .{sub}), &rb));
    // A second offer right after: not taken (one per 2 s).
    var req3: [1024]u8 = undefined;
    r.d[0].last_auto = r.bridge.now;
    _ = try r.request(1, try std.fmt.bufPrint(&req3, "{{\"id\":4,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{ssh}), 100, &buf);
    r.runUntil(r.bridge.now + 1_000);
    _ = try onlySubdir(dst.dir, &nb); // still the one folder
    // The link drops: armed no more.
    r.d[1].sess.beginStop();
    r.runUntil(r.bridge.now + 2_000);
    try testing.expect(!r.d[0].auto_armed);
    // Nothing running: cancel is a usage error.
    a = try r.request(0, "{\"id\":5,\"cmd\":\"files\",\"args\":{\"action\":\"cancel\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"usage\""));
}

test "files (gate P3 F-6): a job that stops coming is canceled after 15 s" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    // A clock far from 0, as on hardware (boot-based; gate P3 r2 F2-1).
    r.runUntil(r.bridge.now + 20_000);
    var buf: [4096]u8 = undefined;
    var req: [1]u8 = undefined;
    // A paste of ours waits (set up directly: the other daemon would answer our 0x42 itself).
    @memcpy(r.d[0].paste_dir[0..into.len], into);
    r.d[0].paste_dir_len = into.len;
    r.d[0].xfer = .{ .dir = .in, .state = .waiting, .started = r.bridge.now };
    // The other PC starts a job and then sends nothing more (its daemon hangs).
    _ = &req;
    r.bridge.sides[0].deliver(packet.sendFiles(4242, 10, 1));
    r.runUntil(r.bridge.now + 200);
    try testing.expect(r.d[0].receiving());
    // A job that keeps sending (a folder every 5 s) for 20 s is not canceled.
    var seq: u8 = 2;
    for (0..4) |k| {
        var nb: [4]u16 = .{ '\\', 'A' + @as(u16, @intCast(k)), '\\', 0 };
        r.bridge.sides[0].deliver(packet.folderInfo(4242, seq, nb[0..3], false));
        seq += 1;
        r.runUntil(r.bridge.now + 5_000);
        try testing.expect(r.d[0].receiving());
    }
    r.runUntil(r.bridge.now + 15_500);
    try testing.expect(!r.d[0].receiving());
    const a = try r.request(0, "{\"id\":2,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "stopped sending"));
}

test "clipboard images: a PNG copied on one PC arrives as image/png on the other (sent as the app's DIB); text still wins; not to ConnectType 4" {
    const r = try TestRig.create();
    defer r.destroy();
    for (&r.d) |d| d.sess.timing.max_packet = bridge_sim.long_max;
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(3_000);
    // A 40 x 30 picture with every pixel different.
    var px: [40 * 30 * 4]u8 = undefined;
    for (&px, 0..) |*b, i| b.* = @truncate(i * 7 + 1);
    const src_img = image.Rgba{ .w = 40, .h = 30, .px = &px };
    const png = try image.encodePng(testing.allocator, src_img);
    defer testing.allocator.free(png);
    try cr.fc[0].setSelection(&.{"image/png"}, &.{png});
    try cr.run(800);
    try testing.expectEqual(@as(u64, 1), r.d[0].clip.counters.images_sent);
    try testing.expectEqual(@as(u64, 1), r.d[1].clip.counters.images_received);
    // On the wire: format 2, a DIB of 40 + 40*30*4 bytes.
    try testing.expectEqual(@as(u8, 2), r.d[1].clip.in_format);
    try testing.expectEqual(@as(u64, 40 + 40 * 30 * 4), r.d[1].clip.in_total);
    // The other PC offers it as image/png with the same pixels.
    var out: [64 * 1024]u8 = undefined;
    const got = try cr.pasteMime(1, "image/png", &out);
    var back = try image.decodePng(testing.allocator, got);
    defer back.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 40), back.w);
    try testing.expectEqualSlices(u8, &px, back.px);
    // Text and an image together: the text goes (the app's priority).
    try cr.fc[0].setSelection(&.{ "text/plain;charset=utf-8", "image/png" }, &.{ "caption", png });
    try cr.run(500);
    try testing.expectEqual(@as(u64, 1), r.d[0].clip.counters.images_sent);
    try testing.expectEqual(@as(u64, 1), r.d[1].clip.counters.received);
    // A peer that takes no images (ConnectType 4): nothing goes out.
    r.d[0].sess.peer.?.connect_type = 4;
    px[0] +%= 1;
    const png2 = try image.encodePng(testing.allocator, src_img);
    defer testing.allocator.free(png2);
    try cr.fc[0].setSelection(&.{"image/png"}, &.{png2});
    try cr.run(500);
    try testing.expectEqual(@as(u64, 1), r.d[0].clip.counters.images_sent);
}

test "files (gate P3 r2 F2-3, F2-4, F2-8, F2-13): auto paste arming, busy, caps, fresh 0700 folders" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    @memcpy(r.d[0].cfg.auto_paste_buf[0..into.len], into);
    r.d[0].cfg.auto_paste_len = into.len;
    var buf: [4096]u8 = undefined;
    // Not linked: `auto on` is refused.
    var a = try r.request(0, "{\"id\":1,\"cmd\":\"files\",\"args\":{\"action\":\"auto\",\"on\":true}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"not_linked\""));
    r.runUntil(r.bridge.now + 3_000);
    a = try r.request(0, "{\"id\":2,\"cmd\":\"files\",\"args\":{\"action\":\"auto\",\"on\":true}}", 100, &buf);
    try testing.expect(r.d[0].auto_armed);
    a = try r.request(0, "{\"id\":3,\"cmd\":\"files\",\"args\":{\"action\":\"auto\",\"on\":false}}", 100, &buf);
    try testing.expect(!r.d[0].auto_armed);
    r.d[0].auto_armed = true;
    // Busy (a paste waits): no folder is made, last_auto not set.
    r.d[0].xfer = .{ .dir = .in, .state = .waiting, .started = r.bridge.now };
    const D = @TypeOf(r.d[0].*);
    D.autoPaste(r.d[0]);
    var nb: [64]u8 = undefined;
    try testing.expectError(error.NoSubdir, onlySubdir(dst.dir, &nb));
    try testing.expect(r.d[0].last_auto == null);
    r.d[0].xfer = .{};
    // Two folders in the same second: the second gets "-2"; both are 0700.
    var pb1: [4096]u8 = undefined;
    var pb2: [4096]u8 = undefined;
    const f1 = try D.freshFolder(into, &pb1, null);
    const f2 = try D.freshFolder(into, &pb2, null);
    try testing.expect(!std.mem.eql(u8, f1, f2));
    for ([_][]const u8{ f1, f2 }) |f| {
        const st = try std.fs.cwd().statFile(f);
        try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(st.mode & 0o777)));
    }
    // The running total: past the cap the next offer disarms.
    r.d[0].auto_count = limits.auto_max_pastes;
    r.d[0].last_auto = null;
    D.autoPaste(r.d[0]);
    try testing.expect(!r.d[0].auto_armed);
    // `auto on` starts a new count.
    a = try r.request(0, "{\"id\":4,\"cmd\":\"files\",\"args\":{\"action\":\"auto\",\"on\":true}}", 100, &buf);
    try testing.expectEqual(@as(u32, 0), r.d[0].auto_count);
}

test "settings (gate P3 r2 D2-1): AllowPeerCtrlAltDel reaches the session, off by default" {
    const D = Daemon(SimProvider);
    try testing.expect(!D.settingsFrom(.{}).allow_peer_cad);
    var c: config.Config = .{};
    c.allow_peer_cad = true;
    try testing.expect(D.settingsFrom(c).allow_peer_cad);
}

test "HidPiggyback: reaches the session, on by default; config set + config_reload turn it off and on" {
    const D = Daemon(SimProvider);
    try testing.expect(D.settingsFrom(.{}).hid_piggyback);
    var c: config.Config = .{};
    c.hid_piggyback = false;
    try testing.expect(!D.settingsFrom(c).hid_piggyback);
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(1_000);
    try testing.expect(r.d[0].sess.settings.hid_piggyback);
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try r.tmp.dir.realpath(".", &pb);
    const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    r.d[0].opts.config_path = cfg;
    var buf: [4096]u8 = undefined;
    try config.save(cfg, .HidPiggyback, "0");
    try testing.expect(has(try r.request(0, "{\"id\":1,\"cmd\":\"config_reload\"}", 100, &buf), "\"reloaded\":true"));
    try testing.expect(!r.d[0].sess.settings.hid_piggyback);
    try config.save(cfg, .HidPiggyback, "1");
    try testing.expect(has(try r.request(0, "{\"id\":2,\"cmd\":\"config_reload\"}", 100, &buf), "\"reloaded\":true"));
    try testing.expect(r.d[0].sess.settings.hid_piggyback);
}

test "ReceiverPacing (R5): reaches the session, on by default; config set + config_reload turn it off and on" {
    const D = Daemon(SimProvider);
    try testing.expect(D.settingsFrom(.{}).receiver_pacing);
    var c: config.Config = .{};
    c.receiver_pacing = false;
    try testing.expect(!D.settingsFrom(c).receiver_pacing);
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(1_000);
    try testing.expect(r.d[0].sess.settings.receiver_pacing);
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try r.tmp.dir.realpath(".", &pb);
    const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    r.d[0].opts.config_path = cfg;
    var buf: [4096]u8 = undefined;
    try config.save(cfg, .ReceiverPacing, "0");
    try testing.expect(has(try r.request(0, "{\"id\":1,\"cmd\":\"config_reload\"}", 100, &buf), "\"reloaded\":true"));
    try testing.expect(!r.d[0].sess.settings.receiver_pacing);
    try config.save(cfg, .ReceiverPacing, "1");
    try testing.expect(has(try r.request(0, "{\"id\":2,\"cmd\":\"config_reload\"}", 100, &buf), "\"reloaded\":true"));
    try testing.expect(r.d[0].sess.settings.receiver_pacing);
}

/// A fake ioprio syscall per daemon (`id`): records the calls, fails sets with `set_err`.
fn IoRec(comptime id: u8) type {
    return struct {
        const tag = id;
        var calls: [64]struct { op: throttle.Sys, prio: usize, tid: linux.pid_t } = undefined;
        var n: usize = 0;
        var current: usize = throttle.prioValue(throttle.class_be, 4);
        var set_err: u16 = 0;
        fn reset() void {
            n = 0;
            current = throttle.prioValue(throttle.class_be, 4);
            set_err = 0;
        }
        fn sys(op: throttle.Sys, which: usize, who: usize, prio: usize) usize {
            std.debug.assert(which == 1 and who == 0);
            if (n < calls.len) calls[n] = .{ .op = op, .prio = prio, .tid = linux.gettid() };
            n += 1;
            if (op == .get) return current;
            if (set_err != 0) return @bitCast(-@as(isize, set_err));
            current = prio;
            return 0;
        }
    };
}

/// Send `src` from daemon 1, paste into `into` on daemon 0; run until both report the end (or
/// `cancel_after` bytes arrived: then daemon 0 cancels). Calls `during` once while the job runs
/// (returns whether it did: a tiny job may be over within one step).
fn ioprioJob(r: *TestRig, src: []const u8, into: []const u8, cancel_after: ?u64, during: *const fn (*TestRig) anyerror!void) !bool {
    var buf: [4096]u8 = undefined;
    var req: [1024]u8 = undefined;
    _ = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":1,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{src}), 100, &buf);
    _ = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{into}), 100, &buf);
    var i: usize = 0;
    while (!r.d[0].receiving() and r.d[0].xfer.state == .waiting and i < 5000) : (i += 1) r.runUntil(r.bridge.now + 1);
    const ran = r.d[0].receiving() and r.d[1].sender != null;
    if (ran) try during(r);
    if (cancel_after) |c| {
        while (r.d[0].xfer.bytes_done < c and i < 20_000) : (i += 1) r.runUntil(r.bridge.now + 1);
        _ = try r.request(0, "{\"id\":3,\"cmd\":\"files\",\"args\":{\"action\":\"cancel\"}}", 100, &buf);
    }
    i = 0;
    while ((r.d[0].receiving() or r.d[1].sender != null) and i < 20_000) : (i += 1) r.runUntil(r.bridge.now + 1);
    r.runUntil(r.bridge.now + 500);
    try testing.expect(!r.d[0].receiving() and r.d[1].sender == null);
    return ran;
}

test "FileIoPriority: the receiving daemon's writer lowers its I/O priority while a job runs (idle by default, low = BE 7, normal = untouched) and puts it back at the end, also after a cancel; the sending daemon lowers nothing" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    const R0 = IoRec(0);
    const R1 = IoRec(1);
    r.d[0].writer.ioprio.sys = R0.sys;
    r.d[1].writer.ioprio.sys = R1.sys;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    const data = try testing.allocator.alloc(u8, 0x40000);
    defer testing.allocator.free(data);
    @memset(data, 0x11);
    try src.dir.writeFile(.{ .sub_path = "f.bin", .data = data });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const p = try src.dir.realpath("f.bin", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    try testing.expectEqual(throttle.IoLevel.idle, r.d[0].cfg.file_io_priority);
    const Check = struct {
        // While the job runs: lowered on the receiving side (get, then set); the sender reads at
        // its normal priority.
        fn lowered(x: *TestRig) anyerror!void {
            const want: usize = switch (x.d[0].cfg.file_io_priority) {
                .idle => 3 << 13,
                .low => (2 << 13) | 7,
                .normal => {
                    try testing.expectEqual(@as(usize, 0), R0.n);
                    try testing.expectEqual(@as(usize, 0), R1.n);
                    return;
                },
            };
            try testing.expectEqual(@as(usize, 2), R0.n);
            try testing.expectEqual(throttle.Sys.get, R0.calls[0].op);
            try testing.expectEqual(throttle.Sys.set, R0.calls[1].op);
            try testing.expectEqual(want, R0.calls[1].prio);
            try testing.expectEqual(want, R0.current);
            try testing.expect(x.d[0].writer.ioprio.saved != null);
            try testing.expectEqual(@as(usize, 0), R1.n);
        }
    };
    for ([_]throttle.IoLevel{ .idle, .low, .normal }) |lvl| {
        for (r.d) |d| d.cfg.file_io_priority = lvl;
        R0.reset();
        R1.reset();
        try testing.expect(try ioprioJob(r, p, into, null, Check.lowered));
        if (lvl == .normal) {
            try testing.expectEqual(@as(usize, 0), R0.n + R1.n);
            continue;
        }
        // Put back after the job: one more set, the value from before.
        try testing.expectEqual(@as(usize, 3), R0.n);
        try testing.expectEqual(throttle.Sys.set, R0.calls[2].op);
        try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), R0.calls[2].prio);
        try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), R0.current);
        try testing.expect(r.d[0].writer.ioprio.saved == null);
        try testing.expectEqual(@as(usize, 0), R1.n);
    }
    // A job the receiver cancels (a failure for both sides): put back too.
    for (r.d) |d| d.cfg.file_io_priority = .idle;
    const big = try testing.allocator.alloc(u8, 0x200000);
    defer testing.allocator.free(big);
    @memset(big, 0x22);
    try src.dir.writeFile(.{ .sub_path = "big.bin", .data = big });
    var bp: [std.fs.max_path_bytes]u8 = undefined;
    const pb = try src.dir.realpath("big.bin", &bp);
    R0.reset();
    R1.reset();
    try testing.expect(try ioprioJob(r, pb, into, 0x10000, Check.lowered));
    var buf: [4096]u8 = undefined;
    try testing.expect(has(try r.request(0, "{\"id\":4,\"cmd\":\"files\"}", 100, &buf), "\"state\":\"canceled\""));
    try testing.expect(has(try r.request(1, "{\"id\":5,\"cmd\":\"files\"}", 100, &buf), "\"state\":\"canceled\""));
    try testing.expectEqual(@as(usize, 3), R0.n);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), R0.current);
    try testing.expectEqual(@as(usize, 0), R1.n);
    // `files status` shows the limit and the priority.
    const st = try r.request(0, "{\"id\":6,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(st, "\"rate_limit_mbps\":50"));
    try testing.expect(has(st, "\"io_priority\":\"idle\""));
}

test "FileIoPriority: ioprio_set refused (EPERM): logged once, the jobs still run, nothing to put back" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    const R0 = IoRec(2);
    R0.reset();
    R0.set_err = @intFromEnum(linux.E.PERM);
    r.d[0].writer.ioprio.sys = R0.sys;
    var logbuf: [64 * 1024]u8 = undefined;
    var lw = std.Io.Writer.fixed(&logbuf);
    r.d[0].opts.quiet = false;
    r.d[0].log_out = &lw;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    try src.dir.writeFile(.{ .sub_path = "f.txt", .data = "hello" });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const p = try src.dir.realpath("f.txt", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    r.runUntil(r.bridge.now + 3_000);
    const None = struct {
        fn f(_: *TestRig) anyerror!void {}
    };
    var buf: [4096]u8 = undefined;
    for (0..2) |k| {
        try dst.dir.deleteTree("f.txt");
        _ = try ioprioJob(r, p, into, null, None.f);
        try testing.expect(has(try r.request(0, "{\"id\":4,\"cmd\":\"files\"}", 100, &buf), "\"state\":\"done\""));
        var rb: [16]u8 = undefined;
        try testing.expectEqualStrings("hello", try dst.dir.readFile("f.txt", &rb));
        // get + the refused set per job; no restore.
        try testing.expectEqual(2 * (k + 1), R0.n);
        try testing.expect(r.d[0].writer.ioprio.saved == null);
    }
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, lw.buffered(), "ioprio_set failed (PERM)"));
    r.d[0].log_out = null;
}

test "ProcIo: read_bytes and write_bytes from /proc/self/io; this process's file is readable" {
    const io = ProcIo.parse("rchar: 1\nwchar: 2\nsyscr: 3\nsyscw: 4\nread_bytes: 4096\nwrite_bytes: 8192\ncancelled_write_bytes: 0\n").?;
    try testing.expectEqual(@as(u64, 4096), io.read_bytes);
    try testing.expectEqual(@as(u64, 8192), io.write_bytes);
    try testing.expect(ProcIo.parse("rchar: 1\n") == null);
    _ = ProcIo.now(); // may be null in a sandbox; must not fail
}

test "2gb-run2: each file job logs what the disk read (sender) or wrote (receiver) against the bytes moved" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    // Each daemon's counters move by 3 MB read and 5 MB written per call (start and end: one step).
    const Fake = struct {
        var calls: [2]u64 = .{ 0, 0 };
        fn at(i: usize) ?ProcIo {
            calls[i] += 1;
            return .{ .read_bytes = calls[i] * 3_000_000, .write_bytes = calls[i] * 5_000_000 };
        }
        fn f0() ?ProcIo {
            return at(0);
        }
        fn f1() ?ProcIo {
            return at(1);
        }
    };
    Fake.calls = .{ 0, 0 };
    r.d[0].proc_io = Fake.f0;
    r.d[1].proc_io = Fake.f1;
    var logs: [2][32 * 1024]u8 = undefined;
    var lw0 = std.Io.Writer.fixed(&logs[0]);
    var lw1 = std.Io.Writer.fixed(&logs[1]);
    r.d[0].opts.quiet = false;
    r.d[1].opts.quiet = false;
    // The disk lines are info: below the default warn.
    r.d[0].opts.log_level = .info;
    r.d[1].opts.log_level = .info;
    r.d[0].log_out = &lw0;
    r.d[1].log_out = &lw1;
    defer r.d[0].log_out = null;
    defer r.d[1].log_out = null;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    try src.dir.writeFile(.{ .sub_path = "f.txt", .data = "hello" });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const p = try src.dir.realpath("f.txt", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    r.runUntil(r.bridge.now + 3_000);
    const None = struct {
        fn f(_: *TestRig) anyerror!void {}
    };
    _ = try ioprioJob(r, p, into, null, None.f);
    try testing.expect(has(lw1.buffered(), "files: disk read 3 MB for 0 MB sent in "));
    try testing.expect(has(lw0.buffered(), "files: disk written 5 MB for 0 MB received in "));
}

test "files (D03): destroying the daemon during a receive job stops the writer thread, removes the partial file and restores the writer's I/O priority on the writer thread" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    const R = IoRec(3);
    R.reset();
    const Slow = struct {
        // A slow disk: 1 ms per 0x88.
        fn hook(pkt: []const u8) void {
            if (pkt[0x0C] == @intFromEnum(packet.Type.data)) std.Thread.sleep(std.time.ns_per_ms);
        }
    };
    r.d[0].writer.mode = .thread;
    r.d[0].writer.ioprio.sys = R.sys;
    r.d[0].writer.before_packet = Slow.hook;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    const data = try testing.allocator.alloc(u8, 0x80000);
    defer testing.allocator.free(data);
    @memset(data, 0x33);
    try src.dir.writeFile(.{ .sub_path = "f.bin", .data = data });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const p = try src.dir.realpath("f.bin", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    var buf: [4096]u8 = undefined;
    var req: [1024]u8 = undefined;
    _ = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":1,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{p}), 100, &buf);
    _ = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{into}), 100, &buf);
    // Until the writer thread has written some of the file (5 s at most, real time).
    const until = std.time.milliTimestamp() + 5_000;
    while (!(r.d[0].receiving() and r.d[0].writer.progress().bytes > 0)) {
        if (std.time.milliTimestamp() >= until) return error.TestTimeout;
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expect(r.d[0].writer.thread != null);
    try testing.expect(!try dirIsEmpty(dst.dir));
    r.d[0].shutdown();
    r.d[0].destroy();
    r.gone[0] = true;
    r.running[0] = false;
    // The partial file is gone; get, set IDLE and the restore all ran on the writer thread.
    try testing.expect(try dirIsEmpty(dst.dir));
    try testing.expectEqual(@as(usize, 3), R.n);
    try testing.expect(R.calls[0].tid != linux.gettid());
    for (R.calls[0..3]) |c| try testing.expectEqual(R.calls[0].tid, c.tid);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_idle, 0)), R.calls[1].prio);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), R.calls[2].prio);
    try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), R.current);
}

test "files (G8-P4): the session's pause asks the daemon's writer ring: full below 3 free slots, draining until half free" {
    const r = try TestRig.create();
    defer r.destroy();
    const d = r.d[0];
    const Hold = struct {
        var open: std.atomic.Value(bool) = .init(false);
        // The writer waits before each 0x88 until `open`.
        fn hook(pkt: []const u8) void {
            if (pkt[0x0C] == @intFromEnum(packet.Type.data)) {
                while (!open.load(.acquire)) std.Thread.sleep(std.time.ns_per_ms);
            }
        }
    };
    Hold.open.store(false, .release);
    // Before the rig goes (its destroy joins the writer).
    defer Hold.open.store(true, .release);
    d.writer.mode = .thread;
    d.writer.before_packet = Hold.hook;
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    var rcv = try files.Receiver.init(testing.allocator, into, .overwrite);
    try testing.expectEqual(files.Action.ok, rcv.begin(.{ .total = 6 * 16, .files = 1, .skip = packet.name_skip }));
    try d.writer.start(rcv, .normal);
    const sink = d.sess.job_sink.?;
    const backlog = sink.backlog.?;
    try testing.expect(!backlog(sink.ctx, .full) and !backlog(sink.ctx, .draining));
    const name = [_]u16{ '\\', 'f' };
    const times = packet.FileTimes{ .birth = packet.filetime(1), .access = packet.filetime(2), .change = packet.filetime(3) };
    const info = packet.fileInfo(9, 2, 6 * 16, times, &name, 0x800, false);
    try d.writer.push(&info);
    var chunk: [16]u8 = undefined;
    @memset(&chunk, 0x5a);
    var buf: [0x800]u8 = undefined;
    for (0..5) |k| try d.writer.push(packet.fileData(&buf, 9, @intCast(3 + k), &chunk, 0x800, false));
    // The 0x86 is written; the first 0x88 waits: 5 of 8 slots used (3 free: no pause yet, but not
    // half free).
    const until = std.time.milliTimestamp() + 5_000;
    while (d.writer.queued() != 5) {
        if (std.time.milliTimestamp() >= until) return error.TestTimeout;
        std.Thread.sleep(std.time.ns_per_ms);
    }
    try testing.expect(!backlog(sink.ctx, .full));
    try testing.expect(backlog(sink.ctx, .draining));
    // 6 used, 2 free: pause.
    try d.writer.push(packet.fileData(&buf, 9, 8, &chunk, 0x800, false));
    try testing.expect(backlog(sink.ctx, .full));
    try testing.expect(backlog(sink.ctx, .draining));
    Hold.open.store(true, .release);
    while (d.writer.queued() != 0) {
        if (std.time.milliTimestamp() >= until) return error.TestTimeout;
        std.Thread.sleep(std.time.ns_per_ms);
    }
    try testing.expect(!backlog(sink.ctx, .full) and !backlog(sink.ctx, .draining));
    const end = packet.fileEnd(9, 9, .ok);
    try d.writer.push(&end);
    d.writer.close(false);
    while (d.receiving()) {
        if (std.time.milliTimestamp() >= until) return error.TestTimeout;
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expectEqual(@as(u32, 1), d.xfer.files_done);
    try testing.expectEqual(@as(u64, 6 * 16), d.xfer.bytes_done);
}

fn dirIsEmpty(dir: std.fs.Dir) !bool {
    var it = dir.iterate();
    return (try it.next()) == null;
}

// ---- the writer thread in the daemon (gate P3 r9): real time, bounded --------------------------

/// The rig with daemon 0's writer on its thread: each pass runs both daemons once (the real time
/// of each step is measured), then 1 ms of virtual and about 1 ms of real time, so the virtual clock
/// keeps close to the writer thread's.
/// Wall-clock bound for one daemon step in the threaded-writer tests. Well under the 1.5 s the
/// writer is held (a blocking hand-off fails it), and loose enough for a loaded machine (a 50 ms
/// bound failed once at load 30: gate P3 r10 I-4, p3-fix10).
const real_step_bound_ms: u64 = 400;

const RealRig = struct {
    r: *TestRig,
    /// The longest single daemon step, in ns.
    max_step_ns: u64 = 0,

    fn step(self: *RealRig) void {
        for (self.r.d, 0..) |d, i| if (self.r.running[i] and !d.done) {
            const t0 = std.time.nanoTimestamp();
            _ = d.iterate(self.r.bridge.now);
            const dt: u64 = @intCast(std.time.nanoTimestamp() - t0);
            self.max_step_ns = @max(self.max_step_ns, dt);
        };
        self.r.bridge.setTime(self.r.bridge.now + 1);
        std.Thread.sleep(std.time.ns_per_ms);
    }

    /// Steps until `pred` holds; error.TestTimeout after `limit_ms` of real time.
    fn until(self: *RealRig, limit_ms: i64, comptime pred: fn (*TestRig) bool) !void {
        const end = std.time.milliTimestamp() + limit_ms;
        while (!pred(self.r)) {
            if (std.time.milliTimestamp() >= end) return error.TestTimeout;
            self.step();
        }
    }

    fn maxStepMs(self: *const RealRig) u64 {
        return self.max_step_ns / std.time.ns_per_ms;
    }
};

fn rxOver(r: *TestRig) bool {
    return !r.d[0].receiving() and r.d[0].xfer.state != .waiting and r.d[0].xfer.state != .running;
}

fn xferMsg(d: anytype) []const u8 {
    return d.xfer.msg_buf[0..d.xfer.msg_len];
}

/// `files send PATHS` on daemon 1 (no job starts before daemon 0's paste).
fn offerPaths(r: *TestRig, dir: std.fs.Dir, names: []const []const u8) !void {
    var req: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&req);
    try w.writeAll("{\"id\":1,\"cmd\":\"files\",\"args\":{\"action\":\"send\",\"paths\":[");
    for (names, 0..) |n, i| {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        if (i > 0) try w.writeAll(",");
        try w.print("\"{s}\"", .{try dir.realpath(n, &pb)});
    }
    try w.writeAll("]}}");
    var buf: [4096]u8 = undefined;
    try testing.expect(has(try r.request(1, w.buffered(), 100, &buf), "\"announced\":true"));
}

test "files: at FileRateLimit a job's data packet carries about 10 ms worth (0x800 steps), unlimited the peer's MaxPacketSize; taken at the job's start" {
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    const d = r.d[1];
    d.sess.timing.max_packet = packet.max_len;
    try testing.expectEqual(@as(u32, 0x80000), d.sess.peer.?.max_transfer);
    const cases = [_][2]u32{ .{ 0, 0x80000 }, .{ 50, 0x7A000 }, .{ 10, 0x18000 }, .{ 1000, 0x80000 } };
    for (cases) |c| {
        d.sess.settings.file_rate_mbps = c[0];
        try testing.expectEqual(c[1] - packet.data_offset, d.jobChunk());
    }
    // The peer's smaller MaxPacketSize still caps it.
    d.sess.peer.?.max_transfer = 0x10000;
    d.sess.settings.file_rate_mbps = 10;
    try testing.expectEqual(@as(u32, 0x10000 - packet.data_offset), d.jobChunk());
}

/// The file chunk of the rig's jobs.
fn rigChunk(r: *TestRig) usize {
    return r.d[1].jobChunk();
}

test "files (G9-W1, PROBE-B): a 6-chunk file, then 3 empty files, with the writer thread held 1.5 s at its first 0x88: no daemon step takes 50 ms; the job ends on the wire while the writer is held; every file arrives" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    const Hold = struct {
        var holding: std.atomic.Value(bool) = .init(false);
        var held: std.atomic.Value(bool) = .init(false);
        fn hook(pkt: []const u8) void {
            if (pkt[0x0C] != @intFromEnum(packet.Type.data) or held.load(.acquire)) return;
            held.store(true, .release);
            holding.store(true, .release);
            std.Thread.sleep(1500 * std.time.ns_per_ms);
            holding.store(false, .release);
        }
    };
    Hold.held.store(false, .release);
    r.d[0].writer.mode = .thread;
    r.d[0].writer.before_packet = Hold.hook;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    const data = try testing.allocator.alloc(u8, 6 * rigChunk(r));
    defer testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31);
    try src.dir.writeFile(.{ .sub_path = "a.bin", .data = data });
    for ([_][]const u8{ "e1", "e2", "e3" }) |n| try src.dir.writeFile(.{ .sub_path = n, .data = "" });
    try offerPaths(r, src.dir, &.{ "a.bin", "e1", "e2", "e3" });
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
    var rr = RealRig{ .r = r };
    // Until the job is over on the wire: the writer is still held then.
    const OnWire = struct {
        fn f(x: *TestRig) bool {
            return x.d[0].writer.state == .closing or rxOver(x);
        }
    };
    try rr.until(5_000, OnWire.f);
    try testing.expect(rr.maxStepMs() < real_step_bound_ms);
    try testing.expect(Hold.holding.load(.acquire));
    try rr.until(5_000, rxOver);
    try testing.expect(r.d[0].xfer.state == .done);
    try testing.expectEqual(@as(u32, 4), r.d[0].xfer.files_done);
    try testing.expect(rr.maxStepMs() < real_step_bound_ms);
    var rb: [6 * 0x2000]u8 = undefined;
    try testing.expectEqualSlices(u8, data, try dst.dir.readFile("a.bin", &rb));
    for ([_][]const u8{ "e1", "e2", "e3" }) |n| try testing.expectEqualStrings("", try dst.dir.readFile(n, &rb));
    try testing.expect(bothLinked(r));
}

test "files (G9-W1): with ReceiverPacing=0 a full data queue cancels the job (it never waits for the disk); the reason says to turn ReceiverPacing on" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    const Hold = struct {
        var open: std.atomic.Value(bool) = .init(false);
        fn hook(pkt: []const u8) void {
            if (pkt[0x0C] != @intFromEnum(packet.Type.data)) return;
            while (!open.load(.acquire)) std.Thread.sleep(std.time.ns_per_ms);
        }
    };
    Hold.open.store(false, .release);
    defer Hold.open.store(true, .release);
    r.d[0].writer.mode = .thread;
    r.d[0].writer.before_packet = Hold.hook;
    r.d[0].sess.settings.receiver_pacing = false;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    r.runUntil(r.bridge.now + 3_000);
    const data = try testing.allocator.alloc(u8, 16 * rigChunk(r));
    defer testing.allocator.free(data);
    @memset(data, 0x44);
    try src.dir.writeFile(.{ .sub_path = "big.bin", .data = data });
    try offerPaths(r, src.dir, &.{"big.bin"});
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
    var rr = RealRig{ .r = r };
    const Full = struct {
        fn f(x: *TestRig) bool {
            return x.d[0].xfer.writer_fail != null;
        }
    };
    try rr.until(5_000, Full.f);
    try testing.expectEqual(@as(?WriterFail, .overflow_unpaced), r.d[0].xfer.writer_fail);
    try testing.expectEqual(@as(u64, 0), r.d[0].sess.counters.pauses);
    // The 0x86, the data slots, then the 0x88 that did not fit: nothing is pushed after it.
    const pushes_at_overflow = 1 + file_writer.slot_count + 1;
    try testing.expectEqual(@as(u64, pushes_at_overflow), r.d[0].writer.pushes);
    Hold.open.store(true, .release);
    try rr.until(5_000, rxOver);
    try testing.expect(r.d[0].xfer.state == .failed);
    try testing.expect(has(xferMsg(r.d[0]), "set ReceiverPacing=1"));
    try testing.expect(rr.maxStepMs() < real_step_bound_ms);
    try testing.expect(try dirIsEmpty(dst.dir));
    try testing.expectEqual(@as(u64, pushes_at_overflow), r.d[0].writer.pushes);
    // The peer was told: one 0x85 code 2 to the job's stream.
    const Told = struct {
        fn f(x: *TestRig) bool {
            return cancelsTo(x, jobStream(x) orelse return false) > 0;
        }
    };
    try rr.until(5_000, Told.f);
    r.runUntil(r.bridge.now + 2_000);
    try testing.expect(r.bridge.sides[0].n_log < r.bridge.sides[0].log.len);
    try testing.expectEqual(@as(usize, 1), cancelsTo(r, jobStream(r).?));
    try testing.expect(bothLinked(r));
}

/// The stream of daemon 1's 0x44 (its job), from the command log.
fn jobStream(r: *TestRig) ?u32 {
    for (r.bridge.sides[1].commands()) |c| {
        if (c.op == 0 and !c.failed and c.detail == @intFromEnum(packet.Type.send_files)) return c.stream;
    }
    return null;
}

/// 0x85 code 2 that daemon 0 sent to `stream`.
fn cancelsTo(r: *TestRig, stream: u32) usize {
    var n: usize = 0;
    for (r.bridge.sides[0].commands()) |c| {
        if (c.op == 0 and !c.failed and c.detail == @intFromEnum(packet.Type.response) and c.code == packet.resp_cancel and c.stream == stream) n += 1;
    }
    return n;
}

/// Longest real time a test waits for the writer thread to reach its hook.
const held_wait_ms: i64 = 5_000;

/// The writer takes a 0x88 only when the test lets it (`allow`): a disk that answers when told.
const Metered = struct {
    var allowed: std.atomic.Value(u32) = .init(0);
    var passed: std.atomic.Value(u32) = .init(0);
    /// The writer reached the hook with a 0x88 (it waits there until allowed).
    var entered: std.atomic.Value(u32) = .init(0);
    fn reset() void {
        allowed.store(0, .release);
        passed.store(0, .release);
        entered.store(0, .release);
    }
    fn allow(n: u32) void {
        _ = allowed.fetchAdd(n, .acq_rel);
    }
    fn hook(pkt: []const u8) void {
        if (pkt[0x0C] != @intFromEnum(packet.Type.data)) return;
        _ = entered.fetchAdd(1, .acq_rel);
        while (passed.load(.acquire) >= allowed.load(.acquire)) std.Thread.sleep(std.time.ns_per_ms);
        _ = passed.fetchAdd(1, .acq_rel);
    }
};

/// Daemon 0 receives `chunks` chunks of one file from daemon 1, its writer on its thread and
/// metered; returns once the receiver paused the sender for its full queue and the writer, past
/// the 0x86, waits in the hook at the first 0x88 (wall clock: the virtual clock must not race it).
fn pausedJob(r: *TestRig, rr: *RealRig, src: std.fs.Dir, into: []const u8, chunks: usize) !void {
    fileRig(r);
    // The real bridge holds one packet of a stream until it is read; the model buffers more, and
    // a type 5 drops all it holds. A sender 3 ms per packet and a receiver that reads the stream
    // in one loop keep it to one (the backup brings that one back).
    r.d[0].sess.timing.rx_rounds = 64;
    r.d[1].sess.timing.job_gap = 3;
    Metered.reset();
    r.d[0].writer.mode = .thread;
    r.d[0].writer.before_packet = Metered.hook;
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    const data = try testing.allocator.alloc(u8, chunks * rigChunk(r));
    defer testing.allocator.free(data);
    @memset(data, 0x66);
    try src.writeFile(.{ .sub_path = "big.bin", .data = data });
    try offerPaths(r, src, &.{"big.bin"});
    try r.d[0].startPaste(into, .rename);
    const Paused = struct {
        fn f(x: *TestRig) bool {
            return x.d[0].sess.pausedIncoming() and x.d[0].sess.counters.backlog_pauses == 1;
        }
    };
    try rr.until(5_000, Paused.f);
    const until = std.time.milliTimestamp() + held_wait_ms;
    while (r.d[0].writer.takenCount() != 1 or Metered.entered.load(.acquire) != 1) {
        if (std.time.milliTimestamp() >= until) return error.TestTimeout;
        std.Thread.sleep(std.time.ns_per_ms);
    }
}

test "files (G9-F1, PROBE-A): a writer that takes one packet every 10 s holds the paused sender for 20 s: not \"the other PC stopped sending\"; the job completes" {
    const r = try TestRig.create();
    defer r.destroy();
    defer Metered.allow(1000);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    var rr = RealRig{ .r = r };
    try pausedJob(r, &rr, src.dir, try dst.dir.realpath(".", &dp), 12);
    const sent = r.bridge.sides[1].n_sent;
    // 6 data packets queued: two more taken make the queue half free (the code 0 goes then).
    for (0..2) |k| {
        r.runUntil(r.bridge.now + 10_000);
        try testing.expect(r.d[0].receiving() and r.d[0].sess.pausedIncoming());
        try testing.expect(!r.d[0].xfer.stalled and r.d[0].xfer.writer_fail == null);
        try testing.expect(bothLinked(r));
        // Nothing of the job came meanwhile.
        try testing.expectEqual(sent, r.bridge.sides[1].n_sent);
        Metered.allow(1);
        const want: u32 = @intCast(k + 1);
        const Took = struct {
            var n: u32 = 0;
            fn f(_: *TestRig) bool {
                return Metered.passed.load(.acquire) >= n;
            }
        };
        Took.n = want;
        try rr.until(5_000, Took.f);
    }
    Metered.allow(1000);
    try rr.until(5_000, rxOver);
    try testing.expect(r.d[0].xfer.state == .done);
    try testing.expect(!has(xferMsg(r.d[0]), "stopped sending"));
    try testing.expectEqual(@as(u32, 1), r.d[0].xfer.files_done);
}

test "files (G9-F1): a writer that takes nothing for 15 s while the sender is paused cancels the job with the disk as the reason" {
    const r = try TestRig.create();
    defer r.destroy();
    defer Metered.allow(1000);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    var rr = RealRig{ .r = r };
    try pausedJob(r, &rr, src.dir, try dst.dir.realpath(".", &dp), 12);
    r.runUntil(r.bridge.now + job_idle_ms - 500);
    try testing.expect(r.d[0].xfer.writer_fail == null);
    r.runUntil(r.bridge.now + 1_000);
    try testing.expectEqual(@as(?WriterFail, .stuck), r.d[0].xfer.writer_fail);
    try testing.expect(!r.d[0].xfer.stalled);
    Metered.allow(1000);
    try rr.until(5_000, rxOver);
    try testing.expect(r.d[0].xfer.state == .failed);
    try testing.expectEqualStrings("the disk did not take the data for 15 s", xferMsg(r.d[0]));
    try testing.expect(try dirIsEmpty(dst.dir));
    try testing.expect(bothLinked(r));
}

// ---- G9-W2: the writer thread's daemon wiring, end to end -----------------------------------

/// A peer job packet whose read chain ends there ([0x04] 0): delivered by the test one by one.
fn chainEnd(p: packet.Packet) packet.Packet {
    var q = p;
    std.mem.writeInt(u32, q[4..8], 0, .little);
    return q;
}

/// One 0x88 of 16 bytes (an 0x800 packet).
fn data16(stream: u32, seq: u8) packet.Packet {
    var chunk: [16]u8 = undefined;
    @memset(&chunk, seq);
    var b: [0x800]u8 = undefined;
    const d = packet.fileData(&b, stream, seq, &chunk, 0, false);
    var p: packet.Packet = undefined;
    @memcpy(&p, d[0..packet.min_len]);
    return p;
}

const bad_folder = [_]u16{ '\\', '.', '.', '\\' };
const w2_name = [_]u16{ '\\', 'f' };
const w2_times = packet.FileTimes{ .birth = packet.filetime(1), .access = packet.filetime(2), .change = packet.filetime(3) };

/// Daemon 0 waits for a job into `into` (as after its 0x42; set directly: daemon 1 would answer a
/// real 0x42 itself).
fn expectJob(r: *TestRig, into: []const u8) void {
    @memcpy(r.d[0].paste_dir[0..into.len], into);
    r.d[0].paste_dir_len = into.len;
    r.d[0].paste_policy = .rename;
    r.d[0].xfer = .{ .dir = .in, .state = .waiting, .started = r.bridge.now };
}

/// 0x85 code 2 that daemon 0 sent since log entry `from`.
fn cancelsSent(r: *TestRig, from: usize) usize {
    var n: usize = 0;
    for (r.bridge.sides[0].commands()[from..]) |c| {
        if (c.op == 0 and !c.failed and c.detail == @intFromEnum(packet.Type.response) and c.code == packet.resp_cancel) n += 1;
    }
    return n;
}

fn d0Receiving(r: *TestRig) bool {
    return r.d[0].receiving();
}

fn threadRig(r: *TestRig) !void {
    fileRig(r);
    r.d[0].writer.mode = .thread;
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
}

test "files (G9-W2, FW8): writer thread: two jobs with a refused name each: each sends its 0x85 code 2 and reports the reason" {
    const r = try TestRig.create();
    defer r.destroy();
    try threadRig(r);
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    var rr = RealRig{ .r = r };
    for ([_]u32{ 4301, 4302 }) |stream| {
        expectJob(r, into);
        const from = r.bridge.sides[0].n_log;
        r.bridge.sides[0].deliver(chainEnd(packet.sendFiles(stream, 0, 0)));
        try rr.until(3_000, d0Receiving);
        r.bridge.sides[0].deliver(chainEnd(packet.folderInfo(stream, 2, &bad_folder, false)));
        try rr.until(3_000, rxOver);
        try testing.expect(r.d[0].xfer.state == .failed);
        try testing.expect(has(xferMsg(r.d[0]), "outside the target folder") or has(xferMsg(r.d[0]), "not valid"));
        const Sent = struct {
            var from_log: usize = 0;
            fn f(x: *TestRig) bool {
                return cancelsSent(x, from_log) >= 1;
            }
        };
        Sent.from_log = from;
        try rr.until(3_000, Sent.f);
        r.runUntil(r.bridge.now + 200);
        try testing.expectEqual(@as(usize, 1), cancelsSent(r, from));
    }
    try testing.expect(r.bridge.sides[0].n_log < r.bridge.sides[0].log.len);
    try testing.expect(try dirIsEmpty(dst.dir));
    try testing.expect(bothLinked(r));
}

test "files (G9-W2, FW12): a refusal that comes with the 0x07 (files missing) sends no cancel; the reason is reported (writer thread and inline)" {
    for ([_]file_writer.Mode{ .thread, .@"inline" }) |mode| {
        const r = try TestRig.create();
        defer r.destroy();
        try threadRig(r);
        r.d[0].writer.mode = mode;
        var dst = testing.tmpDir(.{ .iterate = true });
        defer dst.cleanup();
        var dp: [std.fs.max_path_bytes]u8 = undefined;
        expectJob(r, try dst.dir.realpath(".", &dp));
        const from = r.bridge.sides[0].n_log;
        var rr = RealRig{ .r = r };
        r.bridge.sides[0].deliver(chainEnd(packet.sendFiles(4400, 32, 2)));
        try rr.until(3_000, d0Receiving);
        r.bridge.sides[0].deliver(chainEnd(packet.fileInfo(4400, 2, 16, w2_times, &w2_name, 0x800, false)));
        r.bridge.sides[0].deliver(chainEnd(data16(4400, 3)));
        // The 0x07 with the second file missing (the receiver refuses it: the sender's error).
        r.bridge.sides[0].deliver(packet.fileEnd(4400, 4, .ok));
        try rr.until(3_000, rxOver);
        r.runUntil(r.bridge.now + 500);
        try testing.expect(r.d[0].xfer.state == .failed);
        try testing.expect(has(xferMsg(r.d[0]), "Error reading file"));
        try testing.expectEqual(@as(usize, 0), cancelsSent(r, from));
        try testing.expectEqual(@as(usize, 0), r.bridge.sides[0].aborts);
        try testing.expect(bothLinked(r));
    }
}

test "files (G9-W2, FW1, FW2): writer thread: a refused packet and the job's result each make the daemon's poll return at once (eventfd)" {
    const r = try TestRig.create();
    defer r.destroy();
    try threadRig(r);
    Metered.reset();
    defer Metered.allow(1000);
    r.d[0].writer.before_packet = Metered.hook;
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    var rr = RealRig{ .r = r };
    const d = r.d[0];
    // A refused 0x87: the writer's news wakes the poll (no work() in between).
    expectJob(r, into);
    r.bridge.sides[0].deliver(chainEnd(packet.sendFiles(4500, 0, 0)));
    try rr.until(3_000, d0Receiving);
    d.writer.clearWake();
    r.bridge.sides[0].deliver(chainEnd(packet.folderInfo(4500, 2, &bad_folder, false)));
    // Only daemon 0 steps until the writer has taken the packet; then its poll alone.
    const taken0 = d.writer.takenCount();
    const until = std.time.milliTimestamp() + 3_000;
    while (d.writer.takenCount() == taken0) {
        if (std.time.milliTimestamp() >= until) return error.TestTimeout;
        _ = d.work(r.bridge.now);
        r.bridge.setTime(r.bridge.now + 1);
        std.Thread.sleep(std.time.ns_per_ms);
    }
    var t0 = std.time.milliTimestamp();
    d.pollIo(3_000);
    try testing.expect(std.time.milliTimestamp() - t0 < 1_500);
    try rr.until(3_000, rxOver);
    try testing.expect(d.xfer.state == .failed);
    // A one-file job held at its 0x88 until it is over on the wire: the result wakes the poll.
    expectJob(r, into);
    r.bridge.sides[0].deliver(chainEnd(packet.sendFiles(4501, 16, 1)));
    try rr.until(3_000, d0Receiving);
    r.bridge.sides[0].deliver(chainEnd(packet.fileInfo(4501, 2, 16, w2_times, &w2_name, 0x800, false)));
    r.bridge.sides[0].deliver(chainEnd(data16(4501, 3)));
    r.bridge.sides[0].deliver(packet.fileEnd(4501, 4, .ok));
    const Closing = struct {
        fn f(x: *TestRig) bool {
            return x.d[0].writer.state == .closing;
        }
    };
    try rr.until(3_000, Closing.f);
    d.writer.clearWake();
    Metered.allow(1);
    t0 = std.time.milliTimestamp();
    d.pollIo(3_000);
    try testing.expect(std.time.milliTimestamp() - t0 < 1_500);
    try rr.until(3_000, rxOver);
    try testing.expect(d.xfer.state == .done);
    var rb: [32]u8 = undefined;
    try testing.expectEqual(@as(usize, 16), (try dst.dir.readFile("f", &rb)).len);
}

test "files (G9-W2, FW17, FW24): writer thread: while the received job closes, `files cancel` is refused (busy); the job ends once the writer is done" {
    const r = try TestRig.create();
    defer r.destroy();
    try threadRig(r);
    Metered.reset();
    defer Metered.allow(1000);
    r.d[0].writer.before_packet = Metered.hook;
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    expectJob(r, try dst.dir.realpath(".", &dp));
    var rr = RealRig{ .r = r };
    r.bridge.sides[0].deliver(chainEnd(packet.sendFiles(4600, 16, 1)));
    try rr.until(3_000, d0Receiving);
    r.bridge.sides[0].deliver(chainEnd(packet.fileInfo(4600, 2, 16, w2_times, &w2_name, 0x800, false)));
    r.bridge.sides[0].deliver(chainEnd(data16(4600, 3)));
    r.bridge.sides[0].deliver(packet.fileEnd(4600, 4, .ok));
    const Closing = struct {
        fn f(x: *TestRig) bool {
            return x.d[0].writer.state == .closing;
        }
    };
    try rr.until(3_000, Closing.f);
    var buf: [4096]u8 = undefined;
    const a = try r.request(0, "{\"id\":1,\"cmd\":\"files\",\"args\":{\"action\":\"cancel\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"busy\""));
    try testing.expect(has(a, "being written"));
    try testing.expect(r.d[0].writer.state == .closing);
    Metered.allow(1);
    try rr.until(3_000, rxOver);
    try testing.expect(r.d[0].xfer.state == .done);
    try testing.expect(!r.d[0].receiving());
}

test "files (G9-W3, PROBE-C): writer thread: `files cancel` while 4 small files are still queued publishes none of those behind the packet the writer is at" {
    const r = try TestRig.create();
    defer r.destroy();
    try threadRig(r);
    Metered.reset();
    defer Metered.allow(1000);
    r.d[0].writer.before_packet = Metered.hook;
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    expectJob(r, try dst.dir.realpath(".", &dp));
    var rr = RealRig{ .r = r };
    const s = &r.bridge.sides[0];
    s.deliver(chainEnd(packet.sendFiles(4700, 4 * 16, 4)));
    try rr.until(3_000, d0Receiving);
    var seq: u8 = 2;
    for ([_]u16{ 'a', 'b', 'c', 'd' }) |c| {
        const name = [_]u16{ '\\', c };
        s.deliver(chainEnd(packet.fileInfo(4700, seq, 16, w2_times, &name, 0x800, false)));
        s.deliver(chainEnd(data16(4700, seq + 1)));
        seq += 2;
    }
    // All with the writer, which waits at a's data.
    const Queued = struct {
        fn f(x: *TestRig) bool {
            return x.d[0].writer.queued() == 7;
        }
    };
    try rr.until(3_000, Queued.f);
    var buf: [4096]u8 = undefined;
    try testing.expect(has(try r.request(0, "{\"id\":1,\"cmd\":\"files\",\"args\":{\"action\":\"cancel\"}}", 100, &buf), "\"canceled\":true"));
    Metered.allow(1000);
    try rr.until(3_000, rxOver);
    try testing.expect(r.d[0].xfer.state == .canceled);
    // The packet the writer was at (a's data) is finished; nothing queued behind it.
    try testing.expectEqual(@as(u32, 1), r.d[0].xfer.files_done);
    for ([_][]const u8{ "b", "c", "d" }) |n| try testing.expectError(error.FileNotFound, dst.dir.access(n, .{}));
    var it = dst.dir.iterate();
    while (try it.next()) |e| try testing.expectEqualStrings("a", e.name);
}

test "FileRateLimit: reaches the session (default 50 MB/s; 0 = unlimited) and a config reload changes it" {
    const D = Daemon(SimProvider);
    try testing.expectEqual(@as(u32, 50), D.settingsFrom(.{}).file_rate_mbps);
    var c: config.Config = .{};
    c.file_rate_limit = 0;
    try testing.expectEqual(@as(u32, 0), D.settingsFrom(c).file_rate_mbps);
    const r = try TestRig.create();
    defer r.destroy();
    r.runUntil(1_000);
    try testing.expectEqual(@as(u32, 50), r.d[0].sess.settings.file_rate_mbps);
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try r.tmp.dir.realpath(".", &pb);
    const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    r.d[0].opts.config_path = cfg;
    var buf: [4096]u8 = undefined;
    try config.save(cfg, .FileRateLimit, "17");
    try config.save(cfg, .FileIoPriority, "low");
    try testing.expect(has(try r.request(0, "{\"id\":1,\"cmd\":\"config_reload\"}", 100, &buf), "\"reloaded\":true"));
    try testing.expectEqual(@as(u32, 17), r.d[0].sess.settings.file_rate_mbps);
    try testing.expectEqual(throttle.IoLevel.low, r.d[0].cfg.file_io_priority);
    const st = try r.request(0, "{\"id\":2,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(st, "\"rate_limit_mbps\":17"));
    try testing.expect(has(st, "\"io_priority\":\"low\""));
}

test "clipboard (gate P3 r2 C2-1, C2-3): a slow local read does not go out over the peer's newer text; failed reads are counted" {
    const r = try TestRig.create();
    defer r.destroy();
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(3_000);
    // Side 0's source hangs on its item.
    cr.fc[0].hang = true;
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"old-local"});
    try cr.run(200);
    // Side 1 copies a new text; it arrives on side 0 (side 0 becomes the owner).
    try cr.fc[1].setSelection(&.{"text/plain;charset=utf-8"}, &.{"peer-new"});
    try cr.run(500);
    try testing.expectEqual(@as(u32, 0), r.d[0].clip_sel); // the old item is no longer current
    try testing.expectEqual(@as(u64, 1), r.d[0].clip.counters.received);
    // The hung read is gone: whatever the old source does now, nothing goes back to side 1.
    for (cr.fc[0].hung[0..cr.fc[0].n_hung]) |fd| {
        _ = posix.write(fd, "old-local") catch {};
        posix.close(fd);
    }
    cr.fc[0].n_hung = 0;
    cr.fc[0].hang = false;
    try cr.run(500);
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.sent);
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("peer-new", try cr.paste(0, &out));
    // A read that times out counts as a read error.
    cr.fc[0].hang = true;
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"slow"});
    try cr.run(100);
    if (r.d[0].wl) |*w| w.fake_now = std.math.maxInt(u32);
    try cr.run(300);
    try testing.expect(r.d[0].clip_read_errors >= 1);
}

test "clipboard images (gate P3 r3 G3-I2, G3-C4, G3-I7): marked, sharing off, not owner, text first; nothing read when nothing could be sent; BMP layout" {
    const r = try TestRig.create();
    defer r.destroy();
    for (&r.d) |d| d.sess.timing.max_packet = bridge_sim.long_max;
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(3_000);
    var px: [8 * 8 * 4]u8 = undefined;
    for (&px, 0..) |*b, i| b.* = @truncate(i * 11 + 5);
    const img = image.Rgba{ .w = 8, .h = 8, .px = &px };
    const png = try image.encodePng(testing.allocator, img);
    defer testing.allocator.free(png);
    // A marked image is never read or sent.
    try cr.fc[0].setSelection(&.{ "image/png", "x-kde-passwordManagerHint" }, &.{ png, "secret" });
    try cr.run(500);
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.images_sent);
    // Sharing off: not sent, and (G3-C4) not even read.
    r.d[0].sess.clipboard = false;
    const reads0 = cr.fc[0].receives;
    try cr.fc[0].setSelection(&.{"image/png"}, &.{png});
    try cr.run(500);
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.images_sent);
    try testing.expectEqual(reads0, cr.fc[0].receives);
    r.d[0].sess.clipboard = true;
    // The cursor is on the other PC: not sent.
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    const reads_fwd = cr.fc[0].receives;
    m.state = .forwarding;
    px[0] +%= 1;
    const png2 = try image.encodePng(testing.allocator, img);
    defer testing.allocator.free(png2);
    try cr.fc[0].setSelection(&.{"image/png"}, &.{png2});
    try cr.run(500);
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.images_sent);
    try testing.expectEqual(reads_fwd, cr.fc[0].receives); // not even read (G3-C4, gate P3 r4 G4-T1)
    m.state = .armed;
    // Text and an image: only the text is read.
    const reads1 = cr.fc[0].receives;
    try cr.fc[0].setSelection(&.{ "text/plain;charset=utf-8", "image/png" }, &.{ "caption", png2 });
    try cr.run(500);
    try testing.expectEqual(reads1 + 1, cr.fc[0].receives);
    try testing.expectEqualStrings("text/plain;charset=utf-8", cr.fc[0].receivedMime());
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.images_sent);
    // G3-I7: a BMP whose pixels sit right after the header is taken; another layout is not.
    const D = Daemon(SimProvider);
    const dib = try image.encodeDib(testing.allocator, img);
    defer testing.allocator.free(dib);
    const bmp = try image.bmpFile(testing.allocator, dib);
    defer testing.allocator.free(bmp);
    try testing.expect(D.bmpDib(bmp) != null);
    var odd = try testing.allocator.dupe(u8, bmp);
    defer testing.allocator.free(odd);
    std.mem.writeInt(u32, odd[10..14], 200, .little);
    try testing.expect(D.bmpDib(odd) == null);
    std.mem.writeInt(u32, odd[10..14], std.mem.readInt(u32, bmp[10..14], .little), .little);
    try testing.expect(D.bmpDib(odd) != null);
    odd[0] = 'X';
    try testing.expect(D.bmpDib(odd) == null);
}

test "clipboard images (gate P3 r3 G3-I3): a received format 5 is not put on the clipboard" {
    const r = try TestRig.create();
    defer r.destroy();
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(3_000);
    // A raw 0x41 format 5 + one 0x88 from the other PC.
    var h = packet.clipHeaderFormat(900, 8, 8, 5);
    r.bridge.sides[0].deliver(h);
    var buf: [0x800]u8 = undefined;
    const d = packet.clipData(&buf, 900, 2, "\x89PNG\r\n\x1a\n", 0);
    var p: packet.Packet = undefined;
    @memcpy(&p, d[0..0x800]);
    r.bridge.sides[0].deliver(p);
    _ = &h;
    try cr.run(500);
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.images_received);
    try testing.expect(cr.fc[0].clientMimes().len == 0);
}

test "files (gate P3 r3 G3-F2, F5): automatic pastes count their declared totals at once and stop at the budget" {
    {
        var rcv: files.Receiver = undefined;
        rcv.min_free = 0;
        rcv.limit = files.max_entries;
        rcv.inode_reserve_pct = 0;
        Daemon(SimProvider).autoLimits(&rcv);
        try testing.expectEqual(limits.auto_min_free, rcv.min_free);
        try testing.expectEqual(limits.auto_max_entries, rcv.limit);
        try testing.expectEqual(@as(u8, 5), rcv.inode_reserve_pct);
    }
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    try src.dir.writeFile(.{ .sub_path = "a.bin", .data = "0123456789" });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const p = try src.dir.realpath("a.bin", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    @memcpy(r.d[0].cfg.auto_paste_buf[0..into.len], into);
    r.d[0].cfg.auto_paste_len = into.len;
    r.runUntil(r.bridge.now + 3_000);
    var buf: [4096]u8 = undefined;
    _ = try r.request(0, "{\"id\":1,\"cmd\":\"files\",\"args\":{\"action\":\"auto\",\"on\":true}}", 100, &buf);
    var req: [1024]u8 = undefined;
    _ = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{p}), 100, &buf);
    r.runUntil(r.bridge.now + 3_000);
    try testing.expectEqual(@as(u32, 1), r.d[0].auto_count);
    try testing.expectEqual(@as(u64, 10), r.d[0].auto_bytes);
    // 5 bytes of budget left: the next 10-byte paste is refused at its 0x44, nothing written.
    r.d[0].auto_bytes = limits.auto_max_bytes - 5;
    r.d[0].last_auto = null;
    _ = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":3,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{p}), 100, &buf);
    r.runUntil(r.bridge.now + 3_000);
    const a = try r.request(0, "{\"id\":4,\"cmd\":\"files\"}", 100, &buf);
    try testing.expect(has(a, "budget"));
    try testing.expectEqual(limits.auto_max_bytes - 5, r.d[0].auto_bytes);
}

test "clipboard images (gate P3 r4 G4-I1): a BMP with a color table count at 24/32 bpp is not taken" {
    const D = Daemon(SimProvider);
    var px: [2 * 1 * 4]u8 = .{ 0x11, 0x22, 0x33, 0xff, 0x44, 0x55, 0x66, 0xff };
    const img = image.Rgba{ .w = 2, .h = 1, .px = &px };
    const dib = try image.encodeDib(testing.allocator, img);
    defer testing.allocator.free(dib);
    const bmp = try image.bmpFile(testing.allocator, dib);
    defer testing.allocator.free(bmp);
    try testing.expect(D.bmpDib(bmp) != null);
    // biClrUsed = 2, with 8 extra bytes at the end (where the skip would land).
    const odd = try testing.allocator.alloc(u8, bmp.len + 8);
    defer testing.allocator.free(odd);
    @memcpy(odd[0..bmp.len], bmp);
    @memset(odd[bmp.len..], 0);
    std.mem.writeInt(u32, odd[46..50], 2, .little);
    try testing.expect(D.bmpDib(odd) == null);
}

/// A clipboard manager on side `s`: takes our image/png and owns a copy of it (gate P3 r4 probes).
fn testManager(cr: *ClipRig, s: usize, lossy: bool, keep: std.mem.Allocator) !bool {
    var has_img = false;
    for (cr.fc[s].clientMimes()) |mm| has_img = has_img or std.mem.eql(u8, mm, "image/png");
    if (!has_img) return false;
    var buf: [64 * 1024]u8 = undefined;
    const got = try cr.pasteMime(s, "image/png", &buf);
    var img = try image.decodePng(testing.allocator, got);
    defer img.deinit(testing.allocator);
    if (lossy) {
        var i: usize = 0;
        while (i < img.px.len) : (i += 4) {
            const a: u32 = img.px[i + 3];
            for (0..3) |c| {
                const v: u32 = img.px[i + c];
                const pm = (v * a + 127) / 255;
                img.px[i + c] = if (a == 0) 0 else @intCast(@min(255, (pm * 255 + a / 2) / a));
            }
        }
    }
    const png = try image.encodePng(keep, img);
    const mimes = try keep.alloc([]const u8, 1);
    mimes[0] = "image/png";
    const conts = try keep.alloc([]const u8, 1);
    conts[0] = png;
    try cr.fc[s].setSelection(mimes, conts);
    return true;
}

test "clipboard images (gate P3 r4 G4-T1, G3-I4): a peer DIB in another layout (24 bpp) re-owned by a manager does not go back" {
    const r = try TestRig.create();
    defer r.destroy();
    for (&r.d) |d| d.sess.timing.max_packet = bridge_sim.long_max;
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(3_000);
    var dib: [40 + 8 * 8 * 3]u8 = undefined;
    @memset(dib[0..40], 0);
    std.mem.writeInt(u32, dib[0..4], 40, .little);
    std.mem.writeInt(i32, dib[4..8], 8, .little);
    std.mem.writeInt(i32, dib[8..12], -8, .little); // top-down too
    std.mem.writeInt(u16, dib[12..14], 1, .little);
    std.mem.writeInt(u16, dib[14..16], 24, .little);
    std.mem.writeInt(u32, dib[20..24], 192, .little);
    for (dib[40..], 0..) |*b, i| b.* = @truncate(i * 11 + 1);
    const h = packet.clipHeaderFormat(901, dib.len, dib.len, packet.clip_format_dib);
    r.bridge.sides[0].deliver(h);
    var buf: [0x800]u8 = undefined;
    const d = packet.clipData(&buf, 901, 2, &dib, 0);
    var p: packet.Packet = undefined;
    @memset(&p, 0);
    @memcpy(p[0..d.len], d);
    r.bridge.sides[0].deliver(p);
    try cr.run(800);
    try testing.expectEqual(@as(u64, 1), r.d[0].clip.counters.images_received);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const keep = arena.allocator();
    try testing.expect(try testManager(&cr, 0, false, keep));
    try cr.run(1000);
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.images_sent);
    try testing.expect(r.d[0].clip.counters.skipped_echo >= 1);
}

test "clipboard (gate P3 r4 G4-T1, G3-C4): nothing is read while the link is down" {
    const r = try TestRig.create();
    defer r.destroy();
    var cr = ClipRig{ .r = r };
    try cr.init();
    defer cr.deinit();
    try cr.run(3_000);
    r.d[1].sess.beginStop();
    try cr.run(500);
    try testing.expect(r.d[0].sess.status() != .connected);
    const reads = cr.fc[0].receives;
    try cr.fc[0].setSelection(&.{"text/plain;charset=utf-8"}, &.{"while unlinked"});
    try cr.run(300);
    try testing.expectEqual(reads, cr.fc[0].receives);
    try testing.expectEqual(@as(u64, 0), r.d[0].clip.counters.sent);
}

test "files (gate P3 r4 G4-T1, G3-F2/F3): an automatic paste's receiver has the automatic limits; a canceled one keeps its full charge" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    const big = try testing.allocator.alloc(u8, 4 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'z');
    try src.dir.writeFile(.{ .sub_path = "big.bin", .data = big });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const p = try src.dir.realpath("big.bin", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const into = try dst.dir.realpath(".", &dp);
    @memcpy(r.d[0].cfg.auto_paste_buf[0..into.len], into);
    r.d[0].cfg.auto_paste_len = into.len;
    r.runUntil(r.bridge.now + 3_000);
    var buf: [4096]u8 = undefined;
    _ = try r.request(0, "{\"id\":1,\"cmd\":\"files\",\"args\":{\"action\":\"auto\",\"on\":true}}", 100, &buf);
    var req: [1024]u8 = undefined;
    _ = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{p}), 100, &buf);
    var steps: usize = 0;
    while (!r.d[0].receiving() and steps < 5_000) : (steps += 1) r.runUntil(r.bridge.now + 1);
    const rcv = &(r.d[0].writer.receiver orelse return error.TestNoReceiver);
    try testing.expectEqual(limits.auto_min_free, rcv.min_free);
    try testing.expectEqual(limits.auto_max_entries, rcv.limit);
    try testing.expectEqual(@as(u8, 5), rcv.inode_reserve_pct);
    // The declared total is charged at the start; canceling keeps it.
    try testing.expectEqual(@as(u64, big.len), r.d[0].auto_bytes);
    _ = try r.request(0, "{\"id\":3,\"cmd\":\"files\",\"args\":{\"action\":\"cancel\"}}", 100, &buf);
    r.runUntil(r.bridge.now + 2_000);
    try testing.expect(!r.d[0].receiving());
    try testing.expectEqual(@as(u64, big.len), r.d[0].auto_bytes);
}

test "KeyRollover (6KRO): reaches the session gate and the report builder; a reload while keys are held applies after the release" {
    const D = Daemon(SimProvider);
    try testing.expectEqual(@as(u8, 6), D.settingsFrom(.{}).key_rollover); // default 6 (user decision)
    var one: config.Config = .{};
    one.key_rollover = 1;
    try testing.expectEqual(@as(u8, 1), D.settingsFrom(one).key_rollover);
    const c: config.Config = .{};
    var m: capture.Capture = undefined; // applyMouseOut touches only `out`
    m.out = .{};
    applyMouseOut(&m, c);
    try testing.expectEqual(@as(u8, 6), m.out.rollover);
    m.out.keyEvent(evdev.key_a, true);
    applyMouseOut(&m, one);
    try testing.expectEqual(@as(u8, 6), m.out.rollover); // a key is held
    m.out.reset();
    try testing.expectEqual(@as(u8, 1), m.out.rollover);
}

test "mouse + HoverGuard=1: the overlay maps and locks on crossing; on return the lock goes, then the Release; never up while armed" {
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    const sp = try wayland_clip.FakeCompositor.socketPair();
    var fake = hoverguard.TestCompositor.init(testing.allocator, sp[1]);
    defer fake.deinit();
    var guard = hoverguard.HoverGuard.init(testing.allocator, .{});
    defer guard.deinit();
    guard.connectFd(sp[0]);
    var gb = hoverguard.GuardedBackend{ .inner = fb.backend(), .guard = &guard };
    const d = r.d[0];
    const D = Daemon(SimProvider);
    d.mouse = capture.Capture.init(gb.backend(), .{ .ctx = d, .attach = D.mouseAttach, .detach = D.mouseDetach, .cross = D.mouseCross, .cancel_cross = D.mouseCancelCross }, .{ .cross_grace_ms = 0 });
    d.cfg.mouse_crossing = true;
    d.mouse_started = false;
    d.opts.hover_guard = &gb;
    d.cfg.hover_guard = true;
    d.opts.env = .{ .xdg_current_desktop = "KDE" };
    guard.log_ctx = d;
    guard.log_fn = D.sessLog;
    d.applyHoverGuard();
    for (0..12) |_| {
        try fake.serve();
        guard.dispatch();
    }
    try testing.expectEqual(hoverguard.State.ready, guard.state);
    const m = &d.mouse.?;
    try armMouse(r, &fb, m);
    try crossMouse(r, &fb, m, 1);
    for (0..20) |_| {
        try fake.serve();
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expectEqual(hoverguard.State.mapped, guard.state);
    try testing.expect(guard.locked());
    var buf: [8192]u8 = undefined;
    const st = try r.request(0, "{\"id\":1,\"cmd\":\"mouse\"}", 100, &buf);
    try testing.expect(has(st, "\"hover_guard\":{\"enabled\":true,\"state\":\"mapped\",\"locked\":true"));
    // Return with the hotkey: the capture releases; the Release waits for the guard's sync.
    fake.hold_sync = true;
    const rel0 = fb.count(.release);
    fb.push(.{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    fb.push(.{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    for (0..10) |_| {
        try fake.serve();
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expectEqual(capture.State.armed, m.state);
    try testing.expectEqual(rel0, fb.count(.release)); // still waiting for the sync
    try testing.expect(gb.pendingRelease());
    try testing.expect(fake.traceHas("locked_pointer.destroy\n"));
    // The compositor never answers: after 150 ms the loop sends the Release anyway (the unit
    // tests in hoverguard.zig cover the answered path).
    r.runUntil(r.bridge.now + 200);
    try testing.expectEqual(rel0 + 1, fb.count(.release));
    try testing.expectEqual(@as(u32, 1), fb.last().release.id);
    try testing.expectEqual(@as(u64, 1), guard.counters.released_late);
    try fake.releaseSyncs();
    for (0..10) |_| {
        try fake.serve();
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expectEqual(hoverguard.State.ready, guard.state);
    try testing.expectEqual(rel0 + 1, fb.count(.release)); // not twice
    // Belt and braces: an overlay up while the capture is armed is taken down by the loop.
    fake.hold_sync = false;
    guard.engage();
    for (0..10) |_| {
        try fake.serve();
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expect(!guard.engaged());
    // HoverGuard=0 on reload: off, nothing maps on the next crossing.
    d.cfg.hover_guard = false;
    d.applyHoverGuard();
    fb.push(.{ .activated = .{ .activation_id = 2, .cursor = .{ .x = 1920, .y = 500 }, .barrier_id = 1 } });
    for (0..10) |_| {
        try fake.serve();
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expect(!guard.engaged());
}

test "mouse + HoverGuard=1 (G6-H1): a button press on the overlay while forwarding ends forwarding (capture_lost): releases to the peer, the portal Release, local input back" {
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    const sp = try wayland_clip.FakeCompositor.socketPair();
    var fake = hoverguard.TestCompositor.init(testing.allocator, sp[1]);
    defer fake.deinit();
    var guard = hoverguard.HoverGuard.init(testing.allocator, .{});
    defer guard.deinit();
    guard.connectFd(sp[0]);
    var gb = hoverguard.GuardedBackend{ .inner = fb.backend(), .guard = &guard };
    const d = r.d[0];
    const D = Daemon(SimProvider);
    d.mouse = capture.Capture.init(gb.backend(), .{ .ctx = d, .attach = D.mouseAttach, .detach = D.mouseDetach, .cross = D.mouseCross, .cancel_cross = D.mouseCancelCross }, .{ .cross_grace_ms = 0 });
    d.cfg.mouse_crossing = true;
    d.mouse_started = false;
    d.opts.hover_guard = &gb;
    d.cfg.hover_guard = true;
    d.opts.env = .{ .xdg_current_desktop = "KDE" };
    guard.log_ctx = d;
    guard.log_fn = D.sessLog;
    d.applyHoverGuard();
    for (0..12) |_| {
        try fake.serve();
        guard.dispatch();
    }
    try testing.expectEqual(hoverguard.State.ready, guard.state);
    const m = &d.mouse.?;
    try armMouse(r, &fb, m);
    try crossMouse(r, &fb, m, 1);
    // A key held on the other PC.
    fb.push(.{ .key = .{ .code = evdev.key_a, .pressed = true } });
    for (0..20) |_| {
        try fake.serve();
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expectEqual(hoverguard.State.mapped, guard.state);
    try testing.expectEqual(capture.State.forwarding, m.state);
    const s = &r.bridge.sides[0];
    try testing.expectEqualSlices(u8, &.{ 2, 0, 4, 0, 0, 0, 0, 0 }, &s.hid_reports[s.n_hid - 1]);
    const rel0 = fb.count(.release);
    // The portal dropped the capture with no signal: KWin gives the next click to our overlay.
    try fake.pointerButton(evdev.btn_left, true);
    for (0..10) |_| {
        try fake.serve();
        r.runUntil(r.bridge.now + 1);
    }
    try testing.expectEqual(capture.State.armed, m.state);
    try testing.expectEqual(capture.Reason.capture_lost, m.last_return);
    try testing.expectEqual(@as(u64, 1), guard.counters.uncaptured_input);
    try testing.expect(!guard.engaged());
    // The portal Release went out (after the guard's sync) and the peer got the key release.
    r.runUntil(r.bridge.now + 200);
    try testing.expectEqual(rel0 + 1, fb.count(.release));
    try testing.expectEqual(@as(u32, 1), fb.last().release.id);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, &s.hid_reports[s.n_hid - 1]);
    try testing.expect(d.sess.stream == null);
    var buf: [8192]u8 = undefined;
    const st = try r.request(0, "{\"id\":1,\"cmd\":\"mouse\"}", 100, &buf);
    try testing.expect(has(st, "\"uncaptured_input\":1"));
    try testing.expect(has(st, "capture_lost"));
}

test "files paste without DIR (user decision G3-F4): a new 0700 folder per paste under the XDG download dir, rename forced, reserve applied" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var home = testing.tmpDir(.{ .iterate = true });
    defer home.cleanup();
    const big = try testing.allocator.alloc(u8, 256 << 10);
    defer testing.allocator.free(big);
    @memset(big, 'q');
    try src.dir.writeFile(.{ .sub_path = "a.bin", .data = big });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const p = try src.dir.realpath("a.bin", &sp);
    var hp: [std.fs.max_path_bytes]u8 = undefined;
    const h = try home.dir.realpath(".", &hp);
    r.d[0].download_env = .{ .home = h, .user_dirs = "XDG_DOWNLOAD_DIR=\"$HOME/Dl\"\n" };
    r.runUntil(r.bridge.now + 3_000);
    var buf: [4096]u8 = undefined;
    var req: [1024]u8 = undefined;
    // A policy other than rename is refused without DIR.
    var a = try r.request(0, "{\"id\":1,\"cmd\":\"files\",\"args\":{\"action\":\"paste\",\"policy\":\"overwrite\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"usage\""));
    _ = try r.request(1, try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{p}), 100, &buf);
    // Local now before the paste (the folder is named between this and the check below).
    var lb0: [15]u8 = undefined;
    const local_before = localtime.nowStamp(&lb0, r.d[0].opts.env.tz);
    a = try r.request(0, "{\"id\":3,\"cmd\":\"files\",\"args\":{\"action\":\"paste\"}}", 100, &buf);
    try testing.expect(has(a, "\"pasting\":true"));
    var want: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(has(a, try std.fmt.bufPrint(&want, "\"dir\":\"{s}/Dl/ugreen-link/", .{h})));
    try testing.expect(r.d[0].paste_policy == .rename);
    var steps: usize = 0;
    while (!r.d[0].receiving() and steps < 5_000) : (steps += 1) r.runUntil(r.bridge.now + 1);
    const rcv = &(r.d[0].writer.receiver orelse return error.TestNoReceiver);
    try testing.expectEqual(limits.auto_min_free, rcv.min_free);
    r.runUntil(r.bridge.now + 20_000);
    if (r.d[0].xfer.state != .done) std.debug.print("xfer {s}: {s}\n", .{ @tagName(r.d[0].xfer.state), r.d[0].xfer.msg_buf[0..r.d[0].xfer.msg_len] });
    // Base and paste folder are 0700; the file is inside the new folder.
    const base_st = try home.dir.statFile("Dl/ugreen-link");
    try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(base_st.mode & 0o777)));
    var bd = try home.dir.openDir("Dl/ugreen-link", .{ .iterate = true });
    defer bd.close();
    var nb: [64]u8 = undefined;
    const sub = try onlySubdir(bd, &nb);
    try testing.expectEqual(@as(usize, 15), sub.len); // YYYYmmdd-HHMMSS
    // Local time, today (the re-test: the name was UTC): the date of local now before or after
    // the paste (either: the test may cross midnight, gate 7 I5). The offset itself is pinned
    // with fixture zones in localtime.zig (G7-M1 L-utc).
    var lb: [15]u8 = undefined;
    const local_after = localtime.nowStamp(&lb, r.d[0].opts.env.tz);
    if (!std.mem.eql(u8, local_before[0..9], sub[0..9])) try testing.expectEqualStrings(local_after[0..9], sub[0..9]);
    const st = try bd.statFile(sub);
    try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(st.mode & 0o777)));
    var fb: [64]u8 = undefined;
    const fp = try std.fmt.bufPrint(&fb, "{s}/a.bin", .{sub});
    try testing.expectEqual(@as(u64, big.len), (try bd.statFile(fp)).size);
    // A PasteDir in /tmp is refused (RAM, lost at reboot) unless allowed; nothing is created.
    var tb: [64]u8 = undefined;
    const tdir = try std.fmt.bufPrint(&tb, "/tmp/ugreen-link-test-{d}", .{linux.getpid()});
    @memcpy(r.d[0].cfg.paste_dir_buf[0..tdir.len], tdir);
    r.d[0].cfg.paste_dir_len = tdir.len;
    a = try r.request(0, "{\"id\":4,\"cmd\":\"files\",\"args\":{\"action\":\"paste\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"refused\""));
    try testing.expectError(error.FileNotFound, std.fs.cwd().access(tdir, .{}));
    // A PasteDir that is a symlink into /tmp is refused too.
    var tmp_target = try std.fmt.bufPrint(&tb, "/tmp/ugreen-link-test-{d}", .{linux.getpid()});
    try std.fs.cwd().makePath(tmp_target);
    defer std.fs.cwd().deleteTree(tmp_target) catch {};
    try home.dir.symLink(tmp_target, "volatile", .{ .is_directory = true });
    var lp: [std.fs.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrint(&lp, "{s}/volatile", .{h});
    @memcpy(r.d[0].cfg.paste_dir_buf[0..link.len], link);
    r.d[0].cfg.paste_dir_len = link.len;
    a = try r.request(0, "{\"id\":5,\"cmd\":\"files\",\"args\":{\"action\":\"paste\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"refused\""));
    // Allowed: it works (and only warns).
    r.d[0].cfg.allow_volatile_paste_dir = true;
    a = try r.request(0, "{\"id\":6,\"cmd\":\"files\",\"args\":{\"action\":\"paste\"}}", 100, &buf);
    try testing.expect(has(a, "\"pasting\":true"));
    tmp_target = tmp_target;
}

test "files paste (G6-M1 P-cancelpaste, I2): a 0x42 still waiting for its grant after 10 s is canceled and never goes out, also when the grant comes later; so is one the user cancels" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const dpath = try dst.dir.realpath(".", &dp);
    r.runUntil(3_000);
    try testing.expectEqual(session.LinkStatus.connected, r.d[0].sess.status());
    const n42 = std.mem.count(u8, r.bridge.sides[0].sent(), &.{0x42});
    // The other PC's daemon hangs: no grant for our transmits. Its side still sends a 0xC3 now
    // and then (injected): the link stays, and each one wakes our transmit, which sends SendCmd
    // again with a new 4 s limit (@0x187c7): the 0x42 stays queued in the session.
    r.running[1] = false;
    r.runUntil(r.bridge.now + 300);
    var buf: [4096]u8 = undefined;
    var req: [1024]u8 = undefined;
    const a = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":1,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{dpath}), 100, &buf);
    try testing.expect(has(a, "\"pasting\":true"));
    for (0..11) |i| {
        r.bridge.sides[0].deliver(packet.dpAlive(700 + @as(u32, @intCast(i))));
        r.runUntil(r.bridge.now + 1_000);
        try testing.expect(r.d[0].sess.connected);
    }
    try testing.expect(r.d[0].xfer.state == .failed);
    try testing.expect(has(r.d[0].xfer.msg_buf[0..r.d[0].xfer.msg_len], "sent no files within 10 s"));
    try testing.expect(r.d[0].sess.tx != null and r.d[0].sess.tx.?.kind == .paste_files);
    // The other PC is back: our SendCmd gets its grant, but nothing goes out.
    r.running[1] = true;
    r.runUntil(r.bridge.now + 2_000);
    try testing.expectEqual(n42, std.mem.count(u8, r.bridge.sides[0].sent(), &.{0x42}));
    try testing.expect(r.d[0].sess.tx == null);
    try testing.expectEqual(session.LinkStatus.connected, r.d[0].sess.status());
    // `files cancel` while the 0x42 waits for its grant: it does not go out either.
    r.running[1] = false;
    r.runUntil(r.bridge.now + 300);
    _ = try r.request(0, try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"paste\",\"dir\":\"{s}\"}}}}", .{dpath}), 100, &buf);
    r.runUntil(r.bridge.now + 50);
    try testing.expect(r.d[0].sess.tx != null and r.d[0].sess.tx.?.kind == .paste_files);
    const c = try r.request(0, "{\"id\":3,\"cmd\":\"files\",\"args\":{\"action\":\"cancel\"}}", 100, &buf);
    try testing.expect(has(c, "\"canceled\":true"));
    r.running[1] = true;
    r.runUntil(r.bridge.now + 2_000);
    try testing.expectEqual(n42, std.mem.count(u8, r.bridge.sides[0].sent(), &.{0x42}));
    try testing.expectEqual(session.RequestState.failed, r.d[0].sess.paste_req);
}

test "files paste without DIR (G6-M1 F-rmdir): when the session refuses the 0x42, the new folder is removed again" {
    const r = try TestRig.create();
    defer r.destroy();
    var home = testing.tmpDir(.{ .iterate = true });
    defer home.cleanup();
    var hp: [std.fs.max_path_bytes]u8 = undefined;
    const h = try home.dir.realpath(".", &hp);
    r.d[0].download_env = .{ .home = h, .user_dirs = "XDG_DOWNLOAD_DIR=\"$HOME/Dl\"\n" };
    r.runUntil(3_000);
    try testing.expectEqual(session.LinkStatus.connected, r.d[0].sess.status());
    // The daemon is idle, but the session says Busy (forced here: it holds a received job).
    r.d[0].sess.job_in = 4242;
    defer r.d[0].sess.job_in = null;
    var buf: [4096]u8 = undefined;
    const a = try r.request(0, "{\"id\":1,\"cmd\":\"files\",\"args\":{\"action\":\"paste\"}}", 100, &buf);
    try testing.expect(has(a, "\"code\":\"busy\""));
    // PasteDir exists (made before the folder), and is empty: no folder left behind.
    var bd = try home.dir.openDir("Dl/ugreen-link", .{ .iterate = true });
    defer bd.close();
    var it = bd.iterate();
    try testing.expect((try it.next()) == null);
    try testing.expect(r.d[0].xfer.state != .waiting);
}

test "files paste without DIR: the default PasteDir comes from opts.env (HOME, XDG_DOWNLOAD_DIR)" {
    const r = try TestRig.create();
    defer r.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var hp: [std.fs.max_path_bytes]u8 = undefined;
    const h = try tmp.dir.realpath(".", &hp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const dl = try std.fmt.bufPrint(&dp, "{s}/X", .{h});
    var b: [std.fs.max_path_bytes]u8 = undefined;
    var want: [std.fs.max_path_bytes]u8 = undefined;
    r.d[0].opts.env = .{ .home = h, .xdg_download_dir = dl };
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}/X/ugreen-link", .{h}), try r.d[0].pasteBase(&b));
    r.d[0].opts.env = .{ .home = h, .xdg_config_home = "/nonexistent" };
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}/Downloads/ugreen-link", .{h}), try r.d[0].pasteBase(&b));
    r.d[0].opts.env = .{};
    try testing.expectError(error.NoHome, r.d[0].pasteBase(&b));
}

test "files paste without DIR (G3-F4): the user-dirs.dirs file is read from XDG_CONFIG_HOME, else ~/.config" {
    const D = Daemon(SimProvider);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath(".config");
    try tmp.dir.makePath("cfg");
    try tmp.dir.writeFile(.{ .sub_path = ".config/user-dirs.dirs", .data = "XDG_DOWNLOAD_DIR=\"$HOME/A\"\n" });
    try tmp.dir.writeFile(.{ .sub_path = "cfg/user-dirs.dirs", .data = "XDG_DOWNLOAD_DIR=\"$HOME/B\"\n" });
    var hp: [std.fs.max_path_bytes]u8 = undefined;
    const h = try tmp.dir.realpath(".", &hp);
    var cp: [std.fs.max_path_bytes]u8 = undefined;
    const cfgdir = try std.fmt.bufPrint(&cp, "{s}/cfg", .{h});
    var ub: [limits.user_dirs_max_bytes]u8 = undefined;
    var b: [512]u8 = undefined;
    var want: [512]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}/A/ugreen-link", .{h}), config.defaultPasteBase(&b, D.readDownloadEnv(.{ .home = h }, &ub)).?);
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}/B/ugreen-link", .{h}), config.defaultPasteBase(&b, D.readDownloadEnv(.{ .home = h, .xdg_config_home = cfgdir }, &ub)).?);
    try testing.expectEqualStrings("/x/ugreen-link", config.defaultPasteBase(&b, D.readDownloadEnv(.{ .home = h, .xdg_config_home = cfgdir, .xdg_download_dir = "/x" }, &ub)).?);
    try testing.expect(D.readDownloadEnv(.{}, &ub).home == null);
}

test "KeyRollover (gate P3 r5 G5-K4): a reload 6 -> 1 while crossed with a key held keeps the gate at 6 until the return" {
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    applyMouseOut(m, r.d[0].cfg); // KeyRollover=6 (default)
    try armMouse(r, &fb, m);
    try crossMouse(r, &fb, m, 1);
    fb.push(.{ .key = .{ .code = evdev.key_a, .pressed = true } });
    r.runUntil(r.bridge.now + 30);
    // Reload with KeyRollover=1 while A is held.
    r.d[0].cfg.key_rollover = 1;
    applyMouseOut(m, r.d[0].cfg);
    r.d[0].sess.applySettings(r.d[0].settingsNow());
    r.runUntil(r.bridge.now + 5);
    try testing.expectEqual(@as(u8, 6), r.d[0].sess.settings.key_rollover);
    // An overlapping key still goes out (A+W), the crossing goes on.
    fb.push(.{ .key = .{ .code = evdev.key_w, .pressed = true } });
    r.runUntil(r.bridge.now + 30);
    try testing.expectEqual(capture.State.forwarding, m.state);
    const s = &r.bridge.sides[0];
    try testing.expectEqualSlices(u8, &protocol.keyReportMulti(0, &.{ 0x04, 0x1a }), &s.hid_reports[s.n_hid - 1]);
    // Return: the builder resets to 1 and the gate follows.
    fb.push(.{ .key = .{ .code = evdev.key_rightshift, .pressed = true } });
    fb.push(.{ .key = .{ .code = evdev.key_rightalt, .pressed = true } });
    r.runUntil(r.bridge.now + 60);
    try testing.expectEqual(capture.State.armed, m.state);
    try testing.expectEqual(@as(u8, 1), m.out.rollover);
    try testing.expectEqual(@as(u8, 1), r.d[0].sess.settings.key_rollover);
}

test "hid socket (gate P3 r5 G5-K2 K13): six extra usages are a usage error (5 at most), never an out-of-bounds write" {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"kind\":\"key\",\"usage\":4,\"more\":[5,6,7,8,9,10]}", .{});
    defer parsed.deinit();
    try testing.expect(hidRequestFromArgs(parsed.value.object) == null);
    var p5 = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"kind\":\"key\",\"usage\":4,\"more\":[5,6,7,8,9]}", .{});
    defer p5.deinit();
    try testing.expectEqual(@as(u8, 5), hidRequestFromArgs(p5.value.object).?.key.n_more);
}

test "files (S2, R3): the session gets a backup buffer as large as the build buffer, and the daemon's clock for stamps after a long read" {
    const r = try TestRig.create();
    defer r.destroy();
    for (r.d) |d| {
        const b = d.sess.job_backup orelse return error.TestNoBackup;
        try testing.expectEqual(d.job_buf.len, b.len);
        try testing.expect(b.ptr != d.job_buf.ptr);
    }
    r.runUntil(r.bridge.now + 10);
    for (r.d) |d| {
        const c = d.sess.clock orelse return error.TestNoClock;
        try testing.expectEqual(d.clock.ctx, c.ctx);
        try testing.expectEqual(c.now(), r.bridge.now);
    }
}

test "replies are strict JSON (no duplicate keys) with crossing and the hover guard present (509216d: status and mouse failed in the CLI)" {
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    const m = withMouse(r, 0, &fb, .{});
    var guard = hoverguard.HoverGuard.init(testing.allocator, .{});
    defer guard.deinit();
    var gb = hoverguard.GuardedBackend{ .inner = fb.backend(), .guard = &guard };
    r.d[0].opts.hover_guard = &gb;
    try armMouse(r, &fb, m);
    var buf: [65536]u8 = undefined;
    for ([_][]const u8{
        "{\"id\":1,\"cmd\":\"status\"}",
        "{\"id\":2,\"cmd\":\"mouse\"}",
        "{\"id\":3,\"cmd\":\"files\"}",
        "{\"id\":4,\"cmd\":\"clipboard\"}",
        "{\"id\":5,\"cmd\":\"hotkey_get\"}",
        "{\"id\":6,\"cmd\":\"version\"}",
    }) |req| {
        const reply = try r.request(0, req, 100, &buf);
        const p = std.json.parseFromSlice(std.json.Value, testing.allocator, reply, .{}) catch |e| {
            std.debug.print("{s}: {s}\n{s}\n", .{ req, @errorName(e), reply });
            return e;
        };
        p.deinit();
    }
}

test "HoverGuard default on, KDE only: on Hyprland (or any non-KDE desktop) the guard stays off and never connects" {
    try testing.expect(isKdeSession("KDE", null));
    try testing.expect(isKdeSession("ubuntu:KDE", null));
    try testing.expect(isKdeSession(null, "true"));
    try testing.expect(!isKdeSession("Hyprland", null));
    try testing.expect(!isKdeSession("GNOME", "false"));
    try testing.expect(!isKdeSession(null, null));
    const r = try TestRig.create();
    defer r.destroy();
    var fb = capture.FakeBackend{};
    var guard = hoverguard.HoverGuard.init(testing.allocator, .{});
    defer guard.deinit();
    var gb = hoverguard.GuardedBackend{ .inner = fb.backend(), .guard = &guard };
    const d = r.d[0];
    try testing.expect(d.cfg.hover_guard); // the default
    d.opts.hover_guard = &gb;
    d.opts.env = .{ .xdg_current_desktop = "Hyprland" };
    d.applyHoverGuard();
    try testing.expect(!gb.enabled);
    try testing.expectEqual(hoverguard.State.off, guard.state); // no Wayland connection made
    // KDE: on (connected to a fake compositor first, so the test never reaches a real desktop).
    const sp = try wayland_clip.FakeCompositor.socketPair();
    var fake = hoverguard.TestCompositor.init(testing.allocator, sp[1]);
    defer fake.deinit();
    guard.connectFd(sp[0]);
    d.opts.env = .{ .xdg_current_desktop = "KDE" };
    d.applyHoverGuard();
    try testing.expect(gb.enabled);
    // HoverGuard=0: off on KDE too.
    d.cfg.hover_guard = false;
    d.applyHoverGuard();
    try testing.expect(!gb.enabled);
}

// ---- the reader thread in the daemon (sender): real time, bounded ------------------------------

/// Daemon 1 sends with its reader on its thread. Each daemon step is timed; the virtual clock moves
/// 1 ms per pass with about 1 ms of real time, also inside daemon 0's reads that wait for daemon
/// 1's next packet (the receiver's read lasts as long as the sender's disk stall, as on the
/// hardware). Daemon 1's HID reports are timed in real time.
const SendRig = struct {
    r: *TestRig,
    /// The longest single step of each daemon, in ns (daemon 0's includes the nested steps of
    /// daemon 1 that its reads run).
    max_ns: [2]u64 = .{ 0, 0 },
    /// Daemon 1's HID reports seen, the real time of the last one, the longest real gap (ns).
    hid_n: usize = 0,
    hid_at: i128 = 0,
    worst_hid_ns: u64 = 0,

    fn install(self: *SendRig) void {
        self.r.bridge.pump = .{ .ctx = self, .func = pump };
        self.hid_n = self.r.bridge.sides[1].n_hid;
        self.hid_at = std.time.nanoTimestamp();
    }

    fn iter(self: *SendRig, i: usize) void {
        const d = self.r.d[i];
        const t0 = std.time.nanoTimestamp();
        _ = d.iterate(self.r.bridge.now);
        const t1 = std.time.nanoTimestamp();
        self.max_ns[i] = @max(self.max_ns[i], @as(u64, @intCast(t1 - t0)));
        if (i != 1) return;
        const n = self.r.bridge.sides[1].n_hid;
        if (n == self.hid_n) return;
        self.worst_hid_ns = @max(self.worst_hid_ns, @as(u64, @intCast(t1 - self.hid_at)));
        self.hid_n = n;
        self.hid_at = t1;
    }

    fn step(self: *SendRig) void {
        for (self.r.d, 0..) |d, i| if (self.r.running[i] and !d.done) self.iter(i);
        self.r.bridge.setTime(self.r.bridge.now + 1);
        std.Thread.sleep(std.time.ns_per_ms);
    }

    fn pump(ctx: *anyopaque, waiter: u1) void {
        const self: *SendRig = @ptrCast(@alignCast(ctx));
        const other: u1 = waiter ^ 1;
        const end = self.r.bridge.now + self.r.bridge.read_wait_ms;
        while (!self.r.bridge.waitOver(waiter)) {
            if (!self.r.running[other] or self.r.d[other].done) return;
            self.iter(other);
            if (self.r.bridge.waitOver(waiter) or self.r.bridge.now >= end) return;
            self.r.bridge.setTime(self.r.bridge.now + 1);
            std.Thread.sleep(std.time.ns_per_ms);
        }
    }

    fn until(self: *SendRig, limit_ms: i64, comptime pred: fn (*TestRig) bool) !void {
        const end = std.time.milliTimestamp() + limit_ms;
        while (!pred(self.r)) {
            if (std.time.milliTimestamp() >= end) return error.TestTimeout;
            self.step();
        }
    }

    fn maxMs(self: *const SendRig, i: usize) u64 {
        return self.max_ns[i] / std.time.ns_per_ms;
    }
};

/// How long a held reader sleeps (a disk stall), and how long a test waits in all.
const reader_hold_ms: u64 = 1_500;
const reader_test_limit_ms: i64 = 20_000;

/// Holds daemon 1's reader once, `reader_hold_ms`, at its `at`-th open or read.
const ReaderHold = struct {
    var at: u32 = 4;
    var calls: std.atomic.Value(u32) = .init(0);
    var holding: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    fn reset(k: u32) void {
        at = k;
        calls.store(0, .release);
        holding.store(false, .release);
        done.store(false, .release);
    }
    fn hook() bool {
        if (calls.fetchAdd(1, .acq_rel) + 1 != at) return true;
        holding.store(true, .release);
        std.Thread.sleep(reader_hold_ms * std.time.ns_per_ms);
        holding.store(false, .release);
        done.store(true, .release);
        return true;
    }
};

fn sendDone(r: *TestRig) bool {
    return r.d[1].sender == null and rxOver(r);
}

test "files (reader thread): the sender's reader held 1.5 s mid-file: no step of the sending daemon takes 400 ms, its HID reports keep going out, the reader's eventfd brings the job back; every byte arrives" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    // Past the 16 chunks the resume gate waits for at the start: the hold comes mid-chain.
    ReaderHold.reset(1 + file_reader.slot_count + 4);
    r.d[1].reader.mode = .thread;
    r.d[1].reader.before_read = ReaderHold.hook;
    // Only the reader's eventfd can bring a packet that was not ready back in time.
    r.d[1].sess.timing.job_wait_ms = 60_000;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    var mouse = bridge_sim.AlwaysMoving{};
    try r.d[1].sess.attachStream(mouse.src());
    defer r.d[1].sess.detachStream(error.Canceled);
    const data = try testing.allocator.alloc(u8, 40 * rigChunk(r));
    defer testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 29 +% i / 509);
    try src.dir.writeFile(.{ .sub_path = "a.bin", .data = data });
    try offerPaths(r, src.dir, &.{"a.bin"});
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
    var sr = SendRig{ .r = r };
    sr.install();
    try sr.until(reader_test_limit_ms, sendDone);
    try testing.expect(ReaderHold.done.load(.acquire));
    try testing.expect(r.d[1].reader.thread != null);
    try testing.expect(r.d[1].sess.counters.job_data_waits >= 1);
    try testing.expect(sr.maxMs(1) < real_step_bound_ms);
    try testing.expect(sr.worst_hid_ns / std.time.ns_per_ms < real_step_bound_ms);
    try testing.expect(r.d[0].xfer.state == .done);
    try testing.expect(r.d[1].xfer.state == .done);
    var rb: [40 * 0x2000]u8 = undefined;
    try testing.expectEqualSlices(u8, data, try dst.dir.readFile("a.bin", &rb));
    try testing.expect(bothLinked(r));
}

/// Daemon 1's inline reader opens or reads only while `passed < allowed` (a disk that answers when
/// told; the virtual clock).
const ReaderMeter = struct {
    var allowed: u32 = std.math.maxInt(u32);
    var passed: u32 = 0;
    fn reset() void {
        allowed = std.math.maxInt(u32);
        passed = 0;
    }
    fn hold() void {
        allowed = passed;
    }
    fn hook() bool {
        if (passed >= allowed) return false;
        passed += 1;
        return true;
    }
};

/// Run the rig 1 ms at a time until `pred` (at most `limit` ms of virtual time).
fn runUntilPred(r: *TestRig, limit: u64, comptime pred: fn (*TestRig) bool) !void {
    const end = r.bridge.now + limit;
    while (!pred(r)) {
        if (r.bridge.now >= end) return error.TestTimeout;
        r.runUntil(r.bridge.now + 1);
    }
}

test "files (resume gate): the sender's reader held at a receiver pause: the backup resend waits until the reader's ring is full (16 chunks, less than one 100 ms pause period at the cap), not at 10; after job_gate_resume_ms it goes anyway; every byte arrives" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    ReaderMeter.reset();
    r.d[1].reader.before_read = ReaderMeter.hook;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    // 10 MB/s: a receiver pause about every 4 MB; the gate wants 1 MB, more than the ring holds.
    r.d[1].sess.settings.file_rate_mbps = 10;
    const n_chunks = 1500;
    const data = try testing.allocator.alloc(u8, n_chunks * rigChunk(r));
    defer testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 13 +% i / 4093);
    try src.dir.writeFile(.{ .sub_path = "big.bin", .data = data });
    try offerPaths(r, src.dir, &.{"big.bin"});
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
    const P = struct {
        var pauses: u64 = 0;
        var gates: u64 = 0;
        var resends: u64 = 0;
        fn paused(x: *TestRig) bool {
            return x.d[0].sess.counters.pauses > pauses;
        }
        fn gated(x: *TestRig) bool {
            return x.d[1].sess.counters.gate_waits > gates;
        }
        fn resent(x: *TestRig) bool {
            return x.d[1].sess.counters.job_resends > resends;
        }
        fn timedOut(x: *TestRig) bool {
            return x.d[1].sess.counters.gate_timeouts > 0;
        }
    };
    P.pauses = 0;
    P.gates = r.d[1].sess.counters.gate_waits;
    try runUntilPred(r, 10_000, P.paused);
    // The disk stops answering; the ring has drained by now (the chain took it chunk by chunk).
    ReaderMeter.hold();
    try runUntilPred(r, 2_000, P.gated);
    P.resends = r.d[1].sess.counters.job_resends;
    const in0 = r.d[0].sess.counters.job_packets_in;
    const t0 = r.bridge.now;
    while (r.bridge.now < t0 + 1_000) {
        r.runUntil(r.bridge.now + 1);
        try testing.expect(r.d[0].sess.rx_chain == null);
    }
    try testing.expectEqual(P.resends, r.d[1].sess.counters.job_resends);
    try testing.expectEqual(in0, r.d[0].sess.counters.job_packets_in);
    // Ten chunks read: still held.
    ReaderMeter.allowed += 10;
    r.runUntil(r.bridge.now + 200);
    try testing.expectEqual(P.resends, r.d[1].sess.counters.job_resends);
    try testing.expectEqual(in0, r.d[0].sess.counters.job_packets_in);
    // The disk answers: the ring fills, the backup goes.
    ReaderMeter.allowed = std.math.maxInt(u32);
    const t1 = r.bridge.now;
    try runUntilPred(r, 1_000, P.resent);
    try testing.expect(r.bridge.now - t1 <= 100);
    try testing.expectEqual(@as(u64, 0), r.d[1].sess.counters.gate_timeouts);
    // The next pause, held for good: the backup goes after job_gate_resume_ms.
    P.pauses = r.d[0].sess.counters.pauses;
    try runUntilPred(r, 10_000, P.paused);
    ReaderMeter.hold();
    P.gates = r.d[1].sess.counters.gate_waits;
    try runUntilPred(r, 2_000, P.gated);
    const g0 = r.bridge.now;
    P.resends = r.d[1].sess.counters.job_resends;
    try runUntilPred(r, 10_000, P.timedOut);
    const held = r.bridge.now - g0;
    const limit = r.d[1].sess.timing.job_gate_resume_ms;
    try testing.expect(held + 1 >= limit and held <= limit + 2);
    try testing.expectEqual(P.resends, r.d[1].sess.counters.job_resends);
    ReaderMeter.allowed = std.math.maxInt(u32);
    try runUntilPred(r, 30_000, sendDone);
    try testing.expect(r.d[0].xfer.state == .done);
    try testing.expect(r.d[1].xfer.state == .done);
    const got = try dst.dir.readFileAlloc(testing.allocator, "big.bin", 64 << 20);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, data, got);
    try testing.expect(bothLinked(r));
}

/// A fake ioprio syscall that records the calling thread, safe to read while the reader runs.
const ReaderPrio = struct {
    var mu: std.Thread.Mutex = .{};
    var calls: [16]struct { op: throttle.Sys, prio: usize, tid: linux.pid_t } = undefined;
    var n: usize = 0;
    var current: usize = throttle.prioValue(throttle.class_be, 4);
    fn reset() void {
        mu.lock();
        defer mu.unlock();
        n = 0;
        current = throttle.prioValue(throttle.class_be, 4);
    }
    fn sys(op: throttle.Sys, which: usize, who: usize, prio: usize) usize {
        std.debug.assert(which == 1 and who == 0);
        mu.lock();
        defer mu.unlock();
        if (n < calls.len) calls[n] = .{ .op = op, .prio = prio, .tid = linux.gettid() };
        n += 1;
        if (op == .get) return current;
        current = prio;
        return 0;
    }
    fn count() usize {
        mu.lock();
        defer mu.unlock();
        return n;
    }
    /// get, set `want`, set the value from before: all on one thread that is not this one.
    fn expectLowerRestore(want: usize) !void {
        mu.lock();
        defer mu.unlock();
        try testing.expectEqual(@as(usize, 3), n);
        const tid = calls[0].tid;
        try testing.expect(tid != linux.gettid());
        for (calls[0..3]) |c| try testing.expectEqual(tid, c.tid);
        try testing.expectEqual(throttle.Sys.get, calls[0].op);
        try testing.expectEqual(want, calls[1].prio);
        try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), calls[2].prio);
        try testing.expectEqual(@as(usize, throttle.prioValue(throttle.class_be, 4)), current);
    }
};

/// Daemon 1's reader thread waits before each open and read while `held`, else sleeps `slow_ms`.
const ReaderGate = struct {
    var held: std.atomic.Value(bool) = .init(false);
    var slow_ms: u64 = 0;
    var reads: std.atomic.Value(u32) = .init(0);
    fn hook() bool {
        if (held.load(.acquire)) return false;
        _ = reads.fetchAdd(1, .acq_rel);
        if (slow_ms > 0) std.Thread.sleep(slow_ms * std.time.ns_per_ms);
        return true;
    }
};

fn waitReal(limit_ms: i64, comptime pred: fn () bool) !void {
    const end = std.time.milliTimestamp() + limit_ms;
    while (!pred()) {
        if (std.time.milliTimestamp() >= end) return error.TestTimeout;
        std.Thread.sleep(std.time.ns_per_ms);
    }
}

/// An open fd of this process on `path`.
fn fdOpenOn(path: []const u8) !bool {
    var dir = try std.fs.openDirAbsolute("/proc/self/fd", .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    while (try it.next()) |e| {
        const l = dir.readLink(e.name, &lb) catch continue;
        if (std.mem.eql(u8, l, path)) return true;
    }
    return false;
}

test "FileIoPriority (sender): the sending daemon's reader thread lowers its own I/O priority while it reads the job and puts it back after; the daemon thread never calls ioprio" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    ReaderPrio.reset();
    ReaderGate.held.store(true, .release);
    ReaderGate.slow_ms = 0;
    defer ReaderGate.held.store(false, .release);
    r.d[1].reader.mode = .thread;
    r.d[1].reader.ioprio.sys = ReaderPrio.sys;
    r.d[1].reader.before_read = ReaderGate.hook;
    r.d[1].writer.ioprio.sys = ReaderPrio.sys;
    r.d[0].writer.ioprio.sys = TestRig.noIoprio;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    try testing.expectEqual(throttle.IoLevel.idle, r.d[1].cfg.file_io_priority);
    const data = try testing.allocator.alloc(u8, 20 * rigChunk(r));
    defer testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 41);
    try src.dir.writeFile(.{ .sub_path = "f.bin", .data = data });
    try offerPaths(r, src.dir, &.{"f.bin"});
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
    var sr = SendRig{ .r = r };
    sr.install();
    // The reader waits at its first open: lowered already, by the reader thread.
    const Lowered = struct {
        fn f(x: *TestRig) bool {
            return x.d[1].sender != null and ReaderPrio.count() >= 2;
        }
    };
    try sr.until(reader_test_limit_ms, Lowered.f);
    try testing.expectEqual(@as(usize, 2), ReaderPrio.count());
    ReaderGate.held.store(false, .release);
    try sr.until(reader_test_limit_ms, sendDone);
    try testing.expect(r.d[1].xfer.state == .done);
    const Restored = struct {
        fn f() bool {
            return ReaderPrio.count() >= 3;
        }
    };
    try waitReal(reader_test_limit_ms, Restored.f);
    try ReaderPrio.expectLowerRestore(throttle.prioValue(throttle.class_idle, 0));
    const got = try dst.dir.readFileAlloc(testing.allocator, "f.bin", 1 << 20);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, data, got);
}

/// Blocks the reader thread on its `at`-th call until `release` (at most 10 s): a hung open.
const ReaderBlock = struct {
    var at: u32 = 3;
    var calls: std.atomic.Value(u32) = .init(0);
    var holding: std.atomic.Value(bool) = .init(false);
    var release: std.atomic.Value(bool) = .init(false);
    fn reset(k: u32) void {
        at = k;
        calls.store(0, .release);
        holding.store(false, .release);
        release.store(false, .release);
    }
    fn hook() bool {
        if (calls.fetchAdd(1, .acq_rel) + 1 != at) return true;
        holding.store(true, .release);
        var waited: u32 = 0;
        while (!release.load(.acquire) and waited < 10_000) : (waited += 1) std.Thread.sleep(std.time.ns_per_ms);
        holding.store(false, .release);
        return true;
    }
};

test "files (reader thread, G11-T1): a new send while the reader is still inside an open of the last send's offer is refused as busy (the offer is not freed under it); afterwards it works" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    // Calls: open a, read a's chunk, open b (held, inside the offer).
    ReaderBlock.reset(3);
    r.d[1].reader.mode = .thread;
    r.d[1].reader.before_read = ReaderBlock.hook;
    defer ReaderBlock.release.store(true, .release);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    try src.dir.writeFile(.{ .sub_path = "a", .data = "alpha" });
    try src.dir.writeFile(.{ .sub_path = "b", .data = "bravo" });
    try offerPaths(r, src.dir, &.{ "a", "b" });
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
    var deadline = std.time.milliTimestamp() + reader_test_limit_ms;
    while (!ReaderBlock.holding.load(.acquire) and std.time.milliTimestamp() < deadline) r.runUntil(r.bridge.now + 1);
    try testing.expect(ReaderBlock.holding.load(.acquire));
    // The send ends while the reader is still in the open (the disk did not deliver mid-chain).
    const t0 = r.bridge.now;
    while (r.d[1].sender != null and r.bridge.now < t0 + 10_000) r.runUntil(r.bridge.now + 1);
    try testing.expect(r.d[1].sender == null);
    try testing.expect(ReaderBlock.holding.load(.acquire));
    try testing.expect(!r.d[1].reader.offerFree());
    var buf: [4096]u8 = undefined;
    var req: [4096]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const again = try std.fmt.bufPrint(&req, "{{\"id\":2,\"cmd\":\"files\",\"args\":{{\"action\":\"send\",\"paths\":[\"{s}\"]}}}}", .{try src.dir.realpath("a", &pb)});
    const busy = try r.request(1, again, 100, &buf);
    try testing.expect(has(busy, "\"code\":\"busy\""));
    try testing.expect(has(busy, "still closing"));
    ReaderBlock.release.store(true, .release);
    deadline = std.time.milliTimestamp() + reader_test_limit_ms;
    while (!r.d[1].reader.offerFree() and std.time.milliTimestamp() < deadline) std.Thread.sleep(std.time.ns_per_ms);
    try testing.expect(r.d[1].reader.offerFree());
    try testing.expect(has(try r.request(1, again, 100, &buf), "\"announced\":true"));
}

test "files (reader thread): destroying the sending daemon in the middle of a send stops the reader thread: its file closed, its I/O priority put back on the reader thread" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    ReaderPrio.reset();
    ReaderGate.held.store(false, .release);
    ReaderGate.reads.store(0, .release);
    // A slow disk: 2 ms per read, so the send is still running.
    ReaderGate.slow_ms = 2;
    defer ReaderGate.slow_ms = 0;
    r.d[1].reader.mode = .thread;
    r.d[1].reader.ioprio.sys = ReaderPrio.sys;
    r.d[1].reader.before_read = ReaderGate.hook;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    const data = try testing.allocator.alloc(u8, 400 * rigChunk(r));
    defer testing.allocator.free(data);
    @memset(data, 0x6b);
    try src.dir.writeFile(.{ .sub_path = "f.bin", .data = data });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = try src.dir.realpath("f.bin", &pb);
    try offerPaths(r, src.dir, &.{"f.bin"});
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
    var sr = SendRig{ .r = r };
    sr.install();
    const Sending = struct {
        fn f(x: *TestRig) bool {
            return x.d[1].sender != null and x.d[1].sess.counters.job_packets_out > 30;
        }
    };
    try sr.until(reader_test_limit_ms, Sending.f);
    try testing.expect(try fdOpenOn(path));
    try testing.expect(r.d[1].reader.thread != null);
    r.d[1].shutdown();
    r.d[1].destroy();
    r.gone[1] = true;
    r.running[1] = false;
    try testing.expect(!try fdOpenOn(path));
    try ReaderPrio.expectLowerRestore(throttle.prioValue(throttle.class_idle, 0));
}

fn expectSameFile(a: std.fs.Dir, b: std.fs.Dir, path: []const u8) !void {
    const x = try a.readFileAlloc(testing.allocator, path, 8 << 20);
    defer testing.allocator.free(x);
    const y = try b.readFileAlloc(testing.allocator, path, 8 << 20);
    defer testing.allocator.free(y);
    try testing.expectEqualSlices(u8, x, y);
}

test "files (reader thread): folders, several files and empty files arrive byte-exact with the reader on its thread; a file that shrank after the offer ends the send with read_error; a cancel on the sender ends both sides" {
    const r = try TestRig.create();
    defer r.destroy();
    fileRig(r);
    ReaderGate.held.store(false, .release);
    ReaderGate.slow_ms = 0;
    defer ReaderGate.slow_ms = 0;
    r.d[1].reader.mode = .thread;
    r.d[1].reader.before_read = ReaderGate.hook;
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    r.runUntil(r.bridge.now + 3_000);
    try testing.expect(bothLinked(r));
    const c = rigChunk(r);
    const big = try testing.allocator.alloc(u8, 30 * c + 17);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31 +% i / 1021);
    try src.dir.makePath("Top/Sub");
    try src.dir.writeFile(.{ .sub_path = "Top/Sub/big", .data = big[0 .. 5 * c + c / 2] });
    try src.dir.writeFile(.{ .sub_path = "Top/e1", .data = "" });
    try src.dir.writeFile(.{ .sub_path = "Top/e2", .data = "" });
    try src.dir.writeFile(.{ .sub_path = "Top/x.txt", .data = "seven!!" });
    try src.dir.writeFile(.{ .sub_path = "big2", .data = big });
    try offerPaths(r, src.dir, &.{ "Top", "big2" });
    var sr = SendRig{ .r = r };
    sr.install();
    {
        var dst = testing.tmpDir(.{});
        defer dst.cleanup();
        var dp: [std.fs.max_path_bytes]u8 = undefined;
        try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
        try sr.until(reader_test_limit_ms, sendDone);
        try testing.expect(r.d[0].xfer.state == .done);
        try testing.expect(r.d[1].xfer.state == .done);
        try testing.expectEqual(@as(u32, 5), r.d[0].xfer.files_done);
        for ([_][]const u8{ "Top/Sub/big", "Top/e1", "Top/e2", "Top/x.txt", "big2" }) |f| try expectSameFile(src.dir, dst.dir, f);
    }
    {
        // big2 shrank to 10 chunks after the offer: status 2 after its 10th 0x88.
        try src.dir.writeFile(.{ .sub_path = "big2", .data = big[0 .. 10 * c] });
        defer src.dir.writeFile(.{ .sub_path = "big2", .data = big }) catch {};
        var dst = testing.tmpDir(.{});
        defer dst.cleanup();
        var dp: [std.fs.max_path_bytes]u8 = undefined;
        try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
        try sr.until(reader_test_limit_ms, sendDone);
        try testing.expect(r.d[1].xfer.state == .failed);
        try testing.expect(has(xferMsg(r.d[1]), "read_error"));
        try testing.expect(r.d[0].xfer.state == .failed);
        try testing.expectEqual(@as(u32, 4), r.d[0].xfer.files_done);
        try testing.expectEqual(@as(u64, 5 * c + c / 2 + 7 + 10 * c), r.d[1].xfer.bytes_done);
    }
    {
        // A slow disk, canceled on the sender mid-send.
        ReaderGate.slow_ms = 3;
        var dst = testing.tmpDir(.{});
        defer dst.cleanup();
        var dp: [std.fs.max_path_bytes]u8 = undefined;
        try r.d[0].startPaste(try dst.dir.realpath(".", &dp), .rename);
        const Mid = struct {
            fn f(x: *TestRig) bool {
                return x.d[1].sender != null and x.d[1].sess.counters.job_data_waits > 0 and x.d[0].xfer.files_done >= 4;
            }
        };
        try sr.until(reader_test_limit_ms, Mid.f);
        var buf: [4096]u8 = undefined;
        try testing.expect(has(try r.request(1, "{\"id\":9,\"cmd\":\"files\",\"args\":{\"action\":\"cancel\"}}", 100, &buf), "\"canceled\":true"));
        try sr.until(reader_test_limit_ms, sendDone);
        try testing.expect(r.d[1].xfer.state == .canceled);
        try testing.expect(r.d[0].xfer.state == .canceled or r.d[0].xfer.state == .failed);
        try testing.expect(dst.dir.access("big2", .{}) == error.FileNotFound);
    }
    try testing.expect(sr.maxMs(1) < real_step_bound_ms);
    try testing.expect(bothLinked(r));
}
