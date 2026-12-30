// SPDX-License-Identifier: GPL-3.0-or-later
//! Client commands: each sends one request over the control
//! socket and prints the reply. `config` and `arrangement` edit the file and work without a
//! daemon; they ask a running daemon to reload.

const std = @import("std");
const ugreen = @import("ugreen");
const ipc = ugreen.ipc;
const config = ugreen.config;
const constants = ugreen.constants;
const protocol = ugreen.protocol;
const daemon = ugreen.daemon;
const posix = std.posix;
const limits = ugreen.limits;
const timing = ugreen.timing;
const keys = ugreen.keys;
const capture = ugreen.capture;
const XferState = daemon.XferState;
const Flag = keys.Flag;
const hasFlag = keys.hasFlag;
const flagValue = keys.flagValue;

pub const Global = struct {
    json: bool = false,
    quiet: bool = false,
    verbose: u8 = 0,
    socket: ?[]const u8 = null,
    /// `--config PATH`, else the default (`paths.configFile`, resolved once by main); null = none.
    config_path: ?[]const u8 = null,
    /// The environment, read once by main (the control socket without `--socket`).
    env: ugreen.env.Env = .{},
    /// What `clipboard send --stdin` reads.
    stdin: std.fs.File = std.fs.File.stdin(),
    /// The longest a command waits for the daemon (`timing.cli_reply_ms`; tests shorten it).
    reply_timeout_ms: u64 = timing.cli_reply_ms,
    /// The longest `files send` waits for its reply (`timing.cli_files_send_reply_ms`).
    files_send_timeout_ms: u64 = timing.cli_files_send_reply_ms,
};

/// Exit codes.
pub const Exit = struct {
    const Code = ugreen.exit.Code;
    pub const ok: u8 = Code.ok.int();
    pub const failed: u8 = Code.failed.int();
    pub const usage: u8 = Code.usage.int();
    pub const no_daemon: u8 = Code.no_daemon.int();
    pub const no_device: u8 = Code.no_device.int();
    pub const timeout: u8 = Code.timeout.int();
    pub const canceled: u8 = Code.canceled.int();
    pub const config: u8 = Code.config.int();
    pub const no_reply: u8 = Code.no_reply.int();
};

pub const Reply = struct {
    arena: std.heap.ArenaAllocator,
    ok: bool,
    /// `socket_protocol` of the daemon (null: a daemon from before versioning).
    protocol: ?i64 = null,
    /// `result` or `error` object.
    body: std.json.Value,
    raw_body: []const u8,

    pub fn deinit(self: *Reply) void {
        self.arena.deinit();
    }

    pub fn errCode(self: *const Reply) ipc.ErrorCode {
        if (self.body != .object) return .@"error";
        const c = self.body.object.get("code") orelse return .@"error";
        return if (c == .string) ipc.ErrorCode.parse(c.string) else .@"error";
    }

    fn errMessage(self: *const Reply) []const u8 {
        if (self.body != .object) return "";
        const m = self.body.object.get("message") orelse return "";
        return if (m == .string) m.string else "";
    }
};

fn sockPath(buf: []u8, g: Global) []const u8 {
    return ipc.socketPath(buf, g.socket, g.env) catch "/nonexistent";
}

pub fn parseReply(alloc: std.mem.Allocator, line: []const u8) !Reply {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{ .duplicate_field_behavior = .use_last });
    if (v != .object) return error.BadReply;
    const ok_v = v.object.get("ok") orelse return error.BadReply;
    const ok = ok_v == .bool and ok_v.bool;
    const body = v.object.get(if (ok) "result" else "error") orelse .null;
    const proto = protocolOf(v.object.get("socket_protocol"));
    var w: std.Io.Writer.Allocating = .init(arena.allocator());
    std.json.Stringify.value(body, .{}, &w.writer) catch return error.BadReply;
    return .{ .arena = arena, .ok = ok, .protocol = proto, .body = body, .raw_body = w.written() };
}

fn protocolOf(field: ?std.json.Value) ?i64 {
    const p = field orelse return null;
    if (p != .integer) return -1;
    return p.integer;
}

/// `ProtocolMismatch` (the error and its fix written to `err`) unless the reply's
/// `socket_protocol` is ours.
pub fn checkProtocol(r: *Reply, err: *std.Io.Writer) !void {
    if (r.protocol) |p| if (p == constants.socket_protocol) return;
    try err.print("error: the running daemon speaks control protocol {d}, this ugreen-link speaks {d} (an upgrade with the old daemon still running): run `ugreen-link stop`, then start the daemon again\n", .{ r.protocol orelse 0, constants.socket_protocol });
    r.deinit();
    return error.ProtocolMismatch;
}

fn call(alloc: std.mem.Allocator, g: Global, req: []const u8, err: *std.Io.Writer) !Reply {
    return callWithin(alloc, g, req, g.reply_timeout_ms, err);
}

fn callWithin(alloc: std.mem.Allocator, g: Global, req: []const u8, timeout_ms: u64, err: *std.Io.Writer) !Reply {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const fd = try connectOrSay(g, &pb, timeout_ms, err);
    defer posix.close(fd);
    sendRequest(fd, req) catch |e| return noReplyOr(e, send_failed, timeout_ms, err);
    var lr = ipc.LineReader{ .fd = fd };
    const read = lr.next() catch |e| return noReplyOr(e, read_failed, timeout_ms, err);
    const line = read orelse {
        try err.writeAll(closed_without_reply);
        return error.ConnectFailed;
    };
    var r = try parseOrSay(alloc, line, err);
    try checkProtocol(&r, err);
    return r;
}

fn parseOrSay(alloc: std.mem.Allocator, line: []const u8, err: *std.Io.Writer) !Reply {
    return parseReply(alloc, line) catch |e| {
        if (e == error.OutOfMemory) return e;
        try err.print("error: the daemon's reply is not valid ({s})\n", .{@errorName(e)});
        return error.BadReply;
    };
}

fn connectOrSay(g: Global, pb: []u8, timeout_ms: u64, err: *std.Io.Writer) !posix.fd_t {
    return ipc.connectWithin(sockPath(pb, g), timeout_ms) catch |e| {
        switch (e) {
            error.NoDaemon => {
                try err.writeAll("error: the ugreen-link daemon is not running (start it with `ugreen-link daemon`)\n");
                return error.NoDaemon;
            },
            error.Timeout => return noReplyOr(e, "", timeout_ms, err),
            error.NotOurDaemon => try err.print("error: the process on {s} runs as another user; not talking to it (remove it, or set XDG_RUNTIME_DIR)\n", .{sockPath(pb, g)}),
            else => try err.print("error: cannot connect to the daemon ({s})\n", .{@errorName(e)}),
        }
        return error.ConnectFailed;
    };
}

fn sendRequest(fd: posix.fd_t, req: []const u8) !void {
    try ipc.writeAll(fd, req);
    try ipc.writeAll(fd, "\n");
}

const send_failed = "cannot send the request to the daemon";
const closed_without_reply = "error: the daemon closed the connection without a reply (its log may say why)\n";
const read_failed = "cannot read the daemon's reply";

fn noReplyOr(e: anyerror, what: []const u8, timeout_ms: u64, err: *std.Io.Writer) anyerror {
    if (e != error.Timeout) {
        err.print("error: {s} ({s})\n", .{ what, @errorName(e) }) catch {};
        return error.ConnectFailed;
    }
    err.print("error: the daemon did not answer within {d} s; it may be stuck: see docs/known-issues.md \"The daemon does not answer\"\n", .{timeout_ms / std.time.ms_per_s}) catch {};
    return error.NoReply;
}

fn callExit(e: anyerror) u8 {
    return switch (e) {
        error.NoDaemon => Exit.no_daemon,
        error.NoReply => Exit.no_reply,
        else => Exit.failed,
    };
}

fn callErrorCode(e: anyerror) []const u8 {
    return switch (e) {
        error.NoDaemon => "no_daemon",
        error.NoReply => "no_reply",
        else => "error",
    };
}

fn callErrorMessage(e: anyerror) []const u8 {
    return switch (e) {
        error.NoDaemon => "the daemon is not running",
        error.NoReply => "the daemon did not answer in time",
        else => "cannot talk to the daemon",
    };
}

fn callExitJson(g: Global, out: *std.Io.Writer, e: anyerror) u8 {
    if (g.json) {
        out.print("{{\"ok\":false,\"error\":{{\"code\":\"{s}\",\"message\":\"{s}\"}}}}\n", .{ callErrorCode(e), callErrorMessage(e) }) catch {};
    }
    return callExit(e);
}

fn failReply(r: *const Reply, g: Global, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    if (g.json) try out.print("{{\"ok\":false,\"error\":{s}}}\n", .{r.raw_body});
    try err.print("error: {s} ({s})\n", .{ r.errMessage(), @tagName(r.errCode()) });
    return r.errCode().exitCode();
}

fn get(v: std.json.Value, path: []const []const u8) ?std.json.Value {
    var cur = v;
    for (path) |k| {
        if (cur != .object) return null;
        cur = cur.object.get(k) orelse return null;
    }
    return cur;
}

const missing_field_text = "-";

fn str(v: std.json.Value, path: []const []const u8) []const u8 {
    return strOr(v, path, missing_field_text);
}

fn strOr(v: std.json.Value, path: []const []const u8, default: []const u8) []const u8 {
    const x = get(v, path) orelse return default;
    return switch (x) {
        .string => |s| s,
        else => default,
    };
}

fn enumField(comptime E: type, v: std.json.Value, path: []const []const u8) ?E {
    return std.meta.stringToEnum(E, str(v, path));
}

fn int(v: std.json.Value, path: []const []const u8) ?i64 {
    const x = get(v, path) orelse return null;
    return if (x == .integer) x.integer else null;
}

fn boolean(v: std.json.Value, path: []const []const u8) bool {
    const x = get(v, path) orelse return false;
    return x == .bool and x.bool;
}

const boundary_names = config.boundary_names;
const file_names = config.file_names;

fn kmName(idx: i64) []const u8 {
    if (idx == protocol.KmKey.none_index) return "none";
    const k = std.meta.intToEnum(protocol.KmKey, @as(u8, @intCast(@max(0, @min(idx, std.math.maxInt(u8)))))) catch return "?";
    return @tagName(k);
}

fn roleNote(role: []const u8) []const u8 {
    return switch (daemon.roleFromName(role) orelse return "") {
        .master => " (H)            # this PC has the keyboard and mouse",
        .slave => " (S)             # the other PC has the keyboard and mouse",
        _ => "",
    };
}

fn heldButtonText(key: bool, button: bool) []const u8 {
    if (!button) return "";
    if (key) return " and a mouse button";
    return "a mouse button";
}

fn filesAck(sub: keys.FilesCommand) []const u8 {
    return switch (sub) {
        .cancel => "canceled\n",
        .auto => "ok\n",
        else => "pasting\n",
    };
}

