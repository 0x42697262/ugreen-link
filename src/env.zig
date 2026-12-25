//! The process environment, read once at the entry (guidelines 4.3): `main` calls
//! `Env.fromProcess()` and passes the result down; no other code calls getenv. Tests build an
//! `Env` literal instead of setting variables. Derived paths are in `paths.zig`.

const std = @import("std");

/// The environment variables ugreen-link reads; null = unset. Values are kept as found (an
/// empty value stays ""): each user applies its own rule for empty or relative values.
pub const Env = struct {
    /// $HOME: the config file, the restore token, dragprobe's cache and the default PasteDir
    /// fallbacks (`paths.zig`, daemon `pasteBase`).
    home: ?[]const u8 = null,
    /// $XDG_CONFIG_HOME: the config file (`paths.configFile`) and user-dirs.dirs
    /// (`paths.userDirsFile`).
    xdg_config_home: ?[]const u8 = null,
    /// $XDG_STATE_HOME: the portal restore token (`paths.restoreToken`).
    xdg_state_home: ?[]const u8 = null,
    /// $XDG_CACHE_HOME: dragprobe's drop staging folder (`paths.cacheHome`).
    xdg_cache_home: ?[]const u8 = null,
    /// $XDG_RUNTIME_DIR: the control socket (`paths.controlSocket`), the D-Bus session bus
    /// (`dbus.sessionAddress`) and the Wayland socket (`wayland_clip.socketPath`).
    xdg_runtime_dir: ?[]const u8 = null,
    /// $XDG_DOWNLOAD_DIR: the default PasteDir (`config.defaultPasteBase`).
    xdg_download_dir: ?[]const u8 = null,
    /// $XDG_CURRENT_DESKTOP: KDE / Hyprland session detection (daemon hover guard and capture).
    xdg_current_desktop: ?[]const u8 = null,
    /// $KDE_FULL_SESSION: KDE session detection (daemon hover guard).
    kde_full_session: ?[]const u8 = null,
    /// $HYPRLAND_INSTANCE_SIGNATURE: Hyprland session detection (daemon capture).
    hyprland_instance_signature: ?[]const u8 = null,
    /// $DBUS_SESSION_BUS_ADDRESS: the session bus for the InputCapture portal (`portal.zig`).
    dbus_session_bus_address: ?[]const u8 = null,
    /// $WAYLAND_DISPLAY: the compositor socket (`wayland_clip`, `hoverguard`, `dragprobe`).
    wayland_display: ?[]const u8 = null,
    /// $WAYLAND_SOCKET: an inherited compositor fd (`wayland_clip`, `dragprobe`).
    wayland_socket: ?[]const u8 = null,
    /// $UGREEN_LINK_SOCKET: the control socket (`paths.controlSocket`).
    ugreen_link_socket: ?[]const u8 = null,
    /// $TZ: the zone of the local time in paste folder names (`localtime.nowStamp`).
    tz: ?[]const u8 = null,

    /// Every field from the process environment. The only getenv call in src/.
    pub fn fromProcess() Env {
        var e = Env{};
        inline for (@typeInfo(Env).@"struct".fields) |f| {
            @field(e, f.name) = std.posix.getenv(comptime varName(f.name));
        }
        return e;
    }
};

/// The variable name of a field: upper case (`xdg_config_home` -> `XDG_CONFIG_HOME`).
fn varName(comptime field: []const u8) []const u8 {
    comptime {
        var name: [field.len]u8 = undefined;
        for (field, 0..) |c, i| name[i] = std.ascii.toUpper(c);
        const out = name;
        return &out;
    }
}

const testing = std.testing;

test "varName: every field maps to its upper-case variable" {
    try testing.expectEqualStrings("XDG_CONFIG_HOME", comptime varName("xdg_config_home"));
    try testing.expectEqualStrings("TZ", comptime varName("tz"));
    try testing.expectEqualStrings("HYPRLAND_INSTANCE_SIGNATURE", comptime varName("hyprland_instance_signature"));
}

test "fromProcess reads HOME as getenv does" {
    // Reading is allowed here (this is the file that owns it); the test only compares.
    const e = Env.fromProcess();
    const want = std.posix.getenv("HOME");
    try testing.expectEqual(want == null, e.home == null);
    if (want) |w| try testing.expectEqualStrings(w, e.home.?);
}

/// The ways to read the environment that the lint refuses outside env.zig: the getenv family,
/// the `environ` block through any alias (`std.os.environ`, `os.environ`, `std.c.environ`, an
/// `@extern` named "environ") and the procfs copy (`/proc/self/environ`, `/proc/PID/environ`).
const env_access = [_][]const u8{ "getenv(", "getenvZ(", "getEnvVarOwned(", "getEnvMap(", "hasEnvVar", ".environ", "\"environ\"", "/environ" };

/// The first forbidden way of reading the environment in `src`, or null.
fn envAccess(src: []const u8) ?[]const u8 {
    for (env_access) |needle| {
        if (std.mem.indexOf(u8, src, needle) != null) return needle;
    }
    return null;
}

test "the env lint catches environ through an alias and the procfs copy (HR-9)" {
    const samples = [_][]const u8{
        "const x = std.os.environ;",
        "const os = std.os;\nconst e = os.environ;",
        "const c = std.c;\n_ = c.environ;",
        "const e = @extern([*:null]?[*:0]u8, .{ .name = \"environ\" });",
        "const f = try std.fs.openFileAbsolute(\"/proc/self/environ\", .{});",
        "var b: [64]u8 = undefined;\n_ = try std.fmt.bufPrint(&b, \"/proc/{d}/environ\", .{pid});",
        "_ = std.posix.getenv(\"HOME\");",
    };
    for (samples) |s| try testing.expect(envAccess(s) != null);
    try testing.expect(envAccess("/// The environment, read once by main.\nconst Env = @import(\"env.zig\").Env;") == null);
}

test "only env.zig reads the environment" {
    // Every src/*.zig file (listed by build.zig), as transport.zig's bus lint does. Tests build
    // an Env literal; they do not read the environment either.
    const files = @import("lint_files").src_files;
    comptime var checked = 0;
    inline for (files) |name| {
        if (comptime std.mem.eql(u8, name, "env.zig")) continue;
        checked += 1;
        if (envAccess(@embedFile(name))) |needle| {
            std.debug.print("{s} contains '{s}': only env.zig reads the environment (pass an env.Env)\n", .{ name, needle });
            return error.TestUnexpectedResult;
        }
    }
    inline for (.{ "main.zig", "daemon.zig", "ipc.zig", "paths.zig" }) |want| {
        comptime var found = false;
        inline for (files) |name| found = found or comptime std.mem.eql(u8, name, want);
        try testing.expect(found);
    }
    try testing.expectEqual(files.len - 1, checked);
}
