// SPDX-License-Identifier: GPL-3.0-or-later
//! ~/.config/ugreen-link/config.ini (or $XDG_CONFIG_HOME/ugreen-link/config.ini).
//!
//! The four app keys sit at the top level with the app's names and numeric values
//! (`BoundaryMode=%d\nClipboardMode=%d\nFileMode=%d\nKmKey=%d`, `updateSetupIni`
//! app:0x100005ac0), so a file copied from macOS works. ugreen-link-only keys live in a
//! `[ugreen-link]` section. Keys are accepted in any order; unknown keys are ignored and kept
//! when the file is edited.
//!
//! Versioned (guidelines 4.4): `ConfigVersion` in `[ugreen-link]` (`constants.config_version`).
//! A file without it is version 0 and is migrated on read (`migrate`); a newer one is refused.

const std = @import("std");
const protocol = @import("protocol.zig");
const capture = @import("capture.zig");
const throttle = @import("throttle.zig");
const constants = @import("constants.zig");
const logging = @import("logging.zig");
const limits = @import("limits.zig");

/// The version key in `[ugreen-link]` (managed by ugreen-link; not a `config set` key).
pub const version_key = "ConfigVersion";

pub const Config = struct {
    /// BoundaryMode: 0 Left, 1 Right, 2 Top, 3 Down (app default 0).
    boundary_mode: u32 = defaultNumber(.BoundaryMode),
    /// ClipboardMode (app default 1).
    clipboard_mode: bool = defaultFlag(.ClipboardMode),
    /// FileMode: 0 Ignore, 1 Overwrite, 2 Rename (app default 1).
    file_mode: u32 = defaultNumber(.FileMode),
    /// KmKey: GlSetKmKey index (app default 1 = L_SHIFT); null = 8 ("none", nothing is sent).
    km_key: ?protocol.KmKey = protocol.KmKey.default,
    /// Allow all 27 KM hotkeys, not only the 6 the macOS UI offers. Default off.
    allow_extended_km_keys: bool = defaultFlag(.AllowExtendedKmKeys),
    /// Allow the daemon's `hid` socket command (keyboard / mouse reports into the other PC).
    /// Default off: any process of this user could otherwise type on the other PC through a
    /// running daemon. Direct `debug hid` (no daemon) does not need it.
    allow_socket_hid: bool = defaultFlag(.AllowSocketHid),
    /// Type Ctrl+Alt+Delete to the other PC when it sends 0x52 (the app's Windows build does).
    /// Default off (gate P3 W-3): a Linux peer never needs it.
    allow_peer_cad: bool = defaultFlag(.AllowPeerCtrlAltDel),
    /// ClipboardBackend: auto | wayland | none. (No X11 backend is built: `x11` is refused with
    /// that hint instead of quietly meaning none; guidelines 4.5.)
    clipboard_backend: ClipboardBackend = defaultEnum(ClipboardBackend, .ClipboardBackend),
    /// Mouse crossing (docs/mouse-crossing.md). Default off (D3): `ugreen-link mouse enable`.
    mouse_crossing: bool = defaultFlag(.MouseCrossing),
    /// Cross into a peer that is not linked (no ugreen-link there). Default off (D4).
    mouse_crossing_unlinked: bool = defaultFlag(.MouseCrossingUnlinked),
    /// The return chord (default RSHIFT+RALT); null = "none".
    return_hotkey: ?capture.Chord = capture.Chord.parse(spec(.ReturnHotkey).default).?,
    /// Also accept the app's LSHIFT+LALT. Default off: Left Shift is the switch's KM hotkey.
    app_return_hotkey: bool = defaultFlag(.AppReturnHotkey),
    /// Pixels pushed past the edge before crossing.
    edge_resistance: u32 = defaultNumber(.EdgeResistance),
    /// Multiplier on captured pointer motion, in hundredths (100 = 1.0).
    pointer_scale_pct: u32 = defaultPct(.PointerScale),
    /// Smooth-scroll pixels per wheel click.
    scroll_step: u32 = defaultNumber(.ScrollStep),
    /// Return after this many seconds without input while forwarding (0 = never).
    idle_release_s: u32 = defaultNumber(.IdleReleaseS),
    /// After the compositor's escape (or another off that is not the user's), crossing comes back
    /// on by itself this many seconds after the off, or earlier at a device reopen or relink
    /// (0 = never: off until `mouse enable`).
    rearm_after_escape_s: u32 = defaultNumber(.RearmAfterEscapeS),
    /// Crossing: one mouse/keyboard report per this many ms (the app's pace is the poll interval,
    /// about 10 ms; 4..20 allowed). Lower = smoother remote cursor, more USB commands.
    mouse_report_ms: u32 = defaultNumber(.MouseReportMs),
    /// Keys per keyboard report while crossed: 6 (default, user decision; the descriptor's six slots,
    /// OBSERVED forwarded by the CM691) or 1 (the app's one slot). Not app-evidenced; docs/safety.md
    /// "6-key rollover".
    key_rollover: u8 = defaultNumber(.KeyRollover),
    /// KDE: while the cursor is on the other PC, a transparent overlay with the pointer locked keeps
    /// the hidden local pointer from hovering windows (docs/kwin-hover-re.md option d). On by default
    /// (user decision; OBSERVED working on KWin 6.8.2); used only in a KDE session, 0 = off.
    hover_guard: bool = defaultFlag(.HoverGuard),
    /// HidPiggyback: while crossed, each mouse/keyboard report rides in the CDB of the next transmit,
    /// receive or GetState command when one goes out at its slot, as the app does
    /// (`GlIssueScsiCommand` @0x8d22; docs/safety.md "HID piggyback on types 0, 1 and 4"), else it
    /// goes as type 2. Default on (the app's behavior); 0 = type 2 only.
    hid_piggyback: bool = defaultFlag(.HidPiggyback),
    /// Receiver pacing (user decision R5 (a)): pause the sender of a file job we receive about every
    /// 0.4 s with type 5 + 0x85 code 0, as the app does. Default on; 0 turns it off if it misbehaves.
    receiver_pacing: bool = defaultFlag(.ReceiverPacing),
    /// FileIoPriority: the disk I/O priority of the receiving side's writer thread while a job is
    /// received (idle | low | normal; docs/files.md "Throttling"). Default idle.
    file_io_priority: throttle.IoLevel = defaultEnum(throttle.IoLevel, .FileIoPriority),
    /// FileRateLimit: file jobs at most this many MB (10^6 bytes) per second, both directions
    /// (0 = unlimited; 10..10000). Default 50. The receive side needs ReceiverPacing.
    file_rate_limit: u32 = defaultNumber(.FileRateLimit),
    /// Unlinked edge return: the other PC's screen size (0 x 0 = off).
    peer_w: u32 = 0,
    peer_h: u32 = 0,
    /// Peer pixels per forwarded pixel, in hundredths (100 = 1.0; a flat profile on the peer).
    peer_gain_pct: u32 = defaultPct(.PeerPointerGain),
    /// AutoPasteDir: when the other PC offers files, paste them into this directory at once
    /// (empty = off; then `ugreen-link files paste DIR`).
    auto_paste_buf: [limits.config_value_bytes]u8 = undefined,
    auto_paste_len: usize = 0,

    /// PasteDir: where `files paste` without DIR makes a new folder per paste (absolute; empty =
    /// $XDG_DOWNLOAD_DIR/ugreen-link, fallback ~/Downloads/ugreen-link).
    paste_dir_buf: [limits.config_value_bytes]u8 = undefined,
    paste_dir_len: usize = 0,
    /// AllowVolatilePasteDir: accept a PasteDir under /tmp, /run or /dev/shm (RAM, lost at reboot).
    allow_volatile_paste_dir: bool = defaultFlag(.AllowVolatilePasteDir),
    /// LogLevel: the daemon writes log lines at this level and below to stderr (error, warn, info,
    /// debug; default warn). `daemon --log-level` overrides it; the trace gets every line.
    log_level: logging.Level = logging.Level.default,

    pub fn pasteDir(self: *const Config) ?[]const u8 {
        if (self.paste_dir_len == 0) return null;
        return self.paste_dir_buf[0..self.paste_dir_len];
    }

    pub fn autoPasteDir(self: *const Config) ?[]const u8 {
        if (self.auto_paste_len == 0) return null;
        return self.auto_paste_buf[0..self.auto_paste_len];
    }

    pub fn filePolicy(self: *const Config) u8 {
        return @intCast(@min(self.file_mode, file_names.len - 1));
    }
};

pub const Warning = struct {
    line: usize,
    message: []const u8,
};

/// Something in the config file that cannot be used (guidelines 4.3: the daemon does not start
/// with any). `key` and `value` are slices of the file text (empty when not about one line's key).
pub const Problem = struct {
    line: usize,
    key: []const u8 = "",
    value: []const u8 = "",
    /// The line's text when the problem is not about a key (an unknown section header, a line
    /// without `=`); a slice of the file text, empty = none.
    subject: []const u8 = "",
    message: []const u8,
    /// Static text after the message, in parentheses (an error name); empty = none.
    detail: []const u8 = "",

    /// "line 12: EdgeResistance=5000: allowed 0..2000 (pixels)".
    pub fn format(self: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.line > 0) try w.print("line {d}: ", .{self.line});
        if (self.key.len > 0) try w.print("{s}={s}: ", .{ self.key, self.value });
        if (self.subject.len > 0) try w.print("{s}: ", .{self.subject});
        try w.writeAll(self.message);
        if (self.detail.len > 0) try w.print(" ({s})", .{self.detail});
    }
};

/// The line prefix of a problem: the daemon refuses the file (start and reload) until it is fixed.
pub const problem_prefix = "config problem: ";
/// The line prefix of a warning: shown, but the file is still used.
pub const warning_prefix = "config warning: ";

/// The most problems kept; more are counted in `Parsed.more`.
pub const max_problems = 16;
/// The most warnings kept; more are counted in `Parsed.more_warnings`.
pub const max_warnings = 8;

pub const Parsed = struct {
    config: Config = .{},
    /// Every problem found (a key with a problem keeps its default meanwhile).
    problems: [max_problems]Problem = undefined,
    n_problems: usize = 0,
    /// Problems beyond `max_problems`.
    more: usize = 0,
    /// `ConfigVersion` as found (0 = none: written before versioning).
    version: u32 = 0,
    /// The file cannot be used: written by a newer ugreen-link, or a broken `ConfigVersion`.
    version_error: ?Warning = null,
    /// Values read as another one (`migrateValue`): shown, but the file is still used.
    warnings: [max_warnings]Problem = undefined,
    n_warnings: usize = 0,
    more_warnings: usize = 0,

    pub fn ok(self: *const Parsed) bool {
        return self.n_problems == 0 and self.more == 0;
    }

    pub fn list(self: *const Parsed) []const Problem {
        return self.problems[0..self.n_problems];
    }

    fn add(self: *Parsed, p: Problem) void {
        if (self.n_problems == max_problems) {
            self.more += 1;
            return;
        }
        self.problems[self.n_problems] = p;
        self.n_problems += 1;
    }

    /// Every problem, one per line, each starting with `prefix`.
    pub fn report(self: *const Parsed, w: *std.Io.Writer, prefix: []const u8) std.Io.Writer.Error!void {
        for (self.list()) |p| try w.print("{s}{f}\n", .{ prefix, p });
        if (self.more > 0) try w.print("{s}... and {d} more\n", .{ prefix, self.more });
    }

    pub fn warningList(self: *const Parsed) []const Problem {
        return self.warnings[0..self.n_warnings];
    }

    fn warn(self: *Parsed, p: Problem) void {
        if (self.n_warnings == max_warnings) {
            self.more_warnings += 1;
            return;
        }
        self.warnings[self.n_warnings] = p;
        self.n_warnings += 1;
    }

    /// Every warning, one per line, each starting with `prefix`.
    pub fn reportWarnings(self: *const Parsed, w: *std.Io.Writer, prefix: []const u8) std.Io.Writer.Error!void {
        for (self.warningList()) |p| try w.print("{s}{f}\n", .{ prefix, p });
        if (self.more_warnings > 0) try w.print("{s}... and {d} more\n", .{ prefix, self.more_warnings });
    }
};