/// Human `status` output, with the diagnostics.
pub fn printStatus(out: *std.Io.Writer, s: std.json.Value) !void {
    if (boolean(s, &.{ "device", "present" })) {
        try out.print("device      : 05e3:0627 at {s} (bus {d}, dev {d}), firmware bcd {s}\n", .{
            str(s, &.{ "device", "port" }), int(s, &.{ "device", "busnum" }) orelse 0, int(s, &.{ "device", "devnum" }) orelse 0, str(s, &.{ "device", "bcd_device" }),
        });
    } else try out.writeAll("device      : not present (unplugged, or between re-enumerations)\n");
    if (boolean(s, &.{ "device", "unresponsive" })) try out.writeAll("              the bridge does not answer (INQUIRY fails since the open); unplug its cable from this PC for 5 s and plug it in again\n");
    const role = str(s, &.{"role"});
    try out.print("role        : {s}{s}\n", .{ role, roleNote(role) });
    try out.print("link        : {s} (code {d}", .{ str(s, &.{ "link", "status" }), int(s, &.{ "link", "code" }) orelse 0 });
    if (int(s, &.{ "link", "connect_error" })) |ce| if (ce != 0) try out.print(", connect_error {d}", .{ce});
    try out.writeAll(")\n");
    if (get(s, &.{"peer"})) |p| if (p == .object) {
        const ab = int(s, &.{ "peer", "arrangement_byte" }) orelse 0;
        try out.print("peer        : clipboard {s}, arrangement {s}, connect type {d}\n", .{
            if (boolean(s, &.{ "peer", "clipboard" })) "on" else "off",
            if (ab >= 1 and ab <= boundary_names.len) boundary_names[@intCast(ab - 1)] else "?",
            int(s, &.{ "peer", "connect_type" }) orelse 0,
        });
    } else try out.writeAll("peer        : -\n");
    try out.print("keyboard LED: num {s}, caps {s}, scroll {s}\n", .{
        if (boolean(s, &.{ "leds", "num" })) "on" else "off", if (boolean(s, &.{ "leds", "caps" })) "on" else "off", if (boolean(s, &.{ "leds", "scroll" })) "on" else "off",
    });
    try out.writeAll("transfer    : idle\n");
    const def = config.Config{};
    const def_km: i64 = if (def.km_key) |k| k.index() else protocol.KmKey.none_index;
    const bm = int(s, &.{ "config", "BoundaryMode" }) orelse def.boundary_mode;
    const fm = int(s, &.{ "config", "FileMode" }) orelse def.file_mode;
    try out.print("config      : arrangement={s} clipboard={s} files={s} hotkey={s}\n", .{
        if (bm >= 0 and bm < boundary_names.len) boundary_names[@intCast(bm)] else "?",
        if ((int(s, &.{ "config", "ClipboardMode" }) orelse @intFromBool(def.clipboard_mode)) != 0) "on" else "off",
        if (fm >= 0 and fm < file_names.len) file_names[@intCast(fm)] else "?",
        kmName(int(s, &.{ "config", "KmKey" }) orelse def_km),
    });
    try out.print("session     : phase {s}, last GetState {s}, poll {d} ms", .{
        str(s, &.{ "session", "phase" }), str(s, &.{ "session", "last_state" }), int(s, &.{ "session", "poll_interval_ms" }) orelse 0,
    });
    if (get(s, &.{ "session", "tx" })) |tx| if (tx == .object) {
        try out.print(", waiting for a grant for {s} ({d} requests, {d} ms left)", .{
            str(s, &.{ "session", "tx", "packet" }), int(s, &.{ "session", "tx", "send_cmds" }) orelse 0, int(s, &.{ "session", "tx", "grant_deadline_in_ms" }) orelse 0,
        });
    };
    try out.writeAll("\n");
    if (boolean(s, &.{ "session", "hid_held", "key" }) or boolean(s, &.{ "session", "hid_held", "button" })) {
        try out.print("HID held    : {s}{s} may still be held down on the other PC; release with:{s}{s}\n", .{
            if (boolean(s, &.{ "session", "hid_held", "key" })) "a key" else "",
            heldButtonText(boolean(s, &.{ "session", "hid_held", "key" }), boolean(s, &.{ "session", "hid_held", "button" })),
            if (boolean(s, &.{ "session", "hid_held", "key" })) " ugreen-link debug hid key 0" else "",
            if (boolean(s, &.{ "session", "hid_held", "button" })) " ugreen-link debug hid mouse 0 0" else "",
        });
    }
    if (get(s, &.{"mouse"})) |mo| if (mo == .object) {
        try out.writeAll("mouse       : ");
        try printMouse(out, mo);
    };
    try out.print("counters    : GetState {d}, SendCmd {d}, grants {d}, timeouts {d}, packets out {d} / in {d}, dropped {d}, errors {d}, device opens {d}\n", .{
        int(s, &.{ "counters", "get_state" }) orelse 0,    int(s, &.{ "counters", "send_cmds" }) orelse 0,
        int(s, &.{ "counters", "grants" }) orelse 0,       int(s, &.{ "counters", "timeouts" }) orelse 0,
        int(s, &.{ "counters", "packets_out" }) orelse 0,  int(s, &.{ "counters", "packets_in" }) orelse 0,
        int(s, &.{ "counters", "dropped" }) orelse 0,      int(s, &.{ "counters", "errors" }) orelse 0,
        int(s, &.{ "counters", "device_opens" }) orelse 0,
    });
    if (get(s, &.{"trace"})) |t| if (t == .string) try out.print("trace       : {s}\n", .{t.string});
}

pub fn run(alloc: std.mem.Allocator, g: Global, cmd: keys.Command, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    return switch (cmd) {
        .status => cmdStatus(alloc, g, out, err),
        .@"switch" => cmdSwitch(alloc, g, args, out, err),
        .hotkey => cmdHotkey(alloc, g, args, out, err),
        .config => cmdConfig(alloc, g, args, out, err),
        .arrangement => {
            if (args.len != 1) {
                try err.writeAll("usage: ugreen-link arrangement left|right|top|down\n");
                return Exit.usage;
            }
            return cmdConfig(alloc, g, &.{ "set", "BoundaryMode", args[0] }, out, err);
        },
        .mouse => cmdMouse(alloc, g, args, out, err),
        .clipboard => cmdClipboard(alloc, g, args, out, err),
        .files => cmdFiles(alloc, g, args, out, err),
        .watch => cmdWatch(alloc, g, args, out, err),
        .stop => cmdStop(alloc, g, out, err),
        .version => cmdVersion(alloc, g, out, err),
        .daemon, .debug => Exit.usage,
    };
}

fn cmdStatus(alloc: std.mem.Allocator, g: Global, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var r = call(alloc, g, "{\"id\":1,\"cmd\":\"status\"}", err) catch |e| return callExitJson(g, out, e);
    defer r.deinit();
    if (!r.ok) return failReply(&r, g, out, err);
    if (g.json) {
        try out.print("{s}\n", .{r.raw_body});
    } else try printStatus(out, r.body);
    return if (boolean(r.body, &.{ "device", "present" })) Exit.ok else Exit.no_device;
}

fn cmdSwitch(alloc: std.mem.Allocator, g: Global, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var wait: f64 = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = Flag.parse(args[i]);
        if (flag == .require_link) continue;
        if (flag == .wait and i + 1 < args.len) {
            i += 1;
            wait = std.fmt.parseFloat(f64, args[i]) catch -1;
            if (!std.math.isFinite(wait) or wait < 0 or wait > daemon.max_switch_wait_s) {
                try err.print("switch: --wait takes seconds (0..3600), got '{s}'\n", .{args[i]});
                return Exit.usage;
            }
            continue;
        }
        try err.print("switch: unexpected argument '{s}'\n", .{args[i]});
        return Exit.usage;
    }
    var rb: [limits.json_bytes]u8 = undefined;
    const req = try std.fmt.bufPrint(&rb, "{{\"id\":1,\"cmd\":\"switch\",\"args\":{{\"require_link\":{},\"wait\":{d}}}}}", .{ hasFlag(args, .require_link), wait });
    const wait_ms: u64 = @intFromFloat(@ceil(wait * std.time.ms_per_s));
    var r = callWithin(alloc, g, req, g.reply_timeout_ms + wait_ms, err) catch |e| return callExitJson(g, out, e);
    defer r.deinit();
    if (!r.ok) return failReply(&r, g, out, err);
    const link = str(r.body, &.{"link"});
    const moved = get(r.body, &.{"moved"});
    if (g.json) {
        try out.print("{s}\n", .{r.raw_body});
    } else if (!g.quiet) {
        try out.print("switch sent (link: {s})\n", .{link});
        if (ugreen.session.LinkStatus.parse(link) != .connected)
            try err.writeAll("warning: not linked with the peer; captures show the firmware ignores the switch without a session\n");
        if (moved) |m| if (m == .bool) {
            if (m.bool) try out.writeAll("the bridge re-enumerated on this side (the KM probably moved; check the keyboard and mouse)\n") else try out.print("no re-enumeration on this side within {d} s (check the keyboard and mouse)\n", .{wait});
        };
    }
    if (moved) |m| if (m == .bool and !m.bool) return Exit.timeout;
    return Exit.ok;
}

fn cmdHotkey(alloc: std.mem.Allocator, g: Global, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    if (args.len == 0) {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        if (ipc.connectWithin(sockPath(&pb, g), g.reply_timeout_ms)) |fd| {
            posix.close(fd);
            var r = call(alloc, g, "{\"id\":1,\"cmd\":\"hotkey_get\"}", err) catch |e| return callExitJson(g, out, e);
            defer r.deinit();
            if (!r.ok) return failReply(&r, g, out, err);
            if (g.json) try out.print("{s}\n", .{r.raw_body}) else try out.print("hotkey: {s}\n", .{str(r.body, &.{"name"})});
            return Exit.ok;
        } else |e| if (e == error.Timeout) return callExitJson(g, out, noReplyOr(e, "", g.reply_timeout_ms, err));
        var buf: [config.max_file_bytes + 1]u8 = undefined;
        const parsed = config.loadFrom(g.config_path, &buf);
        try parsed.reportWarnings(err, config.warning_prefix);
        if (!parsed.ok()) {
            try parsed.report(err, config.problem_prefix);
            return Exit.config;
        }
        const c = parsed.config;
        const name = if (c.km_key) |k| @tagName(k) else "none";
        const idx: u8 = if (c.km_key) |k| k.index() else protocol.KmKey.none_index;
        if (g.json) try out.print("{{\"KmKey\":{d},\"name\":\"{s}\"}}\n", .{ idx, name }) else try out.print("hotkey: {s} (config file; daemon not running)\n", .{name});
        return Exit.ok;
    }
    if (std.meta.stringToEnum(keys.ConfigAction, args[0]) != .set or args.len < 2) {
        try err.writeAll("usage: ugreen-link hotkey [set <KEY> [--extended] [--require-link]]\n");
        return Exit.usage;
    }
    const key = protocol.KmKey.parse(args[1]) orelse {
        try err.print("hotkey: unknown key '{s}' (L_CTRL, L_SHIFT, L_ALT, R_CTRL, R_SHIFT, R_ALT)\n", .{args[1]});
        return Exit.usage;
    };
    for (args[2..]) |a| if (Flag.parse(a) != .extended and Flag.parse(a) != .require_link) {
        try err.print("hotkey: unexpected argument '{s}'\n", .{a});
        return Exit.usage;
    };
    var rb: [limits.json_bytes]u8 = undefined;
    const req = try std.fmt.bufPrint(&rb, "{{\"id\":1,\"cmd\":\"hotkey_set\",\"args\":{{\"key\":\"{s}\",\"extended\":{},\"require_link\":{}}}}}", .{
        @tagName(key), hasFlag(args, .extended), hasFlag(args, .require_link),
    });
    var r = call(alloc, g, req, err) catch |e| return callExitJson(g, out, e);
    defer r.deinit();
    if (!r.ok) return failReply(&r, g, out, err);
    var vb: [8]u8 = undefined;
    config.save(g.config_path, .KmKey, std.fmt.bufPrint(&vb, "{d}", .{key.index()}) catch "1") catch |e| {
        try err.print("warning: sent, but the config file could not be written ({s})\n", .{@errorName(e)});
    };
    if (g.json) try out.print("{s}\n", .{r.raw_body}) else if (!g.quiet) try out.print("hotkey: {s} (sent)\n", .{@tagName(key)});
    return Exit.ok;
}

fn notifyReload(alloc: std.mem.Allocator, g: Global, err: *std.Io.Writer) !void {
    var nb: [limits.call_note_bytes]u8 = undefined;
    var note = std.Io.Writer.fixed(&nb);
    var r = call(alloc, g, "{\"id\":1,\"cmd\":\"config_reload\"}", &note) catch |e| {
        if (e == error.NoDaemon) return;
        try err.writeAll(note.buffered());
        try err.print(reload_warning ++ "({s})" ++ reload_warning_end, .{reloadFailure(e)});
        return;
    };
    defer r.deinit();
    if (r.ok) return;
    try err.print(reload_warning ++ "({s}: {s})" ++ reload_warning_end, .{ @tagName(r.errCode()), r.errMessage() });
}

const reload_warning = "warning: the config file was written, but the running daemon did not reload it ";
const reload_warning_end = "; it reads the file at its next start or reload\n";

fn reloadFailure(e: anyerror) []const u8 {
    return switch (e) {
        error.NoReply => "no reply in time",
        error.ProtocolMismatch => "another control protocol",
        else => "no valid reply",
    };
}

