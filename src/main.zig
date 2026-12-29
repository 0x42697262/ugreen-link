// SPDX-License-Identifier: GPL-3.0-or-later
//! ugreen-link command line: `daemon` (phase 2), the client commands that talk to it over the
//! control socket (`cli.zig`), and the phase-1 `debug` subcommands that open the bridge directly.

const std = @import("std");
const ugreen = @import("ugreen");
const protocol = ugreen.protocol;
const device = ugreen.device;
const transport = ugreen.transport;
const config = ugreen.config;
const linux = std.os.linux;
const cli = @import("cli.zig");
const ipc = ugreen.ipc;
const daemon_mod = ugreen.daemon;
const portal = ugreen.portal;
const limits = ugreen.limits;

const top_usage =
    \\usage: ugreen-link [--json] [--socket PATH] [--config PATH] [-q] <command> [ARGS]
    \\
    \\Commands:
    \\  daemon [--wait] [--trace FILE [--trace-payloads]] [--no-reattach] [--device auto]
    \\         [--log-level error|warn|info|debug]
    \\                           own the bridge and run the Data Link session (foreground);
    \\                           --log-level overrides LogLevel (default warn) for this run
    \\  status                   device, role, link state, last GetState, counters
    \\  switch [--require-link] [--wait SECONDS]
    \\                           "Invoke Port-Switching" (SwitchUFP 0x80)
    \\  hotkey [set KEY [--extended] [--require-link]]
    \\                           show / set the KM switching hotkey (L_CTRL ... R_ALT)
    \\  config [get KEY | set KEY VALUE | path]
    \\  arrangement left|right|top|down
    \\  mouse [status | enable | disable | hotkey [CHORD|none]]
    \\  clipboard [status | share on|off | send --text TEXT | send --stdin | recv]
    \\  files [status | send PATH... | paste [DIR] [--policy P] [--no-wait] | cancel | policy P | limit [MBps|off]]
    \\                           copy files between the PCs (P: ignore, overwrite, rename; limit: FileRateLimit)
    \\  watch [--events link,device,leds,config,switch,hotkey,mouse,cad,transfer]
    \\  stop                     stop the daemon (DpDisconnect if linked)
    \\  version
    \\  debug <command>          direct device access without a daemon (see `debug --help`)
    \\
;

const usage =
    \\usage: ugreen-link debug <command>
    \\
    \\Commands (each opens 05e3:0627 over usbfs, detaches usb-storage from interface 0,
    \\runs, then re-attaches usb-storage):
    \\  find                     locate the device in sysfs (no device I/O)
    \\  probe                    vendor INQUIRY + GetState; prints role H/S and raw bytes
    \\  state                    GetState (1 byte)
    \\  flush                    FlushCmdReq
    \\  switch [--arg 0x80|0x01] SwitchUFP (default 0x80 = "Invoke Port-Switching")
    \\  kmkey <KEY> [--extended] SwitchKmKey; KEY is one of the names from `debug keys`.
    \\                           Without opt-in only the 6 macOS menu keys are allowed;
    \\                           --extended (or [ugreen-link] AllowExtendedKmKeys=1 in
    \\                           ~/.config/ugreen-link/config.ini) allows all 27.
    \\  keys                     list KM hotkey names (no device I/O)
    \\  hid mouse <dx> <dy> [--buttons 0|1|2|4] [--wheel N]
    \\                           mouse report(s) through IssueHidCmd (type 2): they appear on
    \\                           the OTHER PC's bridge mouse. Moves over 127 are split.
    \\  hid key <usage> [--mod MASK]
    \\  hid key <usage> <usage>.. --multi-key   (2..6 keys held in one report: a hardware probe,
    \\                                          not app-evidenced, OBSERVED forwarded; docs/safety.md)
    \\                           keyboard press + release (HID usage from the app's KeyCodeTable,
    \\                           e.g. 0x04 = A; modifier bits 01 LCtrl 02 LShift 04 LAlt 08 LGUI ...)
    \\                           With a daemon running, `hid` goes through it instead of the device.
    \\
    \\Only commands the UGREEN app sends are allowed; everything else is refused.
    \\
;

/// Exit codes from docs/cli-spec.md.
const ExitCode = ugreen.exit.Code;

fn exitCodeFor(e: anyerror) ExitCode {
    return switch (e) {
        error.DeviceNotFound, error.DeviceLost => .no_device,
        error.PermissionDenied => .permission,
        error.InterfaceBusy, error.Busy => .busy,
        error.Timeout => .timeout,
        error.BadCdbLength, error.OpcodeNotAllowed, error.InquiryNotAllowed, error.BadChecksum,
        error.UnknownCommandType, error.CommandNotEnabled, error.ArgumentNotAllowed, error.TrailingBytesNotAllowed,
        error.LengthNotAllowed, error.TransferMismatch, error.PayloadNotAllowed, error.CbwNotAllowed, error.KmKeyNotEnabled,
        error.PacketNotAllowed, error.InquiryCheckFailed => .refused,
        else => .failed,
    };
}

pub fn main() !u8 {
    // Re-attach usb-storage on SEGV/BUS/ILL/FPE/TRAP/SYS/ABRT too (they bypass `panic`).
    installFaultHandlers();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const args = try std.process.argsAlloc(arena.allocator());

    var out_buf: [limits.stdout_buf_bytes]u8 = undefined;
    var out_w = std.fs.File.stdout().writer(&out_buf);
    const out = &out_w.interface;
    var err_buf: [limits.stderr_buf_bytes]u8 = undefined;
    var err_w = std.fs.File.stderr().writer(&err_buf);
    const err = &err_w.interface;
    defer out.flush() catch {};
    defer err.flush() catch {};

    // The environment, read once here and passed down (guidelines 4.3; env.zig).
    return runAll(args[1..], out, err, .{ .vars = ugreen.env.Env.fromProcess() }) catch |e| switch (e) {
        error.WriteFailed => return @intFromEnum(ExitCode.failed),
    };
}

/// Global options, then the command (cli-spec.md section 2).
fn runAll(args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer, env: Env) error{WriteFailed}!u8 {
    var g = cli.Global{ .env = env.vars };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--json")) {
            g.json = true;
        } else if (std.mem.eql(u8, a, "-q") or std.mem.eql(u8, a, "--quiet")) {
            g.quiet = true;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--verbose")) {
            g.verbose +|= 1;
        } else if (std.mem.eql(u8, a, "--socket") and i + 1 < args.len) {
            g.socket = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--config") and i + 1 < args.len) {
            g.config_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--version")) {
            try out.print("ugreen-link {s}\n", .{daemon_mod.version});
            return ExitCode.ok.int();
        } else break;
    }
    // Without --config: the default path, resolved once (null when neither XDG_CONFIG_HOME nor
    // HOME is set: the defaults, and `config` asks for --config).
    var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (g.config_path == null) g.config_path = ugreen.paths.configFile(env.vars, &cfg_buf);
    const rest = args[i..];
    if (rest.len == 0 or isHelp(rest[0])) {
        try (if (rest.len == 0) err else out).writeAll(top_usage);
        return if (rest.len == 0) ExitCode.usage.int() else ExitCode.ok.int();
    }
    const cmd = rest[0];
    if (std.mem.eql(u8, cmd, "debug")) {
        var e = env;
        e.config_path = g.config_path;
        e.socket = g.socket;
        return @intFromEnum(try run(rest, out, err, e));
    }
    if (std.mem.eql(u8, cmd, "daemon")) return cmdDaemon(g, rest[1..], err);
    if (cli.isClientCommand(cmd)) {
        // --json and -q are also accepted after the command.
        var sub: [limits.max_command_args][]const u8 = undefined;
        var n: usize = 0;
        for (rest[1..]) |a| {
            if (std.mem.eql(u8, a, "--json")) {
                g.json = true;
            } else if (std.mem.eql(u8, a, "-q") or std.mem.eql(u8, a, "--quiet")) {
                g.quiet = true;
            } else if (n < sub.len) {
                sub[n] = a;
                n += 1;
            }
        }
        return cli.run(std.heap.page_allocator, g, cmd, sub[0..n], out, err) catch |e| switch (e) {
            error.WriteFailed => error.WriteFailed,
            else => blk: {
                try err.print("error: {s}\n", .{@errorName(e)});
                break :blk @intFromEnum(ExitCode.failed);
            },
        };
    }
    try err.print("unknown command '{s}'\n\n", .{cmd});
    try err.writeAll(top_usage);
    return @intFromEnum(ExitCode.usage);
}

/// `ugreen-link daemon` (cli-spec.md 3.1).
fn cmdDaemon(g: cli.Global, args: []const []const u8, err: *std.Io.Writer) error{WriteFailed}!u8 {
    var provider = daemon_mod.UsbProvider{};
    return runDaemon(daemon_mod.UsbProvider, &provider, g, args, err);
}

/// The daemon's command-line options (cli-spec.md 3.1); null after a usage error was written.
fn daemonOptions(g: cli.Global, args: []const []const u8, err: *std.Io.Writer) error{WriteFailed}!?daemon_mod.Options {
    var opts = daemon_mod.Options{ .socket_path = "", .config_path = g.config_path, .json_log = g.json, .quiet = g.quiet, .env = g.env };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--foreground")) {
            // The default (and only) mode.
        } else if (std.mem.eql(u8, a, "--wait")) {
            opts.wait = true;
        } else if (std.mem.eql(u8, a, "--no-reattach")) {
            opts.reattach = false;
        } else if (std.mem.eql(u8, a, "--json")) {
            opts.json_log = true;
        } else if (std.mem.eql(u8, a, "--trace-payloads")) {
            opts.trace_payloads = true;
        } else if (std.mem.eql(u8, a, "--trace") and i + 1 < args.len) {
            opts.trace_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--log-level")) {
            const v = if (i + 1 < args.len) args[i + 1] else "";
            opts.log_level = ugreen.logging.Level.parse(v) orelse {
                try err.print("daemon: --log-level takes error, warn, info or debug, got '{s}'\n", .{v});
                return null;
            };
            i += 1;
        } else if (std.mem.eql(u8, a, "--device") and i + 1 < args.len) {
            if (!std.mem.eql(u8, args[i + 1], "auto")) {
                try err.writeAll("daemon: --device takes only 'auto' in this version (one bridge per PC, found by 05e3:0627)\n");
                return null;
            }
            i += 1;
        } else {
            try err.print("daemon: unexpected argument '{s}'\n", .{a});
            return null;
        }
    }
    if (opts.trace_payloads and opts.trace_path == null) {
        try err.writeAll("daemon: --trace-payloads needs --trace FILE (it only changes what the trace file contains)\n");
        return null;
    }
    return opts;
}

/// The daemon command on any device provider (tests run it on the bridge simulator).
fn runDaemon(comptime P: type, provider: *P, g: cli.Global, args: []const []const u8, err: *std.Io.Writer) error{WriteFailed}!u8 {
    var opts = (try daemonOptions(g, args, err)) orelse return @intFromEnum(ExitCode.usage);
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    opts.socket_path = ipc.socketPath(&sbuf, g.socket, g.env) catch {
        try err.writeAll("daemon: socket path too long\n");
        return @intFromEnum(ExitCode.usage);
    };
    var cbuf: [config.max_file_bytes + 1]u8 = undefined;
    const parsed = config.loadFrom(g.config_path, &cbuf);
    // Fail fast (guidelines 4.3, user decision D-2): every problem, then no start.
    if (!parsed.ok()) {
        try parsed.report(err, "daemon: " ++ config.problem_prefix);
        try err.writeAll("daemon: not started; fix the config file (`ugreen-link config path`), or set the values with `ugreen-link config set`\n");
        return @intFromEnum(ExitCode.config);
    }
    try parsed.reportWarnings(err, "daemon: " ++ config.warning_prefix);

    // Interface 0 stays detached for the daemon's whole life: every blockable signal stays
    // blocked (safety.md); TERM/INT/HUP/QUIT arrive through a signalfd for a clean stop.
    const old_mask = blockSignals();
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);
    var stop_set = linux.sigemptyset();
    for ([_]u6{ linux.SIG.TERM, linux.SIG.INT, linux.SIG.HUP, linux.SIG.QUIT }) |s| linux.sigaddset(&stop_set, s);
    const sfd = std.posix.signalfd(-1, &stop_set, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK) catch {
        try err.writeAll("daemon: signalfd failed\n");
        return @intFromEnum(ExitCode.failed);
    };
    defer std.posix.close(sfd);

    // Mouse crossing: the InputCapture portal backend. It connects only when crossing is
    // enabled (MouseCrossing=1 or `ugreen-link mouse enable`).
    var tok_buf: [std.fs.max_path_bytes]u8 = undefined;
    var pbk = portal.PortalBackend.init(std.heap.page_allocator, .{ .token_path = ugreen.paths.restoreToken(g.env, &tok_buf), .env = g.env });
    defer pbk.deinit();
    // KDE hover guard (`HoverGuard=1`): between the capture and the portal, it maps a locked
    // overlay while the cursor is on the other PC and drops it before every Release.
    var hguard = ugreen.hoverguard.HoverGuard.init(std.heap.page_allocator, .{});
    defer hguard.deinit();
    var gbk = ugreen.hoverguard.GuardedBackend{ .inner = pbk.backend(), .guard = &hguard };
    opts.mouse_backend = gbk.backend();
    opts.hover_guard = &gbk;
    // Clipboard sharing through the Wayland compositor (ClipboardBackend auto / wayland).
    opts.clipboard_wayland = true;
    if (@hasField(P, "reattach")) provider.reattach = opts.reattach;
    const D = daemon_mod.Daemon(P);
    const d = D.create(std.heap.page_allocator, provider, opts, parsed.config) catch {
        try err.writeAll("daemon: out of memory\n");
        return @intFromEnum(ExitCode.failed);
    };
    defer d.destroy();
    d.signal_fd = sfd;
    d.log_out = err;
    d.listen() catch |e| {
        switch (e) {
            error.AlreadyRunning => try err.print("daemon: another daemon is running ({s})\n", .{opts.socket_path}),
            error.DirectoryInsecure => try err.print("daemon: the directory of {s} must be yours, mode 0700 and not a symlink (an existing directory is never chmod-ed; use a new one)\n", .{opts.socket_path}),
            error.NotASocket => try err.print("daemon: {s} exists and is not a socket; not touching it\n", .{opts.socket_path}),
            else => try err.print("daemon: cannot listen on {s} ({s})\n", .{ opts.socket_path, @errorName(e) }),
        }
        return @intFromEnum(if (e == error.AlreadyRunning) ExitCode.busy else ExitCode.failed);
    };
    var tracer: daemon_mod.Tracer = undefined;
    if (opts.trace_path) |tp| {
        const f = daemon_mod.openTraceFile(tp) catch |e| {
            try err.print("daemon: cannot create the trace file {s} ({s})\n", .{ tp, @errorName(e) });
            d.shutdown();
            return @intFromEnum(ExitCode.failed);
        };
        tracer = .{ .file = f, .clock = d.clock, .payloads = opts.trace_payloads };
        tracer.init();
        d.tracer = &tracer;
    }
    defer if (opts.trace_path != null) tracer.file.close();
    d.openUevents();
    d.log(.info, "ugreen-link {s} daemon: socket {s}{s}{s}", .{ daemon_mod.version, opts.socket_path, if (opts.trace_path != null) ", trace " else "", opts.trace_path orelse "" });
    d.openFirst() catch |e| {
        try reportError(err, e, null);
        d.shutdown();
        return @intFromEnum(exitCodeFor(e));
    };
    d.run();
    return ExitCode.ok.int();
}

