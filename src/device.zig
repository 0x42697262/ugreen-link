// SPDX-License-Identifier: GPL-3.0-or-later
//! Finding the host bridge: sysfs lookup by vendor/product ID (the bus address changes after
//! every hardware switch) and USB descriptor parsing (endpoints are never hard-coded).

const std = @import("std");

pub const vendor_id: u16 = 0x05e3;
pub const product_id: u16 = 0x0627;

/// Interface that carries the vendor SCSI commands (Mass Storage, Bulk-Only).
/// Interface 1 (HID) must never be touched: the other PC's input arrives through it.
pub const storage_interface: u8 = 0;

pub const sysfs_usb_devices = "/sys/bus/usb/devices";

pub const Location = struct {
    /// sysfs device name, e.g. "4-2".
    name_buf: [name_buf_len]u8 = undefined,
    name_len: u8 = 0,
    busnum: u16,
    devnum: u16,
    /// bConfigurationValue from sysfs (0 = unconfigured / unknown).
    configuration: u8 = 0,

    pub const name_buf_len = 32;
    /// The longest sysfs device name `findIn` takes.
    pub const max_name_len = name_buf_len - 1;

    pub fn name(self: *const Location) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// A buffer for `devPath`.
    pub const dev_path_bytes = 32;

    /// "/dev/bus/usb/BBB/DDD"
    pub fn devPath(self: *const Location, buf: []u8) ![:0]u8 {
        return std.fmt.bufPrintZ(buf, "/dev/bus/usb/{d:0>3}/{d:0>3}", .{ self.busnum, self.devnum });
    }
};

pub const FindError = error{ DeviceNotFound, MultipleDevices, SysfsUnreadable };

/// A buffer for one sysfs attribute (`idVendor`, `busnum`, ...).
const sysfs_attr_buf_len = 16;
/// sysfs writes `idVendor` and `idProduct` in hex, the other numbers in decimal.
const sysfs_id_radix = 16;
const sysfs_number_radix = 10;

fn readSysfsAttr(dir: std.fs.Dir, path: []const u8, buf: []u8) ?[]const u8 {
    const data = dir.readFile(path, buf) catch return null;
    return std.mem.trim(u8, data, " \t\r\n");
}

/// Walk /sys/bus/usb/devices for vid:pid. Exactly one match is required.
pub fn find(vid: u16, pid: u16) FindError!Location {
    return findIn(sysfs_usb_devices, vid, pid);
}

pub fn findIn(root: []const u8, vid: u16, pid: u16) FindError!Location {
    var dir = std.fs.openDirAbsolute(root, .{ .iterate = true }) catch return error.SysfsUnreadable;
    defer dir.close();
    var it = dir.iterate();
    var found: ?Location = null;
    var count: usize = 0;
    while (it.next() catch return error.SysfsUnreadable) |entry| {
        // Interfaces ("4-2:1.0") have a colon; devices and root hubs ("usb4") do not.
        if (std.mem.indexOfScalar(u8, entry.name, ':') != null) continue;
        if (entry.name.len > Location.max_name_len) continue;
        var sub = dir.openDir(entry.name, .{}) catch continue;
        defer sub.close();
        var b1: [sysfs_attr_buf_len]u8 = undefined;
        var b2: [sysfs_attr_buf_len]u8 = undefined;
        const v = readSysfsAttr(sub, "idVendor", &b1) orelse continue;
        const p = readSysfsAttr(sub, "idProduct", &b2) orelse continue;
        if ((std.fmt.parseInt(u16, v, sysfs_id_radix) catch continue) != vid) continue;
        if ((std.fmt.parseInt(u16, p, sysfs_id_radix) catch continue) != pid) continue;
        const bus = std.fmt.parseInt(u16, readSysfsAttr(sub, "busnum", &b1) orelse continue, sysfs_number_radix) catch continue;
        const dev = std.fmt.parseInt(u16, readSysfsAttr(sub, "devnum", &b1) orelse continue, sysfs_number_radix) catch continue;
        const cfg = std.fmt.parseInt(u8, readSysfsAttr(sub, "bConfigurationValue", &b1) orelse "0", sysfs_number_radix) catch 0;
        var loc = Location{ .busnum = bus, .devnum = dev, .configuration = cfg };
        @memcpy(loc.name_buf[0..entry.name.len], entry.name);
        loc.name_len = @intCast(entry.name.len);
        count += 1;
        found = loc;
    }
    if (count == 0) return error.DeviceNotFound;
    if (count > 1) return error.MultipleDevices;
    return found.?;
}