fn cmdConfig(alloc: std.mem.Allocator, g: Global, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const path = g.config_path orelse {
        try err.writeAll("config: neither XDG_CONFIG_HOME nor HOME is set; pass --config PATH\n");
        return Exit.failed;
    };
    const action: ?keys.ConfigAction = if (args.len >= 1) std.meta.stringToEnum(keys.ConfigAction, args[0]) else null;
    if (action == .path) {
        try out.print("{s}\n", .{path});
        return Exit.ok;
    }
    var buf: [config.max_file_bytes + 1]u8 = undefined;
    const loaded = config.load(path, &buf);
    const text = loaded.text;
    if (args.len == 0 or (args.len == 2 and action == .get)) {
        const config_keys: []const config.Key = if (args.len == 0) std.enums.values(config.Key) else blk: {
            const k = config.Key.parse(args[1]) orelse {
                try err.print("config: unknown key '{s}'\n", .{args[1]});
                return Exit.usage;
            };
            break :blk &[_]config.Key{k};
        };
        if (g.json) try out.writeAll("{");
        for (config_keys, 0..) |k, i| {
            var raw = config.rawValue(text, k) orelse k.default();
            if (config.migrateValue(k, raw)) |m| raw = m.value;
            const v = config.normalize(k, raw) orelse config.normalize(k, k.default()).?;
            if (g.json) {
                if (i > 0) try out.writeAll(",");
                try out.print("\"{s}\":{{\"value\":", .{@tagName(k)});
                if (std.fmt.parseInt(i64, v.file(), 10)) |n| try out.print("{d}", .{n}) else |_| try std.json.Stringify.value(v.file(), .{}, out);
                try out.writeAll(",\"name\":");
                try std.json.Stringify.value(v.name(), .{}, out);
                try out.writeAll("}");
            } else if (v.name().len > 0 and !std.mem.eql(u8, v.name(), v.file())) {
                try out.print("{s}={s} ({s})\n", .{ @tagName(k), v.file(), v.name() });
            } else try out.print("{s}={s}\n", .{ @tagName(k), v.file() });
        }
        if (g.json) try out.writeAll("}\n");
        const parsed = loaded.parsed;
        try parsed.reportWarnings(err, config.warning_prefix);
        if (!parsed.ok()) {
            try parsed.report(err, config.problem_prefix);
            return Exit.config;
        }
        return Exit.ok;
    }
    if (args.len == 3 and action == .set) {
        const k = config.Key.parse(args[1]) orelse {
            try err.print("config: unknown key '{s}'\n", .{args[1]});
            return Exit.usage;
        };
        const v = config.normalize(k, args[2]) orelse {
            try err.print("config: invalid value '{s}' for {s}\n", .{ args[2], @tagName(k) });
            return Exit.usage;
        };
        config.save(path, k, v.file()) catch |e| switch (e) {
            error.NewerVersion => {
                try err.print("config: {s} was written by a newer ugreen-link or has a broken ConfigVersion line; not changing it (upgrade ugreen-link, or fix or remove that line)\n", .{path});
                return Exit.config;
            },
            error.TooLarge => {
                try err.print("config: {s}: {s}; not changing it\n", .{ path, config.too_large_message });
                return Exit.config;
            },
            error.ResultTooLarge => {
                try err.print("config: {s}: {s}; not changing it\n", .{ path, config.result_too_large_message });
                return Exit.config;
            },
            error.NoPath, error.WriteFailed => {
                try err.print("config: cannot write {s} ({s})\n", .{ path, @errorName(e) });
                return Exit.failed;
            },
            else => |re| {
                try err.print("config: {s}: {s} ({s}); not changing it\n", .{ path, config.cannot_read_message, @errorName(re) });
                return Exit.config;
            },
        };
        var after_buf: [config.max_file_bytes + 1]u8 = undefined;
        const after = config.loadFrom(path, &after_buf);
        try after.reportWarnings(err, config.warning_prefix);
        if (!after.ok()) {
            try after.report(err, config.problem_prefix);
            try err.writeAll("config: the daemon will not start or reload with this file until the `config problem` lines are fixed (`config warning` lines do not stop it)\n");
        }
        try notifyReload(alloc, g, err);
        if (g.json) {
            try out.print("{{\"{s}\":{{\"value\":", .{@tagName(k)});
            try std.json.Stringify.value(v.file(), .{}, out);
            try out.writeAll(",\"name\":");
            try std.json.Stringify.value(v.name(), .{}, out);
            try out.writeAll("}}\n");
        } else if (!g.quiet) {
            const nm = v.name();
            const show = nm.len > 0 and !std.mem.eql(u8, nm, v.file());
            try out.print("{s}={s}{s}{s}{s}\n", .{ @tagName(k), v.file(), if (show) " (" else "", if (show) nm else "", if (show) ")" else "" });
        }
        return Exit.ok;
    }
    try err.writeAll("usage: ugreen-link config [get KEY | set KEY VALUE | path]\n");
    return Exit.usage;
}

fn cmdFiles(alloc: std.mem.Allocator, g: Global, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const usage = "usage: ugreen-link files [status | send PATH... | paste [DIR] [--policy ignore|overwrite|rename] [--no-wait] | cancel | auto on|off | policy ignore|overwrite|rename | limit [MBps|off]]\n";
    const sub: keys.FilesCommand = if (args.len == 0) .status else std.meta.stringToEnum(keys.FilesCommand, args[0]) orelse {
        try err.writeAll(usage);
        return Exit.usage;
    };
    if (sub == .limit) {
        if (args.len > 2) {
            try err.writeAll(usage);
            return Exit.usage;
        }
        if (args.len == 1) return cmdConfig(alloc, g, &.{ "get", "FileRateLimit" }, out, err);
        return cmdConfig(alloc, g, &.{ "set", "FileRateLimit", args[1] }, out, err);
    }
    if (sub == .policy) {
        if (args.len != 2) {
            try err.writeAll(usage);
            return Exit.usage;
        }
        return cmdConfig(alloc, g, &.{ "set", "FileMode", args[1] }, out, err);
    }
    var req: std.Io.Writer.Allocating = .init(alloc);
    defer req.deinit();
    var s: std.json.Stringify = .{ .writer = &req.writer };
    try s.beginObject();
    try s.objectField("id");
    try s.write(1);
    try s.objectField("cmd");
    try s.write("files");
    try s.objectField("args");
    try s.beginObject();
    try s.objectField("action");
    const action: daemon.FilesAction = switch (sub) {
        .status => .status,
        .send => .send,
        .paste => .paste,
        .cancel => .cancel,
        .auto => .auto,
        .policy, .limit => unreachable,
    };
    var wait = false;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    if (sub == .auto) {
        const on_off: ?keys.OnOff = if (args.len == 2) std.meta.stringToEnum(keys.OnOff, args[1]) else null;
        const on_or_off = on_off orelse {
            try err.writeAll(usage);
            return Exit.usage;
        };
        try s.write(@tagName(action));
        try s.objectField("on");
        try s.write(on_or_off == .on);
    } else if (sub == .status or sub == .cancel) {
        if (args.len > 1) {
            try err.writeAll(usage);
            return Exit.usage;
        }
        try s.write(@tagName(action));
    } else if (sub == .send) {
        if (args.len < 2) {
            try err.writeAll(usage);
            return Exit.usage;
        }
        try s.write(@tagName(action));
        try s.objectField("paths");
        try s.beginArray();
        for (args[1..]) |p| {
            const abs = std.fs.cwd().realpath(p, &pb) catch {
                try err.print("error: File(s) not found: {s}\n", .{p});
                return Exit.failed;
            };
            try s.write(abs);
        }
        try s.endArray();
    } else if (sub == .paste) {
        try s.write(@tagName(action));
        var dir: ?[]const u8 = null;
        var i: usize = 1;
        wait = true;
        while (i < args.len) : (i += 1) {
            const flag = Flag.parse(args[i]);
            if (flag == .no_wait) {
                wait = false;
            } else if (flag == .policy) {
                i += 1;
                if (i == args.len or std.meta.stringToEnum(ugreen.files.Policy, args[i]) == null) {
                    try err.writeAll(usage);
                    return Exit.usage;
                }
                try s.objectField("policy");
                try s.write(args[i]);
            } else if (keys.looksLikeFlag(args[i])) {
                try err.writeAll(usage);
                return Exit.usage;
            } else dir = args[i];
        }
        if (dir) |d| {
            const abs = std.fs.cwd().realpath(d, &pb) catch {
                try err.print("error: no such directory: {s}\n", .{d});
                return Exit.failed;
            };
            try s.objectField("dir");
            try s.write(abs);
        }
    } else {
        try err.writeAll(usage);
        return Exit.usage;
    }
    try s.endObject();
    try s.endObject();
    const timeout_ms = if (sub == .send) g.files_send_timeout_ms else g.reply_timeout_ms;
    var r = callWithin(alloc, g, req.written(), timeout_ms, err) catch |e| return callExitJson(g, out, e);
    defer r.deinit();
    if (!r.ok) return failReply(&r, g, out, err);
    if (sub == .status) {
        if (g.json) {
            try out.print("{s}\n", .{r.raw_body});
            return Exit.ok;
        }
        try printFilesStatus(r.body, out);
        return Exit.ok;
    }
    if (g.json and !wait) {
        try out.print("{s}\n", .{r.raw_body});
        return Exit.ok;
    }
    if (sub == .paste and !g.quiet and !g.json) if (get(r.body, &.{"dir"})) |d| if (d == .string) try out.print("pasting into a new folder: {s}\n", .{d.string});
    if (sub == .send) {
        if (!g.quiet) try out.print("offered {d} file(s), {d} bytes ({d} skipped); paste them on the other PC\n", .{ int(r.body, &.{"files"}) orelse 0, int(r.body, &.{"bytes"}) orelse 0, int(r.body, &.{"skipped"}) orelse 0 });
        if ((int(r.body, &.{"bytes"}) orelse 0) > large_job_warn_bytes) try err.writeAll("note: large transfers are being re-tested after a bridge hang (docs/known-issues.md); if the bridge stops answering, unplug and replug it\n");
        return Exit.ok;
    }
    if (!wait) {
        if (!g.quiet) try out.writeAll(filesAck(sub));
        return Exit.ok;
    }
    return waitFiles(alloc, g, out, err);
}

fn waitFiles(alloc: std.mem.Allocator, g: Global, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var last_done: i64 = -1;
    var last_bytes: i64 = -1;
    while (true) {
        var r = call(alloc, g, "{\"id\":2,\"cmd\":\"files\",\"args\":{\"action\":\"status\"}}", err) catch |e| return callExitJson(g, out, e);
        defer r.deinit();
        if (!r.ok) return failReply(&r, g, out, err);
        const st = enumField(XferState, r.body, &.{ "transfer", "state" });
        const done = int(r.body, &.{ "transfer", "files_done" }) orelse 0;
        const bytes = int(r.body, &.{ "transfer", "bytes_done" }) orelse 0;
        const final = st != .waiting and st != .running;
        if (g.json) {
            if (final or done != last_done or bytes != last_bytes) try out.print("{s}\n", .{r.raw_body});
        } else if (!g.quiet and (done != last_done or bytes != last_bytes) and st == .running) {
            try printProgress(r.body, out);
        }
        try out.flush();
        last_done = done;
        last_bytes = bytes;
        if (final) {
            if (!g.json and !g.quiet) try out.print("{s}\n", .{str(r.body, &.{ "transfer", "message" })});
            if (st == .done) return Exit.ok;
            if (st == .canceled) return Exit.canceled;
            if (boolean(r.body, &.{ "transfer", "timed_out" })) return Exit.timeout;
            return Exit.failed;
        }
        std.Thread.sleep(timing.transfer_poll_ms * std.time.ns_per_ms);
    }
}

fn printProgress(body: std.json.Value, out: *std.Io.Writer) !void {
    const fd = int(body, &.{ "transfer", "files_done" }) orelse 0;
    const ft = int(body, &.{ "transfer", "files_total" }) orelse 0;
    const bd: f64 = @floatFromInt(int(body, &.{ "transfer", "bytes_done" }) orelse 0);
    const bt: f64 = @floatFromInt(int(body, &.{ "transfer", "bytes_total" }) orelse 0);
    const ms: f64 = @floatFromInt(@max(int(body, &.{ "transfer", "elapsed_ms" }) orelse 1, 1));
    const mb: f64 = @floatFromInt(ugreen.throttle.mb);
    const pct: f64 = if (bt > 0) bd * 100 / bt else 100;
    try out.print("{d} / {d} files copied, {d:.2} MB of {d:.2} MB size copied, {d:.1}%, {d:.1} MB/sec\n", .{ fd, ft, bd / mb, bt / mb, pct, bd / mb / (ms / std.time.ms_per_s) });
}