/// What a key accepts (for the problem message).
pub fn allowed(key: Key) []const u8 {
    return switch (key) {
        .BoundaryMode => "allowed left, right, top, down (or 0..3)",
        .ClipboardMode => "allowed off, on (or 0, 1)",
        .FileMode => "allowed ignore, overwrite, rename (or 0..2)",
        .KmKey => "allowed a KM hotkey (L_CTRL, L_SHIFT, L_ALT, R_CTRL, R_SHIFT, R_ALT; the others of `debug keys` with AllowExtendedKmKeys=1), its number, or none (" ++ km_none_text ++ ")",
        .AllowExtendedKmKeys, .AllowSocketHid, .AllowPeerCtrlAltDel, .AllowVolatilePasteDir, .MouseCrossing, .MouseCrossingUnlinked, .AppReturnHotkey, .HoverGuard, .HidPiggyback, .ReceiverPacing => "allowed 0 or 1 (also off/on, no/yes, false/true)",
        .ClipboardBackend => "allowed auto, wayland, none (no X11 backend is built; X11 sessions: none)",
        .AutoPasteDir, .PasteDir => "allowed an absolute path (starting with /), or empty",
        .ReturnHotkey => "allowed none, or 2 to 4 different keys joined by + (LCTRL, LSHIFT, LALT, LMETA, RCTRL, RSHIFT, RALT, RMETA, ESC, F1..F12, SCROLLLOCK, PAUSE)",
        .EdgeResistance => rangeText(.EdgeResistance, " (pixels)"),
        .PointerScale => scaleText(.PointerScale),
        .PeerPointerGain => scaleText(.PeerPointerGain),
        .ScrollStep => rangeText(.ScrollStep, " (pixels per wheel click)"),
        .IdleReleaseS => rangeText(.IdleReleaseS, seconds_unit),
        .RearmAfterEscapeS => rangeText(.RearmAfterEscapeS, seconds_unit),
        .MouseReportMs => rangeText(.MouseReportMs, " (milliseconds)"),
        .KeyRollover => "allowed " ++ rollover_single_text ++ " or " ++ rollover_full_text,
        .FileIoPriority => "allowed idle, low, normal",
        .FileRateLimit => comptime "allowed off (0) or " ++ rangeDigits(.FileRateLimit) ++ " (MB/s)",
        .PeerScreen => comptime "allowed off, or WIDTHxHEIGHT with each side " ++ rangeDigits(.PeerScreen),
        .LogLevel => "allowed error, warn, info, debug",
    };
}

/// Bring a config read from an older file version up to `constants.config_version`. Version 0
/// (no `ConfigVersion`) means the same as version 1; later default changes add their step here.
pub fn migrate(from: u32, cfg: Config) Config {
    _ = from;
    return cfg;
}

/// A value an older build accepted that this one reads as another (`migrateValue`).
pub const Migration = struct {
    /// The value used instead, as written in the file.
    value: []const u8,
    /// The warning, after `line N: KEY=OLD: `.
    message: []const u8,
};

const rate_limit_floor_text = std.fmt.comptimePrint("{d}", .{min_rate_limit});

/// Migrate one value on read (guidelines 4.4, user decision G9-C1), in any file version: the value
/// is used as `Migration.value` with a warning, and the file is not rewritten. FileRateLimit 1..9
/// (accepted before the 10 MB/s minimum) reads as 10.
pub fn migrateValue(key: Key, raw: []const u8) ?Migration {
    switch (key) {
        .FileRateLimit => {
            const n = std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t"), 10) catch return null;
            if (n == 0 or n >= min_rate_limit) return null;
            return .{ .value = rate_limit_floor_text, .message = "below the minimum of " ++ rate_limit_floor_text ++ " MB/s: read as " ++ rate_limit_floor_text ++ " (`ugreen-link config set FileRateLimit " ++ rate_limit_floor_text ++ "` updates the file)" };
        },
        else => return null,
    }
}

pub const Section = enum { top, ugreen_link };

/// Every key `config get/set` knows, with its section.
pub const Key = enum {
    BoundaryMode,
    ClipboardMode,
    FileMode,
    KmKey,
    AllowExtendedKmKeys,
    AllowSocketHid,
    AllowPeerCtrlAltDel,
    ClipboardBackend,
    AutoPasteDir,
    PasteDir,
    AllowVolatilePasteDir,
    MouseCrossing,
    MouseCrossingUnlinked,
    ReturnHotkey,
    AppReturnHotkey,
    EdgeResistance,
    PointerScale,
    ScrollStep,
    IdleReleaseS,
    RearmAfterEscapeS,
    MouseReportMs,
    KeyRollover,
    HoverGuard,
    HidPiggyback,
    ReceiverPacing,
    FileIoPriority,
    FileRateLimit,
    PeerScreen,
    PeerPointerGain,
    LogLevel,

    pub fn section(self: Key) Section {
        return switch (self) {
            .BoundaryMode, .ClipboardMode, .FileMode, .KmKey => .top,
            else => .ugreen_link,
        };
    }

    pub fn parse(name: []const u8) ?Key {
        inline for (@typeInfo(Key).@"enum".fields) |f| {
            if (std.ascii.eqlIgnoreCase(name, f.name)) return @enumFromInt(f.value);
        }
        return null;
    }

    /// Default value as written in the file.
    pub fn default(self: Key) []const u8 {
        return spec(self).default;
    }
};

/// A key's default, as written in the file, and for a number its range (inclusive; hundredths
/// for PointerScale and PeerPointerGain, each side for PeerScreen). The one place for both:
/// `Config{}`, `Key.default`, `normalize`, `allowed` and `parse` derive from it.
pub const Spec = struct {
    default: []const u8,
    min: u32 = 0,
    max: u32 = 0,
};

pub fn spec(key: Key) Spec {
    return switch (key) {
        .BoundaryMode => .{ .default = "0" },
        .ClipboardMode => .{ .default = "1" },
        .FileMode => .{ .default = "1" },
        .KmKey => .{ .default = decimal(protocol.KmKey.default.index()) },
        .AllowExtendedKmKeys => .{ .default = "0" },
        .AllowSocketHid => .{ .default = "0" },
        .AllowPeerCtrlAltDel => .{ .default = "0" },
        .ClipboardBackend => .{ .default = "auto" },
        .AutoPasteDir => .{ .default = "" },
        .PasteDir => .{ .default = "" },
        .AllowVolatilePasteDir => .{ .default = "0" },
        .MouseCrossing => .{ .default = "0" },
        .MouseCrossingUnlinked => .{ .default = "0" },
        .ReturnHotkey => .{ .default = "RSHIFT+RALT" },
        .AppReturnHotkey => .{ .default = "0" },
        .EdgeResistance => .{ .default = "40", .min = 0, .max = 2000 },
        .PointerScale => .{ .default = "1.0", .min = 10, .max = 1000 },
        .ScrollStep => .{ .default = "15", .min = 1, .max = 1000 },
        .IdleReleaseS => .{ .default = "0", .min = 0, .max = 86400 },
        .RearmAfterEscapeS => .{ .default = "60", .min = 0, .max = 86400 },
        .MouseReportMs => .{ .default = "10", .min = 4, .max = 20 },
        .KeyRollover => .{ .default = rollover_full_text },
        .HoverGuard => .{ .default = "1" },
        .HidPiggyback => .{ .default = "1" },
        .ReceiverPacing => .{ .default = "1" },
        .FileIoPriority => .{ .default = "idle" },
        .FileRateLimit => .{ .default = "50", .min = 10, .max = 10000 },
        .PeerScreen => .{ .default = "", .min = 16, .max = 65535 },
        .PeerPointerGain => .{ .default = "1.0", .min = 10, .max = 1000 },
        .LogLevel => .{ .default = @tagName(logging.Level.default) },
    };
}

fn decimal(comptime n: anytype) []const u8 {
    return std.fmt.comptimePrint("{d}", .{n});
}

/// "MIN..MAX" of a number key.
fn rangeDigits(comptime key: Key) []const u8 {
    const r = comptime spec(key);
    return std.fmt.comptimePrint("{d}..{d}", .{ r.min, r.max });
}

/// "allowed MIN..MAX" and a unit.
fn rangeText(comptime key: Key, comptime unit: []const u8) []const u8 {
    return comptime "allowed " ++ rangeDigits(key) ++ unit;
}

/// The unit of IdleReleaseS and RearmAfterEscapeS in their problem message.
const seconds_unit = " (seconds; 0 = never)";

/// "allowed 0.10..10.00 (at most two decimals)", from the key's range in hundredths.
fn scaleText(comptime key: Key) []const u8 {
    const r = comptime spec(key);
    return comptime std.fmt.comptimePrint("allowed {d}.{d:0>2}..{d}.{d:0>2} (at most two decimals)", .{ r.min / hundredths, r.min % hundredths, r.max / hundredths, r.max % hundredths });
}

/// PointerScale and PeerPointerGain are kept in hundredths (100 = 1.0).
pub const hundredths = 100;
/// Their digits: at most this many before and after the point.
const scale_max_digits = 2;

/// KeyRollover: the app's one slot, or every slot of the descriptor.
pub const rollover_single: u8 = 1;
const rollover_single_text = decimal(rollover_single);
const rollover_full_text = decimal(protocol.key_slots);
const km_none_text = decimal(protocol.KmKey.none_index);

/// The words some keys take instead of a number or a name (any case).
const word_none = "none";
const word_off = "off";
const word_unlimited = "unlimited";
/// The number that means off (FileRateLimit, PeerScreen).
const off_number_text = decimal(0);

/// Our section of the file (`[ugreen-link]`; any case).
const section_name = "ugreen-link";

fn isOurSection(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, section_name);
}

fn defaultNumber(comptime key: Key) comptime_int {
    return comptime std.fmt.parseInt(u32, spec(key).default, 10) catch unreachable;
}

fn defaultFlag(comptime key: Key) bool {
    return comptime parseBool(spec(key).default).?;
}

fn defaultPct(comptime key: Key) u32 {
    return comptime parseScalePct(key, spec(key).default).?;
}

fn defaultEnum(comptime E: type, comptime key: Key) E {
    return comptime std.meta.stringToEnum(E, spec(key).default).?;
}

pub const ClipboardBackend = enum { auto, wayland, none };

/// The defaults, for a value that cannot be read (`parse`).
const defaults = Config{};

pub const boundary_names = [_][]const u8{ "left", "right", "top", "down" };
/// BoundaryMode: where the other PC is (the index of `boundary_names`).
pub const Boundary = enum(u32) { left = 0, right = 1, top = 2, down = 3 };
const clipboard_names = [_][]const u8{ "off", "on" };
pub const file_names = [_][]const u8{ "ignore", "overwrite", "rename" };
const backend_names = [_][]const u8{ "auto", "wayland", "none" };
const io_names = [_][]const u8{ "idle", "low", "normal" };
/// FileRateLimit's largest value (MB/s).
pub const max_rate_limit: u32 = spec(.FileRateLimit).max;
/// Below this the sender's wait between two 512 KiB packets of one stream (52 ms at 10 MB/s)
/// holds up the receiver's chained read, and with it the HID it forwards (gate P3 r8 G8-P3).
pub const min_rate_limit: u32 = spec(.FileRateLimit).min;

fn indexOfName(names: []const []const u8, v: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, v)) return i;
    return null;
}

/// A normalized value for a key: what goes into the file (`file`) and its display name.
/// The value is returned by copy, so it must never hold a slice into its own buffer: a name that
/// is the value itself is `name_is_file`, resolved by `name()` on the copy the caller holds.
pub const Value = struct {
    buf: [limits.config_value_bytes]u8 = undefined,
    len: usize = 0,
    /// A name from static memory ("left", "R_SHIFT", ...), or "" for none.
    static_name: []const u8 = "",
    name_is_file: bool = false,

    pub fn file(self: *const Value) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn name(self: *const Value) []const u8 {
        return if (self.name_is_file) self.file() else self.static_name;
    }

    fn set(self: *Value, s: []const u8, n: []const u8) void {
        @memcpy(self.buf[0..s.len], s);
        self.len = s.len;
        self.static_name = n;
        self.name_is_file = false;
    }
};