// ---------------------------------------------------------------------------------------------
// Descriptors
// ---------------------------------------------------------------------------------------------

const desc_device = 1;
const desc_config = 2;
const desc_interface = 4;
const desc_endpoint = 5;

pub const class_mass_storage = 0x08;
pub const protocol_bulk_only = 0x50;

/// Descriptor layouts (USB 2.0 section 9.6). Every descriptor starts with bLength and
/// bDescriptorType.
const desc = struct {
    const length_offset = 0;
    const type_offset = 1;
    const header_len = 2;
    /// Device: idVendor, idProduct.
    const device_len = 18;
    const device_vendor_offset = 8;
    const device_product_offset = 10;
    /// Configuration: wTotalLength, bConfigurationValue.
    const config_len = 9;
    const config_total_offset = 2;
    const config_value_offset = 5;
    /// Interface: bInterfaceNumber, bAlternateSetting, bInterfaceClass, bInterfaceProtocol.
    const interface_len = 9;
    const interface_number_offset = 2;
    const interface_alt_offset = 3;
    const interface_class_offset = 5;
    const interface_protocol_offset = 7;
    /// Endpoint: bEndpointAddress (bit 7 IN), bmAttributes (bits 0..1 the transfer type),
    /// wMaxPacketSize (bits 0..10 the size).
    const endpoint_len = 7;
    const endpoint_address_offset = 2;
    const endpoint_attributes_offset = 3;
    const endpoint_mps_offset = 4;
    const endpoint_dir_in: u8 = 0x80;
    const endpoint_xfer_mask: u8 = 0x03;
    const endpoint_xfer_bulk: u8 = 2;
    const endpoint_mps_mask: u16 = 0x7ff;
};

fn readU16(b: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, b[offset..][0..@sizeOf(u16)], .little);
}

pub const StorageEndpoints = struct {
    interface: u8,
    bulk_in: u8,
    bulk_out: u8,
    max_packet_in: u16,
    max_packet_out: u16,
};

pub const DescriptorError = error{
    MalformedDescriptors,
    WrongDevice,
    NoStorageInterface,
    NotBulkOnly,
    MissingBulkEndpoints,
};