fn printFilesStatus(body: std.json.Value, out: *std.Io.Writer) !void {
    if (get(body, &.{"offer"})) |o| if (o == .object) {
        try out.print("offering: {d} file(s), {d} bytes\n", .{ int(body, &.{ "offer", "files" }) orelse 0, int(body, &.{ "offer", "bytes" }) orelse 0 });
    };
    if (boolean(body, &.{"peer_offers"})) try out.writeAll("the other PC offers files: `ugreen-link files paste DIR`\n");
    try out.print("policy: {s}, auto paste: {s}\n", .{ str(body, &.{"policy"}), strOr(body, &.{"auto_paste_dir"}, "off") });
    if (int(body, &.{"rate_limit_mbps"})) |l| {
        if (l == 0) try out.writeAll("limit: off") else try out.print("limit: {d} MB/s", .{l});
        try out.print(", disk I/O priority: {s}\n", .{str(body, &.{"io_priority"})});
    }
    const st = str(body, &.{ "transfer", "state" });
    try out.print("transfer: {s} {s}\n", .{ str(body, &.{ "transfer", "direction" }), st });
    if (std.meta.stringToEnum(XferState, st) == .running) try printProgress(body, out);
    const msg = str(body, &.{ "transfer", "message" });
    if (msg.len > 0 and !std.mem.eql(u8, msg, missing_field_text)) try out.print("{s}\n", .{msg});
}

/// `files send` above this many bytes prints a note.
pub const large_job_warn_bytes: i64 = 64 << 20;

/// Largest text `clipboard send` puts on the command socket, measured as JSON (`ipc.jsonStringLen`).
pub const max_socket_text: usize = limits.max_text_json;

fn cmdClipboard(alloc: std.mem.Allocator, g: Global, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const usage = "usage: ugreen-link clipboard [status | share on|off | send --text TEXT [--force] | send --stdin [--force] | recv]\n";
    const sub: keys.ClipboardCommand = if (args.len == 0) .status else std.meta.stringToEnum(keys.ClipboardCommand, args[0]) orelse {
        try err.writeAll(usage);
        return Exit.usage;
    };
    if (sub == .share) {
        if (args.len != 2) {
            try err.writeAll(usage);
            return Exit.usage;
        }
        return cmdConfig(alloc, g, &.{ "set", "ClipboardMode", args[1] }, out, err);
    }
    var req: std.Io.Writer.Allocating = .init(alloc);
    defer req.deinit();
    var s: std.json.Stringify = .{ .writer = &req.writer };
    try s.beginObject();
    try s.objectField("id");
    try s.write(1);
    try s.objectField("cmd");
    try s.write("clipboard");
    try s.objectField("args");
    try s.beginObject();
    try s.objectField("action");
    const action: daemon.ClipboardAction = switch (sub) {
        .status => .status,
        .send => .send,
        .recv => .recv,
        .share => unreachable,
    };
    var stdin_buf: std.ArrayList(u8) = .empty;
    defer stdin_buf.deinit(alloc);
    if (sub == .status or sub == .recv) {
        if (args.len > 1) {
            try err.writeAll(usage);
            return Exit.usage;
        }
        try s.write(@tagName(action));
    } else if (sub == .send) {
        try s.write(@tagName(action));
        try s.objectField("text");
        const text: []const u8 = if (flagValue(args, .text)) |t| t else if (hasFlag(args, .stdin)) blk: {
            var rb: [limits.stdin_buf_bytes]u8 = undefined;
            var fr = g.stdin.reader(&rb);
            fr.interface.appendRemaining(alloc, &stdin_buf, .limited(limits.max_text_json + 1)) catch |e| switch (e) {
                error.StreamTooLong => {},
                error.OutOfMemory => return e,
                error.ReadFailed => {
                    try err.print("clipboard send: cannot read standard input ({s}); nothing sent\n", .{@errorName(fr.err orelse e)});
                    return Exit.failed;
                },
            };
            break :blk stdin_buf.items;
        } else "";
        if (!std.unicode.utf8ValidateSlice(text)) {
            try err.writeAll("clipboard send: the text is not valid UTF-8\n");
            return Exit.usage;
        }
        if (ipc.jsonStringLen(text) > limits.max_text_json) {
            try err.print("clipboard send: at most {d} KiB (as JSON) through the command; copy larger texts on the desktop\n", .{limits.max_text_json / 1024});
            return Exit.usage;
        }
        if (flagValue(args, .text) != null or hasFlag(args, .stdin)) {
            try s.write(text);
        } else {
            try err.writeAll(usage);
            return Exit.usage;
        }
        try s.objectField("force");
        try s.write(hasFlag(args, .force));
    } else {
        try err.writeAll(usage);
        return Exit.usage;
    }
    try s.endObject();
    try s.endObject();
    var r = call(alloc, g, req.written(), err) catch |e| return callExitJson(g, out, e);
    defer r.deinit();
    if (!r.ok) return failReply(&r, g, out, err);
    if (g.json) {
        try out.print("{s}\n", .{r.raw_body});
        return Exit.ok;
    }
    if (g.quiet) return Exit.ok;
    if (sub == .recv) {
        const t = get(r.body, &.{"text"}) orelse return Exit.ok;
        if (t == .string) try out.print("{s}\n", .{t.string});
    } else if (sub == .send) {
        try out.print("sent {d} bytes (text)\n", .{int(r.body, &.{"bytes"}) orelse 0});
    } else {
        try out.print("clipboard: sharing {s}, backend {s}, sent {d}, received {d}, secret items skipped {d}\n", .{
            if (boolean(r.body, &.{"sharing"})) "on" else "off",      str(r.body, &.{"backend"}),
            int(r.body, &.{ "counters", "sent" }) orelse 0,           int(r.body, &.{ "counters", "received" }) orelse 0,
            int(r.body, &.{ "counters", "skipped_secret" }) orelse 0,
        });
    }
    return Exit.ok;
}

fn cmdMouse(alloc: std.mem.Allocator, g: Global, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const mouse_usage = "usage: ugreen-link mouse [status | enable | disable | hotkey [CHORD|none]]\n";
    const sub: keys.MouseCommand = if (args.len == 0) .status else std.meta.stringToEnum(keys.MouseCommand, args[0]) orelse {
        try err.writeAll(mouse_usage);
        return Exit.usage;
    };
    if (sub == .hotkey) {
        if (args.len == 1) return cmdConfig(alloc, g, &.{ "get", "ReturnHotkey" }, out, err);
        if (args.len == 2) return cmdConfig(alloc, g, &.{ "set", "ReturnHotkey", args[1] }, out, err);
        try err.writeAll("usage: ugreen-link mouse hotkey [CHORD|none]   (default RSHIFT+RALT; e.g. RCTRL+RSHIFT; the app's LSHIFT+LALT: config set AppReturnHotkey 1)\n");
        return Exit.usage;
    }
    const action: daemon.MouseAction = switch (sub) {
        .status => .status,
        .enable, .on => .enable,
        .disable, .off => .disable,
        .hotkey => unreachable,
    };
    if (args.len > 1) {
        try err.writeAll(mouse_usage);
        return Exit.usage;
    }
    if (action != .status) {
        var dummy: [limits.discard_config_out_bytes]u8 = undefined;
        var w = std.Io.Writer.fixed(&dummy);
        var q = g;
        q.quiet = true;
        q.json = false;
        const rc = try cmdConfig(alloc, q, &.{ "set", "MouseCrossing", if (action == .enable) "1" else "0" }, &w, err);
        if (rc != Exit.ok) return rc;
    }
    var req: [limits.json_short_bytes]u8 = undefined;
    const line = std.fmt.bufPrint(&req, "{{\"id\":1,\"cmd\":\"mouse\",\"args\":{{\"action\":\"{s}\"}}}}", .{@tagName(action)}) catch unreachable;
    var r = call(alloc, g, line, err) catch |e| {
        if (e == error.NoDaemon and action != .status and !g.json)
            try err.print("MouseCrossing={s} saved; it applies when the daemon starts\n", .{if (action == .enable) "1" else "0"});
        return callExitJson(g, out, e);
    };
    defer r.deinit();
    if (!r.ok) return failReply(&r, g, out, err);
    if (g.json) {
        try out.print("{s}\n", .{r.raw_body});
        return Exit.ok;
    }
    if (g.quiet) return Exit.ok;
    try printMouse(out, r.body);
    if (action == .enable and enumField(capture.State, r.body, &.{"state"}) == .starting)
        try out.writeAll("(KDE asks for permission the first time; on Hyprland bind release_input_capture as an escape, see docs/hardware-test-mouse.md)\n");
    return Exit.ok;
}

fn printMouse(out: *std.Io.Writer, m: std.json.Value) !void {
    const state = str(m, &.{"state"});
    try out.print("mouse crossing: {s} (edge: {s}, backend: {s}", .{ state, str(m, &.{"edge"}), str(m, &.{"backend"}) });
    const st = std.meta.stringToEnum(capture.State, state);
    if (st == .off) try out.print(", reason: {s}", .{str(m, &.{"reason"})});
    const lr = str(m, &.{"last_return"});
    if (std.meta.stringToEnum(capture.Reason, lr) != .none and lr.len > 0) try out.print(", last return: {s}", .{lr});
    try out.print(", crossings: {d})\n", .{int(m, &.{ "counters", "crossings" }) orelse 0});
    if (st == .off and enumField(capture.Reason, m, &.{"reason"}) == .denied)
        try out.writeAll("  the permission was denied: Deny was pressed or the dialog was closed (Escape, or it lost focus).\n  Run `ugreen-link mouse enable` to ask again, and tick \"Allow ... without asking next time\".\n");
    if (st == .armed or st == .forwarding or st == .pending) {
        if (get(m, &.{ "permission", "remembered" })) |v| if (v == .bool and !v.bool)
            try out.writeAll("  permission: this run only (the desktop asks again at the next daemon start)\n");
    }
}

fn cmdWatch(alloc: std.mem.Allocator, g: Global, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var req: std.Io.Writer.Allocating = .init(alloc);
    defer req.deinit();
    try req.writer.writeAll("{\"id\":1,\"cmd\":\"watch\"");
    if (flagValue(args, .events)) |list| {
        try req.writer.writeAll(",\"args\":{\"events\":[");
        var it = std.mem.splitScalar(u8, list, ',');
        var first = true;
        while (it.next()) |n| {
            if (daemon.EventMask.parse(n) == null) {
                try err.print("watch: unknown event '{s}' (link, device, leds, transfer, clipboard, config, switch, hotkey)\n", .{n});
                return Exit.usage;
            }
            try req.writer.print("{s}\"{s}\"", .{ if (first) "" else ",", n });
            first = false;
        }
        try req.writer.writeAll("]}");
    }
    try req.writer.writeAll("}\n");
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const fd = connectOrSay(g, &pb, g.reply_timeout_ms, err) catch |e| return callExit(e);
    defer posix.close(fd);
    ipc.writeAll(fd, req.written()) catch |e| return callExit(noReplyOr(e, send_failed, g.reply_timeout_ms, err));
    var lr = ipc.LineReader{ .fd = fd };
    const ack = lr.next() catch |e| return callExit(noReplyOr(e, read_failed, g.reply_timeout_ms, err));
    {
        const line = ack orelse {
            try err.writeAll(closed_without_reply);
            return Exit.failed;
        };
        var r = parseOrSay(alloc, line, err) catch return Exit.failed;
        checkProtocol(&r, err) catch return Exit.failed;
        defer r.deinit();
        if (!r.ok) return failReply(&r, g, out, err);
    }
    ipc.setReceiveTimeout(fd, 0) catch return Exit.failed;
    while (lr.next() catch null) |line| {
        if (g.json) {
            try out.print("{s}\n", .{line});
        } else {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{}) catch continue;
            try out.print("{s} {s}", .{ str(v, &.{daemon.event_time_field}), str(v, &.{daemon.event_name_field}) });
            if (v == .object) {
                var it = v.object.iterator();
                while (it.next()) |e| {
                    if (std.mem.eql(u8, e.key_ptr.*, daemon.event_time_field) or std.mem.eql(u8, e.key_ptr.*, daemon.event_name_field)) continue;
                    try out.print(" {s}=", .{e.key_ptr.*});
                    switch (e.value_ptr.*) {
                        .string => |s| try out.writeAll(s),
                        .integer => |n| try out.print("{d}", .{n}),
                        .bool => |b| try out.writeAll(if (b) "true" else "false"),
                        else => try out.writeAll("?"),
                    }
                }
            }
            try out.writeAll("\n");
        }
        try out.flush();
    }
    return Exit.ok;
}

fn cmdStop(alloc: std.mem.Allocator, g: Global, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var r = call(alloc, g, "{\"id\":1,\"cmd\":\"stop\"}", err) catch |e| return callExitJson(g, out, e);
    defer r.deinit();
    if (!r.ok) return failReply(&r, g, out, err);
    if (g.json) try out.print("{s}\n", .{r.raw_body}) else if (!g.quiet) try out.writeAll("daemon stopping (DpDisconnect if linked, then usb-storage is re-attached)\n");
    return Exit.ok;
}