/// Parse a CLI or file value: the CLI name or the ini number (cli-spec.md "Value names").
pub fn normalize(key: Key, v: []const u8) ?Value {
    var out = Value{};
    const t = std.mem.trim(u8, v, " \t");
    switch (key) {
        .BoundaryMode, .FileMode, .ClipboardMode => {
            const names: []const []const u8 = switch (key) {
                .BoundaryMode => &boundary_names,
                .FileMode => &file_names,
                else => &clipboard_names,
            };
            const i = indexOfName(names, t) orelse blk: {
                const n = std.fmt.parseInt(usize, t, 10) catch return null;
                if (n >= names.len) return null;
                break :blk n;
            };
            const digits = "0123";
            out.set(digits[i .. i + 1], names[i]);
        },
        .KmKey => {
            if (std.mem.eql(u8, t, km_none_text) or std.ascii.eqlIgnoreCase(t, word_none)) {
                out.set(km_none_text, "none");
                return out;
            }
            const k = protocol.KmKey.parse(t) orelse return null;
            const s = std.fmt.bufPrint(&out.buf, "{d}", .{k.index()}) catch return null;
            out.len = s.len;
            out.static_name = @tagName(k);
        },
        .AllowVolatilePasteDir, .AllowExtendedKmKeys, .AllowSocketHid, .AllowPeerCtrlAltDel, .MouseCrossing, .MouseCrossingUnlinked, .AppReturnHotkey, .HoverGuard, .HidPiggyback, .ReceiverPacing => {
            const b = parseBool(t) orelse return null;
            out.set(if (b) "1" else "0", if (b) "on" else "off");
        },
        .ClipboardBackend => {
            const i = indexOfName(&backend_names, t) orelse return null;
            out.set(backend_names[i], backend_names[i]);
        },
        .LogLevel => {
            const n = (logging.Level.parse(t) orelse return null).name();
            out.set(n, n);
        },
        .FileIoPriority => {
            const i = indexOfName(&io_names, t) orelse return null;
            out.set(io_names[i], io_names[i]);
        },
        .FileRateLimit => {
            if (std.ascii.eqlIgnoreCase(t, word_off) or std.ascii.eqlIgnoreCase(t, word_unlimited) or std.mem.eql(u8, t, off_number_text)) {
                out.set("0", "off");
                return out;
            }
            const n = std.fmt.parseInt(u32, t, 10) catch return null;
            if (n < min_rate_limit or n > max_rate_limit) return null;
            const s = std.fmt.bufPrint(&out.buf, "{d}", .{n}) catch return null;
            out.len = s.len;
            out.name_is_file = true;
        },
        .ReturnHotkey => {
            if (t.len == 0 or std.ascii.eqlIgnoreCase(t, word_none)) {
                out.set("", "none");
                return out;
            }
            if (t.len > out.buf.len) return null;
            _ = capture.Chord.parse(t) orelse return null;
            out.set(t, "");
            out.name_is_file = true;
        },
        .EdgeResistance, .ScrollStep, .IdleReleaseS, .RearmAfterEscapeS, .MouseReportMs => {
            const lim = spec(key);
            const n = std.fmt.parseInt(u32, t, 10) catch return null;
            if (n < lim.min or n > lim.max) return null;
            const s = std.fmt.bufPrint(&out.buf, "{d}", .{n}) catch return null;
            out.len = s.len;
            out.name_is_file = true;
        },
        .KeyRollover => {
            if (!std.mem.eql(u8, t, rollover_single_text) and !std.mem.eql(u8, t, rollover_full_text)) return null;
            out.set(t, "");
            out.name_is_file = true;
        },
        .PeerScreen => {
            if (t.len == 0 or std.mem.eql(u8, t, off_number_text) or std.ascii.eqlIgnoreCase(t, word_off)) {
                out.set("", "off");
                return out;
            }
            const wh = parseScreen(t) orelse return null;
            const s = std.fmt.bufPrint(&out.buf, "{d}x{d}", .{ wh[0], wh[1] }) catch return null;
            out.len = s.len;
            out.name_is_file = true;
        },
        .PointerScale, .PeerPointerGain => {
            const pct = parseScalePct(key, t) orelse return null;
            const s = std.fmt.bufPrint(&out.buf, "{d}.{d:0>2}", .{ pct / hundredths, pct % hundredths }) catch return null;
            out.len = s.len;
            out.name_is_file = true;
        },
        .AutoPasteDir, .PasteDir => {
            // Absolute and whole, or refused with a warning (gate P3 F-9): a cut value could name
            // another folder.
            if (t.len >= out.buf.len or std.mem.indexOfAny(u8, t, line_breaks) != null) return null;
            if (t.len > 0 and t[0] != '/') return null;
            out.set(t, "");
            out.name_is_file = true;
        },
    }
    return out;
}

/// The line breaks a path value may not hold.
const line_breaks = "\r\n";
/// What separates the width from the height in a PeerScreen value.
const screen_separators = "xX";

/// "1920x1080" -> {1920, 1080}; each side in PeerScreen's range (16..65535).
fn parseScreen(v: []const u8) ?[2]u32 {
    const x = std.mem.indexOfAny(u8, v, screen_separators) orelse return null;
    const w = std.fmt.parseInt(u32, std.mem.trim(u8, v[0..x], " "), 10) catch return null;
    const h = std.fmt.parseInt(u32, std.mem.trim(u8, v[x + 1 ..], " "), 10) catch return null;
    const r = spec(.PeerScreen);
    if (w < r.min or h < r.min or w > r.max or h > r.max) return null;
    return .{ w, h };
}

/// "1", "1.0", "0.75", "2.5" -> hundredths, in `key`'s range (PointerScale, PeerPointerGain:
/// 10..1000, 0.1 .. 10.0). At most two decimals.
fn parseScalePct(key: Key, v: []const u8) ?u32 {
    const dot = std.mem.indexOfScalar(u8, v, '.');
    const whole_s = if (dot) |d| v[0..d] else v;
    const frac_s = if (dot) |d| v[d + 1 ..] else "";
    if (whole_s.len == 0 or whole_s.len > scale_max_digits or frac_s.len > scale_max_digits) return null;
    for (whole_s) |c| if (!std.ascii.isDigit(c)) return null;
    for (frac_s) |c| if (!std.ascii.isDigit(c)) return null;
    const whole = std.fmt.parseInt(u32, whole_s, 10) catch return null;
    var frac: u32 = 0;
    if (frac_s.len > 0) frac = (std.fmt.parseInt(u32, frac_s, 10) catch return null) * (if (frac_s.len == 1) @as(u32, hundredths / 10) else 1);
    const pct = whole * hundredths + frac;
    const r = spec(key);
    if (pct < r.min or pct > r.max) return null;
    return pct;
}

fn parseBool(v: []const u8) ?bool {
    const t = [_][]const u8{ "1", "true", "yes", "on" };
    const f = [_][]const u8{ "0", "false", "no", "off" };
    for (t) |s| if (std.ascii.eqlIgnoreCase(v, s)) return true;
    for (f) |s| if (std.ascii.eqlIgnoreCase(v, s)) return false;
    return null;
}

/// Iterate `key=value` lines with their section.
const LineIter = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    section: ?Section = .top,
    n: usize = 0,

    const Kind = enum {
        key_value,
        /// `[name` without the closing `]`.
        header_error,
        /// A header other than `[ugreen-link]` (`key` holds the whole `[...]`).
        unknown_section,
        /// A line without `=` inside `[ugreen-link]` (`key` holds the line).
        no_equals,
    };
    const Entry = struct { line: usize, section: ?Section, key: []const u8, value: []const u8, kind: Kind = .key_value };

    fn init(text: []const u8) LineIter {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    fn next(self: *LineIter) ?Entry {
        while (self.lines.next()) |raw| {
            self.n += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
            if (line[0] == '[') {
                const end = std.mem.indexOfScalar(u8, line, ']') orelse {
                    self.section = null;
                    return .{ .line = self.n, .section = null, .key = "", .value = "", .kind = .header_error };
                };
                const name = std.mem.trim(u8, line[1..end], " \t");
                if (isOurSection(name)) {
                    self.section = .ugreen_link;
                    continue;
                }
                self.section = null;
                return .{ .line = self.n, .section = null, .key = line[0 .. end + 1], .value = "", .kind = .unknown_section };
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
                if (self.section != .ugreen_link) continue;
                return .{ .line = self.n, .section = self.section, .key = line, .value = "", .kind = .no_equals };
            };
            return .{
                .line = self.n,
                .section = self.section,
                .key = std.mem.trim(u8, line[0..eq], " \t"),
                .value = std.mem.trim(u8, line[eq + 1 ..], " \t"),
            };
        }
        return null;
    }
};

pub fn parse(text: []const u8) Parsed {
    var out = Parsed{};
    var it = LineIter.init(text);
    while (it.next()) |e| {
        switch (e.kind) {
            .key_value => {},
            .header_error => {
                out.add(.{ .line = e.line, .message = "unterminated section header (a line starting with [ needs a closing ])" });
                continue;
            },
            .unknown_section => {
                out.add(.{ .line = e.line, .subject = e.key, .message = "unknown section (the only section is [ugreen-link]; the keys under this one are not read)" });
                continue;
            },
            .no_equals => {
                out.add(.{ .line = e.line, .subject = e.key, .message = "not a KEY=VALUE line (inside [ugreen-link] a line is KEY=VALUE, a # or ; comment, or empty)" });
                continue;
            },
        }
        const sec = e.section orelse continue;
        if (sec == .ugreen_link and std.ascii.eqlIgnoreCase(e.key, version_key)) {
            const n = std.fmt.parseInt(u32, e.value, 10) catch 0;
            if (n == 0) {
                out.version_error = .{ .line = e.line, .message = "ConfigVersion must be a whole number from 1 up; fix or remove the line" };
            } else if (n > constants.config_version) {
                out.version_error = .{ .line = e.line, .message = "the file was written by a newer ugreen-link (ConfigVersion above " ++ std.fmt.comptimePrint("{d}", .{constants.config_version}) ++ "); upgrade ugreen-link, or remove the ConfigVersion line to use the file anyway" };
            } else out.version = n;
            if (out.version_error) |ve| out.add(.{ .line = ve.line, .key = e.key, .value = e.value, .message = ve.message });
            continue;
        }
        // Unknown keys: refused in [ugreen-link] (a typo must not pass silently); tolerated at the
        // top level, which the macOS app owns.
        const key = Key.parse(e.key) orelse {
            if (sec == .ugreen_link) out.add(.{ .line = e.line, .key = e.key, .value = e.value, .message = "unknown key (see `ugreen-link config get` for the keys)" });
            continue;
        };
        if (key.section() != sec) {
            if (sec == .ugreen_link) out.add(.{ .line = e.line, .key = e.key, .value = e.value, .message = "this key belongs at the top of the file, above [ugreen-link]" });
            continue;
        }
        var raw = e.value;
        if (migrateValue(key, e.value)) |m| {
            out.warn(.{ .line = e.line, .key = e.key, .value = e.value, .message = m.message });
            raw = m.value;
        }
        const v = normalize(key, raw) orelse {
            out.add(.{ .line = e.line, .key = e.key, .value = e.value, .message = allowed(key) });
            continue;
        };
        const f = v.file();
        switch (key) {
            .BoundaryMode => out.config.boundary_mode = f[0] - '0',
            .ClipboardMode => out.config.clipboard_mode = f[0] == '1',
            .FileMode => out.config.file_mode = f[0] - '0',
            .KmKey => out.config.km_key = if (std.mem.eql(u8, f, km_none_text)) null else protocol.KmKey.parse(f),
            .AllowExtendedKmKeys => out.config.allow_extended_km_keys = f[0] == '1',
            .AllowSocketHid => out.config.allow_socket_hid = f[0] == '1',
            .AllowPeerCtrlAltDel => out.config.allow_peer_cad = f[0] == '1',
            .ClipboardBackend => out.config.clipboard_backend = std.meta.stringToEnum(ClipboardBackend, f) orelse defaults.clipboard_backend,
            .MouseCrossing => out.config.mouse_crossing = f[0] == '1',
            .MouseCrossingUnlinked => out.config.mouse_crossing_unlinked = f[0] == '1',
            .ReturnHotkey => out.config.return_hotkey = if (f.len == 0) null else capture.Chord.parse(f),
            .AppReturnHotkey => out.config.app_return_hotkey = f[0] == '1',
            .EdgeResistance => out.config.edge_resistance = std.fmt.parseInt(u32, f, 10) catch defaults.edge_resistance,
            .ScrollStep => out.config.scroll_step = std.fmt.parseInt(u32, f, 10) catch defaults.scroll_step,
            .IdleReleaseS => out.config.idle_release_s = std.fmt.parseInt(u32, f, 10) catch defaults.idle_release_s,
            .RearmAfterEscapeS => out.config.rearm_after_escape_s = std.fmt.parseInt(u32, f, 10) catch defaults.rearm_after_escape_s,
            .MouseReportMs => out.config.mouse_report_ms = std.fmt.parseInt(u32, f, 10) catch defaults.mouse_report_ms,
            .KeyRollover => out.config.key_rollover = if (std.mem.eql(u8, f, rollover_single_text)) rollover_single else protocol.key_slots,
            .HoverGuard => out.config.hover_guard = f[0] != '0',
            .HidPiggyback => out.config.hid_piggyback = f[0] != '0',
            .ReceiverPacing => out.config.receiver_pacing = f[0] == '1',
            .FileIoPriority => out.config.file_io_priority = std.meta.stringToEnum(throttle.IoLevel, f) orelse defaults.file_io_priority,
            .FileRateLimit => out.config.file_rate_limit = std.fmt.parseInt(u32, f, 10) catch defaults.file_rate_limit,
            .PointerScale => out.config.pointer_scale_pct = parseScalePct(.PointerScale, f) orelse defaults.pointer_scale_pct,
            .PeerPointerGain => out.config.peer_gain_pct = parseScalePct(.PeerPointerGain, f) orelse defaults.peer_gain_pct,
            .PeerScreen => {
                const wh = parseScreen(f) orelse [2]u32{ 0, 0 };
                out.config.peer_w = wh[0];
                out.config.peer_h = wh[1];
            },
            .AutoPasteDir => {
                const n = @min(f.len, out.config.auto_paste_buf.len);
                @memcpy(out.config.auto_paste_buf[0..n], f[0..n]);
                out.config.auto_paste_len = n;
            },
            .PasteDir => {
                const n = @min(f.len, out.config.paste_dir_buf.len);
                @memcpy(out.config.paste_dir_buf[0..n], f[0..n]);
                out.config.paste_dir_len = n;
            },
            .AllowVolatilePasteDir => out.config.allow_volatile_paste_dir = f[0] == '1',
            .LogLevel => out.config.log_level = logging.Level.parse(f) orelse defaults.log_level,
        }
    }
    out.config = migrate(out.version, out.config);
    return out;
}