/// Parse the descriptor blob that usbfs read() (or sysfs `descriptors`) returns:
/// device descriptor followed by the full configuration descriptor(s).
/// `configuration` selects the active configuration (0 = the first one).
pub fn parseStorageEndpoints(blob: []const u8, vid: u16, pid: u16, configuration: u8, iface: u8) DescriptorError!StorageEndpoints {
    if (blob.len < desc.device_len or blob[desc.length_offset] != desc.device_len or blob[desc.type_offset] != desc_device) return error.MalformedDescriptors;
    if (readU16(blob, desc.device_vendor_offset) != vid or readU16(blob, desc.device_product_offset) != pid)
        return error.WrongDevice;

    var pos: usize = desc.device_len;
    // Find the configuration.
    var cfg_end: usize = 0;
    while (pos + desc.config_len <= blob.len) {
        const len = blob[pos + desc.length_offset];
        if (len < desc.header_len or blob[pos + desc.type_offset] != desc_config) return error.MalformedDescriptors;
        const total = readU16(blob, pos + desc.config_total_offset);
        if (total < desc.config_len or pos + total > blob.len) return error.MalformedDescriptors;
        const value = blob[pos + desc.config_value_offset];
        if (configuration == 0 or value == configuration) {
            cfg_end = pos + total;
            pos += len;
            break;
        }
        pos += total;
    } else return error.MalformedDescriptors;

    var in_iface = false;
    var seen_iface = false;
    var ep = StorageEndpoints{ .interface = iface, .bulk_in = 0, .bulk_out = 0, .max_packet_in = 0, .max_packet_out = 0 };
    while (pos + desc.header_len <= cfg_end) {
        const len = blob[pos + desc.length_offset];
        const ty = blob[pos + desc.type_offset];
        if (len < desc.header_len or pos + len > cfg_end) return error.MalformedDescriptors;
        const d = blob[pos .. pos + len];
        switch (ty) {
            desc_interface => {
                if (len < desc.interface_len) return error.MalformedDescriptors;
                // Alternate setting 0 only.
                in_iface = d[desc.interface_number_offset] == iface and d[desc.interface_alt_offset] == 0;
                if (in_iface) {
                    seen_iface = true;
                    if (d[desc.interface_class_offset] != class_mass_storage) return error.NoStorageInterface;
                    if (d[desc.interface_protocol_offset] != protocol_bulk_only) return error.NotBulkOnly;
                }
            },
            desc_endpoint => if (in_iface) {
                if (len < desc.endpoint_len) return error.MalformedDescriptors;
                const addr = d[desc.endpoint_address_offset];
                const xfer = d[desc.endpoint_attributes_offset] & desc.endpoint_xfer_mask;
                const mps = readU16(d, desc.endpoint_mps_offset) & desc.endpoint_mps_mask;
                if (xfer == desc.endpoint_xfer_bulk) {
                    if (addr & desc.endpoint_dir_in != 0) {
                        if (ep.bulk_in == 0) {
                            ep.bulk_in = addr;
                            ep.max_packet_in = mps;
                        }
                    } else if (ep.bulk_out == 0) {
                        ep.bulk_out = addr;
                        ep.max_packet_out = mps;
                    }
                }
            },
            else => {},
        }
        pos += len;
    }
    if (!seen_iface) return error.NoStorageInterface;
    if (ep.bulk_in == 0 or ep.bulk_out == 0) return error.MissingBulkEndpoints;
    return ep;
}

const testing = std.testing;

test "findIn on a fake sysfs tree" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const mk = struct {
        fn dev(d: std.fs.Dir, name: []const u8, vid: []const u8, pid: []const u8, bus: []const u8, devn: []const u8) !void {
            var sub = try d.makeOpenPath(name, .{});
            defer sub.close();
            try sub.writeFile(.{ .sub_path = "idVendor", .data = vid });
            try sub.writeFile(.{ .sub_path = "idProduct", .data = pid });
            try sub.writeFile(.{ .sub_path = "busnum", .data = bus });
            try sub.writeFile(.{ .sub_path = "devnum", .data = devn });
            try sub.writeFile(.{ .sub_path = "bConfigurationValue", .data = "1\n" });
        }
    };
    try mk.dev(tmp.dir, "usb4", "1d6b\n", "0003\n", "4\n", "1\n");
    try mk.dev(tmp.dir, "4-2", "05e3\n", "0627\n", "4\n", "41\n");
    try mk.dev(tmp.dir, "1-10", "05e3\n", "0610\n", "1\n", "7\n");
    try tmp.dir.makePath("4-2:1.0");

    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    const loc = try findIn(root, vendor_id, product_id);
    try testing.expectEqualStrings("4-2", loc.name());
    try testing.expectEqual(@as(u16, 4), loc.busnum);
    try testing.expectEqual(@as(u16, 41), loc.devnum);
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("/dev/bus/usb/004/041", try loc.devPath(&b));

    try testing.expectError(error.DeviceNotFound, findIn(root, 0x1234, 0x5678));
    try mk.dev(tmp.dir, "3-1", "05e3\n", "0627\n", "3\n", "2\n");
    try testing.expectError(error.MultipleDevices, findIn(root, vendor_id, product_id));
}

