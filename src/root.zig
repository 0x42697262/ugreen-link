// SPDX-License-Identifier: GPL-3.0-or-later
//! ugreen-link library: talks to the UGREEN CM691 host bridge (05e3:0627) over Linux usbfs.

pub const protocol = @import("protocol.zig");
pub const bot = @import("bot.zig");
pub const usbfs = @import("usbfs.zig");
pub const device = @import("device.zig");
pub const transport = @import("transport.zig");
pub const gate = @import("gate.zig");
pub const config = @import("config.zig");
pub const constants = @import("constants.zig");
pub const packet = @import("packet.zig");
pub const session = @import("session.zig");
pub const bridge_sim = @import("bridge_sim.zig");
pub const ipc = @import("ipc.zig");
pub const daemon = @import("daemon.zig");
pub const capture_backend = @import("capture_backend.zig");
pub const keymap = @import("keymap.zig");
pub const hidout = @import("hidout.zig");
pub const capture = @import("capture.zig");
pub const eis = @import("eis.zig");
pub const dbus = @import("dbus.zig");
pub const portal = @import("portal.zig");
pub const clipboard = @import("clipboard.zig");
pub const wayland_clip = @import("wayland_clip.zig");
pub const hoverguard = @import("hoverguard.zig");
pub const localtime = @import("localtime.zig");
pub const files = @import("files.zig");
pub const throttle = @import("throttle.zig");
pub const file_writer = @import("file_writer.zig");
pub const file_reader = @import("file_reader.zig");
pub const image = @import("image.zig");
pub const env = @import("env.zig");
pub const paths = @import("paths.zig");
pub const logging = @import("logging.zig");
pub const limits = @import("limits.zig");
pub const timing = @import("timing.zig");
pub const exit = @import("exit.zig");
pub const evdev = @import("evdev.zig");
pub const keys = @import("keys.zig");
pub const events = @import("events.zig");
pub const text = @import("text.zig");

test {
    @import("std").testing.refAllDeclsRecursive(@This());
    _ = @import("test_support.zig");
}