fn run(args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer, env: Env) error{WriteFailed}!ExitCode {
    if (args.len == 0 or isHelp(args[0])) {
        try (if (args.len == 0) err else out).writeAll(usage);
        return if (args.len == 0) .usage else .ok;
    }
    if (!std.mem.eql(u8, args[0], "debug") or args.len < 2) {
        try err.writeAll(usage);
        return .usage;
    }
    const sub = args[1];
    const rest = args[2..];

    const cfg = env.loadConfig(err) orelse return .config;
    if (std.mem.eql(u8, sub, "keys")) return cmdKeys(out, cfg, hasFlag(rest, "--extended"));
    if (std.mem.eql(u8, sub, "find")) return cmdFind(out, err);

    // Parse everything before touching the device.
    var action: Action = undefined;
    if (std.mem.eql(u8, sub, "probe")) {
        action = .probe;
    } else if (std.mem.eql(u8, sub, "state")) {
        action = .state;
    } else if (std.mem.eql(u8, sub, "flush")) {
        action = .flush;
    } else if (std.mem.eql(u8, sub, "switch")) {
        var arg: protocol.SwitchUfpArg = .invoke;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--arg") and i + 1 < rest.len) {
                i += 1;
                const v = std.fmt.parseInt(u8, rest[i], 0) catch 0;
                arg = protocol.SwitchUfpArg.fromByte(v) orelse {
                    try err.print("switch: --arg must be 0x80 or 0x01 (the only values the app sends), got '{s}'\n", .{rest[i]});
                    return .usage;
                };
            } else {
                try err.print("switch: unexpected argument '{s}'\n", .{rest[i]});
                return .usage;
            }
        }
        action = .{ .switch_ufp = arg };
    } else if (std.mem.eql(u8, sub, "kmkey")) {
        var name: ?[]const u8 = null;
        var flag = false;
        for (rest) |a| {
            if (std.mem.eql(u8, a, "--extended")) {
                flag = true;
            } else if (name == null and !std.mem.startsWith(u8, a, "-")) {
                name = a;
            } else {
                try err.print("kmkey: unexpected argument '{s}'\n", .{a});
                return .usage;
            }
        }
        const key_name = name orelse {
            try err.writeAll("kmkey: expected one key name, see `ugreen-link debug keys`\n");
            return .usage;
        };
        const key = protocol.KmKey.parse(key_name) orelse {
            try err.print("kmkey: unknown key '{s}', see `ugreen-link debug keys`\n", .{key_name});
            return .usage;
        };
        const policy = protocol.Policy{ .extended_km_keys = flag or cfg.allow_extended_km_keys };
        if (!key.isUiChoice() and !policy.extended_km_keys) {
            try err.print("kmkey: {s} is an extended key (firmware table, not in the macOS menu). " ++
                "Pass --extended or set [ugreen-link] AllowExtendedKmKeys=1 in the config file.\n", .{@tagName(key)});
            return .refused;
        }
        action = .{ .kmkey = .{ .key = key, .policy = policy } };
    } else if (std.mem.eql(u8, sub, "hid")) {
        const req = parseHid(rest, err) catch |e| return switch (e) {
            error.WriteFailed => error.WriteFailed,
            error.Usage => .usage,
        };
        var rb: [protocol.max_request_reports]protocol.HidReport = undefined;
        _ = req.reports(&rb) catch |e| {
            switch (e) {
                error.UsageNotAllowed => try err.writeAll("hid: that usage is not in the app's KeyCodeTable; the allowlist refuses it\n"),
                error.ButtonsNotAllowed => try err.writeAll("hid: --buttons must be 0, 1, 2 or 4 (the app sends one button value at a time)\n"),
                error.TooManyReports => try err.writeAll("hid: move too large (at most 31 steps of 127)\n"),
            }
            return if (e == error.UsageNotAllowed) .refused else .usage;
        };
        if (try hidViaDaemon(req, out, err, env)) |code| return code;
        action = .{ .hid = req };
    } else {
        try err.print("unknown debug command '{s}'\n\n", .{sub});
        try err.writeAll(usage);
        return .usage;
    }
    return withDevice(action, out, err, env);
}

fn isHelp(a: []const u8) bool {
    return std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "help");
}

const Action = union(enum) {
    probe,
    state,
    flush,
    switch_ufp: protocol.SwitchUfpArg,
    kmkey: struct { key: protocol.KmKey, policy: protocol.Policy },
    hid: protocol.HidRequest,
};

fn parseInt(comptime T: type, s: []const u8) ?T {
    return std.fmt.parseInt(T, s, 0) catch null;
}

/// `debug hid mouse <dx> <dy> [--buttons N] [--wheel N]` / `debug hid key <usage> [--mod MASK]` /
/// `debug hid key <usage> <usage>.. --multi-key` (up to 6, held together in one report).
fn parseHid(args: []const []const u8, err: *std.Io.Writer) error{ WriteFailed, Usage }!protocol.HidRequest {
    const bad = "usage: ugreen-link debug hid mouse <dx> <dy> [--buttons 0|1|2|4] [--wheel N] | hid key <usage> [--mod MASK] | hid key <usage> <usage>.. --multi-key (up to 6)\n";
    if (args.len == 0) {
        try err.writeAll(bad);
        return error.Usage;
    }
    var pos: [protocol.key_slots][]const u8 = undefined;
    var multi = false;
    var npos: usize = 0;
    var buttons: u8 = 0;
    var wheel: i8 = 0;
    var mods: u8 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--multi-key")) {
            multi = true;
            continue;
        }
        const flag = std.mem.eql(u8, a, "--buttons") or std.mem.eql(u8, a, "--wheel") or std.mem.eql(u8, a, "--mod");
        if (flag) {
            if (i + 1 >= args.len) break;
            i += 1;
            const v = args[i];
            if (a[2] == 'b') buttons = parseInt(u8, v) orelse break;
            if (a[2] == 'w') wheel = parseInt(i8, v) orelse break;
            if (a[2] == 'm') mods = parseInt(u8, v) orelse break;
            if (a[2] == 'w' and wheel < -protocol.max_request_wheel) break;
        } else if (npos < pos.len and (a.len == 0 or a[0] != '-' or (a.len > 1 and std.ascii.isDigit(a[1])))) {
            pos[npos] = a;
            npos += 1;
        } else break;
    } else {
        if (std.mem.eql(u8, args[0], "mouse") and npos == 2 and mods == 0 and !multi) {
            const dx = parseInt(i32, pos[0]);
            const dy = parseInt(i32, pos[1]);
            if (dx != null and dy != null and @abs(dx.?) <= protocol.max_request_move and @abs(dy.?) <= protocol.max_request_move)
                return .{ .mouse = .{ .dx = dx.?, .dy = dy.?, .buttons = buttons, .wheel = wheel } };
        }
        if (std.mem.eql(u8, args[0], "key") and npos == 1 and buttons == 0 and wheel == 0 and !multi) {
            if (parseInt(u8, pos[0])) |u| return .{ .key = .{ .usage = u, .modifiers = mods } };
        }
        // Several keys only with the explicit flag (a hardware probe; the gate needs it too).
        if (std.mem.eql(u8, args[0], "key") and npos >= 2 and multi and buttons == 0 and wheel == 0) multi: {
            var r: protocol.HidRequest = .{ .key = .{ .usage = parseInt(u8, pos[0]) orelse break :multi, .modifiers = mods } };
            for (pos[1..npos], 0..) |p, j| r.key.more[j] = parseInt(u8, p) orelse break :multi;
            r.key.n_more = @intCast(npos - 1);
            return r;
        }
    }
    try err.writeAll(bad);
    return error.Usage;
}

/// With a daemon running, send the request over its socket (it owns the device). Returns null
/// when no daemon answers (the caller opens the device itself).
/// `1,2,3` for the JSON array of extra usages.
const Usages = struct {
    u: []const u8,
    pub fn format(self: Usages, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.u, 0..) |x, i| try w.print("{s}{d}", .{ if (i == 0) "" else ",", x });
    }
};

/// The longest wait for the daemon's reply to `debug hid` (its reports wait for grants).
const hid_reply_timeout_ms: u32 = 15_000;

fn hidViaDaemon(req: protocol.HidRequest, out: *std.Io.Writer, err: *std.Io.Writer, env: Env) error{WriteFailed}!?ExitCode {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = ipc.socketPath(&pb, env.socket, env.vars) catch return null;
    const fd = ipc.connect(path) catch |e| switch (e) {
        error.NoDaemon => return null,
        else => {
            // Never fall back to the device when something else answers on our socket path.
            try err.print("error: cannot use the daemon socket {s} ({s})\n", .{ path, @errorName(e) });
            return .failed;
        },
    };
    defer std.posix.close(fd);
    var rb: [limits.hid_request_bytes]u8 = undefined;
    const line = switch (req) {
        .mouse => |m| std.fmt.bufPrint(&rb, "{{\"id\":1,\"cmd\":\"hid\",\"args\":{{\"kind\":\"mouse\",\"dx\":{d},\"dy\":{d},\"buttons\":{d},\"wheel\":{d}}}}}\n", .{ m.dx, m.dy, m.buttons, m.wheel }),
        .key => |k| if (k.n_more == 0)
            std.fmt.bufPrint(&rb, "{{\"id\":1,\"cmd\":\"hid\",\"args\":{{\"kind\":\"key\",\"usage\":{d},\"mod\":{d}}}}}\n", .{ k.usage, k.modifiers })
        else
            std.fmt.bufPrint(&rb, "{{\"id\":1,\"cmd\":\"hid\",\"args\":{{\"kind\":\"key\",\"usage\":{d},\"mod\":{d},\"more\":[{f}]}}}}\n", .{ k.usage, k.modifiers, Usages{ .u = k.more[0..k.n_more] } }),
    } catch unreachable;
    ipc.writeAll(fd, line) catch {
        try err.writeAll("error: cannot talk to the daemon\n");
        return .failed;
    };
    const tv = std.posix.timeval{ .sec = @intCast(env.hid_reply_timeout_ms / std.time.ms_per_s), .usec = @intCast((env.hid_reply_timeout_ms % std.time.ms_per_s) * std.time.us_per_ms) };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {
        try err.writeAll("error: cannot set a timeout on the daemon socket\n");
        return .failed;
    };
    var lr = ipc.LineReader{ .fd = fd };
    const got = lr.next() catch |e| {
        if (e == error.WouldBlock) {
            try err.print("error: no reply from the daemon within {d} ms\n", .{env.hid_reply_timeout_ms});
        } else try err.print("error: no reply from the daemon ({s})\n", .{@errorName(e)});
        return .failed;
    };
    const reply = got orelse {
        try err.writeAll("error: no reply from the daemon\n");
        return .failed;
    };
    // Every reply carries the control protocol (cli-spec section 1), checked as the CLI does.
    var r = cli.parseReply(std.heap.page_allocator, reply) catch {
        try err.print("error: unreadable reply from the daemon: {s}\n", .{reply});
        return .failed;
    };
    cli.checkProtocol(&r, err) catch |e| return switch (e) {
        error.WriteFailed => error.WriteFailed,
        else => .failed,
    };
    defer r.deinit();
    if (r.ok) {
        try out.print("hid via the daemon: {s}\n", .{reply});
        return .ok;
    }
    try err.print("error: {s}\n", .{reply});
    return switch (r.errCode()) {
        .no_device => .no_device,
        .busy => .busy,
        .refused => .refused,
        .usage => .usage,
        else => .failed,
    };
}

fn cmdKeys(out: *std.Io.Writer, cfg: config.Config, flag: bool) error{WriteFailed}!ExitCode {
    const extended = flag or cfg.allow_extended_km_keys;
    try out.print("Extended KM keys: {s}\n", .{if (cfg.allow_extended_km_keys)
        "allowed ([ugreen-link] AllowExtendedKmKeys=1 in the config file)"
    else if (flag)
        "allowed (--extended)"
    else
        "not allowed (only the 6 macOS menu keys; opt in with --extended or AllowExtendedKmKeys=1)"});
    try out.writeAll("KM hotkey names (GlSetKmKey index, payload [modifier, 0, keycode, 0 x 8]):\n");
    inline for (@typeInfo(protocol.KmKey).@"enum".fields) |f| {
        const k: protocol.KmKey = @enumFromInt(f.value);
        const c = k.code();
        const status = if (k.isUiChoice()) "allowed   macOS menu" else if (extended) "allowed   extended" else "needs opt-in";
        try out.print("  {s:<10} index {d:>2}  modifier 0x{x:0>2} keycode 0x{x:0>2}  {s}{s}\n", .{
            f.name,  f.value, c.modifier, c.keycode,
            status, if (k == protocol.KmKey.default) " (app default)" else "",
        });
    }
    return .ok;
}

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, flag)) return true;
    return false;
}

fn cmdFind(out: *std.Io.Writer, err: *std.Io.Writer) error{WriteFailed}!ExitCode {
    const loc = device.find(device.vendor_id, device.product_id) catch |e| {
        try reportError(err, e, null);
        return exitCodeFor(e);
    };
    var pbuf: [device.Location.dev_path_bytes]u8 = undefined;
    const path = loc.devPath(&pbuf) catch unreachable;
    try out.print("device: {s} bus {d:0>3} dev {d:0>3} -> {s}\n", .{ loc.name(), loc.busnum, loc.devnum, path });
    try printAccess(out, nodeAccess(path));
    return .ok;
}

fn printAccess(out: *std.Io.Writer, a: NodeAccess) error{WriteFailed}!void {
    try out.print("access: {s}\n", .{if (a.writable) "read/write (ok)" else "no write access (install the udev rule, see docs/udev.md)"});
    if (accessHint(a)) |h| try out.print("hint: {s}\n", .{h});
}

/// What `debug find` knows about the usbfs node's permissions.
const NodeAccess = struct {
    writable: bool,
    mode: u32 = 0,
    gid: u32 = 0,
    /// Name of the owning group, if found in /etc/group.
    group_name: ?[]const u8 = null,
    /// The process has the owning group (primary or supplementary).
    in_group: bool = false,
    /// The node has a POSIX ACL (uaccess grants one).
    has_acl: bool = false,
    name_buf: [limits.group_name_bytes]u8 = undefined,
};

