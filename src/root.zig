//! ugreen-link library: talks to the UGREEN CM691 host bridge (05e3:0627) over Linux usbfs.

pub const protocol = @import("protocol.zig");
pub const bot = @import("bot.zig");
pub const usbfs = @import("usbfs.zig");
pub const device = @import("device.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