/// The raw value of `key` in `text` (last one wins), or null.
pub fn rawValue(text: []const u8, key: Key) ?[]const u8 {
    var it = LineIter.init(text);
    var found: ?[]const u8 = null;
    while (it.next()) |e| {
        if (e.kind != .key_value) continue;
        const sec = e.section orelse continue;
        if (sec != key.section()) continue;
        if (std.ascii.eqlIgnoreCase(e.key, @tagName(key))) found = e.value;
    }
    return found;
}

/// Write `text` with `key` set to `value` into `out`: existing lines are replaced in place
/// (all of them, if the key repeats); a missing top-level key goes after the last top-level
/// key line (or at the top); a missing `[ugreen-link]` key goes at the end of that section,
/// which is created at the end of the file when needed. Everything else is kept.
pub fn withKey(out: *std.Io.Writer, text: []const u8, key: Key, value: []const u8) std.Io.Writer.Error!void {
    return withName(out, text, @tagName(key), key.section(), value);
}

/// `withKey` for any key name in `want` (also `version_key`).
fn withName(out: *std.Io.Writer, text: []const u8, key_name: []const u8, want: Section, value: []const u8) std.Io.Writer.Error!void {
    // Pass 1: where to insert if the key is missing.
    var lines = std.mem.splitScalar(u8, text, '\n');
    var section: ?Section = .top;
    var present = false;
    var last_in_section: ?usize = null; // line index after which to insert
    var section_seen = want == .top;
    var idx: usize = 0;
    var n_lines: usize = 0;
    while (lines.next()) |raw| : (idx += 1) {
        n_lines += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse line.len;
            const name = std.mem.trim(u8, line[1..end], " \t");
            section = if (isOurSection(name)) .ugreen_link else null;
            if (section == want) {
                section_seen = true;
                last_in_section = idx;
            }
            continue;
        }
        if (section != want) continue;
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        last_in_section = idx;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..eq], " \t"), key_name)) present = true;
    }
    // A trailing newline gives one empty last element; do not emit an extra line for it.
    const ends_nl = text.len > 0 and text[text.len - 1] == '\n';
    const emit_lines = if (text.len == 0) 0 else if (ends_nl) n_lines - 1 else n_lines;

    if (!present and want == .top and last_in_section == null) {
        try out.print("{s}={s}\n", .{ key_name, value });
    }
    lines = std.mem.splitScalar(u8, text, '\n');
    section = .top;
    idx = 0;
    while (lines.next()) |raw| : (idx += 1) {
        if (idx >= emit_lines) break;
        const line = std.mem.trim(u8, raw, " \t\r");
        var replaced = false;
        if (line.len > 0 and line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse line.len;
            const name = std.mem.trim(u8, line[1..end], " \t");
            section = if (isOurSection(name)) .ugreen_link else null;
        } else if (section == want and line.len > 0 and line[0] != '#' and line[0] != ';') {
            if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..eq], " \t"), key_name)) {
                    try out.print("{s}={s}\n", .{ key_name, value });
                    replaced = true;
                }
            }
        }
        if (!replaced) try out.print("{s}\n", .{raw});
        if (!present and last_in_section != null and idx == last_in_section.?) {
            try out.print("{s}={s}\n", .{ key_name, value });
        }
    }
    if (!present and !section_seen) {
        if (emit_lines > 0) try out.writeAll("\n");
        try out.print("[ugreen-link]\n{s}={s}\n", .{ key_name, value });
    }
}

/// The largest config file read; its readers use `max_file_bytes + 1`-byte buffers. A larger file
/// is a problem, never cut off (a cut-off file written back would lose keys).
pub const max_file_bytes = 64 * 1024 - 1;
/// Room for what one `save` adds to a file (the ConfigVersion line, then the key's line).
const edit_headroom_bytes = 8 * 1024;

pub const too_large_message = std.fmt.comptimePrint("the config file is too large ({d} bytes at most)", .{max_file_bytes});
pub const result_too_large_message = std.fmt.comptimePrint("the file would be too large with this change ({d} bytes at most)", .{max_file_bytes});

pub const cannot_read_message = "the config file cannot be read";

/// Why the config file could not be read (shown by its errno name).
pub const ReadFailure = std.fs.File.OpenError || std.fs.File.ReadError;

pub const ReadError = error{TooLarge} || ReadFailure;

/// The text of the file at `p` ("" when it does not exist). `buf` holds at most `buf.len - 1`
/// bytes of text: a file that fills it is `TooLarge` (Zig 0.15's readFile returns the first
/// `buf.len` bytes of a larger file without an error).
pub fn readText(p: []const u8, buf: []u8) ReadError![]const u8 {
    const text = std.fs.cwd().readFile(p, buf) catch |e| switch (e) {
        error.FileNotFound => return "",
        else => |re| return re,
    };
    if (text.len >= buf.len) return error.TooLarge;
    return text;
}

/// A parsed file and its text (a slice of the caller's buffer; "" for a missing or unreadable file).
pub const Loaded = struct {
    parsed: Parsed,
    text: []const u8,
};

/// `loadFrom`, also returning the text.
pub fn load(p_opt: ?[]const u8, file_buf: []u8) Loaded {
    const p = p_opt orelse return .{ .parsed = .{}, .text = "" };
    const text = readText(p, file_buf[0..@min(file_buf.len, max_file_bytes + 1)]) catch |e| {
        var out = Parsed{};
        switch (e) {
            error.TooLarge => out.add(.{ .line = 0, .message = too_large_message }),
            else => |re| out.add(.{ .line = 0, .message = cannot_read_message, .detail = @errorName(re) }),
        }
        return .{ .parsed = out, .text = "" };
    };
    return .{ .parsed = parse(text), .text = text };
}

/// Read and parse the config file at `p` (`--config`, else `paths.configFile`, resolved once by
/// main). A missing file, or no path at all (neither XDG_CONFIG_HOME nor HOME), gives the defaults.
/// A file that cannot be read or is larger than `max_file_bytes` is a problem.
pub fn loadFrom(p_opt: ?[]const u8, file_buf: []u8) Parsed {
    return load(p_opt, file_buf).parsed;
}

pub const SaveError = error{ NoPath, WriteFailed, TooLarge, ResultTooLarge, NewerVersion } || ReadFailure;

/// Set one key in the file at `p` (null: no config path could be found, `NoPath`), creating the
/// file and its directory when needed. Written through a temporary file and rename. A file that
/// cannot be read returns its errno (a `ReadFailure`) and is left as it is. `TooLarge`: the file is
/// over `max_file_bytes` already; `ResultTooLarge`: it would be after this change.
pub fn save(p_opt: ?[]const u8, key: Key, value: []const u8) SaveError!void {
    const p = p_opt orelse return error.NoPath;
    var in_buf: [max_file_bytes + 1]u8 = undefined;
    const text = try readText(p, &in_buf);
    // Never rewrite a file this build cannot read (a newer or broken ConfigVersion).
    const parsed = parse(text);
    if (parsed.version_error != null) return error.NewerVersion;
    // A file without ConfigVersion gets it with this edit (migrated: it means the same).
    var ver_buf: [max_file_bytes + 1 + edit_headroom_bytes]u8 = undefined;
    var vw = std.Io.Writer.fixed(&ver_buf);
    const base = if (parsed.version == 0) blk: {
        withName(&vw, text, version_key, .ugreen_link, std.fmt.comptimePrint("{d}", .{constants.config_version})) catch return error.ResultTooLarge;
        break :blk vw.buffered();
    } else text;
    var out_buf: [max_file_bytes + 1 + 2 * edit_headroom_bytes]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);
    withKey(&w, base, key, value) catch return error.ResultTooLarge;
    if (w.buffered().len > max_file_bytes) return error.ResultTooLarge;
    if (std.fs.path.dirname(p)) |d| std.fs.cwd().makePath(d) catch return error.WriteFailed;
    var tbuf: [std.fs.max_path_bytes + 8]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tbuf, "{s}.tmp", .{p}) catch return error.NoPath;
    std.fs.cwd().writeFile(.{ .sub_path = tmp, .data = w.buffered() }) catch return error.WriteFailed;
    std.fs.cwd().rename(tmp, p) catch return error.WriteFailed;
}

/// The roots of RAM-backed or per-boot storage (lost at reboot).
const volatile_roots = [_][]const u8{ "/tmp", "/run", "/dev/shm" };

/// A path in RAM-backed or per-boot storage (lost at reboot): /tmp, /run, /dev/shm.
pub fn isVolatilePath(p: []const u8) bool {
    for (volatile_roots) |v| {
        if (std.mem.startsWith(u8, p, v) and (p.len == v.len or p[v.len] == '/')) return true;
    }
    return false;
}

/// Where the default PasteDir lives: $XDG_DOWNLOAD_DIR (environment, else the user-dirs.dirs
/// file), fallback $HOME/Downloads; plus "/ugreen-link". Null without a usable home.
pub const DownloadEnv = struct {
    xdg_download_dir: ?[]const u8 = null,
    home: ?[]const u8 = null,
    /// The contents of $XDG_CONFIG_HOME/user-dirs.dirs (or ~/.config/user-dirs.dirs).
    user_dirs: ?[]const u8 = null,
};

/// The folder of the default PasteDir inside the download folder.
const paste_folder = "ugreen-link";
/// The download folder under $HOME without an XDG setting.
const download_fallback = "Downloads";
/// The line of user-dirs.dirs that names the download folder.
const user_dirs_download_key = "XDG_DOWNLOAD_DIR=";
/// How user-dirs.dirs writes a folder under the home ("$HOME/Downloads"); alone it means disabled.
const user_dirs_home_prefix = "$HOME/";