fn nodeAccess(path: [:0]const u8) NodeAccess {
    var a = NodeAccess{ .writable = linux.E.init(linux.access(path, std.posix.W_OK)) == .SUCCESS };
    var st: linux.Stat = undefined;
    if (linux.E.init(linux.stat(path, &st)) != .SUCCESS) return a;
    a.mode = st.mode;
    a.gid = st.gid;
    var groups: [limits.max_groups]linux.gid_t = undefined;
    const rc = linux.getgroups(groups.len, &groups[0]);
    if (linux.E.init(rc) == .SUCCESS) {
        for (groups[0..rc]) |g| if (g == st.gid) {
            a.in_group = true;
        };
    }
    if (linux.getegid() == st.gid) a.in_group = true;
    var xbuf: [1]u8 = undefined;
    a.has_acl = linux.E.init(linux.getxattr(path, "system.posix_acl_access", &xbuf, 0)) == .SUCCESS;
    var gbuf: [limits.group_file_max_bytes]u8 = undefined;
    if (std.fs.cwd().readFile("/etc/group", &gbuf)) |text| {
        if (groupName(text, st.gid)) |n| {
            const len = @min(n.len, a.name_buf.len);
            @memcpy(a.name_buf[0..len], n[0..len]);
            a.group_name = a.name_buf[0..len];
        }
    } else |_| {}
    return a;
}

/// Group name for `gid` from /etc/group text ("name:x:gid:members").
fn groupName(etc_group: []const u8, gid: u32) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, etc_group, '\n');
    while (lines.next()) |line| {
        var it = std.mem.splitScalar(u8, line, ':');
        const name = it.next() orelse continue;
        _ = it.next() orelse continue;
        const g = std.fmt.parseInt(u32, it.next() orelse continue, 10) catch continue;
        if (g == gid) return name;
    }
    return null;
}

fn accessHint(a: NodeAccess) ?[]const u8 {
    if (a.writable) return null;
    const ours = if (a.group_name) |n| std.mem.eql(u8, n, "ugreen-link") else false;
    if (ours and !a.in_group and !a.has_acl)
        return "the node is group ugreen-link but you are not in that group and have no ACL, so the " ++
            "uaccess tag did not apply. On NixOS, services.udev.extraRules runs after uaccess " ++
            "(99-local.rules): install the rule with services.udev.packages instead, or add yourself " ++
            "to the ugreen-link group and log in again (docs/udev.md)";
    if (ours and a.in_group)
        return "you are in group ugreen-link but the node is not group-writable; check the rule's MODE";
    if (!ours)
        return "the ugreen-link udev rule has not been applied to this node (install it, then replug " ++
            "or run udevadm trigger; docs/udev.md)";
    return null;
}

test "debug find hint: NixOS extraRules case (group-owned, not a member, no ACL)" {
    var a = NodeAccess{ .writable = false, .mode = 0o20660, .gid = 977, .in_group = false, .has_acl = false };
    a.group_name = "ugreen-link";
    const h = accessHint(a).?;
    try std.testing.expect(std.mem.indexOf(u8, h, "services.udev.packages") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "not in that group") != null);
    // With an ACL or group membership that hint does not apply.
    a.has_acl = true;
    try std.testing.expect(accessHint(a) == null);
    a.has_acl = false;
    a.in_group = true;
    try std.testing.expect(std.mem.indexOf(u8, accessHint(a).?, "not in that group") == null);
    // Writable: no hint at all.
    try std.testing.expect(accessHint(.{ .writable = true }) == null);
    // root-owned node: rule not applied.
    var r = NodeAccess{ .writable = false, .mode = 0o20664, .gid = 0 };
    r.group_name = "root";
    try std.testing.expect(std.mem.indexOf(u8, accessHint(r).?, "has not been applied") != null);
}

test "daemon options: --trace FILE --trace-payloads, the other flags, usage errors" {
    var eb: [512]u8 = undefined;
    var ew = std.Io.Writer.fixed(&eb);
    const o = (try daemonOptions(.{}, &.{ "--trace", "/x/t.log", "--trace-payloads", "--wait", "--no-reattach" }, &ew)).?;
    try std.testing.expectEqualStrings("/x/t.log", o.trace_path.?);
    try std.testing.expect(o.trace_payloads and o.wait and !o.reattach);
    const d = (try daemonOptions(.{}, &.{"--trace"}, &ew));
    try std.testing.expect(d == null); // --trace without FILE
    try std.testing.expect(!(try daemonOptions(.{}, &.{}, &ew)).?.trace_payloads);
    try std.testing.expect((try daemonOptions(.{}, &.{ "--device", "1:2" }, &ew)) == null);
    // HR-7: --trace-payloads alone would change nothing: a usage error (exit 2).
    ew.end = 0;
    try std.testing.expect((try daemonOptions(.{}, &.{ "--wait", "--trace-payloads" }, &ew)) == null);
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "--trace-payloads needs --trace FILE") != null);
    var ob: [256]u8 = undefined;
    var ow = std.Io.Writer.fixed(&ob);
    ew.end = 0;
    try std.testing.expectEqual(@as(u8, 2), try runAll(&.{ "daemon", "--trace-payloads" }, &ow, &ew, .{ .config = .{} }));
}

test "daemon options: --log-level LEVEL overrides LogLevel; a bad or missing value is a usage error (exit 2)" {
    var eb: [512]u8 = undefined;
    var ew = std.Io.Writer.fixed(&eb);
    try std.testing.expect((try daemonOptions(.{}, &.{"--wait"}, &ew)).?.log_level == null);
    try std.testing.expectEqual(ugreen.logging.Level.debug, (try daemonOptions(.{}, &.{ "--log-level", "DEBUG", "--wait" }, &ew)).?.log_level.?);
    try std.testing.expectEqual(ugreen.logging.Level.err, (try daemonOptions(.{}, &.{ "--log-level", "error" }, &ew)).?.log_level.?);
    try std.testing.expectEqualStrings("", ew.buffered());
    try std.testing.expect((try daemonOptions(.{}, &.{ "--log-level", "loud" }, &ew)) == null);
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "daemon: --log-level takes error, warn, info or debug, got 'loud'") != null);
    ew.end = 0;
    try std.testing.expect((try daemonOptions(.{}, &.{"--log-level"}, &ew)) == null);
    var ob: [256]u8 = undefined;
    var ow = std.Io.Writer.fixed(&ob);
    ew.end = 0;
    try std.testing.expectEqual(@as(u8, 2), try runAll(&.{ "daemon", "--log-level", "loud" }, &ow, &ew, .{ .config = .{} }));
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "--log-level takes") != null);
}

test "groupName parses /etc/group" {
    const text = "root:x:0:\nwheel:x:1:alice\nugreen-link:x:977:\n";
    try std.testing.expectEqualStrings("ugreen-link", groupName(text, 977).?);
    try std.testing.expectEqualStrings("root", groupName(text, 0).?);
    try std.testing.expect(groupName(text, 5) == null);
}

/// Block every signal that can be blocked while interface 0 is detached from usb-storage, so
/// no signal (Ctrl-C, Ctrl-\, Ctrl-Z, SIGTERM, SIGHUP...) can end or stop the process with the
/// driver unbound. Pending signals are delivered after cleanup. The fault signals in
/// `fault_signals` stay unblocked: a blocked synchronous SEGV/BUS/ILL/FPE is force-delivered
/// with the default action (no handler runs). Unblocked, they reach `faultHandler`, which
/// re-attaches the driver first (see `installFaultHandlers`).
pub fn blockSignals() linux.sigset_t {
    var set = linux.sigfillset();
    for (fault_signals) |s| linux.sigdelset(&set, s);
    var old: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, &old);
    // The mask is inherited across fork and exec: if our parent started us with fault signals
    // blocked, a real fault would be force-delivered with SIG_DFL and skip the re-attach.
    // Unblock them for the detached window (the caller's SETMASK restores the original mask).
    // ABRT is left as inherited: `panic` re-attaches before it aborts.
    var faults = linux.sigemptyset();
    for (unblocked_while_detached) |s| linux.sigaddset(&faults, s);
    _ = linux.sigprocmask(linux.SIG.UNBLOCK, &faults, null);
    return old;
}

/// Fault signals `blockSignals` actively unblocks (all of `fault_signals` except ABRT).
pub const unblocked_while_detached = [_]u6{ linux.SIG.SEGV, linux.SIG.BUS, linux.SIG.ILL, linux.SIG.FPE, linux.SIG.TRAP, linux.SIG.SYS };

/// Signals that end the process abnormally without passing through `panic`: the synchronous
/// faults (Zig's own segfault handler dumps and aborts, it never calls `panic`), plus TRAP, SYS
/// and ABRT (also when sent by another process with kill).
pub const fault_signals = [_]u6{ linux.SIG.SEGV, linux.SIG.BUS, linux.SIG.ILL, linux.SIG.FPE, linux.SIG.TRAP, linux.SIG.SYS, linux.SIG.ABRT };

/// The handlers that were installed before ours (Zig's segfault handler for SEGV/BUS/ILL/FPE
/// in safe builds, SIG_DFL otherwise), chained after the re-attach.
var previous_fault_actions: [fault_signals.len]linux.Sigaction = undefined;

/// Signals that are ignored when inherited as SIG_IGN: we do not install over that (a `kill`
/// must stay a no-op). SEGV/BUS/ILL/FPE are always installed: their kernel-generated (fault)
/// form cannot be ignored anyway.
const keep_inherited_ign = [_]u6{ linux.SIG.TRAP, linux.SIG.SYS, linux.SIG.ABRT };

/// Install `faultHandler` for every signal in `fault_signals` (SA_SIGINFO | SA_RESETHAND, all
/// other signals blocked while it runs), except TRAP/SYS/ABRT when they were inherited as
/// SIG_IGN. Call once at startup, after Zig installed its own handlers.
fn faultAction() linux.Sigaction {
    return .{
        .handler = .{ .sigaction = faultHandler },
        .mask = linux.sigfillset(),
        .flags = linux.SA.SIGINFO | linux.SA.RESETHAND,
    };
}

pub fn installFaultHandlers() void {
    var act = faultAction();
    for (fault_signals, 0..) |s, i| {
        _ = linux.sigaction(s, null, &previous_fault_actions[i]);
        if (isIgnored(previous_fault_actions[i]) and std.mem.indexOfScalar(u6, &keep_inherited_ign, s) != null) continue;
        _ = linux.sigaction(s, &act, null);
    }
    _ = &act;
}

fn isIgnored(a: linux.Sigaction) bool {
    return @intFromPtr(a.handler.handler) == @intFromPtr(linux.SIG.IGN);
}

/// Async-signal-safe: `transport.panicReattach` uses only ioctl/open/close. Then hand the signal
/// to the previous handler (Zig's dump, which aborts) or, with SA_RESETHAND having restored
/// SIG_DFL, re-raise it so the default action (core dump / termination) happens.
/// A signal the process ignored before (previous SIG_IGN) that was sent by kill/tkill/sigqueue
/// (si_code <= 0) is ignored again: no re-attach, the command keeps running, handler re-armed.
fn faultHandler(sig: i32, info: *const linux.siginfo_t, ctx: ?*anyopaque) callconv(.c) void {
    const idx = for (fault_signals, 0..) |s, i| {
        if (s == sig) break i;
    } else null;
    if (idx) |i| {
        const prev = previous_fault_actions[i];
        if (isIgnored(prev) and info.code <= 0) {
            // Re-arm our handler (SA_RESETHAND removed it): `previous_fault_actions` stays IGN,
            // so later kills are ignored again and a later real fault still re-attaches.
            var act = faultAction();
            _ = linux.sigaction(@intCast(sig), &act, null);
            return;
        }
    }
    transport.panicReattach();
    if (idx) |i| {
        const prev = previous_fault_actions[i];
        const raw = @intFromPtr(prev.handler.handler);
        if (raw == @intFromPtr(linux.SIG.IGN)) {
            // Kernel-generated fault: restore IGN; the faulting instruction runs again and the
            // kernel force-delivers the fault with the default action.
            _ = linux.sigaction(@intCast(sig), &prev, null);
            return;
        }
        if (raw != @intFromPtr(linux.SIG.DFL)) {
            if (prev.flags & linux.SA.SIGINFO != 0) {
                prev.handler.sigaction.?(sig, info, ctx);
            } else prev.handler.handler.?(sig);
            return;
        }
    }
    // Disposition is SIG_DFL again (SA_RESETHAND). The signal is blocked while we run, so it is
    // delivered with the default action as soon as this handler returns.
    _ = linux.tkill(linux.gettid(), sig);
}

/// Re-attach usb-storage before the default panic output and abort.
pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    transport.panicReattach();
    std.debug.defaultPanic(msg, first_trace_addr);
}

/// How `debug` commands get a device (tests inject a scripted one), and the process environment.
pub const Env = struct {
    /// The environment variables, read once in `main` (tests: a literal; unset = all unset).
    vars: ugreen.env.Env = .{},
    ctx: ?*anyopaque = null,
    open: *const fn (ctx: ?*anyopaque) transport.OpenError!transport.Device = openReal,
    /// Config override (tests); null = read ~/.config/ugreen-link/config.ini.
    config: ?config.Config = null,
    /// `--config PATH`.
    config_path: ?[]const u8 = null,
    /// `--socket PATH` (for `debug hid`, which goes through a running daemon).
    socket: ?[]const u8 = null,
    /// The longest wait for the daemon's reply to `debug hid`.
    hid_reply_timeout_ms: u32 = hid_reply_timeout_ms,

    /// The config, or null after its problems were written (fail fast, as the daemon).
    fn loadConfig(self: Env, err: *std.Io.Writer) ?config.Config {
        if (self.config) |c| return c;
        var buf: [config.max_file_bytes + 1]u8 = undefined;
        const p = config.loadFrom(self.config_path, &buf);
        p.reportWarnings(err, config.warning_prefix) catch {};
        if (!p.ok()) {
            p.report(err, config.problem_prefix) catch {};
            return null;
        }
        return p.config;
    }

    fn openReal(_: ?*anyopaque) transport.OpenError!transport.Device {
        return transport.Device.open();
    }
};

fn closeDevice(dev: *transport.Device, err: *std.Io.Writer) void {
    dev.close() catch |e| {
        err.print("warning: could not re-attach {s} to interface 0: {s}\n", .{ dev.detachedDriver() orelse "usb-storage", @errorName(e) }) catch {};
        err.flush() catch {};
    };
}