fn cmdVersion(alloc: std.mem.Allocator, g: Global, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var dev_json: []const u8 = "null";
    var r_opt: ?Reply = null;
    defer if (r_opt) |*r| r.deinit();
    if (ipc.connectWithin(sockPath(&pb, g), g.reply_timeout_ms)) |fd| {
        posix.close(fd);
        var dummy: [limits.discard_reply_bytes]u8 = undefined;
        var w = std.Io.Writer.fixed(&dummy);
        r_opt = call(alloc, g, "{\"id\":1,\"cmd\":\"version\"}", &w) catch null;
    } else |_| {}
    _ = err;
    if (g.json) {
        if (r_opt) |r| if (r.ok) {
            try out.print("{s}\n", .{r.raw_body});
            return Exit.ok;
        };
        try out.print("{{\"version\":{f},\"protocol\":{f},\"app\":{f},\"device\":{s}}}\n", .{ std.json.fmt(daemon.version, .{}), std.json.fmt(daemon.protocol_version, .{}), std.json.fmt(daemon.app_version, .{}), dev_json });
        return Exit.ok;
    }
    try out.print("ugreen-link {s}\n", .{daemon.version});
    try out.writeAll("protocol    : DpConnect version 0x0300 / 0x0102 (Host_bridge_Framework 1.03)\n");
    try out.print("mirrors app : UGREEN Data Link App {s}\n", .{daemon.app_version});
    if (r_opt) |r| if (r.ok) if (get(r.body, &.{"device"})) |d| if (d == .object) {
        try out.print("device      : \"{s}\" {s}, bcd {s}\n", .{ str(d, &.{"vendor_tag"}), str(d, &.{"vid_pid"}), str(d, &.{"bcd_device"}) });
        dev_json = "";
    };
    return Exit.ok;
}

const testing = std.testing;

test "status human output from a daemon reply" {
    const json =
        \\{"device":{"present":true,"port":"4-2","busnum":4,"devnum":31,"bcd_device":"7802","inquiry":{"vendor_check":true,"role_byte":"H","version_byte":2}},
        \\ "role":"Master","link":{"status":"Connected","code":3,"connect_error":0},
        \\ "peer":{"clipboard":true,"arrangement_byte":2,"connect_type":2,"max_transfer":524288},"leds":{"num":false,"caps":true,"scroll":false},
        \\ "transfer":{"active":false},"config":{"BoundaryMode":0,"ClipboardMode":1,"FileMode":1,"KmKey":1},
        \\ "session":{"phase":"running","last_state":"0x02","poll_interval_ms":20,"tx":null,"alive_age_ms":100,"arrangement":0,"clipboard":true},
        \\ "counters":{"get_state":100,"send_cmds":3,"grants":3,"timeouts":0,"packets_out":3,"packets_in":2,"dropped":0,"flushes":1,"errors":0,"refused":0,"km_keys":2,"switches":0,"device_opens":1},"trace":"/tmp/t.log"}
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{});
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try printStatus(&w, v);
    const o = w.buffered();
    try testing.expect(std.mem.indexOf(u8, o, "device      : 05e3:0627 at 4-2 (bus 4, dev 31), firmware bcd 7802\n") != null);
    try testing.expect(std.mem.indexOf(u8, o, "role        : Master (H)") != null);
    try testing.expect(std.mem.indexOf(u8, o, "link        : Connected (code 3)\n") != null);
    try testing.expect(std.mem.indexOf(u8, o, "peer        : clipboard on, arrangement right, connect type 2\n") != null);
    try testing.expect(std.mem.indexOf(u8, o, "keyboard LED: num off, caps on, scroll off\n") != null);
    try testing.expect(std.mem.indexOf(u8, o, "config      : arrangement=left clipboard=on files=overwrite hotkey=L_SHIFT\n") != null);
    try testing.expect(std.mem.indexOf(u8, o, "last GetState 0x02") != null);
    try testing.expect(std.mem.indexOf(u8, o, "grants 3, timeouts 0, packets out 3 / in 2") != null);
    try testing.expect(std.mem.indexOf(u8, o, "trace       : /tmp/t.log\n") != null);
}

test "version without a daemon: the JSON line is unchanged (the version from build.zig.zon, the protocol from packet)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .json = true };
    var ob: [1024]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&.{});
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .version, &.{}, &o, &e));
    try testing.expectEqualStrings("{\"version\":\"" ++ daemon.version ++ "\",\"protocol\":\"0x0300/0x0102\",\"app\":\"1.0.001 (\\\"1.0.005\\\")\",\"device\":null}\n", o.buffered());
}

test "client commands without a daemon: exit 3; config works offline" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/c/config.ini", .{root}) };
    var ob: [4096]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    for ([_]keys.Command{ .status, .@"switch", .stop }) |c| try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, c, &.{}, &o, &e));
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .hotkey, &.{ "set", "L_ALT" }, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .hotkey, &.{ "set", "SHIFT" }, &o, &e));
    for ([_][]const u8{ "x", "nan", "-nan", "NaN", "inf", "-1", "3601" }) |w|
        try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .@"switch", &.{ "--wait", w }, &o, &e));
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .arrangement, &.{"Top"}, &o, &e));
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "set", "kmkey", "r_ctrl" }, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .config, &.{ "set", "BoundaryMode", "bottom" }, &o, &e));
    var o2 = std.Io.Writer.fixed(&ob);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{}, &o2, &e));
    try testing.expect(std.mem.indexOf(u8, o2.buffered(), "BoundaryMode=2 (top)\n") != null);
    try testing.expect(std.mem.indexOf(u8, o2.buffered(), "KmKey=4 (R_CTRL)\n") != null);
    try testing.expect(std.mem.indexOf(u8, o2.buffered(), "FileMode=1 (overwrite)\n") != null);
    var o3 = std.Io.Writer.fixed(&ob);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .hotkey, &.{}, &o3, &e));
    try testing.expect(std.mem.indexOf(u8, o3.buffered(), "hotkey: R_CTRL") != null);
}

test "--json: errors on stdout too, and config get as JSON" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .json = true, .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    var ob: [4096]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .status, &.{}, &o, &e));
    try testing.expectEqualStrings("{\"ok\":false,\"error\":{\"code\":\"no_daemon\",\"message\":\"the daemon is not running\"}}\n", o.buffered());
    var o2 = std.Io.Writer.fixed(&ob);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "get", "BoundaryMode" }, &o2, &e));
    try testing.expectEqualStrings("{\"BoundaryMode\":{\"value\":0,\"name\":\"left\"}}\n", o2.buffered());
    var o3 = std.Io.Writer.fixed(&ob);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{}, &o3, &e));
    try testing.expect(std.mem.indexOf(u8, o3.buffered(), "\"LogLevel\":{\"value\":\"warn\",\"name\":\"warn\"}") != null);
}

test "I2: status shows keys or buttons still held on the other PC" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const held = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"device":{"present":true},"session":{"phase":"running","hid_held":{"key":true,"button":true}}}
    , .{});
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try printStatus(&w, held);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "HID held    : a key and a mouse button may still be held down on the other PC; release with: ugreen-link debug hid key 0 ugreen-link debug hid mouse 0 0\n") != null);
    const clear = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"device":{"present":true},"session":{"phase":"running","hid_held":{"key":false,"button":false}}}
    , .{});
    var w2 = std.Io.Writer.fixed(&buf);
    try printStatus(&w2, clear);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "HID held") == null);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "does not answer") == null);
    // restart-wedge-2: a bridge that does not answer INQUIRY gets the replug hint.
    const stuck = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"device":{"present":true,"unresponsive":true}}
    , .{});
    var w3 = std.Io.Writer.fixed(&buf);
    try printStatus(&w3, stuck);
    try testing.expect(std.mem.indexOf(u8, w3.buffered(), "the bridge does not answer (INQUIRY fails since the open); unplug its cable from this PC for 5 s and plug it in again\n") != null);
}

test "mouse without a daemon: status exit 3; enable / disable save MouseCrossing; hotkey in the config; usage errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    var ob: [4096]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .mouse, &.{}, &o, &e));
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .mouse, &.{"enable"}, &o, &e));
    var fb: [1024]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try std.fs.cwd().readFile(g.config_path.?, &fb), "MouseCrossing=1") != null);
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "MouseCrossing=1 saved") != null);
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .mouse, &.{"off"}, &o, &e));
    try testing.expect(std.mem.indexOf(u8, try std.fs.cwd().readFile(g.config_path.?, &fb), "MouseCrossing=0") != null);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .mouse, &.{ "hotkey", "rctrl+rshift" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, try std.fs.cwd().readFile(g.config_path.?, &fb), "ReturnHotkey=rctrl+rshift") != null);
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .mouse, &.{ "hotkey", "A" }, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .mouse, &.{"jump"}, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .mouse, &.{ "enable", "x" }, &o, &e));
}

test "mouse status line, also in status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"device":{"present":true},"mouse":{"state":"off","reason":"escaped","last_return":"hotkey","backend":"portal","edge":"right","counters":{"crossings":4}}}
    , .{});
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try printStatus(&w, v);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "mouse       : mouse crossing: off (edge: right, backend: portal, reason: escaped, last return: hotkey, crossings: 4)\n") != null);
}

/// A stand-in daemon on `path` that answers one request with `reply`.
const OneShot = struct {
    fd: posix.fd_t,
    reply: []const u8,
    /// Connections without a request (a client's "is a daemon there?" probe) are skipped.
    fn serve(self: *OneShot) void {
        for (0..4) |_| {
            const c = ipc.test_util.acceptWait(self.fd) catch return;
            defer posix.close(c);
            var lr = ipc.LineReader{ .fd = c };
            _ = (lr.next() catch continue) orelse continue;
            ipc.writeAll(c, self.reply) catch {};
            return;
        }
    }
};

test "socket protocol (4.4): a daemon speaking another control protocol (or none) is a clear error, not a misread reply" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    const replies = [_]struct { []const u8, u8, []const u8 }{
        .{ "{\"id\":1,\"ok\":true,\"result\":{\"version\":\"0.1\"}}\n", Exit.failed, "speaks control protocol 0, this ugreen-link speaks 1" },
        .{ "{\"id\":1,\"ok\":true,\"result\":{\"version\":\"9\"},\"socket_protocol\":2}\n", Exit.failed, "speaks control protocol 2" },
        .{ "{\"id\":1,\"ok\":true,\"result\":{\"stopping\":true},\"socket_protocol\":1}\n", Exit.ok, "" },
    };
    for (replies, 0..) |c, k| {
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        const sock = try std.fmt.bufPrint(&sb, "{s}/run{d}/control.sock", .{ root, k });
        var srv = OneShot{ .fd = try ipc.listen(sock), .reply = c[0] };
        defer posix.close(srv.fd);
        const th = try std.Thread.spawn(.{}, OneShot.serve, .{&srv});
        var ob: [2048]u8 = undefined;
        var o = std.Io.Writer.fixed(&ob);
        var eb: [1024]u8 = undefined;
        var e = std.Io.Writer.fixed(&eb);
        const code = try run(testing.allocator, .{ .socket = sock }, .stop, &.{}, &o, &e);
        th.join();
        try testing.expectEqual(c[1], code);
        if (c[2].len > 0) try testing.expect(std.mem.indexOf(u8, e.buffered(), c[2]) != null);
    }
}

test "config set refuses a file written by a newer ugreen-link (exit 12), leaving it as it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "[ugreen-link]\nConfigVersion=2\n" });
    var ob: [512]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.config, try run(testing.allocator, g, .config, &.{ "set", "KmKey", "R_ALT" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "newer ugreen-link") != null);
    var rb: [256]u8 = undefined;
    try testing.expectEqualStrings("[ugreen-link]\nConfigVersion=2\n", try tmp.dir.readFile("config.ini", &rb));
}

test "HR-1: config set refuses a config file over the size limit (exit 12) and does not write it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    const big = try testing.allocator.alloc(u8, 70 * 1000);
    defer testing.allocator.free(big);
    @memset(big, '#');
    for (0..big.len / 64) |i| big[i * 64 + 63] = '\n';
    const tail = "\n[ugreen-link]\nMouseCrossing=1\n";
    @memcpy(big[big.len - tail.len ..], tail);
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = big });
    var ob: [512]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.config, try run(testing.allocator, g, .config, &.{ "set", "KmKey", "R_ALT" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "too large") != null);
    const back = try tmp.dir.readFileAlloc(testing.allocator, "config.ini", 1 << 20);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, big, back);
}