pub fn defaultPasteBase(buf: []u8, env: DownloadEnv) ?[]const u8 {
    const home = env.home orelse return null;
    if (home.len == 0 or home[0] != '/') return null;
    if (env.xdg_download_dir) |d| if (d.len > 0 and d[0] == '/') return std.fmt.bufPrint(buf, "{s}/" ++ paste_folder, .{std.mem.trimRight(u8, d, "/")}) catch null;
    if (env.user_dirs) |text| {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (!std.mem.startsWith(u8, line, user_dirs_download_key)) continue;
            var v = std.mem.trim(u8, line[user_dirs_download_key.len..], " \t");
            if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') v = v[1 .. v.len - 1];
            // xdg-user-dirs: "$HOME/..." or an absolute path; "$HOME/" alone means disabled.
            if (std.mem.startsWith(u8, v, user_dirs_home_prefix) and v.len > user_dirs_home_prefix.len) {
                return std.fmt.bufPrint(buf, "{s}/{s}/" ++ paste_folder, .{ std.mem.trimRight(u8, home, "/"), std.mem.trimRight(u8, v[user_dirs_home_prefix.len..], "/") }) catch null;
            }
            if (v.len > 1 and v[0] == '/') return std.fmt.bufPrint(buf, "{s}/" ++ paste_folder, .{std.mem.trimRight(u8, v, "/")}) catch null;
            break;
        }
    }
    return std.fmt.bufPrint(buf, "{s}/" ++ download_fallback ++ "/" ++ paste_folder, .{std.mem.trimRight(u8, home, "/")}) catch null;
}

const testing = std.testing;

test "spec: a file with every key at its default reads as Config{}; the hotkey is capture's default" {
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    for ([_]Section{ .top, .ugreen_link }) |sec| {
        if (sec == .ugreen_link) try w.writeAll("[ugreen-link]\n");
        inline for (@typeInfo(Key).@"enum".fields) |f| {
            const k: Key = @enumFromInt(f.value);
            if (k.section() == sec) try w.print("{s}={s}\n", .{ f.name, k.default() });
        }
    }
    const p = parse(w.buffered());
    try testing.expect(p.ok());
    const d = Config{};
    inline for (@typeInfo(Config).@"struct".fields) |f| {
        if (@typeInfo(f.type) != .array) try testing.expectEqual(@field(d, f.name), @field(p.config, f.name));
    }
    try testing.expectEqual(capture.default_hotkey, d.return_hotkey.?);
}

test "fail fast (4.3): every problem is collected with its line, key, value and what is allowed; unknown keys in [ugreen-link] too" {
    const p = parse("BoundaryMode=9\nSomethingMacOS=1\n[ugreen-link]\nEdgeResistance=5000\nMousCrossing=1\nKmKey=2\nPointerScale=0.5\n[bad\n");
    try testing.expect(!p.ok());
    try testing.expectEqual(@as(usize, 5), p.n_problems);
    var b: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&b);
    try p.report(&w, "> ");
    const t = w.buffered();
    try testing.expect(std.mem.indexOf(u8, t, "> line 1: BoundaryMode=9: allowed left, right, top, down (or 0..3)\n") != null);
    try testing.expect(std.mem.indexOf(u8, t, "> line 4: EdgeResistance=5000: allowed 0..2000 (pixels)\n") != null);
    try testing.expect(std.mem.indexOf(u8, t, "> line 5: MousCrossing=1: unknown key") != null);
    try testing.expect(std.mem.indexOf(u8, t, "> line 6: KmKey=2: this key belongs at the top of the file") != null);
    try testing.expect(std.mem.indexOf(u8, t, "> line 8: unterminated section header") != null);
    // Unknown top-level keys belong to the macOS app: not a problem. Valid values still apply.
    try testing.expect(std.mem.indexOf(u8, t, "SomethingMacOS") == null);
    try testing.expectEqual(@as(u32, 50), p.config.pointer_scale_pct);
    // More than max_problems: counted.
    var many: [4096]u8 = undefined;
    var mw = std.Io.Writer.fixed(&many);
    try mw.writeAll("[ugreen-link]\n");
    for (0..max_problems + 3) |i| try mw.print("Nope{d}=1\n", .{i});
    const m = parse(mw.buffered());
    try testing.expectEqual(@as(usize, max_problems), m.n_problems);
    try testing.expectEqual(@as(usize, 3), m.more);
    // Every key says what it allows.
    inline for (@typeInfo(Key).@"enum".fields) |f| try testing.expect(std.mem.startsWith(u8, allowed(@enumFromInt(f.value)), "allowed "));
    // A file that cannot be read is a problem too (a directory here).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var fb: [1024]u8 = undefined;
    try testing.expect(!loadFrom(try tmp.dir.realpath(".", &pb), &fb).ok());
}

test "I-9: warnings beyond max_warnings are counted and reported as \"... and N more\"; the file is still used" {
    var buf: [4096]u8 = undefined;
    var bw = std.Io.Writer.fixed(&buf);
    try bw.writeAll("[ugreen-link]\n");
    for (0..max_warnings + 3) |_| try bw.writeAll("FileRateLimit=5\n");
    const p = parse(bw.buffered());
    try testing.expect(p.ok());
    try testing.expectEqual(@as(usize, max_warnings), p.n_warnings);
    try testing.expectEqual(@as(usize, 3), p.more_warnings);
    var b: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&b);
    try p.reportWarnings(&w, "> ");
    const t = w.buffered();
    try testing.expectEqual(@as(usize, max_warnings + 1), std.mem.count(u8, t, "\n"));
    try testing.expect(std.mem.indexOf(u8, t, std.fmt.comptimePrint("> line {d}: FileRateLimit=5: below the minimum", .{max_warnings + 1})) != null);
    try testing.expect(std.mem.endsWith(u8, t, "\n> ... and 3 more\n"));
}

/// A config of `size` bytes: `KmKey=2`, padding comments, and `[ugreen-link]` keys at the end.
fn bigConfig(buf: []u8, size: usize) []const u8 {
    const head = "KmKey=2\n";
    const tail = "[ugreen-link]\nMouseCrossing=1\nEdgeResistance=7\n";
    @memcpy(buf[0..head.len], head);
    var i: usize = head.len;
    while (i < size - tail.len) : (i += 1) buf[i] = if ((i + 1) % 64 == 0) '\n' else '#';
    buf[size - tail.len - 1] = '\n';
    @memcpy(buf[size - tail.len .. size], tail);
    return buf[0..size];
}

test "HR-1: a config file over the limit is a problem, never cut off; save refuses it and leaves it untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    const big = try testing.allocator.alloc(u8, 70 * 1000);
    defer testing.allocator.free(big);
    const text = bigConfig(big, big.len);
    try std.fs.cwd().writeFile(.{ .sub_path = p, .data = text });
    var fb: [64 * 1024]u8 = undefined;
    const l = loadFrom(p, &fb);
    try testing.expect(!l.ok());
    try testing.expectEqualStrings(too_large_message, l.problems[0].message);
    try testing.expectError(error.TooLarge, save(p, .KmKey, "3"));
    const back = try std.fs.cwd().readFileAlloc(testing.allocator, p, 1 << 20);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, text, back);
    // At the limit: read whole, the keys at the end apply.
    try std.fs.cwd().writeFile(.{ .sub_path = p, .data = bigConfig(big, max_file_bytes) });
    const at = loadFrom(p, &fb);
    try testing.expect(at.ok());
    try testing.expectEqual(@as(u32, 7), at.config.edge_resistance);
    // A save that would grow it past the limit is refused too.
    try testing.expectError(error.ResultTooLarge, save(p, .PasteDir, "/srv/in"));
}

test "HR-3: a line without = inside [ugreen-link] and any section other than [ugreen-link] are problems; top-level lines are the app's" {
    const p = parse("KmKey=2\nstray macOS words\n[ugreen-link]\nMouseCrossing\nEdgeResistance=9\n[ugreen_link]\nEdgeResistance=99999\n[Other]\nx\n");
    var b: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&b);
    try p.report(&w, "> ");
    const t = w.buffered();
    try testing.expectEqual(@as(usize, 3), p.n_problems);
    try testing.expect(std.mem.indexOf(u8, t, "> line 4: MouseCrossing: not a KEY=VALUE line") != null);
    try testing.expect(std.mem.indexOf(u8, t, "> line 6: [ugreen_link]: unknown section (the only section is [ugreen-link]") != null);
    try testing.expect(std.mem.indexOf(u8, t, "> line 8: [Other]: unknown section") != null);
    // The keys under a misspelled section are not read (nor reported one by one); the others apply.
    try testing.expectEqual(@as(u32, 9), p.config.edge_resistance);
    try testing.expect(std.mem.indexOf(u8, t, "stray") == null);
    try testing.expectEqual(protocol.KmKey.L_ALT, p.config.km_key.?);
    try testing.expect(parse("KmKey=1\n# [comment]\n[ ugreen-link ]\n; MouseCrossing\n").ok());
    // rawValue never takes a line without = for a key.
    try testing.expect(rawValue("[ugreen-link]\nLogLevel\n", .LogLevel) == null);
}

test "ConfigVersion (4.4): none = version 0, read as 1; a newer or broken one is an error that names the fix" {
    const old = parse("KmKey=2\n[ugreen-link]\nMouseCrossing=1\n");
    try testing.expectEqual(@as(u32, 0), old.version);
    try testing.expect(old.version_error == null);
    try testing.expect(old.config.mouse_crossing);
    const v1 = parse("[ugreen-link]\nConfigVersion=1\n");
    try testing.expectEqual(@as(u32, 1), v1.version);
    try testing.expect(v1.version_error == null);
    const newer = parse("[ugreen-link]\nMouseCrossing=1\nConfigVersion=2\n");
    try testing.expectEqual(@as(usize, 3), newer.version_error.?.line);
    try testing.expect(std.mem.indexOf(u8, newer.version_error.?.message, "newer ugreen-link") != null);
    try testing.expect(parse("[ugreen-link]\nConfigVersion=one\n").version_error != null);
    try testing.expect(parse("[ugreen-link]\nConfigVersion=0\n").version_error != null);
    // Only in [ugreen-link]: a top-level ConfigVersion is someone else's key.
    try testing.expect(parse("ConfigVersion=9\n").version_error == null);
}

test "ConfigVersion (4.4): a save adds it once, never rewrites a newer file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&cb, "{s}/config.ini", .{root});
    try save(p, .KmKey, "2");
    try save(p, .MouseCrossing, "1");
    var rb: [4096]u8 = undefined;
    try testing.expectEqualStrings("KmKey=2\n[ugreen-link]\nConfigVersion=1\nMouseCrossing=1\n", try std.fs.cwd().readFile(p, &rb));
    const newer = "[ugreen-link]\nConfigVersion=7\n";
    try std.fs.cwd().writeFile(.{ .sub_path = p, .data = newer });
    try testing.expectError(error.NewerVersion, save(p, .KmKey, "3"));
    try testing.expectEqualStrings(newer, try std.fs.cwd().readFile(p, &rb));
}

test "AllowExtendedKmKeys: off by default, on only in [ugreen-link]" {
    try testing.expect(!parse("").config.allow_extended_km_keys);
    try testing.expect(!parse("BoundaryMode=0\nClipboardMode=1\nFileMode=1\nKmKey=1\n").config.allow_extended_km_keys);
    try testing.expect(parse("KmKey=1\n[ugreen-link]\nAllowExtendedKmKeys=1\n").config.allow_extended_km_keys);
    try testing.expect(parse("[ugreen-link]\r\n  allowextendedkmkeys = true \r\n").config.allow_extended_km_keys);
    // Top-level or other sections do not count.
    try testing.expect(!parse("AllowExtendedKmKeys=1\n").config.allow_extended_km_keys);
    try testing.expect(!parse("[other]\nAllowExtendedKmKeys=1\n").config.allow_extended_km_keys);
    // Comments and explicit 0.
    try testing.expect(!parse("[ugreen-link]\n# AllowExtendedKmKeys=1\nAllowExtendedKmKeys=0\n").config.allow_extended_km_keys);
}

test "bad values warn and stay off" {
    const p = parse("[ugreen-link]\nAllowExtendedKmKeys=maybe\n");
    try testing.expect(!p.config.allow_extended_km_keys);
    try testing.expectEqual(@as(usize, 2), p.problems[0].line);
}

