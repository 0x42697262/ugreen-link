// SPDX-License-Identifier: GPL-3.0-or-later
//! Golden-vector tests: the encoder and the Bulk-Only codec must reproduce the bytes the real
//! app sent (tests/fixtures/capture-*.hex) and the static-analysis table (protocol-md.hex).

const std = @import("std");
const ugreen = @import("ugreen");
const protocol = ugreen.protocol;
const bot = ugreen.bot;
const testing = std.testing;

const capture = @embedFile("fixtures/capture-20261221-103528.hex");
const protocol_md = @embedFile("fixtures/protocol-md.hex");

const Vector = struct {
    kind: []const u8,
    name: []const u8,
    bytes: []const u8,
};

/// Parse "<kind> <name> <hex bytes...>" lines. Caller frees each `bytes` and the slice.
fn parseVectors(alloc: std.mem.Allocator, text: []const u8) ![]Vector {
    var list: std.ArrayList(Vector) = .empty;
    errdefer list.deinit(alloc);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw, " \t\r");
        if (line.len == 0) continue;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const kind = it.next() orelse return error.BadFixture;
        const name = it.next() orelse return error.BadFixture;
        var bytes: std.ArrayList(u8) = .empty;
        while (it.next()) |tok| {
            if (tok.len != 2) return error.BadFixture;
            try bytes.append(alloc, try std.fmt.parseInt(u8, tok, 16));
        }
        if (bytes.items.len == 0) return error.BadFixture;
        try list.append(alloc, .{ .kind = kind, .name = name, .bytes = try bytes.toOwnedSlice(alloc) });
    }
    return list.toOwnedSlice(alloc);
}

fn freeVectors(alloc: std.mem.Allocator, v: []Vector) void {
    for (v) |x| alloc.free(x.bytes);
    alloc.free(v);
}

fn parseNum(s: []const u8) !u32 {
    return std.fmt.parseInt(u32, s, 0);
}

/// Map a fixture command name to the encoder input. Returns null for non-app commands.
fn commandFromName(name: []const u8) !?protocol.Command {
    const colon = std.mem.indexOfScalar(u8, name, ':');
    const base = if (colon) |i| name[0..i] else name;
    const arg = if (colon) |i| name[i + 1 ..] else "";
    if (std.mem.eql(u8, base, "test_unit_ready")) return null;
    if (std.mem.eql(u8, base, "vendor_inquiry")) return .vendor_inquiry;
    if (std.mem.eql(u8, base, "hid_cmd")) return .hid_cmd;
    if (std.mem.eql(u8, base, "send_cmd")) return .send_cmd;
    if (std.mem.eql(u8, base, "get_state")) return .get_state;
    if (std.mem.eql(u8, base, "get_state_hid")) return .get_state_hid;
    if (std.mem.eql(u8, base, "transmit_packet")) {
        if (try parseNum(arg) != 0x800) return error.BadFixture;
        return .transmit_packet;
    }
    if (std.mem.eql(u8, base, "receive_data")) return .{ .receive_data = try parseNum(arg) };
    if (std.mem.eql(u8, base, "flush_cmd_req")) return .flush_cmd_req;
    if (std.mem.eql(u8, base, "abort_transfer")) return .abort_transfer;
    if (std.mem.eql(u8, base, "switch_ufp")) {
        const a = protocol.SwitchUfpArg.fromByte(@intCast(try parseNum(arg))) orelse return error.BadFixture;
        return .{ .switch_ufp = a };
    }
    if (std.mem.eql(u8, base, "switch_km_key")) return .{ .switch_km_key = protocol.KmKey.parse(arg) orelse return error.BadFixture };
    return error.BadFixture;
}

const Counts = struct { pkt: usize = 0, ui: usize = 0, km_ui: usize = 0, km_extended: usize = 0, off: usize = 0, cdb: usize = 0, cbw: usize = 0, csw: usize = 0, out: usize = 0, in: usize = 0 };