test "L-4: config set on a file it cannot read exits 12 with the errno and leaves the file alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    var ob: [512]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    // A directory where the file should be (EISDIR).
    try tmp.dir.makeDir("config.ini");
    try testing.expectEqual(Exit.config, try run(testing.allocator, g, .config, &.{ "set", "KmKey", "R_ALT" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "the config file cannot be read (IsDir); not changing it") != null);
    try testing.expect((try tmp.dir.statFile("config.ini")).kind == .directory);
    try tmp.dir.deleteDir("config.ini");
    // No read permission (EACCES); root reads it anyway, so the case is skipped there.
    if (std.os.linux.geteuid() == 0) return;
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "[ugreen-link]\nScrollStep=15\n" });
    var f = try tmp.dir.openFile("config.ini", .{});
    try f.chmod(0);
    f.close();
    e.end = 0;
    try testing.expectEqual(Exit.config, try run(testing.allocator, g, .config, &.{ "set", "KmKey", "R_ALT" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "the config file cannot be read (AccessDenied); not changing it") != null);
    try testing.expectEqual(@as(std.fs.File.Mode, 0), (try tmp.dir.statFile("config.ini")).mode & 0o777);
}

test "I-8: config set on a file at the size limit that it would grow says the result would be too large" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    const big = try testing.allocator.alloc(u8, config.max_file_bytes);
    defer testing.allocator.free(big);
    @memset(big, '#');
    for (0..big.len / 64) |i| big[i * 64 + 63] = '\n';
    const tail = "\n[ugreen-link]\nConfigVersion=1\n";
    @memcpy(big[big.len - tail.len ..], tail);
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = big });
    var ob: [512]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.config, try run(testing.allocator, g, .config, &.{ "set", "KmKey", "R_ALT" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), ": the file would be too large with this change (65535 bytes at most); not changing it\n") != null);
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "the config file is too large") == null);
    const back = try tmp.dir.readFileAlloc(testing.allocator, "config.ini", 1 << 20);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, big, back);
}

test "fail fast (4.3): config get and the offline hotkey report the file's problems (exit 12); config set lists the others as config problems" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "KmKey=77\n[ugreen-link]\nScrollStep=15\n" });
    var ob: [16384]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [2048]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.config, try run(testing.allocator, g, .config, &.{}, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "config problem: line 1: KmKey=77: allowed a KM hotkey") != null);
    e.end = 0;
    try testing.expectEqual(Exit.config, try run(testing.allocator, g, .hotkey, &.{}, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "KmKey=77") != null);
    // Setting another key works, and says what is still wrong.
    e.end = 0;
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "set", "ScrollStep", "20" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "config problem: line 1: KmKey=77") != null);
    // Fixed: no more problems.
    e.end = 0;
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "set", "KmKey", "R_ALT" }, &o, &e));
    try testing.expectEqualStrings("", e.buffered());
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{}, &o, &e));
}

test "L-5: after config set, the lines that block the daemon and the warnings have their own prefixes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "[ugreen-link]\nConfigVersion=1\nScrollStep=0\nFileRateLimit=5\n" });
    var ob: [512]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [2048]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "set", "EdgeResistance", "20" }, &o, &e));
    try testing.expectEqualStrings(
        "config warning: line 4: FileRateLimit=5: below the minimum of 10 MB/s: read as 10 (`ugreen-link config set FileRateLimit 10` updates the file)\n" ++
            "config problem: line 3: ScrollStep=0: allowed 1..1000 (pixels per wheel click)\n" ++
            "config: the daemon will not start or reload with this file until the `config problem` lines are fixed (`config warning` lines do not stop it)\n",
        e.buffered(),
    );
}

test "HR-2: config get reads the file as the daemon does: unreadable or too large is a problem (exit 12), not the defaults" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    var ob: [16384]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    // A directory where the file should be (EISDIR; EACCES takes the same path).
    try tmp.dir.makeDir("config.ini");
    try testing.expectEqual(Exit.config, try run(testing.allocator, g, .config, &.{ "get", "KmKey" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "config problem: the config file cannot be read (IsDir)") != null);
    try tmp.dir.deleteDir("config.ini");
    // Over the size limit.
    const big = try testing.allocator.alloc(u8, 70 * 1000);
    defer testing.allocator.free(big);
    @memset(big, '#');
    for (0..big.len / 64) |i| big[i * 64 + 63] = '\n';
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = big });
    e.end = 0;
    try testing.expectEqual(Exit.config, try run(testing.allocator, g, .config, &.{}, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "config problem: the config file is too large (65535 bytes at most)\n") != null);
    // Missing: the defaults, no problem.
    try tmp.dir.deleteFile("config.ini");
    e.end = 0;
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "get", "KmKey" }, &o, &e));
}

test "G9-C1: config get shows FileRateLimit 1..9 from the file as 10 with the warning (exit 0); config set 5 stays a usage error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "[ugreen-link]\nFileRateLimit=5\n" });
    var ob: [1024]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "get", "FileRateLimit" }, &o, &e));
    try testing.expectEqualStrings("FileRateLimit=10\n", o.buffered());
    try testing.expectEqualStrings("config warning: line 2: FileRateLimit=5: below the minimum of 10 MB/s: read as 10 (`ugreen-link config set FileRateLimit 10` updates the file)\n", e.buffered());
    o.end = 0;
    e.end = 0;
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .config, &.{ "set", "FileRateLimit", "5" }, &o, &e));
    var rb: [256]u8 = undefined;
    try testing.expectEqualStrings("[ugreen-link]\nFileRateLimit=5\n", try tmp.dir.readFile("config.ini", &rb));
    // Setting another key keeps the line and shows its warning.
    e.end = 0;
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "set", "ScrollStep", "20" }, &o, &e));
    try testing.expectEqualStrings("config warning: line 2: FileRateLimit=5: below the minimum of 10 MB/s: read as 10 (`ugreen-link config set FileRateLimit 10` updates the file)\n", e.buffered());
    // Setting it replaces the old line: no warning after that.
    e.end = 0;
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "set", "FileRateLimit", "10" }, &o, &e));
    try testing.expectEqualStrings("", e.buffered());
}

test "config set LogLevel debug writes it (exit 0, no warning); a bad value is a usage error, nothing written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    var ob: [1024]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .config, &.{ "set", "LogLevel", "loud" }, &o, &e));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile("config.ini"));
    e.end = 0;
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "set", "LogLevel", "DEBUG" }, &o, &e));
    try testing.expectEqualStrings("", e.buffered());
    try testing.expectEqualStrings("LogLevel=debug\n", o.buffered());
    var fb: [256]u8 = undefined;
    const text = try tmp.dir.readFile("config.ini", &fb);
    try testing.expectEqualStrings("debug", config.rawValue(text, .LogLevel).?);
    try testing.expectEqual(ugreen.logging.Level.debug, config.parse(text).config.log_level);
    o.end = 0;
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, &.{ "get", "LogLevel" }, &o, &e));
    try testing.expectEqualStrings("", e.buffered());
    try testing.expect(std.mem.indexOf(u8, o.buffered(), "debug") != null);
}

test "config set and mouse hotkey print the value cleanly (no garbage after it)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    var eb: [4096]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "set", "PointerScale", "0.5" }, "PointerScale=0.50\n" },
        .{ &.{ "set", "ReturnHotkey", "RSHIFT+RALT" }, "ReturnHotkey=RSHIFT+RALT\n" },
        .{ &.{ "set", "EdgeResistance", "25" }, "EdgeResistance=25\n" },
        .{ &.{ "set", "AutoPasteDir", "/tmp/x" }, "AutoPasteDir=/tmp/x\n" },
        .{ &.{ "set", "BoundaryMode", "top" }, "BoundaryMode=2 (top)\n" },
        .{ &.{ "set", "ReturnHotkey", "none" }, "ReturnHotkey= (none)\n" },
        .{ &.{ "set", "ReceiverPacing", "off" }, "ReceiverPacing=0 (off)\n" },
    };
    for (cases) |c| {
        var ob: [512]u8 = undefined;
        var o = std.Io.Writer.fixed(&ob);
        try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .config, c[0], &o, &e));
        try testing.expectEqualStrings(c[1], o.buffered());
    }
    var ob: [512]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .mouse, &.{ "hotkey", "RSHIFT+RALT" }, &o, &e));
    try testing.expectEqualStrings("ReturnHotkey=RSHIFT+RALT\n", o.buffered());
    // --json escapes and keeps the value.
    var jg = g;
    jg.json = true;
    var oj = std.Io.Writer.fixed(&ob);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, jg, .config, &.{ "set", "PointerScale", "2" }, &oj, &e));
    try testing.expectEqualStrings("{\"PointerScale\":{\"value\":\"2.00\",\"name\":\"2.00\"}}\n", oj.buffered());
}

test "mouse status explains a denial and a permission that is not remembered" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const denied = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"state":"off","reason":"denied","last_return":"none","backend":"portal","edge":"right","counters":{"crossings":0}}
    , .{});
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try printMouse(&w, denied);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "Deny was pressed or the dialog was closed") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "ugreen-link mouse enable") != null);
    const once = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"state":"armed","reason":"none","last_return":"none","backend":"portal","edge":"right","permission":{"restored":false,"remembered":false},"counters":{"crossings":0}}
    , .{});
    var w2 = std.Io.Writer.fixed(&buf);
    try printMouse(&w2, once);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "this run only") != null);
    const kept = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"state":"armed","reason":"none","last_return":"none","backend":"portal","edge":"right","permission":{"restored":true,"remembered":true},"counters":{"crossings":0}}
    , .{});
    var w3 = std.Io.Writer.fixed(&buf);
    try printMouse(&w3, kept);
    try testing.expect(std.mem.indexOf(u8, w3.buffered(), "this run only") == null);
}

test "clipboard command: share writes ClipboardMode offline; usage errors; no daemon" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    var ob: [1024]u8 = undefined;
    var eb: [1024]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .clipboard, &.{ "share", "off" }, &o, &e));
    var fb: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try std.fs.cwd().readFile(g.config_path.?, &fb), "ClipboardMode=0") != null);
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .clipboard, &.{}, &o, &e));
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .clipboard, &.{ "send", "--text", "hi" }, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .clipboard, &.{"send"}, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .clipboard, &.{"paste"}, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .clipboard, &.{"share"}, &o, &e));
    const big = [_]u8{'a'} ** (13 * 1024);
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .clipboard, &.{ "send", "--text", &big }, &o, &e));
    // Counted as JSON (gate P3 r2 C2-2): 3 KiB of control bytes is 18 KiB escaped.
    const ctl = [_]u8{0x01} ** (3 * 1024);
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .clipboard, &.{ "send", "--text", &ctl }, &o, &e));
    const bad = [_]u8{ 0xff, 0xfe, 'a' };
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .clipboard, &.{ "send", "--text", &bad }, &o, &e));
    const ok = [_]u8{'a'} ** (7 * 1024);
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .clipboard, &.{ "send", "--text", &ok }, &o, &e));
}

test "clipboard send --stdin: a read error sends nothing (exit 1, the errno on stderr); a short or an oversized input is read as before" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}) };
    var ob: [1024]u8 = undefined;
    var eb: [1024]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try tmp.dir.makeDir("d");
    var dir_file = try tmp.dir.openFile("d", .{});
    defer dir_file.close();
    g.stdin = dir_file;
    try testing.expectEqual(Exit.failed, try run(testing.allocator, g, .clipboard, &.{ "send", "--stdin" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "clipboard send: cannot read standard input (IsDir); nothing sent\n") != null);
    try tmp.dir.writeFile(.{ .sub_path = "short", .data = "hello" });
    var short = try tmp.dir.openFile("short", .{});
    defer short.close();
    g.stdin = short;
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .clipboard, &.{ "send", "--stdin" }, &o, &e));
    const big = [_]u8{'a'} ** (13 * 1024);
    try tmp.dir.writeFile(.{ .sub_path = "big", .data = &big });
    var big_file = try tmp.dir.openFile("big", .{});
    defer big_file.close();
    g.stdin = big_file;
    e.end = 0;
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .clipboard, &.{ "send", "--stdin" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "at most 12 KiB") != null);
}

test "files command: policy writes FileMode offline; usage errors; missing paths; no daemon" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    var ob: [2048]u8 = undefined;
    var eb: [2048]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .files, &.{ "policy", "rename" }, &o, &e));
    var fb: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try std.fs.cwd().readFile(g.config_path.?, &fb), "FileMode=2") != null);
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .files, &.{}, &o, &e));
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .files, &.{ "paste", root, "--no-wait" }, &o, &e));
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .files, &.{ "send", root }, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .files, &.{"send"}, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .files, &.{ "paste", root, "--policy", "merge" }, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .files, &.{ "paste", "--bogus" }, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .files, &.{"copy"}, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .files, &.{"policy"}, &o, &e));
    try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .files, &.{ "auto", "maybe" }, &o, &e));
    try testing.expectEqual(Exit.no_daemon, try run(testing.allocator, g, .files, &.{ "auto", "on" }, &o, &e));
    e.end = 0;
    try testing.expectEqual(Exit.failed, try run(testing.allocator, g, .files, &.{ "send", "/nonexistent/x" }, &o, &e));
    try testing.expect(std.mem.indexOf(u8, e.buffered(), "File(s) not found") != null);
    try testing.expectEqual(Exit.failed, try run(testing.allocator, g, .files, &.{ "paste", "/nonexistent/dir" }, &o, &e));
}