test "app keys: the macOS ini as written by updateSetupIni, any order, defaults" {
    const c = parse("BoundaryMode=2\nClipboardMode=0\nFileMode=2\nKmKey=6\n").config;
    try testing.expectEqual(@as(u32, 2), c.boundary_mode);
    try testing.expect(!c.clipboard_mode);
    try testing.expectEqual(@as(u32, 2), c.file_mode);
    try testing.expectEqual(protocol.KmKey.R_ALT, c.km_key.?);
    const d = parse("KmKey=8\nFileMode=0\n").config;
    try testing.expectEqual(@as(?protocol.KmKey, null), d.km_key);
    try testing.expectEqual(@as(u32, 0), d.file_mode);
    try testing.expectEqual(@as(u32, 0), d.boundary_mode);
    try testing.expect(d.clipboard_mode);
    // App keys inside [ugreen-link] do not count; out-of-range values warn and keep defaults.
    try testing.expectEqual(@as(u32, 0), parse("[ugreen-link]\nBoundaryMode=3\n").config.boundary_mode);
    const bad = parse("BoundaryMode=7\n");
    try testing.expectEqual(@as(u32, 0), bad.config.boundary_mode);
    try testing.expect(!bad.ok());
    try testing.expectEqual(protocol.KmKey.L_SHIFT, parse("").config.km_key.?);
}

test "value names: CLI names and ini numbers, case-insensitive" {
    try testing.expectEqualStrings("1", normalize(.BoundaryMode, "Right").?.file());
    try testing.expectEqualStrings("right", normalize(.BoundaryMode, "1").?.name());
    try testing.expectEqualStrings("3", normalize(.BoundaryMode, "down").?.file());
    try testing.expect(normalize(.BoundaryMode, "4") == null);
    try testing.expect(normalize(.BoundaryMode, "bottom") == null);
    try testing.expectEqualStrings("0", normalize(.ClipboardMode, "OFF").?.file());
    try testing.expectEqualStrings("2", normalize(.FileMode, "rename").?.file());
    try testing.expectEqualStrings("5", normalize(.KmKey, "r_shift").?.file());
    try testing.expectEqualStrings("R_SHIFT", normalize(.KmKey, "5").?.name());
    try testing.expectEqualStrings("11", normalize(.KmKey, "F1").?.file());
    try testing.expectEqualStrings("8", normalize(.KmKey, "none").?.file());
    try testing.expect(normalize(.KmKey, "SHIFT") == null);
    try testing.expectEqualStrings("1", normalize(.AllowExtendedKmKeys, "yes").?.file());
    try testing.expectEqualStrings("debug", normalize(.LogLevel, "DEBUG").?.file());
    try testing.expect(Key.parse("kmkey") == .KmKey);
    try testing.expect(Key.parse("Nope") == null);
}

fn edited(text: []const u8, key: Key, value: []const u8) ![]const u8 {
    const S = struct {
        var buf: [4096]u8 = undefined;
    };
    var w = std.Io.Writer.fixed(&S.buf);
    try withKey(&w, text, key, value);
    return w.buffered();
}

test "editing: replace in place, insert app keys after the last app key, create the section" {
    const mac = "BoundaryMode=0\nClipboardMode=1\nFileMode=1\nKmKey=1\n";
    try testing.expectEqualStrings("BoundaryMode=0\nClipboardMode=1\nFileMode=1\nKmKey=5\n", try edited(mac, .KmKey, "5"));
    try testing.expectEqualStrings("BoundaryMode=0\nClipboardMode=1\nFileMode=1\nKmKey=1\n\n[ugreen-link]\nLogLevel=debug\n", try edited(mac, .LogLevel, "debug"));
    try testing.expectEqualStrings("KmKey=2\n", try edited("", .KmKey, "2"));
    try testing.expectEqualStrings("[ugreen-link]\nAllowExtendedKmKeys=1\n", try edited("", .AllowExtendedKmKeys, "1"));
    // Missing app key with only a section in the file: inserted at the top.
    try testing.expectEqualStrings("BoundaryMode=3\n[ugreen-link]\nLogLevel=info\n", try edited("[ugreen-link]\nLogLevel=info\n", .BoundaryMode, "3"));
    // Section key appended to the existing section, before a following foreign section.
    try testing.expectEqualStrings("KmKey=1\n[ugreen-link]\nLogLevel=info\nMouseCrossing=0\n[other]\nx=1\n", try edited("KmKey=1\n[ugreen-link]\nLogLevel=info\n[other]\nx=1\n", .MouseCrossing, "0"));
    // App key after the section: replaced only at top level; the one in the section is kept.
    try testing.expectEqualStrings("KmKey=4\n# c\n[ugreen-link]\nKmKey=9\n", try edited("KmKey=1\n# c\n[ugreen-link]\nKmKey=9\n", .KmKey, "4"));
    // Unknown keys and comments are kept; no trailing newline in the input is fine.
    try testing.expectEqualStrings("Foo=bar\nKmKey=0\n", try edited("Foo=bar\nKmKey=1", .KmKey, "0"));
    // Round trip through the parser.
    try testing.expectEqual(protocol.KmKey.L_CTRL, parse(try edited(mac, .KmKey, "0")).config.km_key.?);
}

test "save writes through a temporary file and creates the directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var fbuf: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&fbuf, "{s}/sub/config.ini", .{root});
    try save(p, .KmKey, "6");
    try save(p, .BoundaryMode, "2");
    var rbuf: [1024]u8 = undefined;
    const c = loadFrom(p, &rbuf).config;
    try testing.expectEqual(protocol.KmKey.R_ALT, c.km_key.?);
    try testing.expectEqual(@as(u32, 2), c.boundary_mode);
    try testing.expectEqualStrings("6", rawValue(try std.fs.cwd().readFile(p, &rbuf), .KmKey).?);
}

test "AllowSocketHid: off by default, on only as [ugreen-link] AllowSocketHid=1" {
    try testing.expect(!parse("").config.allow_socket_hid);
    try testing.expect(!parse("AllowSocketHid=1\n").config.allow_socket_hid);
    try testing.expect(parse("[ugreen-link]\nAllowSocketHid=1\n").config.allow_socket_hid);
    try testing.expect(!parse("[ugreen-link]\nAllowSocketHid=0\n").config.allow_socket_hid);
    try testing.expectEqualStrings("1", normalize(.AllowSocketHid, "on").?.file());
}

test "mouse keys: defaults off, values parsed and bounded, bad values keep the default" {
    const d = parse("").config;
    try testing.expect(!d.mouse_crossing);
    try testing.expect(!d.mouse_crossing_unlinked);
    try testing.expectEqualSlices(u32, &.{ 54, 100 }, d.return_hotkey.?.slice());
    try testing.expect(!d.app_return_hotkey);
    try testing.expect(parse("[ugreen-link]\nReturnHotkey=none\n").config.return_hotkey == null);
    try testing.expect(parse("[ugreen-link]\nReturnHotkey=\n").config.return_hotkey == null);
    try testing.expect(parse("[ugreen-link]\nAppReturnHotkey=1\n").config.app_return_hotkey);
    try testing.expectEqual(@as(u32, 40), d.edge_resistance);
    try testing.expectEqual(@as(u32, 100), d.pointer_scale_pct);
    try testing.expectEqual(@as(u32, 15), d.scroll_step);
    try testing.expectEqual(@as(u32, 0), d.idle_release_s);
    const c = parse("[ugreen-link]\nMouseCrossing=1\nMouseCrossingUnlinked=on\nReturnHotkey=RCTRL+RSHIFT\nEdgeResistance=0\nPointerScale=0.75\nScrollStep=30\nIdleReleaseS=600\n").config;
    try testing.expect(c.mouse_crossing);
    try testing.expect(c.mouse_crossing_unlinked);
    try testing.expectEqualSlices(u32, &.{ 97, 54 }, c.return_hotkey.?.slice());
    try testing.expectEqual(@as(u32, 0), c.edge_resistance);
    try testing.expectEqual(@as(u32, 75), c.pointer_scale_pct);
    try testing.expectEqual(@as(u32, 30), c.scroll_step);
    try testing.expectEqual(@as(u32, 600), c.idle_release_s);
    // Top-level copies are ignored (the keys live in [ugreen-link]).
    try testing.expect(!parse("MouseCrossing=1\n").config.mouse_crossing);
    const bad = parse("[ugreen-link]\nEdgeResistance=5000\nPointerScale=20\nScrollStep=0\nReturnHotkey=A+B\nIdleReleaseS=-1\n");
    try testing.expect(!bad.ok());
    try testing.expectEqual(@as(u32, 40), bad.config.edge_resistance);
    try testing.expectEqual(@as(u32, 100), bad.config.pointer_scale_pct);
    try testing.expectEqual(@as(u32, 15), bad.config.scroll_step);
    try testing.expectEqualSlices(u32, &.{ 54, 100 }, bad.config.return_hotkey.?.slice()); // a bad value keeps the default
    try testing.expectEqual(@as(u32, 0), bad.config.idle_release_s);
}

test "mouse keys: normalized file values" {
    try testing.expectEqualStrings("1.00", normalize(.PointerScale, "1").?.file());
    try testing.expectEqualStrings("0.50", normalize(.PointerScale, "0.5").?.file());
    try testing.expectEqualStrings("2.25", normalize(.PointerScale, "2.25").?.file());
    try testing.expect(normalize(.PointerScale, "0.05") == null);
    try testing.expect(normalize(.PointerScale, "1.234") == null);
    try testing.expect(normalize(.PointerScale, "x") == null);
    try testing.expectEqualStrings("", normalize(.ReturnHotkey, "none").?.file());
    try testing.expectEqualStrings("LCTRL+F12", normalize(.ReturnHotkey, "LCTRL+F12").?.file());
    try testing.expect(normalize(.ReturnHotkey, "LCTRL") == null);
    try testing.expectEqualStrings("2000", normalize(.EdgeResistance, "2000").?.file());
    try testing.expect(normalize(.EdgeResistance, "2001") == null);
    try testing.expectEqualStrings("off", normalize(.MouseCrossingUnlinked, "0").?.name());
}

/// Overwrite a stretch of stack (what a dangling slice into a returned frame would show).
noinline fn clobberStack() void {
    var junk: [8192]u8 = undefined;
    @memset(&junk, 0xAA);
    std.mem.doNotOptimizeAway(&junk);
}

test "Value: the display name survives the copy for every key (no slice into a dead frame)" {
    const samples = [_]struct { Key, []const u8, []const u8 }{
        .{ .BoundaryMode, "top", "top" },
        .{ .ClipboardMode, "0", "off" },
        .{ .FileMode, "rename", "rename" },
        .{ .KmKey, "r_shift", "R_SHIFT" },
        .{ .KmKey, "none", "none" },
        .{ .AllowExtendedKmKeys, "1", "on" },
        .{ .AllowSocketHid, "0", "off" },
        .{ .AllowPeerCtrlAltDel, "1", "on" },
        .{ .ClipboardBackend, "wayland", "wayland" },
        .{ .AutoPasteDir, "/tmp/in", "/tmp/in" },
        .{ .PasteDir, "/home/u/In", "/home/u/In" },
        .{ .AllowVolatilePasteDir, "1", "on" },
        .{ .MouseCrossing, "on", "on" },
        .{ .MouseCrossingUnlinked, "0", "off" },
        .{ .AppReturnHotkey, "1", "on" },
        .{ .ReturnHotkey, "RSHIFT+RALT", "RSHIFT+RALT" },
        .{ .ReturnHotkey, "none", "none" },
        .{ .EdgeResistance, "25", "25" },
        .{ .PointerScale, "0.5", "0.50" },
        .{ .ScrollStep, "30", "30" },
        .{ .IdleReleaseS, "600", "600" },
        .{ .RearmAfterEscapeS, "0", "0" },
        .{ .MouseReportMs, "5", "5" },
        .{ .KeyRollover, "6", "6" },
        .{ .HoverGuard, "1", "on" },
        .{ .HidPiggyback, "no", "off" },
        .{ .ReceiverPacing, "0", "off" },
        .{ .FileIoPriority, "LOW", "low" },
        .{ .FileRateLimit, "off", "off" },
        .{ .FileRateLimit, "25", "25" },
        .{ .PeerScreen, "2560 x 1440", "2560x1440" },
        .{ .PeerScreen, "off", "off" },
        .{ .PeerPointerGain, "0.8", "0.80" },
        .{ .LogLevel, "debug", "debug" },
    };
    for (samples) |s| {
        const v = normalize(s[0], s[1]) orelse return error.TestUnexpectedResult;
        clobberStack();
        try testing.expectEqualStrings(s[2], v.name());
    }
    // Every key has a sample.
    inline for (@typeInfo(Key).@"enum".fields) |f| {
        var found = false;
        for (samples) |s| found = found or @intFromEnum(s[0]) == f.value;
        try testing.expect(found);
    }
}