fn withDevice(action: Action, out: *std.Io.Writer, err: *std.Io.Writer, env: Env) error{WriteFailed}!ExitCode {
    const old_mask = blockSignals();
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);

    var dev = env.open(env.ctx) catch |e| {
        try reportError(err, e, null);
        return exitCodeFor(e);
    };
    // Close on every path out of this scope, including output errors (closed stdout, full disk).
    defer closeDevice(&dev, err);

    var pbuf: [device.Location.dev_path_bytes]u8 = undefined;
    const path = dev.location.devPath(&pbuf) catch unreachable;
    try out.print("device: {s} ({s}), interface 0 bulk-in 0x{x:0>2} bulk-out 0x{x:0>2}, detached driver: {s}\n", .{
        dev.location.name(), path, dev.endpoints.bulk_in, dev.endpoints.bulk_out, dev.detachedDriver() orelse "none",
    });
    try out.flush();

    perform(&dev, action, out) catch |e| switch (e) {
        error.WriteFailed => return error.WriteFailed,
        else => |te| {
            try reportError(err, te, path);
            return exitCodeFor(te);
        },
    };
    return .ok;
}

fn printCdb(out: *std.Io.Writer, cmd: protocol.Command) error{WriteFailed}!void {
    const req = protocol.encode(cmd) catch unreachable;
    try out.print("  CDB {x}", .{req.cdb()});
    if (req.fixedOut()) |d| try out.print("  data-out {x}", .{d});
    try out.writeAll("\n");
}

fn perform(dev: *transport.Device, action: Action, out: *std.Io.Writer) (transport.Error || error{ WriteFailed, InquiryCheckFailed })!void {
    const t = &dev.transport;
    switch (action) {
        .probe => {
            const inq = try t.inquiry();
            try out.print("inquiry: {d} bytes, CSW passed, residue {d}\n", .{ inq.len, inq.residue });
            try printCdb(out, .vendor_inquiry);
            try hexdump(out, inq.data());
            const info = inq.info();
            if (info.gene_offset) |o| {
                try out.print("  \"GENE\" at 0x{x:0>2}\n", .{o});
            } else try out.writeAll("  \"GENE\" not found (the app would reject this device)\n");
            if (info.role) |r| {
                const what = switch (r) {
                    .master => "H (Master: this host owns the KM)",
                    .slave => "S (Slave: the other host owns the KM)",
                    _ => "unknown",
                };
                try out.print("  role (byte 0x2e): 0x{x:0>2} {s}\n", .{ r.letter(), what });
            } else try out.writeAll("  role: not present (short INQUIRY data)\n");
            if (info.version) |v| try out.print("  byte 0x2f: 0x{x:0>2}{s}\n", .{ v, if (v == 2) " (ok)" else " (app expects 0x02: MisMatch)" });
            try printState(out, try t.getState());
            try printCdb(out, .get_state);
        },
        .state => {
            try printState(out, try t.getState());
            try printCdb(out, .get_state);
        },
        .flush => {
            try t.flushCmdReq();
            try out.writeAll("FlushCmdReq: ok (CSW passed)\n");
            try printCdb(out, .flush_cmd_req);
        },
        .switch_ufp => |arg| {
            try t.switchUfp(arg);
            try out.print("SwitchUFP 0x{x:0>2}: ok (CSW passed)\n", .{@intFromEnum(arg)});
            try printCdb(out, .{ .switch_ufp = arg });
            try out.writeAll("  If the KM moved, the bridge re-enumerates with a new address.\n");
        },
        .kmkey => |k| {
            const key = k.key;
            t.policy = k.policy;
            try t.setKmKey(key);
            try out.print("SwitchKmKey {s} (index {d}): ok (CSW passed)\n", .{ @tagName(key), key.index() });
            try printCdb(out, .{ .switch_km_key = key });
        },
        .hid => |req| {
            // Like the daemon (F1): only a bridge that passes the app's INQUIRY check
            // (`checkFwContent` @0xa299) gets anything after the INQUIRY.
            const inq = try t.inquiry();
            const info = inq.info();
            if (!(info.matchesApp() and info.gene_offset.? == 0x28)) return error.InquiryCheckFailed;
            var rb: [protocol.max_request_reports]protocol.HidReport = undefined;
            const reports = req.reports(&rb) catch unreachable; // checked before the open
            // `--multi-key`: this batch may hold several keys (descriptor-evidenced only).
            if (req == .key and req.key.n_more > 0) t.policy.key_rollover = protocol.key_slots;
            var held = protocol.HidHeld{};
            for (reports, 0..) |r, i| {
                if (i > 0) std.Thread.sleep(ugreen.session.hid_gap_ms * std.time.ns_per_ms);
                t.sendHidReport(r) catch |e| {
                    // A press must always be followed by its release: count the failed report
                    // as possibly delivered, release what may be held, then report the error.
                    if (!ugreen.session.isRefusal(e)) {
                        var maybe = held;
                        maybe.noteSent(r);
                        held.key = held.key or maybe.key;
                        held.button = held.button or maybe.button;
                    }
                    try releaseHeld(t, held, out, e);
                    return e;
                };
                held.noteSent(r);
                try out.print("IssueHidCmd report {x}: ok (CSW passed)\n", .{&r});
                try printCdb(out, .{ .hid_report = r });
            }
            try out.writeAll("  The report appears on the OTHER PC's bridge HID interface (if the firmware forwards it).\n");
        },
    }
}

/// Best effort after a failed `debug hid` report: send the releases for what may be held,
/// each tried twice (the transport has run BOT recovery after the error).
fn releaseHeld(t: anytype, held: protocol.HidHeld, out: *std.Io.Writer, cause: anyerror) error{WriteFailed}!void {
    var rb: [2]protocol.HidReport = undefined;
    const gone = cause == error.DeviceLost or cause == error.Poisoned;
    for (held.releases(&rb)) |r| {
        var ok = false;
        for (0..2) |_| {
            if (gone) break;
            std.Thread.sleep(ugreen.session.hid_gap_ms * std.time.ns_per_ms);
            t.sendHidReport(r) catch |e| switch (e) {
                error.DeviceLost, error.Poisoned => break,
                else => continue,
            };
            ok = true;
            break;
        }
        try out.print("IssueHidCmd release {x}: {s}\n", .{ &r, if (ok) "sent after the error" else "FAILED (a key or button may stay held on the other PC)" });
        if (!ok) try out.print("  to release it: ugreen-link debug hid {s}\n", .{if (r[0] == protocol.hid_report_id_keyboard) "key 0" else "mouse 0 0"});
    }
}

fn printState(out: *std.Io.Writer, s: protocol.State) error{WriteFailed}!void {
    try out.print("state: 0x{x:0>2} (CSW passed; grant-send {d}, peer-data {d}, keyboard LEDs 0b{b:0>3})\n", .{
        s.raw, @intFromBool(s.grantSend()), @intFromBool(s.peerData()), s.leds(),
    });
}

fn hexdump(out: *std.Io.Writer, data: []const u8) error{WriteFailed}!void {
    var i: usize = 0;
    while (i < data.len) : (i += 16) {
        const line = data[i..@min(i + 16, data.len)];
        try out.print("  {x:0>4}: ", .{i});
        for (line) |b| try out.print("{x:0>2} ", .{b});
        for (line.len..16) |_| try out.writeAll("   ");
        try out.writeAll(" |");
        for (line) |b| try out.writeByte(if (std.ascii.isPrint(b)) b else '.');
        try out.writeAll("|\n");
    }
}

fn reportError(err: *std.Io.Writer, e: anyerror, path: ?[]const u8) error{WriteFailed}!void {
    const msg: []const u8 = switch (e) {
        error.DeviceNotFound => "05e3:0627 (UGREEN host bridge) not found in /sys/bus/usb/devices",
        error.MultipleDevices => "more than one 05e3:0627 device found; unplug the extra one",
        error.PermissionDenied => "permission denied on the usbfs node: install packaging/udev/70-ugreen-link.rules and replug (see docs/udev.md)",
        error.DeviceLost => "the device disappeared (it re-enumerates with a new address after every switch); run the command again",
        error.InterfaceBusy => "interface 0 is claimed by another process (another ugreen-link?)",
        error.Timeout => "the device did not answer in time (Bulk-Only reset done)",
        error.CommandFailed => "the device reported command failure (CSW status 1)",
        error.PhaseError => "Bulk-Only phase error (reset recovery done)",
        error.InvalidCsw => "invalid or missing status wrapper (reset recovery done)",
        error.ShortData => "the device answered without the expected data bytes (no reset needed)",
        error.CommandNotEnabled, error.CbwNotAllowed => "refused by the command allowlist",
        error.InquiryCheckFailed => "this 05e3:0627 failed the INQUIRY check (\"GENE\" at 0x28, byte 0x2f == 2): no HID report is sent to it",
        error.KmKeyNotEnabled => "extended KM key refused: pass --extended or set [ugreen-link] AllowExtendedKmKeys=1",
        error.NoStorageInterface, error.NotBulkOnly, error.MissingBulkEndpoints, error.WrongDevice, error.MalformedDescriptors => "unexpected USB descriptors: is this really the CM691 host bridge?",
        else => "",
    };
    if (msg.len > 0) {
        try err.print("error: {s} ({s})", .{ msg, @errorName(e) });
    } else {
        try err.print("error: {s}", .{@errorName(e)});
    }
    if (path) |p| try err.print(" [{s}]", .{p});
    try err.writeAll("\n");
}

test "argument parsing never touches the device for bad input" {
    var buf: [64 * 1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var ebuf: [64 * 1024]u8 = undefined;
    var ew = std.Io.Writer.fixed(&ebuf);
    const cases = [_][]const []const u8{
        &.{},
        &.{"bogus"},
        &.{ "debug", "switch", "--arg", "0x02" },
        &.{ "debug", "switch", "--arg", "0x00" },
        &.{ "debug", "switch", "--port", "1" },
        &.{ "debug", "kmkey", "SHIFT" },
        &.{ "debug", "kmkey", "8" },
        &.{ "debug", "kmkey" },
        &.{ "debug", "reset" },
    };
    for (cases) |c| try std.testing.expectEqual(ExitCode.usage, try run(c, &w, &ew, .{ .config = .{} }));
    try std.testing.expectEqual(ExitCode.ok, try run(&.{ "debug", "keys" }, &w, &ew, .{ .config = .{} }));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "L_SHIFT") != null);
}

test "exit codes follow docs/cli-spec.md" {
    const t = std.testing;
    try t.expectEqual(ExitCode.no_device, exitCodeFor(error.DeviceNotFound));
    try t.expectEqual(ExitCode.no_device, exitCodeFor(error.DeviceLost));
    try t.expectEqual(ExitCode.permission, exitCodeFor(error.PermissionDenied));
    try t.expectEqual(ExitCode.busy, exitCodeFor(error.InterfaceBusy));
    try t.expectEqual(ExitCode.timeout, exitCodeFor(error.Timeout));
    try t.expectEqual(ExitCode.refused, exitCodeFor(error.ArgumentNotAllowed));
    try t.expectEqual(ExitCode.failed, exitCodeFor(error.CommandFailed));
}

const FakeEnv = struct {
    f: ugreen.usbfs.FakeSys,
    s: ugreen.usbfs.Sys = undefined,
    csw: [13]u8 = undefined,
    replies: [2]ugreen.usbfs.FakeSys.UrbReply = undefined,
    replies3: [3]ugreen.usbfs.FakeSys.UrbReply = undefined,

    /// Kernel side for one FlushCmdReq: CBW accepted, CSW passed with tag 1.
    fn initFlush(self: *FakeEnv) void {
        self.f = .{};
        self.csw = ugreen.bot.encodeCsw(.{ .tag = 1, .residue = 0, .status = .passed });
        self.replies = .{ .{}, .{ .data = &self.csw } };
        self.f.replies = &self.replies;
    }

    /// Kernel side for one SwitchKmKey: CBW, 11-byte payload, CSW passed with tag 1.
    fn initKmKey(self: *FakeEnv) void {
        self.f = .{};
        self.csw = ugreen.bot.encodeCsw(.{ .tag = 1, .residue = 0, .status = .passed });
        self.replies = .{ .{}, .{} };
        self.replies3 = .{ .{}, .{}, .{ .data = &self.csw } };
        self.f.replies = &self.replies3;
    }

    fn open(ctx: ?*anyopaque) transport.OpenError!transport.Device {
        const self: *FakeEnv = @ptrCast(@alignCast(ctx.?));
        return transport.attachFake(&self.f, &self.s);
    }

    fn env(self: *FakeEnv) Env {
        return .{ .ctx = self, .open = open, .config = .{} };
    }
};

fn nthSubmit(f: *const ugreen.usbfs.FakeSys, n: usize) ugreen.usbfs.FakeSys.Event {
    var i: usize = 0;
    for (f.events[0..f.n]) |e| if (e.kind == .submit) {
        if (i == n) return e;
        i += 1;
    };
    @panic("no such URB submit");
}

fn expectReattached(f: *const ugreen.usbfs.FakeSys) !void {
    const K = ugreen.usbfs.FakeSys.Kind;
    var buf: [64]K = undefined;
    const k = f.kinds(&buf);
    try std.testing.expect(k.len >= 3);
    try std.testing.expectEqualSlices(K, &.{ .release, .connect, .close }, k[k.len - 3 ..]);
    try std.testing.expectEqualStrings("usb-storage", f.driver.?);
}

test "debug flush on a scripted device: detach, command, re-attach" {
    var fe: FakeEnv = undefined;
    fe.initFlush();
    var obuf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&obuf);
    var ebuf: [1024]u8 = undefined;
    var ew = std.Io.Writer.fixed(&ebuf);
    try std.testing.expectEqual(ExitCode.ok, try run(&.{ "debug", "flush" }, &w, &ew, fe.env()));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "FlushCmdReq: ok") != null);
    try std.testing.expectEqualSlices(u8, &.{ 0xF2, 0x08, 0x06 }, fe.f.events[3].data[15..18]);
    try expectReattached(&fe.f);
}

test "stdout failure still re-attaches usb-storage" {
    var fe: FakeEnv = undefined;
    fe.initFlush();
    var w = std.Io.Writer.failing;
    var ebuf: [1024]u8 = undefined;
    var ew = std.Io.Writer.fixed(&ebuf);
    try std.testing.expectError(error.WriteFailed, run(&.{ "debug", "flush" }, &w, &ew, fe.env()));
    try expectReattached(&fe.f);
}

test "every blockable signal is blocked while interface 0 is detached, and restored after" {
    var fe: FakeEnv = undefined;
    fe.initFlush();
    var obuf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&obuf);
    var ebuf: [1024]u8 = undefined;
    var ew = std.Io.Writer.fixed(&ebuf);
    _ = try run(&.{ "debug", "flush" }, &w, &ew, fe.env());
    const K = ugreen.usbfs.FakeSys.Kind;
    var saw_disconnect = false;
    for (fe.f.events[0..fe.f.n]) |e| if (e.kind == K.disconnect) {
        saw_disconnect = true;
        for ([_]u6{ linux.SIG.INT, linux.SIG.QUIT, linux.SIG.TSTP, linux.SIG.TERM, linux.SIG.HUP, linux.SIG.USR1, linux.SIG.PIPE, linux.SIG.TTIN, linux.SIG.ALRM }) |s|
            try std.testing.expect(linux.sigismember(&e.blocked, s));
        // Fault signals stay deliverable so a crash still reaches the panic handler.
        try std.testing.expect(!linux.sigismember(&e.blocked, linux.SIG.SEGV));
    };
    try std.testing.expect(saw_disconnect);
    var now: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, null, &now);
    try std.testing.expect(!linux.sigismember(&now, linux.SIG.INT));
    try std.testing.expect(!linux.sigismember(&now, linux.SIG.QUIT));
}