fn checkVectors(text: []const u8) !Counts {
    const alloc = testing.allocator;
    const vectors = try parseVectors(alloc, text);
    defer freeVectors(alloc, vectors);
    var n = Counts{};

    for (vectors) |v| {
        if (std.mem.eql(u8, v.kind, "ui")) {
            // protocol.md section 6: the macOS menu keys, pinned against KmKey.ui_choices.
            const k = protocol.KmKey.parse(v.name) orelse return error.BadFixture;
            try testing.expectEqual(v.bytes[0], k.index());
            try testing.expect(k.isUiChoice());
            try testing.expectEqual(@as(usize, 1), v.bytes.len);
            try testing.expectEqual(protocol.KmKey.ui_choices[n.ui], k);
            n.ui += 1;
            continue;
        }
        if (std.mem.eql(u8, v.kind, "pkt")) {
            // protocol.md 8.1: the DpConnect bytes, name "dp_connect:<arrangement>:<clipboard>".
            var it = std.mem.splitScalar(u8, v.name, ':');
            if (!std.mem.eql(u8, it.next().?, "dp_connect")) return error.BadFixture;
            const arrangement = try parseNum(it.next() orelse return error.BadFixture);
            const clipboard = (try parseNum(it.next() orelse return error.BadFixture)) != 0;
            const stream_id = std.mem.readInt(u32, v.bytes[8..12], .little);
            const p = ugreen.packet.dpConnect(stream_id, .{ .clipboard = clipboard, .arrangement = arrangement });
            try testing.expectEqualSlices(u8, v.bytes, p[0..v.bytes.len]);
            for (p[v.bytes.len..]) |b| try testing.expectEqual(@as(u8, 0), b);
            try ugreen.packet.checkOutbound(&p);
            try protocol.checkAllowed(&(try protocol.encode(.transmit_packet)).cdb_buf, .out, 0x800, &p);
            n.pkt += 1;
            continue;
        }
        if (std.mem.eql(u8, v.kind, "off")) {
            // App command that is disabled until a phase needs it: valid checksum, but refused.
            try testing.expectEqual(@as(u8, 0), protocol.byteSum(v.bytes));
            try testing.expectError(error.CommandNotEnabled, protocol.checkAllowed(v.bytes, .none, 0, null));
            n.off += 1;
            continue;
        }
        const cmd = try commandFromName(v.name);
        errdefer std.debug.print("vector failed: {s} {s} {x}\n", .{ v.kind, v.name, v.bytes });

        if (std.mem.eql(u8, v.kind, "cdb")) {
            const req = try protocol.encode(cmd.?);
            try testing.expectEqualSlices(u8, v.bytes, req.cdb());
            // Golden CDBs are always allowed; vendor ones sum to zero.
            if (v.bytes[0] == protocol.vendor_opcode) try testing.expectEqual(@as(u8, 0), protocol.byteSum(v.bytes));
            n.cdb += 1;
        } else if (std.mem.eql(u8, v.kind, "cbw")) {
            const d = try bot.decodeCbw(v.bytes);
            const req = try protocol.encode(cmd.?);
            const dir: bot.DataDirection = switch (req.direction) {
                .none => .none,
                .in => .in,
                .out => .out,
            };
            // Re-encode with the captured tag: must match byte for byte.
            const enc = try bot.encodeCbw(.{ .tag = d.tag, .data_len = req.data_len, .direction = dir, .cb = req.cdb() });
            try testing.expectEqualSlices(u8, v.bytes, &enc);
            // And the raw CDB in the CBW passes the allowlist.
            const cb = d.cb[0..d.cb_len];
            try protocol.checkAllowed(cb, req.direction, d.data_len, req.fixedOut());
            n.cbw += 1;
        } else if (std.mem.eql(u8, v.kind, "csw")) {
            const c = try bot.decodeCsw(v.bytes);
            const back = bot.encodeCsw(c);
            try testing.expectEqualSlices(u8, v.bytes, &back);
            if (cmd == null) {
                try testing.expectEqual(bot.Status.failed, c.status);
            } else {
                try testing.expectEqual(bot.Status.passed, c.status);
                if (cmd.? == .vendor_inquiry) try testing.expectEqual(@as(u32, 17), c.residue);
            }
            n.csw += 1;
        } else if (std.mem.eql(u8, v.kind, "out")) {
            const req = try protocol.encode(cmd.?);
            try testing.expectEqualSlices(u8, v.bytes, req.fixedOut().?);
            try protocol.checkRequestWith(.{ .extended_km_keys = true }, &req, null);
            // Default policy: only the 6 macOS UI keys.
            switch (cmd.?) {
                .switch_km_key => |k| if (k.isUiChoice()) {
                    try protocol.checkRequest(&req, null);
                    n.km_ui += 1;
                } else {
                    try testing.expectError(error.KmKeyNotEnabled, protocol.checkRequest(&req, null));
                    n.km_extended += 1;
                },
                else => try protocol.checkRequest(&req, null),
            }
            n.out += 1;
        } else if (std.mem.eql(u8, v.kind, "in")) {
            switch (cmd.?) {
                .get_state => try testing.expectEqual(@as(u8, 0), v.bytes[0]),
                .vendor_inquiry => {
                    const info = protocol.parseInquiry(v.bytes);
                    try testing.expectEqual(@as(usize, 55), info.len);
                    try testing.expectEqual(@as(?usize, 0x28), info.gene_offset);
                    try testing.expectEqual(protocol.Role.master, info.role.?);
                    try testing.expect(info.matchesApp());
                },
                else => return error.BadFixture,
            }
            n.in += 1;
        } else return error.BadFixture;
    }
    return n;
}