test "RearmAfterEscapeS: 60 s by default, 0 = never, 0..86400; a bad value keeps the default" {
    try testing.expectEqual(@as(u32, 60), parse("").config.rearm_after_escape_s);
    try testing.expectEqualStrings("60", Key.RearmAfterEscapeS.default());
    try testing.expectEqual(@as(u32, 0), parse("[ugreen-link]\nRearmAfterEscapeS=0\n").config.rearm_after_escape_s);
    try testing.expectEqual(@as(u32, 300), parse("[ugreen-link]\nRearmAfterEscapeS=300\n").config.rearm_after_escape_s);
    const bad = parse("[ugreen-link]\nRearmAfterEscapeS=86401\n");
    try testing.expect(!bad.ok());
    try testing.expectEqual(@as(u32, 60), bad.config.rearm_after_escape_s);
    try testing.expectEqual(@as(u32, 60), parse("[ugreen-link]\nRearmAfterEscapeS=-1\n").config.rearm_after_escape_s);
}

test "PeerScreen and PeerPointerGain: parsed, bounded, off by default" {
    const d = parse("").config;
    try testing.expectEqual(@as(u32, 0), d.peer_w);
    try testing.expectEqual(@as(u32, 100), d.peer_gain_pct);
    const c = parse("[ugreen-link]\nPeerScreen=1920x1080\nPeerPointerGain=0.5\n").config;
    try testing.expectEqual(@as(u32, 1920), c.peer_w);
    try testing.expectEqual(@as(u32, 1080), c.peer_h);
    try testing.expectEqual(@as(u32, 50), c.peer_gain_pct);
    try testing.expect(normalize(.PeerScreen, "10x10") == null);
    try testing.expect(normalize(.PeerScreen, "1920") == null);
    try testing.expect(normalize(.PeerScreen, "70000x1080") == null);
    try testing.expectEqual(@as(u32, 0), parse("[ugreen-link]\nPeerScreen=off\n").config.peer_w);
}

test "PeerPointerGain and RearmAfterEscapeS: parsed and described from their own spec rows" {
    var b2: [64]u8 = undefined;
    inline for (.{ Key.PointerScale, Key.PeerPointerGain }) |key| {
        const r = comptime spec(key);
        var b: [16]u8 = undefined;
        inline for (.{ .{ r.min, r.min }, .{ r.max, r.max }, .{ r.min - 1, null }, .{ r.max + 1, null } }) |c| {
            const text = try std.fmt.bufPrint(&b, "{d}.{d:0>2}", .{ c[0] / hundredths, c[0] % hundredths });
            try testing.expectEqual(@as(?u32, c[1]), parseScalePct(key, text));
        }
        const want = try std.fmt.bufPrint(&b2, "allowed {d}.{d:0>2}..{d}.{d:0>2} (at most two decimals)", .{ r.min / hundredths, r.min % hundredths, r.max / hundredths, r.max % hundredths });
        try testing.expectEqualStrings(want, allowed(key));
    }
    inline for (.{ Key.IdleReleaseS, Key.RearmAfterEscapeS }) |key| {
        const r = comptime spec(key);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&b2, "allowed {d}..{d} (seconds; 0 = never)", .{ r.min, r.max }), allowed(key));
    }
    // Today's texts: the paired keys have the same ranges, so the same text.
    try testing.expectEqualStrings("allowed 0.10..10.00 (at most two decimals)", allowed(.PointerScale));
    try testing.expectEqualStrings("allowed 0.10..10.00 (at most two decimals)", allowed(.PeerPointerGain));
    try testing.expectEqualStrings("allowed 0..86400 (seconds; 0 = never)", allowed(.IdleReleaseS));
    try testing.expectEqualStrings("allowed 0..86400 (seconds; 0 = never)", allowed(.RearmAfterEscapeS));
}

test "flags (4.5): every config key is listed in docs/flags.md (as a flag with an owner and review date, or as a setting)" {
    const doc = @embedFile("flags_md");
    inline for (@typeInfo(Key).@"enum".fields) |f| {
        if (std.mem.indexOf(u8, doc, "`" ++ f.name ++ "`") == null) {
            std.debug.print("docs/flags.md does not list `{s}`\n", .{f.name});
            return error.TestUnexpectedResult;
        }
    }
    try checkFlagsDoc(doc);
}

/// "2027-03-31" at the start of `cell`: four digits, a month 01..12 and a day 01..31.
fn startsWithDate(cell: []const u8) bool {
    if (cell.len < 10 or cell[4] != '-' or cell[7] != '-') return false;
    for ([_]usize{ 0, 1, 2, 3, 5, 6, 8, 9 }) |i| if (!std.ascii.isDigit(cell[i])) return false;
    const month = std.fmt.parseInt(u8, cell[5..7], 10) catch return false;
    const day = std.fmt.parseInt(u8, cell[8..10], 10) catch return false;
    return month >= 1 and month <= 12 and day >= 1 and day <= 31;
}

/// A backticked word that looks like a config key: a capital letter, then letters and digits.
fn looksLikeKey(word: []const u8) bool {
    if (word.len < 2 or !std.ascii.isUpper(word[0])) return false;
    for (word) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

/// docs/flags.md (guidelines 4.5): in the flag tables (the sections up to "Permanent settings"),
/// every row has an Owner and a Review cell that starts with a date; every backticked word in the
/// file that looks like a config key is one.
fn checkFlagsDoc(doc: []const u8) !void {
    var lines = std.mem.splitScalar(u8, doc, '\n');
    var in_flags = false;
    var owner_col: ?usize = null;
    var review_col: ?usize = null;
    var rows: usize = 0;
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        if (std.mem.startsWith(u8, line, "## ")) {
            in_flags = std.mem.indexOf(u8, line, "flags") != null;
            owner_col = null;
            review_col = null;
            continue;
        }
        if (!in_flags or !std.mem.startsWith(u8, line, "|")) continue;
        var cells: [12][]const u8 = undefined;
        var nc: usize = 0;
        var it = std.mem.splitScalar(u8, std.mem.trim(u8, line, "| "), '|');
        while (it.next()) |c| {
            if (nc == cells.len) return error.TestUnexpectedResult;
            cells[nc] = std.mem.trim(u8, c, " ");
            nc += 1;
        }
        if (std.mem.startsWith(u8, cells[0], "---")) continue;
        if (!std.mem.startsWith(u8, cells[0], "`")) {
            for (cells[0..nc], 0..) |c, i| {
                if (std.mem.eql(u8, c, "Owner")) owner_col = i;
                if (std.mem.eql(u8, c, "Review")) review_col = i;
            }
            continue;
        }
        const oc = owner_col orelse {
            std.debug.print("docs/flags.md line {d}: the table has no Owner column\n", .{n});
            return error.TestUnexpectedResult;
        };
        const rc = review_col orelse {
            std.debug.print("docs/flags.md line {d}: the table has no Review column\n", .{n});
            return error.TestUnexpectedResult;
        };
        if (oc >= nc or rc >= nc or cells[oc].len == 0 or !startsWithDate(cells[rc])) {
            std.debug.print("docs/flags.md line {d}: a flag needs an owner and a review date (YYYY-MM-DD): {s}\n", .{ n, line });
            return error.TestUnexpectedResult;
        }
        rows += 1;
    }
    if (rows == 0) return error.TestUnexpectedResult;
    var ticks = std.mem.splitScalar(u8, doc, '`');
    var inside = false;
    while (ticks.next()) |span| : (inside = !inside) {
        if (!inside or !looksLikeKey(span)) continue;
        if (Key.parse(span) == null) {
            std.debug.print("docs/flags.md: `{s}` looks like a config key but config.Key has none\n", .{span});
            return error.TestUnexpectedResult;
        }
    }
}

test "flags (4.5): the docs check refuses a flag without an owner or a date, and a listed key that does not exist" {
    try checkFlagsDoc("## Risk flags\n\n| Key | Owner | Review |\n|---|---|---|\n| `AllowSocketHid` | user | 2027-03-31: note |\n");
    const bad = [_][]const u8{
        "## Risk flags\n\n| Key | Owner | Review |\n|---|---|---|\n| `AllowSocketHid` | user | after the hardware test |\n",
        "## Risk flags\n\n| Key | Owner | Review |\n|---|---|---|\n| `AllowSocketHid` |  | 2027-03-31 |\n",
        "## Risk flags\n\n| Key | Review |\n|---|---|\n| `AllowSocketHid` | 2027-03-31 |\n",
        "## Risk flags\n\n| Key | Owner | Review |\n|---|---|---|\n| `AllowSocketHid` | user | 2027-13-31 |\n",
        "## Risk flags\n\n| Key | Owner | Review |\n|---|---|---|\n| `AllowSocketHid` | user | 2027-03-31 |\n\n## Permanent settings\n\n`LogLevel`, `NoSuchKey`.\n",
    };
    for (bad) |d| try testing.expectError(error.TestUnexpectedResult, checkFlagsDoc(d));
    // Switches written with their command are not keys; settings need no date.
    try checkFlagsDoc("## Risk flags\n\n| Key | Owner | Review |\n|---|---|---|\n| `daemon --trace-payloads` | user | 2027-03-31 |\n\n## Permanent settings (no review date)\n\n`LogLevel`\n");
}

test "docs: every config key is in docs/cli-spec.md section 4 (as a KEY= line of the example file)" {
    const doc = @embedFile("cli_spec_md");
    const start = std.mem.indexOf(u8, doc, "\n## 4. Config file") orelse return error.TestUnexpectedResult;
    const len = std.mem.indexOf(u8, doc[start + 1 ..], "\n## ") orelse doc.len - start - 1;
    const sec = doc[start .. start + 1 + len];
    inline for (@typeInfo(Key).@"enum".fields) |f| {
        if (std.mem.indexOf(u8, sec, "\n" ++ f.name ++ "=") == null and std.mem.indexOf(u8, sec, "\n# " ++ f.name ++ "=") == null) {
            std.debug.print("docs/cli-spec.md section 4 has no {s}= line\n", .{f.name});
            return error.TestUnexpectedResult;
        }
    }
}

test "ClipboardBackend is stored" {
    try testing.expectEqual(.auto, parse("").config.clipboard_backend);
    try testing.expectEqual(.none, parse("[ugreen-link]\nClipboardBackend=none\n").config.clipboard_backend);
    try testing.expectEqual(.wayland, parse("[ugreen-link]\nClipboardBackend=Wayland\n").config.clipboard_backend);
    // Not built: refused with the hint, not quietly treated as none (4.5).
    const x = parse("[ugreen-link]\nClipboardBackend=x11\n");
    try testing.expect(!x.ok());
    try testing.expect(std.mem.indexOf(u8, x.problems[0].message, "no X11 backend is built") != null);
    try testing.expect(normalize(.ClipboardBackend, "x11") == null);
}

test "AutoPasteDir and FileMode are stored" {
    const c = parse("[ugreen-link]\nAutoPasteDir=/home/u/Incoming\n").config;
    try testing.expectEqualStrings("/home/u/Incoming", c.autoPasteDir().?);
    try testing.expect(parse("").config.autoPasteDir() == null);
    try testing.expectEqual(@as(u8, 2), parse("FileMode=2\n").config.filePolicy());
    try testing.expectEqual(@as(u8, 1), parse("").config.filePolicy());
}

test "MouseReportMs: 4..20, default 10" {
    try testing.expectEqual(@as(u32, 10), parse("").config.mouse_report_ms);
    try testing.expectEqual(@as(u32, 5), parse("[ugreen-link]\nMouseReportMs=5\n").config.mouse_report_ms);
    try testing.expect(normalize(.MouseReportMs, "3") == null);
    try testing.expect(normalize(.MouseReportMs, "21") == null);
    try testing.expectEqualStrings("4", normalize(.MouseReportMs, "4").?.file());
}