test "a panic handler that re-attaches usb-storage is installed" {
    try std.testing.expect(@hasDecl(@This(), "panic"));
    try std.testing.expect(@This().panic.call == panicHandler);
}

test "panic handler calls panicReattach before the default panic (static check: a panic cannot run in-process)" {
    const src = @embedFile("main.zig");
    const start = std.mem.indexOf(u8, src, "fn panicHandler(").?;
    const body = src[start..][0..std.mem.indexOf(u8, src[start..], "\n}\n").?];
    const reattach_at = std.mem.indexOf(u8, body, "transport.panicReattach();") orelse return error.TestUnexpectedResult;
    const default_at = std.mem.indexOf(u8, body, "std.debug.defaultPanic(") orelse return error.TestUnexpectedResult;
    try std.testing.expect(reattach_at < default_at);
}

test "every allowlist and gate rejection maps to exit code 9 (refused)" {
    inline for (@typeInfo(ugreen.gate.Error).error_set.?) |e| {
        const err = @field(anyerror, e.name);
        std.testing.expectEqual(ExitCode.refused, exitCodeFor(err)) catch |x| {
            std.debug.print("{s} does not map to refused\n", .{e.name});
            return x;
        };
    }
}

test "a short GetState is not reported as a reset" {
    var ebuf: [256]u8 = undefined;
    var ew = std.Io.Writer.fixed(&ebuf);
    try reportError(&ew, error.ShortData, null);
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "reset recovery") == null);
    try std.testing.expectEqual(ExitCode.failed, exitCodeFor(error.ShortData));
}

test "debug kmkey: UI keys by default; extended keys only with --extended or the config key" {
    var obuf: [2048]u8 = undefined;
    var ebuf: [1024]u8 = undefined;
    // Default: F1 refused before the device is opened (the open would fail the test).
    {
        var w = std.Io.Writer.fixed(&obuf);
        var ew = std.Io.Writer.fixed(&ebuf);
        const no_device = Env{ .open = struct {
            fn f(_: ?*anyopaque) transport.OpenError!transport.Device {
                @panic("the device must not be opened for a refused key");
            }
        }.f, .config = .{} };
        try std.testing.expectEqual(ExitCode.refused, try run(&.{ "debug", "kmkey", "F1" }, &w, &ew, no_device));
        try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "--extended") != null);
    }
    // --extended: sent, payload 00 00 3a.
    inline for (.{ false, true }) |via_config| {
        var fe: FakeEnv = undefined;
        fe.initKmKey();
        var env = fe.env();
        var args: []const []const u8 = &.{ "debug", "kmkey", "F1", "--extended" };
        if (via_config) {
            env.config = .{ .allow_extended_km_keys = true };
            args = &.{ "debug", "kmkey", "F1" };
        }
        var w = std.Io.Writer.fixed(&obuf);
        var ew = std.Io.Writer.fixed(&ebuf);
        try std.testing.expectEqual(ExitCode.ok, try run(args, &w, &ew, env));
        // events: getdriver, disconnect, claim, submit CBW, submit payload, ...
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0x3A }, nthSubmit(&fe.f, 1).data[0..3]);
        try expectReattached(&fe.f);
    }
    // UI key without opt-in: sent.
    {
        var fe: FakeEnv = undefined;
        fe.initKmKey();
        var w = std.Io.Writer.fixed(&obuf);
        var ew = std.Io.Writer.fixed(&ebuf);
        try std.testing.expectEqual(ExitCode.ok, try run(&.{ "debug", "kmkey", "R_ALT" }, &w, &ew, fe.env()));
        try std.testing.expectEqual(@as(u8, 0x40), nthSubmit(&fe.f, 1).data[0]);
    }
}

test "debug keys shows the opt-in state" {
    var obuf: [4096]u8 = undefined;
    var ebuf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&obuf);
    var ew = std.Io.Writer.fixed(&ebuf);
    _ = try run(&.{ "debug", "keys" }, &w, &ew, .{ .config = .{} });
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "Extended KM keys: not allowed") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "F1         index 11  modifier 0x00 keycode 0x3a  needs opt-in") != null);
    var w2 = std.Io.Writer.fixed(&obuf);
    _ = try run(&.{ "debug", "keys" }, &w2, &ew, .{ .config = .{ .allow_extended_km_keys = true } });
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "F1         index 11  modifier 0x00 keycode 0x3a  allowed   extended") != null);
}

test "debug find prints the hint line" {
    var a = NodeAccess{ .writable = false, .mode = 0o20660, .gid = 977 };
    a.group_name = "ugreen-link";
    var obuf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&obuf);
    try printAccess(&w, a);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "access: no write access") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "hint: the node is group ugreen-link") != null);
    var w2 = std.Io.Writer.fixed(&obuf);
    try printAccess(&w2, .{ .writable = true });
    try std.testing.expectEqualStrings("access: read/write (ok)\n", w2.buffered());
}

/// Test Sys: FakeSys, plus a byte written to a pipe on every CONNECT (visible across fork).
const PipeSys = struct {
    fake: ugreen.usbfs.FakeSys = .{},
    inner: ugreen.usbfs.Sys = undefined,
    pipe_fd: i32,

    fn ioctl(ctx: ?*anyopaque, fd: std.posix.fd_t, req: u32, arg: usize) usize {
        const self: *PipeSys = @ptrCast(@alignCast(ctx.?));
        if (req == ugreen.usbfs.IOCTL_) {
            const r: *const ugreen.usbfs.IoctlReq = @ptrFromInt(arg);
            if (@as(u32, @bitCast(r.ioctl_code)) == ugreen.usbfs.CONNECT and r.ifno == 0) _ = linux.write(self.pipe_fd, "C", 1);
        }
        return self.inner.ioctl(self.inner.ctx, fd, req, arg);
    }
    fn poll(ctx: ?*anyopaque, fd: std.posix.fd_t, t: i32) i16 {
        const self: *PipeSys = @ptrCast(@alignCast(ctx.?));
        return self.inner.poll(self.inner.ctx, fd, t);
    }
    fn open(ctx: ?*anyopaque, p: [*:0]const u8) usize {
        const self: *PipeSys = @ptrCast(@alignCast(ctx.?));
        return self.inner.open(self.inner.ctx, p);
    }
    fn close(ctx: ?*anyopaque, fd: std.posix.fd_t) void {
        const self: *PipeSys = @ptrCast(@alignCast(ctx.?));
        self.inner.close(self.inner.ctx, fd);
    }
    fn sys(self: *PipeSys) ugreen.usbfs.Sys {
        self.inner = self.fake.sys();
        return .{ .ctx = self, .ioctl = ioctl, .poll = poll, .open = open, .close = close };
    }
};

/// Exit statuses of the test child processes (beside the `ExitCode` a command returns).
const ChildExit = enum(u8) {
    /// The scripted device could not be attached.
    attach_failed = 10,
    /// Zig's own fault handler is not installed: the `.keep` case would prove nothing.
    no_zig_handler = 12,
    /// The bridge simulator could not be allocated.
    no_memory = 20,
    /// The command under test returned an error.
    run_error = 30,
    /// The command under test did not print the expected text.
    wrong_text = 31,
    /// The process survived the signal.
    survived = 33,
    /// The previous handler ran (chained).
    chained = 42,
    /// The previous handler got another signal than the one sent.
    wrong_signal = 43,

    fn exit(self: ChildExit) noreturn {
        linux.exit_group(@intFromEnum(self));
    }
};

var chain_pipe_fd: i32 = -1;
fn fakePreviousHandler(_: i32) callconv(.c) void {
    _ = linux.write(chain_pipe_fd, "P", 1);
    ChildExit.chained.exit();
}

fn fakePreviousSiginfo(sig: i32, info: *const linux.siginfo_t, ctx: ?*anyopaque) callconv(.c) void {
    // Proves the 3-argument SA_SIGINFO form was called with the real siginfo and context.
    const b = [_]u8{ 'P', @intCast(info.signo), if (ctx != null) 'X' else '-' };
    if (info.signo != sig) ChildExit.wrong_signal.exit();
    _ = linux.write(chain_pipe_fd, &b, b.len);
    ChildExit.chained.exit();
}

/// What the previous disposition of the signal is when `installFaultHandlers` runs.
/// `keep`: whatever is installed (Zig's real segfault handler for SEGV in a test binary).
const PrevKind = enum { dfl, plain, siginfo, ign, keep };
/// How the signal arrives: `tkill` (si_code SI_TKILL < 0), `kill` (SI_USER = 0), or a real fault
/// (write to address 8, si_code > 0).
const Trigger = enum { tkill, kill, fault, illegal };

/// Child process: attach a scripted device (CONNECT writes `C` to the pipe), set the previous
/// disposition, install the fault handlers, deliver `sig`. If the process survives, it writes
/// `R` and exits `ChildExit.survived`. Never returns.
fn faultChild(sig: u6, pipe_w: i32, prev_kind: PrevKind, trigger: Trigger) noreturn {
    _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0); // no core files
    _ = linux.syscall1(.alarm, 5); // a looping handler must fail the test, not hang it
    var ps = PipeSys{ .pipe_fd = pipe_w };
    const s = ps.sys();
    var dev = transport.attachWithSys(&s) catch ChildExit.attach_failed.exit();
    _ = &dev;
    chain_pipe_fd = pipe_w;
    // Note: SIG.DFL is the null handler, so `.keep` is a separate case, not a null.
    if (prev_kind != .keep) {
        const handler: ?linux.Sigaction.handler_fn = switch (prev_kind) {
            .dfl => linux.SIG.DFL,
            .plain => fakePreviousHandler,
            .siginfo => null,
            .ign => linux.SIG.IGN,
            .keep => unreachable,
        };
        var prev = linux.Sigaction{ .handler = .{ .handler = handler }, .mask = linux.sigemptyset(), .flags = 0 };
        if (prev_kind == .siginfo) {
            prev.handler = .{ .sigaction = fakePreviousSiginfo };
            prev.flags = linux.SA.SIGINFO;
        }
        _ = linux.sigaction(sig, &prev, null);
    } else {
        // Zig's own handler must be there, or this test proves nothing.
        var cur: linux.Sigaction = undefined;
        _ = linux.sigaction(sig, null, &cur);
        const raw = @intFromPtr(cur.handler.handler);
        if (raw == @intFromPtr(linux.SIG.DFL) or raw == @intFromPtr(linux.SIG.IGN) or cur.flags & linux.SA.SIGINFO == 0) ChildExit.no_zig_handler.exit();
        // Zig's dump goes to stderr: keep the test output clean.
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
        if (linux.E.init(devnull) == .SUCCESS) _ = linux.dup2(@intCast(devnull), 2);
    }
    installFaultHandlers();
    var set = linux.sigemptyset();
    linux.sigaddset(&set, sig);
    _ = linux.sigprocmask(linux.SIG.UNBLOCK, &set, null);
    switch (trigger) {
        .tkill => _ = linux.tkill(linux.gettid(), sig),
        .kill => _ = linux.kill(linux.getpid(), sig),
        .fault => {
            const p: *volatile u8 = @ptrFromInt(8);
            p.* = 1;
        },
        .illegal => asm volatile ("ud2"), // SIGILL, si_code ILL_ILLOPN > 0
    }
    _ = linux.write(pipe_w, "R", 1);
    ChildExit.survived.exit();
}

const ChildResult = struct { status: u32, pipe_buf: [8]u8, pipe_len: usize };

fn runFaultChild(sig: u6, prev_kind: PrevKind, trigger: Trigger) !ChildResult {
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe(&fds));
    const pid = linux.fork();
    if (pid == 0) {
        _ = linux.close(fds[0]);
        faultChild(sig, fds[1], prev_kind, trigger);
    }
    _ = linux.close(fds[1]);
    var r = ChildResult{ .status = 0, .pipe_buf = undefined, .pipe_len = 0 };
    _ = linux.waitpid(@intCast(pid), &r.status, 0);
    const n = linux.read(fds[0], &r.pipe_buf, r.pipe_buf.len);
    _ = linux.close(fds[0]);
    r.pipe_len = @min(n, r.pipe_buf.len);
    return r;
}

test "fault signals re-attach usb-storage, then chain to the previous handler or die by the signal" {
    for (fault_signals) |sig| for ([_]bool{ false, true }) |chain| {
        const r = try runFaultChild(sig, if (chain) .plain else .dfl, .tkill);
        const got = r.pipe_buf[0..r.pipe_len];
        errdefer std.debug.print("signal {d} chain={} status=0x{x} pipe='{s}'\n", .{ sig, chain, r.status, got });
        if (chain) {
            try std.testing.expect(linux.W.IFEXITED(r.status) and linux.W.EXITSTATUS(r.status) == @intFromEnum(ChildExit.chained));
            try std.testing.expectEqualStrings("CP", got); // re-attach first, then the old handler
        } else {
            try std.testing.expect(linux.W.IFSIGNALED(r.status) and linux.W.TERMSIG(r.status) == sig);
            try std.testing.expectEqualStrings("C", got);
        }
    };
}

test "a signal inherited as SIG_IGN and sent with kill stays ignored: no re-attach, command continues" {
    for (fault_signals) |sig| for ([_]Trigger{ .tkill, .kill }) |trigger| {
        const r = try runFaultChild(sig, .ign, trigger);
        const got = r.pipe_buf[0..r.pipe_len];
        errdefer std.debug.print("signal {d} status=0x{x} pipe='{s}'\n", .{ sig, r.status, got });
        try std.testing.expect(linux.W.IFEXITED(r.status) and linux.W.EXITSTATUS(r.status) == @intFromEnum(ChildExit.survived));
        try std.testing.expectEqualStrings("R", got);
    };
}

