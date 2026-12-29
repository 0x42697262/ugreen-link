// SPDX-License-Identifier: GPL-3.0-or-later
//! Paths derived from the environment (guidelines 4.3): pure functions of an `env.Env` and a
//! buffer, so every rule about unset, empty or relative values is in one place and tested with
//! literal values.

const std = @import("std");
const Env = @import("env.zig").Env;

/// A directory only the owner may enter (the socket directory, the token directory, paste
/// folders).
pub const dir_private: std.posix.mode_t = 0o700;
/// A file only the owner may read and write (the restore token, the control socket node).
pub const file_private: std.posix.mode_t = 0o600;
/// A directory a file paste makes (the umask applies).
pub const dir_public: std.posix.mode_t = 0o755;
/// A file a file paste makes (the umask applies).
pub const file_public: std.posix.mode_t = 0o644;
/// The group and other permission bits (a private directory has none of them).
pub const group_other_bits: std.posix.mode_t = 0o077;
/// The umask while the control socket is bound, so the node is `file_private` from the start.
pub const socket_umask: std.posix.mode_t = 0o177;

/// The config file: $XDG_CONFIG_HOME/ugreen-link/config.ini (when non-empty), else
/// $HOME/.config/ugreen-link/config.ini; null when neither is set (or `buf` is too small).
pub fn configFile(e: Env, buf: []u8) ?[]const u8 {
    if (e.xdg_config_home) |x| if (x.len > 0)
        return std.fmt.bufPrint(buf, "{s}/ugreen-link/config.ini", .{x}) catch null;
    const home = e.home orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/ugreen-link/config.ini", .{home}) catch null;
}

/// The portal's single-use restore token: $XDG_STATE_HOME/ugreen-link/inputcapture.token (when
/// absolute), else $HOME/.local/state/ugreen-link/inputcapture.token; null without a non-empty
/// $HOME.
pub fn restoreToken(e: Env, buf: []u8) ?[]const u8 {
    if (e.xdg_state_home) |s| if (s.len > 0 and s[0] == '/')
        return std.fmt.bufPrint(buf, "{s}/ugreen-link/inputcapture.token", .{s}) catch null;
    const home = e.home orelse return null;
    if (home.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/.local/state/ugreen-link/inputcapture.token", .{home}) catch null;
}

/// The control socket without `--socket`: $UGREEN_LINK_SOCKET > $XDG_RUNTIME_DIR/ugreen-link/
/// control.sock > /tmp/ugreen-link-`uid`/control.sock (empty values are skipped).
pub fn controlSocket(e: Env, buf: []u8, uid: std.posix.uid_t) error{NoSpaceLeft}![]const u8 {
    if (e.ugreen_link_socket) |s| if (s.len > 0) return std.fmt.bufPrint(buf, "{s}", .{s});
    if (e.xdg_runtime_dir) |x| if (x.len > 0) return std.fmt.bufPrint(buf, "{s}/ugreen-link/control.sock", .{x});
    return std.fmt.bufPrint(buf, "/tmp/ugreen-link-{d}/control.sock", .{uid});
}

/// The user-dirs.dirs file (for the default PasteDir): $XDG_CONFIG_HOME/user-dirs.dirs when set,
/// else $HOME/.config/user-dirs.dirs; null without $HOME (or when `buf` is too small).
pub fn userDirsFile(e: Env, buf: []u8) ?[]const u8 {
    const home = e.home orelse return null;
    if (e.xdg_config_home) |x| return std.fmt.bufPrint(buf, "{s}/user-dirs.dirs", .{x}) catch null;
    return std.fmt.bufPrint(buf, "{s}/.config/user-dirs.dirs", .{home}) catch null;
}

const testing = std.testing;

test "configFile: XDG_CONFIG_HOME when non-empty, else HOME, else none" {
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("/x/ugreen-link/config.ini", configFile(.{ .xdg_config_home = "/x", .home = "/h" }, &b).?);
    try testing.expectEqualStrings("/h/.config/ugreen-link/config.ini", configFile(.{ .xdg_config_home = "", .home = "/h" }, &b).?);
    try testing.expectEqualStrings("/h/.config/ugreen-link/config.ini", configFile(.{ .home = "/h" }, &b).?);
    // A relative XDG_CONFIG_HOME is used as is (as before; the file is then relative to the cwd).
    try testing.expectEqualStrings("rel/ugreen-link/config.ini", configFile(.{ .xdg_config_home = "rel" }, &b).?);
    try testing.expect(configFile(.{}, &b) == null);
    try testing.expect(configFile(.{ .xdg_config_home = "" }, &b) == null);
    var small: [8]u8 = undefined;
    try testing.expect(configFile(.{ .home = "/h" }, &small) == null);
}

test "restoreToken: absolute XDG_STATE_HOME, else a non-empty HOME, else none" {
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("/s/ugreen-link/inputcapture.token", restoreToken(.{ .xdg_state_home = "/s", .home = "/h" }, &b).?);
    try testing.expectEqualStrings("/h/.local/state/ugreen-link/inputcapture.token", restoreToken(.{ .xdg_state_home = "rel", .home = "/h" }, &b).?);
    try testing.expectEqualStrings("/h/.local/state/ugreen-link/inputcapture.token", restoreToken(.{ .xdg_state_home = "", .home = "/h" }, &b).?);
    try testing.expect(restoreToken(.{ .home = "" }, &b) == null);
    try testing.expect(restoreToken(.{ .xdg_state_home = "rel" }, &b) == null);
    try testing.expect(restoreToken(.{}, &b) == null);
}

test "controlSocket: UGREEN_LINK_SOCKET > XDG_RUNTIME_DIR > /tmp/ugreen-link-UID" {
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("/s.sock", try controlSocket(.{ .ugreen_link_socket = "/s.sock", .xdg_runtime_dir = "/r" }, &b, 7));
    try testing.expectEqualStrings("/r/ugreen-link/control.sock", try controlSocket(.{ .ugreen_link_socket = "", .xdg_runtime_dir = "/r" }, &b, 7));
    try testing.expectEqualStrings("/tmp/ugreen-link-7/control.sock", try controlSocket(.{ .xdg_runtime_dir = "" }, &b, 7));
    try testing.expectEqualStrings("/tmp/ugreen-link-1000/control.sock", try controlSocket(.{}, &b, 1000));
    var small: [8]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, controlSocket(.{}, &small, 1));
}

test "userDirsFile: XDG_CONFIG_HOME when set (even empty), else HOME/.config; none without HOME" {
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("/c/user-dirs.dirs", userDirsFile(.{ .home = "/h", .xdg_config_home = "/c" }, &b).?);
    try testing.expectEqualStrings("/user-dirs.dirs", userDirsFile(.{ .home = "/h", .xdg_config_home = "" }, &b).?);
    try testing.expectEqualStrings("/h/.config/user-dirs.dirs", userDirsFile(.{ .home = "/h" }, &b).?);
    try testing.expect(userDirsFile(.{ .xdg_config_home = "/c" }, &b) == null);
}