/// Synthetic descriptors: interface 0 alt 0 = BOT with an interrupt endpoint listed before the
/// bulk pair; interface 0 alt 1 = UAS (protocol 0x62) with other bulk endpoints, as on
/// UAS-capable bridges; interface 1 = HID.
const synthetic_blob = [_]u8{
    // device: VID 05e3 PID 0627, 1 configuration
    18, 1, 0x00, 0x03, 0, 0, 0, 9, 0xe3, 0x05, 0x27, 0x06, 0x02, 0x78, 0, 0, 0, 1,
    // configuration 1, total length 9+9+7+7+7+9+7+7+9+7 = 78
    9, 2, 78, 0, 2, 1, 0, 0xe0, 1,
    // interface 0 alt 0: 08/06/50
    9, 4, 0, 0, 3, 0x08, 0x06, 0x50, 0,
    7, 5, 0x84, 0x03, 0x08, 0x00, 4, // interrupt IN 0x84 (must not be taken as bulk-in)
    7, 5, 0x81, 0x02, 0x00, 0x02, 0, // bulk IN 0x81, 512
    7, 5, 0x02, 0x02, 0x00, 0x02, 0, // bulk OUT 0x02, 512
    // interface 0 alt 1: UAS 08/06/62
    9, 4, 0, 1, 2, 0x08, 0x06, 0x62, 0,
    7, 5, 0x85, 0x02, 0x00, 0x04, 0,
    7, 5, 0x06, 0x02, 0x00, 0x04, 0,
    // interface 1: HID
    9, 4, 1, 0, 1, 0x03, 0, 0, 0,
    7, 5, 0x83, 0x03, 0x09, 0x00, 2,
};

test "descriptor parsing: alt setting 0 only, bulk endpoints only" {
    comptime std.debug.assert(synthetic_blob.len == 18 + 78);
    const ep = try parseStorageEndpoints(&synthetic_blob, vendor_id, product_id, 1, storage_interface);
    try testing.expectEqual(@as(u8, 0x81), ep.bulk_in); // not the interrupt 0x84, not UAS 0x85
    try testing.expectEqual(@as(u8, 0x02), ep.bulk_out); // not UAS 0x06
    try testing.expectEqual(@as(u16, 512), ep.max_packet_in);
}

test "descriptor parsing: no bulk pair in alt 0 is an error even if alt 1 has one" {
    var blob = synthetic_blob;
    // Turn alt 0's bulk endpoints into interrupt endpoints.
    blob[18 + 9 + 9 + 7 + 3] = 0x03;
    blob[18 + 9 + 9 + 7 + 7 + 3] = 0x03;
    try testing.expectError(error.MissingBulkEndpoints, parseStorageEndpoints(&blob, vendor_id, product_id, 1, storage_interface));
}

/// The non-comment line of a rules file; an error unless there is exactly one (so a second rule,
/// e.g. a GROUP= line added above the uaccess one, cannot slip past the test).
fn ruleLine(text: []const u8) ![]const u8 {
    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (t.len == 0 or t[0] == '#') continue;
        if (found != null) return error.MoreThanOneRule;
        found = t;
    }
    return found orelse error.NoRule;
}

test "udev: the default rule grants uaccess only; the group rule is a separate optional file" {
    const o = @import("lint_files");
    const match = "SUBSYSTEM==\"usb\", ENV{DEVTYPE}==\"usb_device\", ATTR{idVendor}==\"05e3\", ATTR{idProduct}==\"0627\", ";
    const def = try ruleLine(o.udev_rule);
    try testing.expectEqualStrings(match ++ "TAG+=\"uaccess\"", def);
    // A GROUP= naming a missing group makes systemd-udevd drop the whole line, uaccess with it.
    try testing.expect(std.mem.indexOf(u8, def, "GROUP=") == null);
    try testing.expect(std.mem.indexOf(u8, def, "MODE=") == null);
    const grp = try ruleLine(o.udev_group_rule);
    try testing.expectEqualStrings(match ++ "MODE=\"0660\", GROUP=\"ugreen-link\"", grp);
}

test "ruleLine rejects a file with a second rule line" {
    try testing.expectError(error.MoreThanOneRule, ruleLine("# c\nA==\"1\", GROUP=\"x\"\nB==\"2\"\n"));
    try testing.expectError(error.NoRule, ruleLine("# only comments\n\n"));
    try testing.expectEqualStrings("B==\"2\"", try ruleLine("# c\n\nB==\"2\"\n"));
}