test "TRAP/SYS/ABRT inherited as SIG_IGN keep SIG_IGN (no handler installed over it)" {
    var saved: [fault_signals.len]linux.Sigaction = undefined;
    for (fault_signals, 0..) |s, i| _ = linux.sigaction(s, null, &saved[i]);
    defer for (fault_signals, 0..) |s, i| {
        _ = linux.sigaction(s, &saved[i], null);
    };
    var ign = linux.Sigaction{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    for (fault_signals) |s| _ = linux.sigaction(s, &ign, null);
    installFaultHandlers();
    for (fault_signals) |s| {
        var cur: linux.Sigaction = undefined;
        _ = linux.sigaction(s, null, &cur);
        const keep = s == linux.SIG.TRAP or s == linux.SIG.SYS or s == linux.SIG.ABRT;
        errdefer std.debug.print("signal {d}\n", .{s});
        if (keep) {
            try std.testing.expect(isIgnored(cur));
        } else {
            try std.testing.expect(cur.handler.sigaction == faultHandler);
        }
    }
}

test "a real fault with SIG_IGN as the previous disposition still re-attaches, then dies by SEGV" {
    const r = try runFaultChild(linux.SIG.SEGV, .ign, .fault);
    const got = r.pipe_buf[0..r.pipe_len];
    errdefer std.debug.print("status=0x{x} pipe='{s}'\n", .{ r.status, got });
    try std.testing.expect(linux.W.IFSIGNALED(r.status) and linux.W.TERMSIG(r.status) == linux.SIG.SEGV);
    try std.testing.expectEqualStrings("C", got);
}

test "fault handlers are installed for every listed signal with SA_RESETHAND" {
    try std.testing.expectEqualSlices(u6, &.{ linux.SIG.SEGV, linux.SIG.BUS, linux.SIG.ILL, linux.SIG.FPE, linux.SIG.TRAP, linux.SIG.SYS, linux.SIG.ABRT }, &fault_signals);
    var saved: [fault_signals.len]linux.Sigaction = undefined;
    for (fault_signals, 0..) |s, i| _ = linux.sigaction(s, null, &saved[i]);
    defer for (fault_signals, 0..) |s, i| {
        _ = linux.sigaction(s, &saved[i], null);
    };
    installFaultHandlers();
    for (fault_signals) |s| {
        var cur: linux.Sigaction = undefined;
        _ = linux.sigaction(s, null, &cur);
        try std.testing.expect(cur.handler.sigaction == faultHandler);
        try std.testing.expect(cur.flags & linux.SA.RESETHAND != 0);
        try std.testing.expect(cur.flags & linux.SA.SIGINFO != 0);
    }
    // main() installs them before anything else.
    const src = @embedFile("main.zig");
    const m = std.mem.indexOf(u8, src, "pub fn main() !u8 {").?;
    const first_stmt = std.mem.indexOf(u8, src[m..], "installFaultHandlers();").?;
    try std.testing.expect(first_stmt < std.mem.indexOf(u8, src[m..], "argsAlloc").?);
}

test "a real SIGILL with SIG_IGN as the previous disposition re-attaches, then dies by SIGILL itself" {
    const r = try runFaultChild(linux.SIG.ILL, .ign, .illegal);
    const got = r.pipe_buf[0..r.pipe_len];
    errdefer std.debug.print("status=0x{x} pipe='{s}'\n", .{ r.status, got });
    // Dying by SIGILL (not SIGSEGV) shows the handler restored IGN and returned, so the kernel
    // force-delivered the re-executed fault; it never jumped to the IGN "handler" address.
    try std.testing.expect(linux.W.IFSIGNALED(r.status) and linux.W.TERMSIG(r.status) == linux.SIG.ILL);
    try std.testing.expectEqualStrings("C", got);
}

test "SA_SIGINFO previous handler (the form Zig's handler uses) gets signo, info and context" {
    for (fault_signals) |sig| {
        const r = try runFaultChild(sig, .siginfo, .tkill);
        const got = r.pipe_buf[0..r.pipe_len];
        errdefer std.debug.print("signal {d} status=0x{x} pipe='{any}'\n", .{ sig, r.status, got });
        try std.testing.expect(linux.W.IFEXITED(r.status) and linux.W.EXITSTATUS(r.status) == @intFromEnum(ChildExit.chained));
        try std.testing.expectEqualSlices(u8, &.{ 'C', 'P', sig, 'X' }, got);
    }
}

test "real null-page write with Zig's real segfault handler: re-attach first, then Zig aborts" {
    const r = try runFaultChild(linux.SIG.SEGV, .keep, .fault);
    const got = r.pipe_buf[0..r.pipe_len];
    errdefer std.debug.print("status=0x{x} pipe='{s}'\n", .{ r.status, got });
    // Zig's handler dumps (to /dev/null here) and calls abort(); abort() runs inside our handler
    // with every signal masked, resets SIGABRT to SIG_DFL and unblocks it, so the process dies
    // by SIGABRT without our ABRT handler running again.
    try std.testing.expect(linux.W.IFSIGNALED(r.status) and linux.W.TERMSIG(r.status) == linux.SIG.ABRT);
    try std.testing.expectEqualStrings("C", got);
}

/// Child for the inherited-mask test: start with `sig` blocked (as a parent could leave it),
/// install the handlers, attach, enter the detached window via `blockSignals`, fault for real.
fn blockedFaultChild(sig: u6, pipe_w: i32) noreturn {
    _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    _ = linux.syscall1(.alarm, 5);
    var blocked = linux.sigemptyset();
    linux.sigaddset(&blocked, sig);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &blocked, null);
    var dfl = linux.Sigaction{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(sig, &dfl, null);
    installFaultHandlers();
    var ps = PipeSys{ .pipe_fd = pipe_w };
    const s = ps.sys();
    var dev = transport.attachWithSys(&s) catch ChildExit.attach_failed.exit();
    _ = &dev;
    _ = blockSignals();
    switch (sig) {
        linux.SIG.SEGV => {
            const p: *volatile u8 = @ptrFromInt(8);
            p.* = 1;
        },
        linux.SIG.ILL => asm volatile ("ud2"),
        else => _ = linux.tkill(linux.gettid(), sig),
    }
    _ = linux.write(pipe_w, "R", 1);
    ChildExit.survived.exit();
}

test "fault signals inherited as blocked are unblocked while detached: real fault re-attaches" {
    for (unblocked_while_detached) |sig| {
        var fds: [2]i32 = undefined;
        try std.testing.expectEqual(@as(usize, 0), linux.pipe(&fds));
        const pid = linux.fork();
        if (pid == 0) {
            _ = linux.close(fds[0]);
            blockedFaultChild(sig, fds[1]);
        }
        _ = linux.close(fds[1]);
        var status: u32 = 0;
        _ = linux.waitpid(@intCast(pid), &status, 0);
        var buf: [8]u8 = undefined;
        const n = linux.read(fds[0], &buf, buf.len);
        _ = linux.close(fds[0]);
        const got = buf[0..@min(n, buf.len)];
        errdefer std.debug.print("signal {d} status=0x{x} pipe='{s}'\n", .{ sig, status, got });
        try std.testing.expect(linux.W.IFSIGNALED(status) and linux.W.TERMSIG(status) == sig);
        try std.testing.expectEqualStrings("C", got);
    }
    try std.testing.expectEqualSlices(u6, &.{ linux.SIG.SEGV, linux.SIG.BUS, linux.SIG.ILL, linux.SIG.FPE, linux.SIG.TRAP, linux.SIG.SYS }, &unblocked_while_detached);
}

/// Child for the re-arm test: SIGSEGV inherited as SIG_IGN; two user-sent SEGVs (ignored), then a
/// real fault, which must still re-attach.
fn rearmChild(pipe_w: i32) noreturn {
    _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    _ = linux.syscall1(.alarm, 5);
    var ign = linux.Sigaction{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(linux.SIG.SEGV, &ign, null);
    installFaultHandlers();
    var ps = PipeSys{ .pipe_fd = pipe_w };
    const s = ps.sys();
    var dev = transport.attachWithSys(&s) catch ChildExit.attach_failed.exit();
    _ = &dev;
    _ = blockSignals();
    _ = linux.tkill(linux.gettid(), linux.SIG.SEGV);
    _ = linux.kill(linux.getpid(), linux.SIG.SEGV);
    _ = linux.write(pipe_w, "K", 1); // survived both kills
    const p: *volatile u8 = @ptrFromInt(8);
    p.* = 1;
    _ = linux.write(pipe_w, "R", 1);
    ChildExit.survived.exit();
}

test "after ignored kills our handler is re-armed: a later real fault still re-attaches" {
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe(&fds));
    const pid = linux.fork();
    if (pid == 0) {
        _ = linux.close(fds[0]);
        rearmChild(fds[1]);
    }
    _ = linux.close(fds[1]);
    var status: u32 = 0;
    _ = linux.waitpid(@intCast(pid), &status, 0);
    var buf: [8]u8 = undefined;
    const n = linux.read(fds[0], &buf, buf.len);
    _ = linux.close(fds[0]);
    const got = buf[0..@min(n, buf.len)];
    errdefer std.debug.print("status=0x{x} pipe='{s}'\n", .{ status, got });
    try std.testing.expect(linux.W.IFSIGNALED(status) and linux.W.TERMSIG(status) == linux.SIG.SEGV);
    try std.testing.expectEqualStrings("KC", got);
}

test {
    _ = cli;
}

test "runAll: the environment from main reaches the config path and the control socket" {
    var ob: [4096]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try std.testing.expectEqual(@as(u8, 0), try runAll(&.{ "config", "path" }, &o, &e, .{ .vars = .{ .xdg_config_home = "/x", .home = "/h" } }));
    try std.testing.expectEqualStrings("/x/ugreen-link/config.ini\n", o.buffered());
    o.end = 0;
    try std.testing.expectEqual(@as(u8, 0), try runAll(&.{ "config", "path" }, &o, &e, .{ .vars = .{ .home = "/h" } }));
    try std.testing.expectEqualStrings("/h/.config/ugreen-link/config.ini\n", o.buffered());
    o.end = 0;
    try std.testing.expectEqual(@as(u8, 0), try runAll(&.{ "--config", "/c.ini", "config", "path" }, &o, &e, .{ .vars = .{ .home = "/h" } }));
    try std.testing.expectEqualStrings("/c.ini\n", o.buffered());
    o.end = 0;
    // Neither variable: no default path.
    try std.testing.expectEqual(@as(u8, 1), try runAll(&.{ "config", "path" }, &o, &e, .{}));
    try std.testing.expect(std.mem.indexOf(u8, e.buffered(), "neither XDG_CONFIG_HOME nor HOME") != null);
    // UGREEN_LINK_SOCKET reaches the client: a path too long for a unix socket fails (1), where
    // the default path would only find no daemon (3).
    try std.testing.expectEqual(@as(u8, 1), try runAll(&.{ "status", "-q" }, &o, &e, .{ .vars = .{ .ugreen_link_socket = "/nonexistent/" ++ "s" ** 200 } }));
}

test "top-level dispatch: usage, --version, unknown command, daemon argument errors" {
    var ob: [4096]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try std.testing.expectEqual(@as(u8, 2), try runAll(&.{}, &o, &e, .{ .config = .{} }));
    try std.testing.expectEqual(@as(u8, 0), try runAll(&.{"--version"}, &o, &e, .{ .config = .{} }));
    try std.testing.expect(std.mem.indexOf(u8, o.buffered(), "ugreen-link 0.1.0") != null);
    try std.testing.expectEqual(@as(u8, 2), try runAll(&.{"frobnicate"}, &o, &e, .{ .config = .{} }));
    try std.testing.expectEqual(@as(u8, 2), try runAll(&.{ "daemon", "--device", "4:31" }, &o, &e, .{ .config = .{} }));
    try std.testing.expectEqual(@as(u8, 2), try runAll(&.{ "daemon", "--bogus" }, &o, &e, .{ .config = .{} }));
    // Global options before the command still reach `debug`.
    try std.testing.expectEqual(@as(u8, 0), try runAll(&.{ "--json", "debug", "keys" }, &o, &e, .{ .config = .{} }));
}

/// `runDaemon` on a simulated bridge in a forked child, for the tests that expect it to refuse to
/// start: a regression (a daemon that starts) fails the test after `bounded_daemon_ms` instead of
/// hanging it. The child's error output is copied to `err_out`.
const bounded_daemon_ms: i64 = 5000;

fn daemonBounded(g: cli.Global, args: []const []const u8, err_out: *std.Io.Writer) !u8 {
    return daemonBoundedOpt(g, args, err_out, false);
}

/// `daemonBounded`; with `term_when_up`, SIGTERM once the daemon listens (a start that must succeed).
fn daemonBoundedOpt(g: cli.Global, args: []const []const u8, err_out: *std.Io.Writer, term_when_up: bool) !u8 {
    const fds = try std.posix.pipe2(.{ .CLOEXEC = true });
    const fork_rc = linux.fork();
    if (linux.E.init(fork_rc) != .SUCCESS) {
        std.posix.close(fds[0]);
        std.posix.close(fds[1]);
        return error.ForkFailed;
    }
    const pid: linux.pid_t = @intCast(fork_rc);
    if (pid == 0) {
        std.posix.close(fds[0]);
        _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
        const bridge = std.heap.page_allocator.create(ugreen.bridge_sim.Bridge) catch ChildExit.no_memory.exit();
        bridge.* = .{};
        bridge.sides[0].present = false;
        var prov = daemon_mod.SimProvider{ .bridge = bridge, .side = 0 };
        var wb: [256]u8 = undefined;
        var fw = (std.fs.File{ .handle = fds[1] }).writer(&wb);
        const code = runDaemon(daemon_mod.SimProvider, &prov, g, args, &fw.interface) catch @intFromEnum(ChildExit.run_error);
        fw.interface.flush() catch {};
        linux.exit_group(code);
    }
    std.posix.close(fds[1]);
    defer std.posix.close(fds[0]);
    var reaped = false;
    errdefer if (!reaped) {
        _ = linux.kill(pid, linux.SIG.KILL);
        var st: u32 = 0;
        _ = linux.waitpid(pid, &st, 0);
    };
    const t0 = std.time.milliTimestamp();
    var buf: [1024]u8 = undefined;
    var termed = false;
    while (true) {
        const left = bounded_daemon_ms - (std.time.milliTimestamp() - t0);
        if (left <= 0) break;
        if (term_when_up and !termed) {
            if (ipc.connect(g.socket.?)) |fd| {
                std.posix.close(fd);
                _ = linux.kill(pid, linux.SIG.TERM);
                termed = true;
            } else |_| {}
        }
        var pfd = [1]std.posix.pollfd{.{ .fd = fds[0], .events = linux.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pfd, @intCast(@min(left, 20))) == 0) continue;
        const n = std.posix.read(fds[0], &buf) catch break;
        if (n == 0) break;
        err_out.writeAll(buf[0..n]) catch {};
    }
    var status: u32 = 0;
    while (true) {
        if (linux.waitpid(pid, &status, linux.W.NOHANG) == pid) break;
        if (std.time.milliTimestamp() - t0 >= bounded_daemon_ms) {
            _ = linux.kill(pid, linux.SIG.KILL);
            _ = linux.waitpid(pid, &status, 0);
            reaped = true;
            std.debug.print("the daemon was still running after {d} ms (it should have refused to start)\n", .{bounded_daemon_ms});
            return error.TestUnexpectedResult;
        }
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    reaped = true;
    if (!linux.W.IFEXITED(status)) return error.TestUnexpectedResult;
    return @intCast(linux.W.EXITSTATUS(status));
}

test "daemon command: a config file from a newer ugreen-link stops the start (exit 12) with the line and the fix" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "KmKey=1\n[ugreen-link]\nConfigVersion=9\n" });
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    const g = cli.Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/run/control.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}), .quiet = true };
    try std.testing.expectEqual(@as(u8, 12), try daemonBounded(g, &.{"--wait"}, &e));
    try std.testing.expect(std.mem.indexOf(u8, e.buffered(), "daemon: config problem: line 3: ConfigVersion=9: the file was written by a newer ugreen-link") != null);
}