test "FileIoPriority (idle | low | normal, default idle) and FileRateLimit (MB/s, 0 = off, 10..10000, default 50) in [ugreen-link]" {
    const d = parse("").config;
    try testing.expectEqual(throttle.IoLevel.idle, d.file_io_priority);
    try testing.expectEqual(@as(u32, 50), d.file_rate_limit);
    try testing.expectEqualStrings("idle", Key.FileIoPriority.default());
    try testing.expectEqualStrings("50", Key.FileRateLimit.default());
    try testing.expectEqual(Section.ugreen_link, Key.FileIoPriority.section());
    try testing.expectEqual(Section.ugreen_link, Key.FileRateLimit.section());
    const c = parse("[ugreen-link]\nFileIoPriority=normal\nFileRateLimit=0\n").config;
    try testing.expectEqual(throttle.IoLevel.normal, c.file_io_priority);
    try testing.expectEqual(@as(u32, 0), c.file_rate_limit);
    try testing.expectEqual(throttle.IoLevel.low, parse("[ugreen-link]\nFileIoPriority=low\n").config.file_io_priority);
    try testing.expectEqual(@as(u32, 10000), parse("[ugreen-link]\nFileRateLimit=10000\n").config.file_rate_limit);
    try testing.expectEqual(@as(u32, 10), parse("[ugreen-link]\nFileRateLimit=10\n").config.file_rate_limit);
    // Below 10 MB/s the receiver's HID would wait up to about 1 s per packet (G8-P3): `config set`
    // refuses it; an older file's 1..9 is read as 10 with a warning (G9-C1).
    try testing.expect(normalize(.FileRateLimit, "1") == null);
    // Invalid values: the default, with a warning.
    const bad = parse("[ugreen-link]\nFileRateLimit=10001\nFileIoPriority=realtime\n");
    try testing.expectEqual(@as(u32, 50), bad.config.file_rate_limit);
    try testing.expectEqual(throttle.IoLevel.idle, bad.config.file_io_priority);
    try testing.expect(!bad.ok());
    try testing.expectEqual(@as(u32, 50), parse("FileRateLimit=5\n").config.file_rate_limit); // wrong section
    try testing.expectEqualStrings("0", normalize(.FileRateLimit, "off").?.file());
    try testing.expectEqualStrings("0", normalize(.FileRateLimit, "unlimited").?.file());
    try testing.expect(normalize(.FileRateLimit, "-1") == null);
    try testing.expect(normalize(.FileRateLimit, "2.5") == null);
    try testing.expect(normalize(.FileRateLimit, "10001") == null);
    try testing.expectEqualStrings("normal", normalize(.FileIoPriority, "Normal").?.file());
    try testing.expect(normalize(.FileIoPriority, "rt") == null);
}

test "G9-C1: FileRateLimit 1..9 in a file is read as 10 with a warning naming the line and both values, not a problem" {
    for ([_][]const u8{ "1", "5", "9", " 9" }) |old| {
        var tb: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&tb, "KmKey=1\n[ugreen-link]\nConfigVersion=1\nFileRateLimit={s}\n", .{old});
        const p = parse(text);
        try testing.expect(p.ok());
        try testing.expectEqual(@as(u32, 10), p.config.file_rate_limit);
        try testing.expectEqual(@as(usize, 1), p.n_warnings);
        var b: [512]u8 = undefined;
        var w = std.Io.Writer.fixed(&b);
        try p.reportWarnings(&w, "> ");
        var want_b: [160]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_b, "> line 4: FileRateLimit={s}: below the minimum of 10 MB/s: read as 10 (`ugreen-link config set FileRateLimit 10` updates the file)\n", .{std.mem.trim(u8, old, " ")});
        try testing.expectEqualStrings(want, w.buffered());
    }
    // 0 (off), 10 and up: no warning; other bad values stay problems.
    for ([_][]const u8{ "[ugreen-link]\nFileRateLimit=0\n", "[ugreen-link]\nFileRateLimit=10\n", "" }) |t| try testing.expectEqual(@as(usize, 0), parse(t).n_warnings);
    try testing.expect(!parse("[ugreen-link]\nFileRateLimit=-3\n").ok());
    try testing.expect(!parse("[ugreen-link]\nFileRateLimit=10001\n").ok());
    try testing.expect(migrateValue(.FileRateLimit, "fast") == null);
    try testing.expect(migrateValue(.EdgeResistance, "5") == null);
}

test "LogLevel: default warn; error, warn, info, debug (any case) are read, no warning; a bad value is a problem" {
    try testing.expectEqual(logging.Level.warn, parse("").config.log_level);
    try testing.expectEqualStrings("warn", Key.LogLevel.default());
    const p = parse("[ugreen-link]\nLogLevel=DEBUG\nEdgeResistance=9\n");
    try testing.expect(p.ok());
    try testing.expectEqual(@as(usize, 0), p.n_warnings);
    try testing.expectEqual(logging.Level.debug, p.config.log_level);
    try testing.expectEqual(@as(u32, 9), p.config.edge_resistance);
    try testing.expectEqual(logging.Level.err, parse("[ugreen-link]\nLogLevel=error\n").config.log_level);
    try testing.expectEqual(logging.Level.info, parse("[ugreen-link]\nLogLevel=info\n").config.log_level);
    try testing.expectEqual(logging.Level.warn, parse("[ugreen-link]\nLogLevel=warn\n").config.log_level);
    const bad = parse("[ugreen-link]\nLogLevel=loud\n");
    try testing.expect(!bad.ok());
    var b: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&b);
    try bad.report(&w, "> ");
    try testing.expectEqualStrings("> line 2: LogLevel=loud: allowed error, warn, info, debug\n", w.buffered());
    try testing.expect(normalize(.LogLevel, "warning") == null);
    try testing.expectEqualStrings("error", normalize(.LogLevel, "Error").?.file());
}

test "HidPiggyback: on by default (the app's GlIssueScsiCommand @0x8d22); 0 turns it off" {
    try testing.expect(parse("").config.hid_piggyback);
    try testing.expectEqualStrings("1", Key.HidPiggyback.default());
    try testing.expect(!parse("[ugreen-link]\nHidPiggyback=0\n").config.hid_piggyback);
    try testing.expect(parse("[ugreen-link]\nHidPiggyback=1\n").config.hid_piggyback);
    try testing.expect(parse("HidPiggyback=0\n").config.hid_piggyback); // wrong section
    try testing.expect(parse("[ugreen-link]\nHidPiggyback=2\n").config.hid_piggyback); // invalid: default
    try testing.expectEqualStrings("0", normalize(.HidPiggyback, "off").?.file());
    try testing.expectEqualStrings("1", normalize(.HidPiggyback, "yes").?.file());
    try testing.expect(normalize(.HidPiggyback, "2") == null);
    try testing.expectEqual(Section.ugreen_link, Key.HidPiggyback.section());
}

test "ReceiverPacing: on by default (user decision R5 (a)); 0 turns it off" {
    try testing.expect(parse("").config.receiver_pacing);
    try testing.expectEqualStrings("1", Key.ReceiverPacing.default());
    try testing.expect(!parse("[ugreen-link]\nReceiverPacing=0\n").config.receiver_pacing);
    try testing.expect(parse("[ugreen-link]\nReceiverPacing=1\n").config.receiver_pacing);
    try testing.expect(parse("ReceiverPacing=0\n").config.receiver_pacing); // wrong section
    try testing.expect(parse("[ugreen-link]\nReceiverPacing=2\n").config.receiver_pacing); // invalid: default
    try testing.expectEqualStrings("0", normalize(.ReceiverPacing, "off").?.file());
    try testing.expectEqual(Section.ugreen_link, Key.ReceiverPacing.section());
}

test "AllowPeerCtrlAltDel: off by default" {
    try testing.expect(!parse("[ugreen-link]\nAllowPeerCtrlAltDel=0\n").config.allow_peer_cad);
    try testing.expectEqualStrings("0", Key.AllowPeerCtrlAltDel.default());
    try testing.expect(!parse("").config.allow_peer_cad);
    try testing.expect(parse("[ugreen-link]\nAllowPeerCtrlAltDel=1\n").config.allow_peer_cad);
}

test "AutoPasteDir must be absolute and fit (gate P3 F-9); MouseReportMs out of range is the default" {
    const rel = parse("[ugreen-link]\nAutoPasteDir=Incoming\n");
    try testing.expect(rel.config.autoPasteDir() == null);
    try testing.expect(!rel.ok());
    var long: [300]u8 = undefined;
    @memset(&long, 'a');
    long[0] = '/';
    var text: [400]u8 = undefined;
    const t = try std.fmt.bufPrint(&text, "[ugreen-link]\nAutoPasteDir={s}\n", .{long});
    try testing.expect(parse(t).config.autoPasteDir() == null);
    try testing.expectEqual(@as(u32, 10), parse("[ugreen-link]\nMouseReportMs=1\n").config.mouse_report_ms);
    try testing.expectEqual(@as(u32, 10), parse("[ugreen-link]\nMouseReportMs=50\n").config.mouse_report_ms);
}

test "KeyRollover: 6 or 1, default 6 (user decision; hardware-proven)" {
    try testing.expectEqual(@as(u8, 6), parse("").config.key_rollover);
    try testing.expectEqualStrings("6", Key.KeyRollover.default());
    try testing.expectEqual(@as(u8, 6), parse("[ugreen-link]\nKeyRollover=6\n").config.key_rollover);
    // The explicit opt-out (gate P3 r5 G5-K1): exactly what `config set KeyRollover 1` writes.
    try testing.expectEqual(@as(u8, 1), parse("[ugreen-link]\nKeyRollover=1\n").config.key_rollover);
    try testing.expectEqual(@as(u8, 6), parse("[ugreen-link]\nKeyRollover=3\n").config.key_rollover);
    try testing.expectEqual(@as(u8, 6), parse("KeyRollover=1\n").config.key_rollover); // wrong section
    try testing.expect(normalize(.KeyRollover, "2") == null);
    try testing.expectEqualStrings("6", normalize(.KeyRollover, "6").?.file());
}

test "HoverGuard: on by default (user decision, hardware-proven on KDE); 0 is the opt-out" {
    try testing.expect(parse("").config.hover_guard);
    try testing.expect(parse("[ugreen-link]\nHoverGuard=1\n").config.hover_guard);
    try testing.expect(!parse("[ugreen-link]\nHoverGuard=0\n").config.hover_guard);
    try testing.expect(parse("HoverGuard=0\n").config.hover_guard); // wrong section: default
    try testing.expectEqualStrings("1", Key.HoverGuard.default());
}

test "PasteDir: absolute only; volatile paths; the XDG download default" {
    const c = parse("[ugreen-link]\nPasteDir=/home/u/In\nAllowVolatilePasteDir=1\n").config;
    try testing.expectEqualStrings("/home/u/In", c.pasteDir().?);
    try testing.expect(c.allow_volatile_paste_dir);
    try testing.expect(parse("").config.pasteDir() == null);
    try testing.expect(!parse("").config.allow_volatile_paste_dir);
    try testing.expect(parse("[ugreen-link]\nPasteDir=In\n").config.pasteDir() == null);
    try testing.expect(normalize(.PasteDir, "relative/dir") == null);
    for ([_][]const u8{ "/tmp", "/tmp/x", "/run/user/1000/x", "/dev/shm/a" }) |p| try testing.expect(isVolatilePath(p));
    for ([_][]const u8{ "/tmpx", "/home/u/tmp", "/runner", "/" }) |p| try testing.expect(!isVolatilePath(p));
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("/data/dl/ugreen-link", defaultPasteBase(&b, .{ .home = "/home/u", .xdg_download_dir = "/data/dl/" }).?);
    try testing.expectEqualStrings("/home/u/Téléchargements/ugreen-link", defaultPasteBase(&b, .{ .home = "/home/u", .user_dirs = "# comment\nXDG_DESKTOP_DIR=\"$HOME/Desktop\"\nXDG_DOWNLOAD_DIR=\"$HOME/Téléchargements\"\n" }).?);
    try testing.expectEqualStrings("/srv/d/ugreen-link", defaultPasteBase(&b, .{ .home = "/home/u", .user_dirs = "XDG_DOWNLOAD_DIR=\"/srv/d\"\n" }).?);
    try testing.expectEqualStrings("/home/u/Downloads/ugreen-link", defaultPasteBase(&b, .{ .home = "/home/u", .user_dirs = "XDG_DOWNLOAD_DIR=\"$HOME/\"\n" }).?);
    try testing.expectEqualStrings("/home/u/Downloads/ugreen-link", defaultPasteBase(&b, .{ .home = "/home/u/" }).?);
    try testing.expect(defaultPasteBase(&b, .{}) == null);
    try testing.expect(defaultPasteBase(&b, .{ .home = "rel" }) == null);
}