test "files limit: = config get / set FileRateLimit (MB/s, off = 0), offline; bad values and extra words are usage errors; files status shows it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const g = Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}) };
    var eb: [2048]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    const cases = [_]struct { []const []const u8, []const u8, []const u8 }{
        .{ &.{"limit"}, "FileRateLimit=50\n", "" },
        .{ &.{ "limit", "20" }, "FileRateLimit=20\n", "FileRateLimit=20" },
        .{ &.{"limit"}, "FileRateLimit=20\n", "FileRateLimit=20" },
        .{ &.{ "limit", "off" }, "FileRateLimit=0 (off)\n", "FileRateLimit=0" },
        .{ &.{"limit"}, "FileRateLimit=0 (off)\n", "FileRateLimit=0" },
        .{ &.{ "limit", "10000" }, "FileRateLimit=10000\n", "FileRateLimit=10000" },
    };
    for (cases) |c| {
        var ob: [256]u8 = undefined;
        var o = std.Io.Writer.fixed(&ob);
        try testing.expectEqual(Exit.ok, try run(testing.allocator, g, .files, c[0], &o, &e));
        try testing.expectEqualStrings(c[1], o.buffered());
        var fb: [256]u8 = undefined;
        const text = std.fs.cwd().readFile(g.config_path.?, &fb) catch "";
        try testing.expect(std.mem.indexOf(u8, text, c[2]) != null);
        if (c[2].len > 0) try testing.expect(std.mem.indexOf(u8, text, "[ugreen-link]") != null);
    }
    var ob: [256]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    for ([_][]const []const u8{ &.{ "limit", "0.5" }, &.{ "limit", "10001" }, &.{ "limit", "-3" }, &.{ "limit", "5", "6" }, &.{ "limit", "9" } }) |a| {
        try testing.expectEqual(Exit.usage, try run(testing.allocator, g, .files, a, &o, &e));
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "{\"policy\":\"rename\",\"rate_limit_mbps\":50,\"io_priority\":\"idle\",\"transfer\":{\"direction\":\"in\",\"state\":\"idle\"}}", "limit: 50 MB/s, disk I/O priority: idle\n" },
        .{ "{\"policy\":\"rename\",\"rate_limit_mbps\":0,\"io_priority\":\"normal\",\"transfer\":{\"direction\":\"in\",\"state\":\"idle\"}}", "limit: off, disk I/O priority: normal\n" },
    }) |c| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), c[0], .{});
        var sbuf: [1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&sbuf);
        try printFilesStatus(v, &w);
        try testing.expect(std.mem.indexOf(u8, w.buffered(), c[1]) != null);
    }
}

/// The most real time a test drives the daemons for a CLI call on another thread (a hang guard;
/// the calls take well under a second). Not a count of steps: how many steps fit in the CLI's
/// real-time polls depends on the machine.
const cli_wait_ms: i64 = 30_000;

/// Runs the rig, 1 ms of virtual time per step, until the CLI call on `th` is `done`, then joins
/// it. A call that does not finish within `cli_wait_ms` is released before the join (both daemons
/// go, which closes its connection): error.TestTimeout.
fn driveCli(r: *ugreen.daemon.TestRig, done: *const std.atomic.Value(bool), th: std.Thread, what: []const u8) !void {
    const end = std.time.milliTimestamp() + cli_wait_ms;
    var steps: usize = 0;
    while (!done.load(.acquire) and std.time.milliTimestamp() < end) : (steps += 1) {
        r.runUntil(r.bridge.now + 1);
        std.Thread.sleep(50 * std.time.ns_per_us);
    }
    if (done.load(.acquire)) return th.join();
    std.debug.print("{s}: the CLI call did not finish ({d} steps, at most {d} ms); stopping the daemons to release it\n", .{ what, steps, cli_wait_ms });
    for (r.d, 0..) |d, i| if (!r.gone[i]) {
        d.shutdown();
        d.destroy();
        r.gone[i] = true;
        r.running[i] = false;
    };
    th.join();
    return error.TestTimeout;
}

test "files paste end to end through the CLI: the last line has the real counts (filetest-1 bug 2)" {
    const r = try ugreen.daemon.TestRig.create();
    defer r.destroy();
    for (&r.d) |d| d.sess.timing.max_packet = ugreen.bridge_sim.long_max;
    r.runUntil(3_000);
    var src = testing.tmpDir(.{});
    defer src.cleanup();
    var dst = testing.tmpDir(.{});
    defer dst.cleanup();
    try src.dir.writeFile(.{ .sub_path = "a.bin", .data = "0123456789" });
    try src.dir.writeFile(.{ .sub_path = "b.bin", .data = "abcdefghijklmnopqrst" });
    var sp: [std.fs.max_path_bytes]u8 = undefined;
    const sroot = try src.dir.realpath(".", &sp);
    var dp: [std.fs.max_path_bytes]u8 = undefined;
    const droot = try dst.dir.realpath(".", &dp);
    var pa: [std.fs.max_path_bytes]u8 = undefined;
    var pb2: [std.fs.max_path_bytes]u8 = undefined;
    const a = try std.fmt.bufPrint(&pa, "{s}/a.bin", .{sroot});
    const b = try std.fmt.bufPrint(&pb2, "{s}/b.bin", .{sroot});
    const Cli = struct {
        g: Global,
        cmd: []const []const u8,
        code: u8 = 255,
        done: std.atomic.Value(bool) = .init(false),
        out: [4096]u8 = undefined,
        out_len: usize = 0,
        fn go(self: *@This()) void {
            var o = std.Io.Writer.fixed(&self.out);
            var eb: [2048]u8 = undefined;
            var e = std.Io.Writer.fixed(&eb);
            self.code = run(testing.allocator, self.g, .files, self.cmd, &o, &e) catch 254;
            self.out_len = o.buffered().len;
            self.done.store(true, .release);
        }
    };
    var send = Cli{ .g = .{ .socket = r.path(1) }, .cmd = &.{ "send", a, b } };
    const t1 = try std.Thread.spawn(.{}, Cli.go, .{&send});
    try driveCli(r, &send.done, t1, "files send");
    try testing.expectEqual(@as(u8, 0), send.code);
    var paste = Cli{ .g = .{ .socket = r.path(0) }, .cmd = &.{ "paste", droot } };
    const t2 = try std.Thread.spawn(.{}, Cli.go, .{&paste});
    try driveCli(r, &paste.done, t2, "files paste");
    try testing.expectEqual(@as(u8, 0), paste.code);
    const text = paste.out[0..paste.out_len];
    try testing.expect(std.mem.indexOf(u8, text, "received 2 file(s), 30 bytes\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "2863311530") == null);
}

test "status and mouse end to end through the CLI with a large reply (crossing + hover guard; 509216d bug)" {
    const D = ugreen.daemon;
    const r = try D.TestRig.create();
    defer r.destroy();
    var fb = ugreen.capture.FakeBackend{};
    const m = D.withMouse(r, 0, &fb, .{});
    var guard = ugreen.hoverguard.HoverGuard.init(testing.allocator, .{});
    defer guard.deinit();
    var gb = ugreen.hoverguard.GuardedBackend{ .inner = fb.backend(), .guard = &guard };
    r.d[0].opts.hover_guard = &gb;
    try D.armMouse(r, &fb, m);
    const Cli = struct {
        g: Global,
        cmd: keys.Command,
        code: u8 = 255,
        done: std.atomic.Value(bool) = .init(false),
        out: [16384]u8 = undefined,
        out_len: usize = 0,
        fn go(self: *@This()) void {
            var o = std.Io.Writer.fixed(&self.out);
            var eb: [2048]u8 = undefined;
            var e = std.Io.Writer.fixed(&eb);
            self.code = run(testing.allocator, self.g, self.cmd, &.{}, &o, &e) catch 254;
            self.out_len = o.buffered().len;
            self.done.store(true, .release);
        }
    };
    for ([_]keys.Command{ .status, .mouse }) |cmd| {
        for ([_]bool{ false, true }) |json| {
            var c = Cli{ .g = .{ .socket = r.path(0), .json = json }, .cmd = cmd };
            const th = try std.Thread.spawn(.{}, Cli.go, .{&c});
            try driveCli(r, &c.done, th, @tagName(cmd));
            if (c.code != 0) std.debug.print("{s} json={}: exit {d}\n{s}\n", .{ @tagName(cmd), json, c.code, c.out[0..c.out_len] });
            try testing.expectEqual(@as(u8, 0), c.code);
            if (json) try testing.expect(std.mem.indexOf(u8, c.out[0..c.out_len], "\"hover_guard\"") != null);
        }
    }
}

test "files paste exits 8 when the daemon says the paste timed out, whatever the message says" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    const replies = [_]struct { []const u8, u8 }{
        .{ "{\"id\":2,\"ok\":true,\"result\":{\"transfer\":{\"state\":\"failed\",\"message\":\"x\",\"timed_out\":true}},\"socket_protocol\":1}\n", Exit.timeout },
        .{ "{\"id\":2,\"ok\":true,\"result\":{\"transfer\":{\"state\":\"failed\",\"message\":\"the other PC sent no files within 10 s\",\"timed_out\":false}},\"socket_protocol\":1}\n", Exit.failed },
        .{ "{\"id\":2,\"ok\":true,\"result\":{\"transfer\":{\"state\":\"canceled\",\"message\":\"paste canceled\",\"timed_out\":false}},\"socket_protocol\":1}\n", Exit.canceled },
        .{ "{\"id\":2,\"ok\":true,\"result\":{\"transfer\":{\"state\":\"done\",\"message\":\"received 1 file(s), 3 bytes\",\"timed_out\":false}},\"socket_protocol\":1}\n", Exit.ok },
    };
    for (replies, 0..) |c, k| {
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        const sock = try std.fmt.bufPrint(&sb, "{s}/run{d}/control.sock", .{ root, k });
        var srv = OneShot{ .fd = try ipc.listen(sock), .reply = c[0] };
        defer posix.close(srv.fd);
        const th = try std.Thread.spawn(.{}, OneShot.serve, .{&srv});
        var ob: [2048]u8 = undefined;
        var o = std.Io.Writer.fixed(&ob);
        var eb: [1024]u8 = undefined;
        var e = std.Io.Writer.fixed(&eb);
        const code = try waitFiles(testing.allocator, .{ .socket = sock, .quiet = true }, &o, &e);
        th.join();
        try testing.expectEqual(c[1], code);
    }
}

test "HR-13, HR-14: the status and files helpers (no nested conditional expressions; American English)" {
    try testing.expectEqualStrings("canceled\n", filesAck(.cancel));
    try testing.expectEqualStrings("ok\n", filesAck(.auto));
    try testing.expectEqualStrings("pasting\n", filesAck(.paste));
    try testing.expectEqualStrings("", roleNote("Unknown"));
    try testing.expect(std.mem.startsWith(u8, roleNote("Slave"), " (S)"));
    try testing.expectEqualStrings("", heldButtonText(true, false));
    try testing.expectEqualStrings(" and a mouse button", heldButtonText(true, true));
    try testing.expectEqualStrings("a mouse button", heldButtonText(false, true));
    try testing.expectEqual(@as(?i64, null), protocolOf(null));
    try testing.expectEqual(@as(?i64, -1), protocolOf(.{ .string = "1" }));
    try testing.expectEqual(@as(?i64, 1), protocolOf(.{ .integer = 1 }));
}

test "parseReply tolerates duplicate keys, last wins (gate P3 r7 G7-M1 CLI-dup)" {
    var r = try parseReply(testing.allocator, "{\"ok\":true,\"result\":{\"a\":0,\"a\":1}}");
    defer r.deinit();
    try testing.expect(r.ok);
    try testing.expectEqual(@as(?i64, 1), int(r.body, &.{"a"}));
}

/// A stand-in for a stuck daemon: it listens and never takes a connection, so a request is
/// written into the socket buffer and no reply comes.
const StuckDaemon = struct {
    tmp: std.testing.TmpDir,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    fd: posix.fd_t = -1,
    fill: [64]posix.fd_t = undefined,
    n_fill: usize = 0,

    fn start(self: *StuckDaemon) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}) };
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const root = try self.tmp.dir.realpath(".", &pb);
        self.path_len = (try std.fmt.bufPrint(&self.path_buf, "{s}/run/control.sock", .{root})).len;
        self.fd = try ipc.listen(self.path());
    }

    fn path(self: *StuckDaemon) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Fill the listen backlog, so the next connect waits.
    fn fillBacklog(self: *StuckDaemon) !void {
        self.n_fill = try ipc.test_util.fillBacklog(self.path(), &self.fill);
    }

    fn stop(self: *StuckDaemon) void {
        for (self.fill[0..self.n_fill]) |c| posix.close(c);
        posix.close(self.fd);
        self.tmp.cleanup();
    }
};