test "fail fast (4.3, D-2): the daemon does not start with an invalid value; every problem is listed (exit 12); debug commands too" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "KmKey=1\n[ugreen-link]\nScrollStep=0\nFileRateLimit=fast\n" });
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var eb: [2048]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    const g = cli.Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/run/control.sock", .{root}), .config_path = cfg, .quiet = true };
    try std.testing.expectEqual(@as(u8, 12), try daemonBounded(g, &.{"--wait"}, &e));
    try std.testing.expect(std.mem.indexOf(u8, e.buffered(), "daemon: config problem: line 3: ScrollStep=0: allowed 1..1000") != null);
    try std.testing.expect(std.mem.indexOf(u8, e.buffered(), "daemon: config problem: line 4: FileRateLimit=fast: allowed off (0) or 10..10000") != null);
    try std.testing.expect(std.mem.indexOf(u8, e.buffered(), "daemon: not started") != null);
    // The socket was never created.
    try std.testing.expectError(error.FileNotFound, std.fs.cwd().statFile(g.socket.?));
    var ob: [1024]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    e.end = 0;
    try std.testing.expectEqual(@as(u8, 12), try runAll(&.{ "--config", cfg, "debug", "keys" }, &o, &e, .{}));
    try std.testing.expect(std.mem.indexOf(u8, e.buffered(), "config problem: line 3: ScrollStep=0") != null);
}

test "HR-1: a config file over the size limit stops the daemon start (exit 12), it is not cut off" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    const big = try std.testing.allocator.alloc(u8, 70 * 1000);
    defer std.testing.allocator.free(big);
    @memset(big, '#');
    for (0..big.len / 64) |i| big[i * 64 + 63] = '\n';
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = big });
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var eb: [1024]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    const g = cli.Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/run/control.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}), .quiet = true };
    try std.testing.expectEqual(@as(u8, 12), try daemonBounded(g, &.{"--wait"}, &e));
    try std.testing.expect(std.mem.indexOf(u8, e.buffered(), "daemon: config problem: the config file is too large") != null);
}

test "G9-C1: FileRateLimit 1..9 in the file starts the daemon with a warning (read as 10), not exit 12" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "KmKey=1\n[ugreen-link]\nFileRateLimit=3\n" });
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var e = std.Io.Writer.fixed(&eb);
    const g = cli.Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/run/control.sock", .{root}), .config_path = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root}), .quiet = true };
    try std.testing.expectEqual(@as(u8, 0), try daemonBoundedOpt(g, &.{"--wait"}, &e, true));
    try std.testing.expect(std.mem.indexOf(u8, e.buffered(), "daemon: config warning: line 3: FileRateLimit=3: below the minimum of 10 MB/s: read as 10") != null);
}

test "daemon command: --log-level debug wins over LogLevel=error in the file (the start line is written); without it the start line is not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    try tmp.dir.writeFile(.{ .sub_path = "config.ini", .data = "[ugreen-link]\nLogLevel=error\n" });
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    for ([_]bool{ true, false }, 0..) |flag, k| {
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        var eb: [4096]u8 = undefined;
        var e = std.Io.Writer.fixed(&eb);
        const g = cli.Global{ .socket = try std.fmt.bufPrint(&sb, "{s}/run{d}/control.sock", .{ root, k }), .config_path = cfg };
        const args: []const []const u8 = &.{ "--wait", "--log-level", "debug" };
        try std.testing.expectEqual(@as(u8, 0), try daemonBoundedOpt(g, if (flag) args else args[0..1], &e, true));
        errdefer std.debug.print("flag {}: {s}\n", .{ flag, e.buffered() });
        try std.testing.expectEqual(flag, std.mem.indexOf(u8, e.buffered(), " daemon: socket ") != null);
    }
}

/// Child: `ugreen-link daemon --wait` on a simulated bridge with no device present.
fn daemonChild(sock: []const u8, cfg: []const u8, args: []const []const u8) noreturn {
    _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    _ = linux.syscall1(.alarm, 10); // a hung child dies instead of hanging the test (if SIGALRM is not blocked)
    const bridge = std.heap.page_allocator.create(ugreen.bridge_sim.Bridge) catch ChildExit.no_memory.exit();
    bridge.* = .{};
    bridge.sides[0].present = false;
    var prov = daemon_mod.SimProvider{ .bridge = bridge, .side = 0 };
    var w = std.Io.Writer.Discarding.init(&.{});
    const code = runDaemon(daemon_mod.SimProvider, &prov, .{ .socket = sock, .config_path = cfg, .quiet = true }, args, &w.writer) catch @intFromEnum(ChildExit.run_error);
    linux.exit_group(code);
}

test "daemon command: SIGTERM and SIGINT stop it cleanly (exit 0, socket removed), they never kill it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    for ([_]u6{ linux.SIG.TERM, linux.SIG.INT, linux.SIG.HUP }, 0..) |sig, k| {
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        const sock = try std.fmt.bufPrint(&sb, "{s}/run{d}/control.sock", .{ root, k });
        var cb: [std.fs.max_path_bytes]u8 = undefined;
        const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
        const pid = linux.fork();
        if (pid == 0) daemonChild(sock, cfg, &.{"--wait"});
        // Wait until it listens.
        var up = false;
        for (0..300) |_| {
            if (ipc.connect(sock)) |fd| {
                std.posix.close(fd);
                up = true;
                break;
            } else |_| std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        errdefer _ = linux.kill(@intCast(pid), linux.SIG.KILL);
        try std.testing.expect(up);
        _ = linux.kill(@intCast(pid), sig);
        var status: u32 = 0;
        var done = false;
        for (0..300) |_| {
            const rc = linux.waitpid(@intCast(pid), &status, linux.W.NOHANG);
            if (rc == pid) {
                done = true;
                break;
            }
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        if (!done) {
            _ = linux.kill(@intCast(pid), linux.SIG.KILL);
            _ = linux.waitpid(@intCast(pid), &status, 0);
            std.debug.print("signal {d}: the daemon did not stop within 3 s\n", .{sig});
            return error.TestUnexpectedResult;
        }
        errdefer std.debug.print("signal {d}: status 0x{x}\n", .{ sig, status });
        try std.testing.expect(linux.W.IFEXITED(status));
        try std.testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(status));
        try std.testing.expectError(error.FileNotFound, std.fs.cwd().statFile(sock));
    }
}

test "HR-7: --trace-payloads reaches the trace file: its header says \"with payloads\", without the flag \"payloads redacted\"" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    for ([_]bool{ false, true }, 0..) |payloads, k| {
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        const sock = try std.fmt.bufPrint(&sb, "{s}/run{d}/control.sock", .{ root, k });
        var cb: [std.fs.max_path_bytes]u8 = undefined;
        const cfg = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
        var tb: [std.fs.max_path_bytes]u8 = undefined;
        const trace = try std.fmt.bufPrint(&tb, "{s}/t{d}.trace", .{ root, k });
        const with: []const []const u8 = &.{ "--wait", "--trace", trace, "--trace-payloads" };
        const pid = linux.fork();
        if (pid == 0) daemonChild(sock, cfg, if (payloads) with else with[0..3]);
        var up = false;
        for (0..300) |_| {
            if (ipc.connect(sock)) |fd| {
                std.posix.close(fd);
                up = true;
                break;
            } else |_| std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        _ = linux.kill(@intCast(pid), linux.SIG.TERM);
        var status: u32 = 0;
        var done = false;
        for (0..300) |_| {
            if (linux.waitpid(@intCast(pid), &status, linux.W.NOHANG) == pid) {
                done = true;
                break;
            }
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        if (!done) {
            _ = linux.kill(@intCast(pid), linux.SIG.KILL);
            _ = linux.waitpid(@intCast(pid), &status, 0);
        }
        try std.testing.expect(up and done);
        var rb: [512]u8 = undefined;
        const text = try std.fs.cwd().readFile(trace, &rb);
        const want = if (payloads) ", with payloads)\n" else ", payloads redacted)\n";
        const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return error.TestUnexpectedResult;
        errdefer std.debug.print("trace header: {s}\n", .{text[0..nl]});
        try std.testing.expect(std.mem.startsWith(u8, text, "# ugreen-link trace "));
        try std.testing.expect(std.mem.endsWith(u8, text[0 .. nl + 1], want));
    }
}

test "debug hid: parsing, refusals before any device access, and the daemon route" {
    var ob: [64 * 1024]u8 = undefined;
    var eb: [64 * 1024]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    // No socket answers here, so these would open the device: this Env panics if they try.
    const no_device = Env{ .open = struct {
        fn f(_: ?*anyopaque) transport.OpenError!transport.Device {
            @panic("the device must not be opened");
        }
    }.f, .config = .{}, .socket = "/nonexistent/ugreen-link.sock" };
    const usage_cases = [_][]const []const u8{
        &.{ "debug", "hid" },
        &.{ "debug", "hid", "mouse", "10" },
        &.{ "debug", "hid", "mouse", "x", "0" },
        &.{ "debug", "hid", "mouse", "1", "0", "--buttons", "3" },
        &.{ "debug", "hid", "mouse", "1", "0", "--wheel", "300" },
        &.{ "debug", "hid", "mouse", "99999", "0" },
        &.{ "debug", "hid", "key" },
        &.{ "debug", "hid", "key", "4", "--buttons", "1" },
        &.{ "debug", "hid", "key", "300" },
        &.{ "debug", "hid", "joystick", "1" },
    };
    for (usage_cases) |c| std.testing.expectEqual(ExitCode.usage, try run(c, &o, &e, no_device)) catch |x| {
        std.debug.print("case {any}\n", .{c});
        return x;
    };
    // Usage 0x66 (Power) is not in KeyCodeTable: refused (exit 9), still without a device.
    try std.testing.expectEqual(ExitCode.refused, try run(&.{ "debug", "hid", "key", "0x66" }, &o, &e, no_device));
    // parseHid results.
    var w = std.Io.Writer.fixed(&eb);
    const m = try parseHid(&.{ "mouse", "-100", "5", "--buttons", "1", "--wheel", "-2" }, &w);
    try std.testing.expectEqual(@as(i32, -100), m.mouse.dx);
    try std.testing.expectEqual(@as(u8, 1), m.mouse.buttons);
    try std.testing.expectEqual(@as(i8, -2), m.mouse.wheel);
    const k = try parseHid(&.{ "key", "0x04", "--mod", "0x02" }, &w);
    try std.testing.expectEqual(@as(u8, 4), k.key.usage);
    try std.testing.expectEqual(@as(u8, 2), k.key.modifiers);
}

/// Accepts one connection, reads the request line, answers `reply`.
const HidServer = struct {
    fd: std.posix.fd_t,
    reply: []const u8,
    fn serve(self: *HidServer) void {
        const c = ipc.test_util.acceptWait(self.fd) catch return;
        defer std.posix.close(c);
        var lr = ipc.LineReader{ .fd = c };
        _ = (lr.next() catch return) orelse return;
        ipc.writeAll(c, self.reply) catch {};
    }
};

test "HR-5: debug hid through the daemon checks socket_protocol like the CLI and never waits for the reply forever" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var ob: [4096]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    const no_device = struct {
        fn f(_: ?*anyopaque) transport.OpenError!transport.Device {
            @panic("the device must not be opened while something answers on the socket");
        }
    }.f;
    const cases = [_]struct { []const u8, ExitCode, []const u8 }{
        .{ "{\"id\":1,\"ok\":true,\"result\":{\"reports\":[]}}\n", .failed, "speaks control protocol 0, this ugreen-link speaks 1" },
        .{ "{\"id\":1,\"ok\":false,\"error\":{\"code\":\"busy\",\"message\":\"x\"},\"socket_protocol\":2}\n", .failed, "speaks control protocol 2" },
        .{ "{\"id\":1,\"ok\":false,\"error\":{\"code\":\"refused\",\"message\":\"x\"},\"socket_protocol\":1}\n", .refused, "\"refused\"" },
        .{ "{\"id\":1,\"ok\":true,\"result\":{\"reports\":[]},\"socket_protocol\":1}\n", .ok, "" },
    };
    for (cases, 0..) |c, k| {
        var sb: [std.fs.max_path_bytes]u8 = undefined;
        const sock = try std.fmt.bufPrint(&sb, "{s}/run{d}/control.sock", .{ root, k });
        var srv = HidServer{ .fd = try ipc.listen(sock), .reply = c[0] };
        defer std.posix.close(srv.fd);
        const th = try std.Thread.spawn(.{}, HidServer.serve, .{&srv});
        e.end = 0;
        const code = try run(&.{ "debug", "hid", "key", "4" }, &o, &e, .{ .open = no_device, .config = .{}, .socket = sock });
        th.join();
        errdefer std.debug.print("case {d}: {s}\n", .{ k, e.buffered() });
        try std.testing.expectEqual(c[1], code);
        if (c[2].len > 0) try std.testing.expect(std.mem.indexOf(u8, e.buffered(), c[2]) != null);
    }
    // A listener that never answers (the connection waits in its backlog): bounded by the timeout.
    // In a child, so that a missing timeout fails the test instead of hanging it.
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sb, "{s}/mute/control.sock", .{root});
    const lfd = try ipc.listen(sock);
    defer std.posix.close(lfd);
    const pid = linux.fork();
    if (pid == 0) {
        var cw = std.Io.Writer.Discarding.init(&.{});
        var ce = std.Io.Writer.fixed(&eb);
        const code = run(&.{ "debug", "hid", "key", "4" }, &cw.writer, &ce, .{ .open = no_device, .config = .{}, .socket = sock, .hid_reply_timeout_ms = 200 }) catch ChildExit.run_error.exit();
        if (std.mem.indexOf(u8, ce.buffered(), "no reply from the daemon within 200 ms") == null) ChildExit.wrong_text.exit();
        linux.exit_group(@intFromEnum(code));
    }
    var status: u32 = 0;
    var done = false;
    for (0..500) |_| {
        if (linux.waitpid(@intCast(pid), &status, linux.W.NOHANG) == pid) {
            done = true;
            break;
        }
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    if (!done) {
        _ = linux.kill(@intCast(pid), linux.SIG.KILL);
        _ = linux.waitpid(@intCast(pid), &status, 0);
    }
    try std.testing.expect(done);
    try std.testing.expect(linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u32, @intFromEnum(ExitCode.failed)), linux.W.EXITSTATUS(status));
}