test "golden vectors from the real-app capture" {
    const n = try checkVectors(capture);
    // Every distinct F2 CDB in the capture (6) plus the vendor INQUIRY.
    try testing.expectEqual(@as(usize, 7), n.cdb);
    try testing.expectEqual(@as(usize, 7), n.cbw);
    try testing.expectEqual(@as(usize, 8), n.csw);
    try testing.expectEqual(@as(usize, 2), n.out);
    try testing.expectEqual(@as(usize, 2), n.in);
}

test "golden vectors from protocol.md" {
    const n = try checkVectors(protocol_md);
    // 8 phase-1 CDBs + transmit 0x800, receive 0x800, GetState with piggyback, abort (3c).
    try testing.expectEqual(@as(usize, 12), n.cdb);
    try testing.expectEqual(@as(usize, 2), n.off);
    try testing.expectEqual(@as(usize, 1), n.pkt);
    // SendCmd + HID report + all 27 KmKey payloads.
    try testing.expectEqual(@as(usize, 2 + 27), n.out);
    try testing.expectEqual(@as(usize, 6), n.km_ui);
    try testing.expectEqual(@as(usize, 21), n.km_extended);
    try testing.expectEqual(protocol.KmKey.ui_choices.len, n.ui);
}

test "capture covers every F2 command type the app sent" {
    const alloc = testing.allocator;
    const vectors = try parseVectors(alloc, capture);
    defer freeVectors(alloc, vectors);
    var seen = std.StaticBitSet(10).initEmpty();
    for (vectors) |v| {
        if (std.mem.eql(u8, v.kind, "cdb") and v.bytes[0] == 0xF2) seen.set(v.bytes[2]);
    }
    // GetState 4, SendCmd 3, FlushCmdReq 6, SwitchUFP 7, SwitchKmKey 8.
    for ([_]usize{ 3, 4, 6, 7, 8 }) |t| try testing.expect(seen.isSet(t));
    try testing.expectEqual(@as(usize, 5), seen.count());
}

const descriptors = @embedFile("fixtures/descriptors-05e3-0627.hex");

test "storage endpoints from the real descriptors" {
    const alloc = testing.allocator;
    const vectors = try parseVectors(alloc, descriptors);
    defer freeVectors(alloc, vectors);
    try testing.expectEqual(@as(usize, 1), vectors.len);
    const blob = vectors[0].bytes;
    const dev = ugreen.device;

    const ep = try dev.parseStorageEndpoints(blob, dev.vendor_id, dev.product_id, 1, dev.storage_interface);
    try testing.expectEqual(@as(u8, 0x81), ep.bulk_in);
    try testing.expectEqual(@as(u8, 0x02), ep.bulk_out);
    try testing.expectEqual(@as(u16, 1024), ep.max_packet_in);
    try testing.expectEqual(@as(u16, 1024), ep.max_packet_out);
    // "First configuration" selection gives the same answer.
    try testing.expectEqual(ep, try dev.parseStorageEndpoints(blob, dev.vendor_id, dev.product_id, 0, 0));

    // Interface 1 is HID: refused as a storage interface.
    try testing.expectError(error.NoStorageInterface, dev.parseStorageEndpoints(blob, dev.vendor_id, dev.product_id, 1, 1));
    // Another device behind the same bus address (re-enumeration race) is refused.
    try testing.expectError(error.WrongDevice, dev.parseStorageEndpoints(blob, dev.vendor_id, 0x0610, 1, 0));
    // Missing configuration / truncated blobs.
    try testing.expectError(error.MalformedDescriptors, dev.parseStorageEndpoints(blob, dev.vendor_id, dev.product_id, 2, 0));
    try testing.expectError(error.MalformedDescriptors, dev.parseStorageEndpoints(blob[0..40], dev.vendor_id, dev.product_id, 1, 0));
    try testing.expectError(error.MalformedDescriptors, dev.parseStorageEndpoints(blob[0..10], dev.vendor_id, dev.product_id, 1, 0));
}