const stuck_test_timeout_ms: u64 = 100;
/// How long the parent waits for the child of `expectGivesUp`.
const stuck_child_limit_ms: u64 = 5000;
const stuck_child_poll_ms: u64 = 10;

/// The child's exit statuses of `expectGivesUp`, besides the command's own.
const StuckChildExit = enum(u8) {
    run_error = 30,
    wrong_text = 31,
};

/// Run the command in a child process (a missing timeout then fails the test instead of hanging
/// it) and expect it to give up with exit 13 and the reply timeout line (and `want_out` on stdout).
fn expectGivesUp(g: Global, cmd: keys.Command, args: []const []const u8, want_out: []const u8) !void {
    const pid = std.os.linux.fork();
    if (pid == 0) {
        var ob: [1024]u8 = undefined;
        var eb: [1024]u8 = undefined;
        var o = std.Io.Writer.fixed(&ob);
        var e = std.Io.Writer.fixed(&eb);
        const code = run(testing.allocator, g, cmd, args, &o, &e) catch std.os.linux.exit_group(@intFromEnum(StuckChildExit.run_error));
        if (std.mem.indexOf(u8, e.buffered(), "error: the daemon did not answer within 0 s; it may be stuck: see docs/known-issues.md \"The daemon does not answer\"\n") == null)
            std.os.linux.exit_group(@intFromEnum(StuckChildExit.wrong_text));
        if (std.mem.indexOf(u8, o.buffered(), want_out) == null) std.os.linux.exit_group(@intFromEnum(StuckChildExit.wrong_text));
        std.os.linux.exit_group(code);
    }
    var status: u32 = 0;
    var done = false;
    for (0..stuck_child_limit_ms / stuck_child_poll_ms) |_| {
        if (std.os.linux.waitpid(@intCast(pid), &status, std.os.linux.W.NOHANG) == pid) {
            done = true;
            break;
        }
        std.Thread.sleep(stuck_child_poll_ms * std.time.ns_per_ms);
    }
    if (!done) {
        _ = std.os.linux.kill(@intCast(pid), std.os.linux.SIG.KILL);
        _ = std.os.linux.waitpid(@intCast(pid), &status, 0);
    }
    try testing.expect(done);
    try testing.expect(std.os.linux.W.IFEXITED(status));
    try testing.expectEqual(@as(u32, Exit.no_reply), std.os.linux.W.EXITSTATUS(status));
}

test "V-6: a daemon that takes the connection but never answers: status gives up after the reply timeout (exit 13, a clear line; --json too)" {
    var sd: StuckDaemon = undefined;
    try sd.start();
    defer sd.stop();
    var g = Global{ .socket = sd.path(), .reply_timeout_ms = stuck_test_timeout_ms };
    try expectGivesUp(g, .status, &.{}, "");
    g.json = true;
    try expectGivesUp(g, .stop, &.{}, "{\"ok\":false,\"error\":{\"code\":\"no_reply\",\"message\":\"the daemon did not answer in time\"}}\n");
}

test "V-6: watch waits the reply timeout for its first line only" {
    var sd: StuckDaemon = undefined;
    try sd.start();
    defer sd.stop();
    try expectGivesUp(.{ .socket = sd.path(), .reply_timeout_ms = stuck_test_timeout_ms }, .watch, &.{}, "");
}

test "V-6: a daemon whose listen backlog is full (it accepts nothing): the connect gives up after the reply timeout (exit 13)" {
    var sd: StuckDaemon = undefined;
    try sd.start();
    defer sd.stop();
    try sd.fillBacklog();
    try expectGivesUp(.{ .socket = sd.path(), .reply_timeout_ms = stuck_test_timeout_ms }, .stop, &.{}, "");
}

test "F3: hotkey without arguments gives up on a stuck daemon (exit 13) instead of reading the config file as if no daemon ran" {
    var sd: StuckDaemon = undefined;
    try sd.start();
    defer sd.stop();
    try sd.fillBacklog();
    try expectGivesUp(.{ .socket = sd.path(), .reply_timeout_ms = stuck_test_timeout_ms }, .hotkey, &.{}, "");
}

test "V-6: switch --wait waits the reply timeout plus the wait" {
    var sd: StuckDaemon = undefined;
    try sd.start();
    defer sd.stop();
    const wait_ms = 400;
    const t0 = std.time.milliTimestamp();
    try expectGivesUp(.{ .socket = sd.path(), .reply_timeout_ms = stuck_test_timeout_ms }, .@"switch", &.{ "--wait", "0.4" }, "");
    try testing.expect(std.time.milliTimestamp() - t0 >= wait_ms + stuck_test_timeout_ms);
}

/// The reply timeout of the test below: its first line comes from a server thread, which a busy
/// machine may wake late; the event after it comes twice as late.
const late_watch_timeout_ms: u64 = 500;

test "V-6: watch keeps waiting for events after its first line, longer than the reply timeout" {
    var sd: StuckDaemon = undefined;
    try sd.start();
    defer sd.stop();
    const Late = struct {
        fd: posix.fd_t,
        fn serve(self: *@This()) void {
            const c = ipc.test_util.acceptWait(self.fd) catch return;
            defer posix.close(c);
            var lr = ipc.LineReader{ .fd = c };
            _ = (lr.next() catch return) orelse return;
            ipc.writeAll(c, "{\"id\":1,\"ok\":true,\"result\":{\"watching\":true},\"socket_protocol\":1}\n") catch return;
            std.Thread.sleep(2 * late_watch_timeout_ms * std.time.ns_per_ms);
            ipc.writeAll(c, "{\"t\":\"2026-01-01T00:00:00.000Z\",\"event\":\"link\",\"status\":\"Connected\"}\n") catch return;
        }
    };
    var srv = Late{ .fd = sd.fd };
    const th = try std.Thread.spawn(.{}, Late.serve, .{&srv});
    var ob: [1024]u8 = undefined;
    var eb: [1024]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    const code = try run(testing.allocator, .{ .socket = sd.path(), .reply_timeout_ms = late_watch_timeout_ms }, .watch, &.{}, &o, &e);
    th.join();
    try testing.expectEqual(Exit.ok, code);
    try testing.expect(std.mem.indexOf(u8, o.buffered(), "2026-01-01T00:00:00.000Z link status=Connected\n") != null);
}

/// The limit of `files send` in the test below: far above its daemon's late reply, so a slow
/// machine passes, and it still ends a broken run.
const late_send_limit_ms: u64 = 20_000;

test "F1: files send waits its own limit for the reply (the daemon walks the paths first), not the reply timeout; it still gives up on a stuck daemon" {
    var sd: StuckDaemon = undefined;
    try sd.start();
    defer sd.stop();
    const Late = struct {
        fd: posix.fd_t,
        fn serve(self: *@This()) void {
            const c = ipc.test_util.acceptWait(self.fd) catch return;
            defer posix.close(c);
            var lr = ipc.LineReader{ .fd = c };
            _ = (lr.next() catch return) orelse return;
            std.Thread.sleep(3 * stuck_test_timeout_ms * std.time.ns_per_ms);
            ipc.writeAll(c, "{\"id\":1,\"ok\":true,\"result\":{\"files\":2,\"bytes\":5,\"skipped\":0},\"socket_protocol\":1}\n") catch return;
        }
    };
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try sd.tmp.dir.realpath(".", &pb);
    var srv = Late{ .fd = sd.fd };
    const th = try std.Thread.spawn(.{}, Late.serve, .{&srv});
    var ob: [1024]u8 = undefined;
    var eb: [1024]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    const g = Global{ .socket = sd.path(), .reply_timeout_ms = stuck_test_timeout_ms, .files_send_timeout_ms = late_send_limit_ms };
    const code = try run(testing.allocator, g, .files, &.{ "send", root }, &o, &e);
    th.join();
    try testing.expectEqualStrings("", e.buffered());
    try testing.expectEqual(Exit.ok, code);
    try testing.expectEqualStrings("offered 2 file(s), 5 bytes (0 skipped); paste them on the other PC\n", o.buffered());
    try expectGivesUp(.{ .socket = sd.path(), .reply_timeout_ms = late_send_limit_ms, .files_send_timeout_ms = stuck_test_timeout_ms }, .files, &.{ "send", root }, "");
}

test "V-5: config set reports a daemon that refuses the reload or answers garbage (a warning, exit 0, the file written); no daemon stays silent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{\"id\":1,\"ok\":false,\"error\":{\"code\":\"config\",\"message\":\"the config file has problems\"},\"socket_protocol\":1}\n", "warning: the config file was written, but the running daemon did not reload it (config: the config file has problems); it reads the file at its next start or reload\n" },
        .{ "not json\n", "warning: the config file was written, but the running daemon did not reload it (no valid reply); it reads the file at its next start or reload\n" },
        .{ "{\"id\":1,\"ok\":true,\"result\":{\"reloaded\":true},\"socket_protocol\":2}\n", "speaks control protocol 2" },
        .{ "{\"id\":1,\"ok\":true,\"result\":{\"reloaded\":true},\"socket_protocol\":1}\n", "" },
    };
    for (cases, 0..) |c, k| {
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        const sock = try std.fmt.bufPrint(&sb, "{s}/run{d}/control.sock", .{ root, k });
        var srv = OneShot{ .fd = try ipc.listen(sock), .reply = c[0] };
        defer posix.close(srv.fd);
        const th = try std.Thread.spawn(.{}, OneShot.serve, .{&srv});
        var ob: [512]u8 = undefined;
        var o = std.Io.Writer.fixed(&ob);
        var eb: [1024]u8 = undefined;
        var e = std.Io.Writer.fixed(&eb);
        const code = try run(testing.allocator, .{ .socket = sock, .config_path = cfg }, .config, &.{ "set", "KmKey", "R_ALT" }, &o, &e);
        th.join();
        errdefer std.debug.print("case {d}: {s}\n", .{ k, e.buffered() });
        try testing.expectEqual(Exit.ok, code);
        if (c[1].len > 0) {
            try testing.expect(std.mem.indexOf(u8, e.buffered(), c[1]) != null);
        } else try testing.expectEqualStrings("", e.buffered());
        var fb: [256]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, try tmp.dir.readFile("config.ini", &fb), "KmKey=6") != null);
        try tmp.dir.deleteFile("config.ini");
    }
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var ob: [512]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    try testing.expectEqual(Exit.ok, try run(testing.allocator, .{ .socket = try std.fmt.bufPrint(&sb, "{s}/none.sock", .{root}), .config_path = cfg }, .config, &.{ "set", "KmKey", "R_ALT" }, &o, &e));
    try testing.expectEqualStrings("", e.buffered());
}

test "a daemon that closes the connection without a reply, or answers garbage, is an error line (exit 1), not silence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    const cases = [_]struct { []const u8, keys.Command, []const u8 }{
        .{ "", .status, "error: the daemon closed the connection without a reply (its log may say why)\n" },
        .{ "", .watch, "error: the daemon closed the connection without a reply (its log may say why)\n" },
        .{ "not json\n", .status, "error: the daemon's reply is not valid (" },
        .{ "not json\n", .watch, "error: the daemon's reply is not valid (" },
    };
    for (cases, 0..) |c, k| {
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        const sock = try std.fmt.bufPrint(&sb, "{s}/run{d}/control.sock", .{ root, k });
        var srv = OneShot{ .fd = try ipc.listen(sock), .reply = c[0] };
        defer posix.close(srv.fd);
        const th = try std.Thread.spawn(.{}, OneShot.serve, .{&srv});
        var ob: [512]u8 = undefined;
        var o = std.Io.Writer.fixed(&ob);
        var eb: [1024]u8 = undefined;
        var e = std.Io.Writer.fixed(&eb);
        const code = try run(testing.allocator, .{ .socket = sock }, c[1], &.{}, &o, &e);
        th.join();
        errdefer std.debug.print("case {d}: {s}\n", .{ k, e.buffered() });
        try testing.expectEqual(Exit.failed, code);
        try testing.expect(std.mem.startsWith(u8, e.buffered(), c[2]));
    }
}