/// The kernel side of the vendor INQUIRY as the real bridge answers it: CBW, 55 of 72 bytes
/// then a bulk-in stall, CSW with residue 17 (tag 1).
const epipe = -@as(i32, @intFromEnum(linux.E.PIPE));
var inquiry_csw = ugreen.bot.encodeCsw(.{ .tag = 1, .residue = 17, .status = .passed });
fn inquiryReplies(template: []const u8) [3]ugreen.usbfs.FakeSys.UrbReply {
    return .{ .{}, .{ .data = template, .status = epipe }, .{ .data = &inquiry_csw } };
}

test "debug hid without a daemon: INQUIRY check, then each report as type 2" {
    var fe: FakeEnv = undefined;
    fe.f = .{};
    fe.csw = ugreen.bot.encodeCsw(.{ .tag = 2, .residue = 0, .status = .passed });
    var csw2 = ugreen.bot.encodeCsw(.{ .tag = 3, .residue = 0, .status = .passed });
    var replies = inquiryReplies(&ugreen.bridge_sim.inquiry_template) ++ [_]ugreen.usbfs.FakeSys.UrbReply{ .{}, .{}, .{ .data = &fe.csw }, .{}, .{}, .{ .data = &csw2 } };
    fe.f.replies = &replies;
    var env = fe.env();
    env.socket = "/nonexistent/ugreen-link.sock";
    var ob: [4096]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try std.testing.expectEqual(ExitCode.ok, try run(&.{ "debug", "hid", "key", "4", "--mod", "2" }, &o, &e, env));
    // CBW (type 2, 8 bytes out), then the report, twice: press and release.
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x00, 0x00, 0x55, 0x48, 0x00 }, nthSubmit(&fe.f, 0).data[15..21]);
    try std.testing.expectEqualSlices(u8, &.{ 0xF2, 0x04, 0x02, 0x00, 0x00, 0x00, 0x00, 0x08 }, nthSubmit(&fe.f, 3).data[15..23]);
    try std.testing.expectEqualSlices(u8, &.{ 2, 2, 4, 0, 0, 0, 0, 0 }, nthSubmit(&fe.f, 4).data[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, nthSubmit(&fe.f, 7).data[0..8]);
    try expectReattached(&fe.f);
}

test "debug hid with a daemon running: the request goes through the socket, the device is not opened" {
    const bridge = try std.testing.allocator.create(ugreen.bridge_sim.Bridge);
    defer std.testing.allocator.destroy(bridge);
    bridge.* = .{};
    var prov = daemon_mod.SimProvider{ .bridge = bridge, .side = 0 };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sb, "{s}/run/control.sock", .{root});
    const D = daemon_mod.Daemon(daemon_mod.SimProvider);
    const d = try D.create(std.testing.allocator, &prov, .{ .socket_path = sock, .quiet = true }, .{ .allow_socket_hid = true });
    defer d.destroy();
    const Clk = struct {
        fn f(ctx: ?*anyopaque) u64 {
            const b: *ugreen.bridge_sim.Bridge = @ptrCast(@alignCast(ctx.?));
            return b.now;
        }
    };
    d.clock = .{ .ctx = bridge, .func = Clk.f };
    try d.listen();
    try d.openFirst();
    while (bridge.now < 700) bridge.setTime(@max(d.iterate(bridge.now), bridge.now + 1));

    const Cli = struct {
        code: ExitCode = .failed,
        done: std.atomic.Value(bool) = .init(false),
        out: [4096]u8 = undefined,
        out_len: usize = 0,
        sock: []const u8,
        fn go(self: *@This()) void {
            var o = std.Io.Writer.fixed(&self.out);
            var eb: [4096]u8 = undefined;
            var e = std.Io.Writer.fixed(&eb);
            const env = Env{ .open = struct {
                fn f(_: ?*anyopaque) transport.OpenError!transport.Device {
                    @panic("the device must not be opened while a daemon runs");
                }
            }.f, .config = .{}, .socket = self.sock };
            self.code = run(&.{ "debug", "hid", "mouse", "100", "0" }, &o, &e, env) catch .failed;
            self.out_len = o.buffered().len;
            self.done.store(true, .release);
        }
    };
    var cli_state = Cli{ .sock = sock };
    const th = try std.Thread.spawn(.{}, Cli.go, .{&cli_state});
    var spins: usize = 0;
    while (!cli_state.done.load(.acquire) and spins < 20_000) : (spins += 1) {
        bridge.setTime(@max(d.iterate(bridge.now), bridge.now + 1));
        std.Thread.sleep(50 * std.time.ns_per_us);
    }
    th.join();
    try std.testing.expectEqual(ExitCode.ok, cli_state.code);
    try std.testing.expect(std.mem.indexOf(u8, cli_state.out[0..cli_state.out_len], "\"reports\":[\"0100006400000000\"]") != null);
    try std.testing.expectEqual(@as(usize, 1), bridge.sides[0].n_hid);
    d.shutdown();
}

test "hid G1, direct mode: a report that fails mid-sequence is followed by the release before the device closes" {
    var fe: FakeEnv = undefined;
    fe.f = .{};
    const B = ugreen.bot;
    var c1 = B.encodeCsw(.{ .tag = 2, .residue = 0, .status = .passed });
    var c2 = B.encodeCsw(.{ .tag = 3, .residue = 0, .status = .failed });
    var c3 = B.encodeCsw(.{ .tag = 4, .residue = 0, .status = .passed });
    var replies = inquiryReplies(&ugreen.bridge_sim.inquiry_template) ++ [_]ugreen.usbfs.FakeSys.UrbReply{
        .{}, .{}, .{ .data = &c1 }, // move 1 with button 1: ok
        .{}, .{}, .{ .data = &c2 }, // move 2: CSW status 1
        .{}, .{}, .{ .data = &c3 }, // release 01 00..
    };
    fe.f.replies = &replies;
    var env = fe.env();
    env.socket = "/nonexistent/ugreen-link.sock";
    var ob: [4096]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try std.testing.expectEqual(ExitCode.failed, try run(&.{ "debug", "hid", "mouse", "300", "0", "--buttons", "1" }, &o, &e, env));
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 0, 127, 0, 0, 0, 0 }, nthSubmit(&fe.f, 4).data[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }, nthSubmit(&fe.f, 10).data[0..8]);
    try std.testing.expect(std.mem.indexOf(u8, o.buffered(), "release 0100000000000000: sent after the error") != null);
    try expectReattached(&fe.f);
}

test "hid G1, direct mode: device lost after the press: no send on the dead device, the way to release is printed" {
    var fe: FakeEnv = undefined;
    fe.f = .{};
    var c1 = ugreen.bot.encodeCsw(.{ .tag = 2, .residue = 0, .status = .passed });
    var replies = inquiryReplies(&ugreen.bridge_sim.inquiry_template) ++ [_]ugreen.usbfs.FakeSys.UrbReply{
        .{}, .{}, .{ .data = &c1 }, // press: ok
        .{ .status = -@as(i32, @intFromEnum(linux.E.NODEV)) }, // release CBW: device gone
    };
    fe.f.replies = &replies;
    var env = fe.env();
    env.socket = "/nonexistent/ugreen-link.sock";
    var ob: [4096]u8 = undefined;
    var eb: [4096]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    try std.testing.expectEqual(ExitCode.no_device, try run(&.{ "debug", "hid", "key", "4" }, &o, &e, env));
    try std.testing.expect(std.mem.indexOf(u8, o.buffered(), "release 0200000000000000: FAILED") != null);
    try std.testing.expect(std.mem.indexOf(u8, o.buffered(), "to release it: ugreen-link debug hid key 0") != null);
    try std.testing.expectEqual(@as(usize, 7), fe.f.count(.submit)); // nothing after the lost CBW
}

test "G3: direct debug hid sends nothing but the INQUIRY to a bridge that fails the check" {
    // Byte 0x2f wrong; "GENE" gone; "GENE" present but not at 0x28.
    for (0..3) |case| {
        var inq = ugreen.bridge_sim.inquiry_template;
        switch (case) {
            0 => inq[0x2f] = 3,
            1 => inq[0x28] = 'X',
            else => {
                inq[0x28] = 'X';
                @memcpy(inq[0x08..0x0c], "GENE");
            },
        }
        var fe: FakeEnv = undefined;
        fe.f = .{};
        var replies = inquiryReplies(&inq);
        fe.f.replies = &replies;
        var env = fe.env();
        env.socket = "/nonexistent/ugreen-link.sock";
        var ob: [4096]u8 = undefined;
        var eb: [4096]u8 = undefined;
        var o = std.Io.Writer.fixed(&ob);
        var e = std.Io.Writer.fixed(&eb);
        try std.testing.expectEqual(ExitCode.refused, try run(&.{ "debug", "hid", "key", "4" }, &o, &e, env));
        try std.testing.expectEqual(@as(usize, 3), fe.f.count(.submit)); // INQUIRY CBW, data, CSW only
        for (0..3) |i| try std.testing.expect(nthSubmit(&fe.f, i).data[15] != 0xF2);
        try std.testing.expect(std.mem.indexOf(u8, e.buffered(), "failed the INQUIRY check") != null);
        try expectReattached(&fe.f);
    }
}

test "debug hid key --multi-key via the daemon: one report with all keys held, then all up (6KRO probe)" {
    const bridge = try std.testing.allocator.create(ugreen.bridge_sim.Bridge);
    defer std.testing.allocator.destroy(bridge);
    bridge.* = .{};
    var prov = daemon_mod.SimProvider{ .bridge = bridge, .side = 0 };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sb, "{s}/run/control.sock", .{root});
    const D = daemon_mod.Daemon(daemon_mod.SimProvider);
    const d = try D.create(std.testing.allocator, &prov, .{ .socket_path = sock, .quiet = true }, .{ .allow_socket_hid = true });
    defer d.destroy();
    const Clk = struct {
        fn f(ctx: ?*anyopaque) u64 {
            const b: *ugreen.bridge_sim.Bridge = @ptrCast(@alignCast(ctx.?));
            return b.now;
        }
    };
    d.clock = .{ .ctx = bridge, .func = Clk.f };
    try d.listen();
    try d.openFirst();
    while (bridge.now < 700) bridge.setTime(@max(d.iterate(bridge.now), bridge.now + 1));

    const Cli = struct {
        code: ExitCode = .failed,
        done: std.atomic.Value(bool) = .init(false),
        out: [4096]u8 = undefined,
        out_len: usize = 0,
        sock: []const u8,
        fn go(self: *@This()) void {
            var o = std.Io.Writer.fixed(&self.out);
            var eb: [4096]u8 = undefined;
            var e = std.Io.Writer.fixed(&eb);
            const env = Env{ .open = struct {
                fn f(_: ?*anyopaque) transport.OpenError!transport.Device {
                    @panic("the device must not be opened while a daemon runs");
                }
            }.f, .config = .{}, .socket = self.sock };
            self.code = run(&.{ "debug", "hid", "key", "4", "5", "6", "--multi-key" }, &o, &e, env) catch .failed;
            self.out_len = o.buffered().len;
            self.done.store(true, .release);
        }
    };
    var cli_state = Cli{ .sock = sock };
    const th = try std.Thread.spawn(.{}, Cli.go, .{&cli_state});
    var spins: usize = 0;
    while (!cli_state.done.load(.acquire) and spins < 20_000) : (spins += 1) {
        bridge.setTime(@max(d.iterate(bridge.now), bridge.now + 1));
        std.Thread.sleep(50 * std.time.ns_per_us);
    }
    th.join();
    try std.testing.expectEqual(ExitCode.ok, cli_state.code);
    try std.testing.expect(std.mem.indexOf(u8, cli_state.out[0..cli_state.out_len], "\"reports\":[\"0200040506000000\",\"0200000000000000\"]") != null);
    try std.testing.expectEqual(@as(usize, 2), bridge.sides[0].n_hid);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 4, 5, 6, 0, 0, 0 }, &bridge.sides[0].hid_reports[0]);
    d.shutdown();
}

test "debug hid key --multi-key: parsing, refusals, and the direct route with the opt-in" {
    var eb: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&eb);
    const k = try parseHid(&.{ "key", "4", "5", "0x06", "--multi-key", "--mod", "2" }, &w);
    try std.testing.expectEqual(@as(u8, 4), k.key.usage);
    try std.testing.expectEqual(@as(u8, 2), k.key.n_more);
    try std.testing.expectEqualSlices(u8, &.{ 5, 6 }, k.key.more[0..2]);
    try std.testing.expectEqual(@as(u8, 2), k.key.modifiers);
    // Two keys without the flag, seven keys, the flag with one key or with mouse: usage errors.
    try std.testing.expectError(error.Usage, parseHid(&.{ "key", "4", "5" }, &w));
    try std.testing.expectError(error.Usage, parseHid(&.{ "key", "4", "5", "6", "7", "8", "9", "10", "--multi-key" }, &w));
    try std.testing.expectError(error.Usage, parseHid(&.{ "key", "4", "--multi-key" }, &w));
    try std.testing.expectError(error.Usage, parseHid(&.{ "mouse", "1", "1", "--multi-key" }, &w));
    // A duplicate or a usage over 0x65: refused before any device access.
    var ob: [2048]u8 = undefined;
    var o = std.Io.Writer.fixed(&ob);
    var e = std.Io.Writer.fixed(&eb);
    const no_device = Env{ .open = struct {
        fn f(_: ?*anyopaque) transport.OpenError!transport.Device {
            @panic("no device access");
        }
    }.f, .config = .{}, .socket = "/nonexistent/ugreen-link.sock" };
    try std.testing.expectEqual(ExitCode.refused, try run(&.{ "debug", "hid", "key", "4", "4", "--multi-key" }, &o, &e, no_device));
    try std.testing.expectEqual(ExitCode.refused, try run(&.{ "debug", "hid", "key", "4", "0x6b", "--multi-key" }, &o, &e, no_device));
    // Direct: the multi-key report passes the gate with the opt-in and reaches the device.
    var fe: FakeEnv = undefined;
    fe.f = .{};
    fe.csw = ugreen.bot.encodeCsw(.{ .tag = 2, .residue = 0, .status = .passed });
    var csw2 = ugreen.bot.encodeCsw(.{ .tag = 3, .residue = 0, .status = .passed });
    var replies = inquiryReplies(&ugreen.bridge_sim.inquiry_template) ++ [_]ugreen.usbfs.FakeSys.UrbReply{ .{}, .{}, .{ .data = &fe.csw }, .{}, .{}, .{ .data = &csw2 } };
    fe.f.replies = &replies;
    var env = fe.env();
    env.socket = "/nonexistent/ugreen-link.sock";
    try std.testing.expectEqual(ExitCode.ok, try run(&.{ "debug", "hid", "key", "4", "5", "--multi-key" }, &o, &e, env));
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 4, 5, 0, 0, 0, 0 }, nthSubmit(&fe.f, 4).data[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, nthSubmit(&fe.f, 7).data[0..8]);
}