test "Transport.run writes the captured CBWs byte for byte (tag replaced)" {
    const alloc = testing.allocator;
    const vectors = try parseVectors(alloc, capture);
    defer freeVectors(alloc, vectors);
    const T = ugreen.transport.Transport(ugreen.transport.FakeBus);
    const Step = ugreen.transport.FakeBus.Step;
    var checked: usize = 0;

    for (vectors) |v| {
        if (!std.mem.eql(u8, v.kind, "cbw")) continue;
        const cmd = (try commandFromName(v.name)).?;
        const req = try protocol.encode(cmd);
        // Script: CBW out, data phase (captured data-in where we have it), CSW.
        var steps: [3]Step = undefined;
        var n: usize = 0;
        steps[n] = .{ .out = .{} };
        n += 1;
        var in_data: []const u8 = &.{};
        for (vectors) |w| if (std.mem.eql(u8, w.kind, "in") and std.mem.eql(u8, w.name, v.name)) {
            in_data = w.bytes;
        };
        switch (req.direction) {
            .none => {},
            .out => {
                steps[n] = .{ .out = .{} };
                n += 1;
            },
            .in => {
                steps[n] = .{ .in = .{ .data = in_data, .stall = in_data.len < req.data_len } };
                n += 1;
            },
        }
        steps[n] = .{ .csw = .{ .residue = req.data_len - @as(u32, @intCast(@min(in_data.len, req.data_len))) * @intFromBool(req.direction == .in) } };
        n += 1;

        const captured_tag = std.mem.readInt(u32, v.bytes[4..8], .little);
        var t = T{ .bus = .{ .script = steps[0..n] }, .ep_in = 0x81, .ep_out = 0x02, .tag = captured_tag -% 1 };
        var in_buf: [72]u8 = undefined;
        _ = try t.execute(cmd, .{ .in = &in_buf });
        try testing.expectEqual(@as(usize, 1), t.bus.n_cbw);
        errdefer std.debug.print("CBW mismatch for {s}\n", .{v.name});
        try testing.expectEqualSlices(u8, v.bytes, &t.bus.cbws[0]);
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 7), checked);
}

test "Transport.run puts exactly the golden data-out payload on the wire" {
    const alloc = testing.allocator;
    const vectors = try parseVectors(alloc, protocol_md);
    defer freeVectors(alloc, vectors);
    const T = ugreen.transport.Transport(ugreen.transport.FakeBus);
    var checked: usize = 0;
    for (vectors) |v| {
        if (!std.mem.eql(u8, v.kind, "out")) continue;
        const cmd = (try commandFromName(v.name)).?;
        var t = T{
            .bus = .{ .script = &.{ .{ .out = .{} }, .{ .out = .{} }, .{ .csw = .{} } } },
            .ep_in = 0x81,
            .ep_out = 0x02,
            .policy = .{ .extended_km_keys = true },
        };
        _ = try t.execute(cmd, .{});
        errdefer std.debug.print("payload mismatch for {s}\n", .{v.name});
        try testing.expectEqual(@as(usize, 1), t.bus.n_out);
        try testing.expectEqualSlices(u8, v.bytes, t.bus.outPayload(0));
        // The CBW declared exactly that many bytes.
        try testing.expectEqual(@as(u32, @intCast(v.bytes.len)), std.mem.readInt(u32, t.bus.cbws[0][8..12], .little));
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 2 + 27), checked); // SendCmd, HID report, 27 KM keys
}
