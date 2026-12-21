//! File transfer, phase 3c (docs/files-re.md sections 2, 3, 4): the job the app runs after a
//! 0x42 PasteFiles, in both roles.
//!
//! - Sender (`SendfilesProcess` @0x132d7, the PC that owns the files): `Offer` walks the selected
//!   paths like `GetAllFolderAndFileOnDirByUrl` @0x5ee9, `Sender` builds the packets of the job
//!   (0x44, then per entry 0x87 or 0x86 + 0x88s, then 0x07) with the builders of `packet.zig`.
//! - Receiver (`PasteFilesProcess` @0x12bcc, the PC that pasted): `Receiver` creates the folders
//!   and files below the paste target.
//!
//! The receiver is where we deliberately differ from the app: the app joins the peer's name to
//! the target directory without any check (`AppendFileName` @0x1520a, files-re 4.2: `..`,
//! a `/` inside a name and symlinks all lead outside the target). We decode and check every name
//! component, walk the target with `openat(O_NOFOLLOW)` one component at a time and never write
//! through or replace a symlink.
//!
//! No libc: only `std.os.linux` syscalls (the binary is a static build without libc).

const std = @import("std");
const packet = @import("packet.zig");
const linux = std.os.linux;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const fd_t = posix.fd_t;

/// The duplicate policy, ini `FileMode` (`s_cfg+8`, used by `MAC_CreateFileFunc` @0x13b1a).
pub const Policy = enum(u8) { ignore = 0, overwrite = 1, rename = 2 };

/// Most entries (folders + files) one offer may hold.
pub const max_entries: usize = 1_000_000;
/// NAME_MAX and PATH_MAX - 1 (the checks of `MAC_checkFileNameLength` @0x139f1).
const name_max: usize = 255;
const path_max: usize = 4095;
/// FAT32 file size limit (`MAC_CreateFileFunc` @0x13b78..0x13ba8).
const fat_limit: u64 = 1 << 32;
/// statfs f_type of vfat/msdos (MSDOS_SUPER_MAGIC).
const msdos_magic: i64 = 0x4d44;
/// Highest number of a renamed copy, `%s(%04d)` (@0x13bec..0x13d23, @0x13df5..0x13fbb).
const max_copy: u32 = 9999;
/// Most folder renames remembered in one job (each one is a prefix remap).
const max_remaps: usize = 4096;

// ---- syscall helpers ---------------------------------------------------------------------------

fn errno(rc: usize) linux.E {
    const s: isize = @bitCast(rc);
    return if (s > -4096 and s < 0) @enumFromInt(-s) else .SUCCESS;
}

fn closeFd(fd: fd_t) void {
    _ = linux.close(fd);
}

/// `s` (one path component, at most NAME_MAX bytes) as a NUL-terminated string in `buf`.
fn zName(buf: *[name_max + 1]u8, s: []const u8) [:0]const u8 {
    std.debug.assert(s.len <= name_max);
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

fn openAt(dir: fd_t, path: [*:0]const u8, flags: linux.O, mode: linux.mode_t, out: *fd_t) linux.E {
    while (true) {
        const rc = linux.openat(dir, path, flags, mode);
        const e = errno(rc);
        if (e == .INTR) continue;
        if (e == .SUCCESS) out.* = @intCast(rc);
        return e;
    }
}

const stat_mask = linux.STATX_TYPE | linux.STATX_MODE | linux.STATX_SIZE | linux.STATX_ATIME |
    linux.STATX_MTIME | linux.STATX_INO | linux.STATX_BTIME;

fn statxAt(dir: fd_t, path: [*:0]const u8, flags: u32, out: *linux.Statx) linux.E {
    return errno(linux.statx(dir, path, flags, stat_mask, out));
}

/// fstat through statx (no arch-specific `struct stat`).
fn statxFd(fd: fd_t, out: *linux.Statx) linux.E {
    return statxAt(fd, "", linux.AT.EMPTY_PATH, out);
}

fn isDir(st: *const linux.Statx) bool {
    return linux.S.ISDIR(st.mode);
}

fn isReg(st: *const linux.Statx) bool {
    return linux.S.ISREG(st.mode);
}

/// `struct statfs` of the 64-bit Linux ABIs (x86_64 and asm-generic).
const Statfs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

fn fstatfs(fd: fd_t, out: *Statfs) linux.E {
    switch (@import("builtin").cpu.arch) {
        .x86_64, .aarch64, .riscv64, .loongarch64 => {},
        else => @compileError("files.zig: struct statfs is laid out for 64-bit Linux only"),
    }
    const fdu: usize = @bitCast(@as(isize, fd));
    return errno(linux.syscall2(.fstatfs, fdu, @intFromPtr(out)));
}

/// Free bytes for an unprivileged writer: f_bavail * f_frsize (`getFileSysInfo` @0x13741 uses
/// statvfs, whose f_frsize Linux fills from statfs f_frsize, else f_bsize).
fn freeBytes(st: *const Statfs) u64 {
    const unit: u64 = @intCast(if (st.f_frsize > 0) st.f_frsize else @max(st.f_bsize, 0));
    return std.math.mul(u64, st.f_bavail, unit) catch std.math.maxInt(u64);
}

/// The app's space check (@0x12d43..0x12d50): the job fits only if free > total, strictly.
pub fn enoughSpace(free: u64, total: u64) bool {
    return free > total;
}

fn unixTimes(t: packet.FileTimes) [2]linux.timespec {
    return .{
        .{ .sec = @intCast(packet.unixTime(t.access)), .nsec = 0 },
        .{ .sec = @intCast(packet.unixTime(t.change)), .nsec = 0 },
    };
}

// ---- sender ------------------------------------------------------------------------------------

pub const Entry = struct {
    pub const Kind = enum { dir, file };
    kind: Kind,
    /// Absolute path (owned by the offer).
    path: []u8,
    /// Wire name (UTF-16, owned): `\Top\Sub\` for a folder, `\Top\a.txt` for a file.
    name: []u16,
    /// File size at walk time (folders 0); the 0x86 carries it and exactly this many bytes are sent.
    size: u64,
    times: packet.FileTimes,
};

const Info = struct { kind: ?Entry.Kind, size: u64, times: packet.FileTimes };

/// Kind, size and times of a statx result. Times (files-re 2.3): birth = btime when the
/// filesystem reports it, else mtime; access = atime; change = **mtime**. The app puts st_ctime
/// at [0x28] (`MAC_sendFileInfoPacket` @0x15c81) and its receiver applies [0x28] as the mtime
/// (`setFileStat` @0x14352), so a copy gets the inode change time as its modification time. We
/// send the real mtime instead (deviation: the receiver keeps the file's modification time).
fn infoOf(st: *const linux.Statx) Info {
    const kind: ?Entry.Kind = if (isDir(st)) .dir else if (isReg(st)) .file else null;
    const birth = if (st.mask & linux.STATX_BTIME != 0) st.btime.sec else st.mtime.sec;
    return .{
        .kind = kind,
        .size = if (kind == .file) st.size else 0,
        .times = .{ .birth = packet.filetime(birth), .access = packet.filetime(st.atime.sec), .change = packet.filetime(st.mtime.sec) },
    };
}

const Child = struct { name: []u8, info: Info };

fn childLess(_: void, a: Child, b: Child) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// What to send: the entries in the app's order (files-re 3).
pub const Offer = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry),
    /// Sum of the file sizes ([0x10] of the 0x44).
    total: u64,
    /// Number of files, folders not counted ([0x18] of the 0x44, @0x158a5).
    files: u32,
    /// Entries left out because they could not be opened, or their name cannot go on the wire;
    /// also selected items that are neither a directory nor a regular file.
    skipped: u32,
    /// `max_entries` (smaller in tests).
    limit: usize = max_entries,

    /// Walk `paths` (absolute) in the app's order (`GetAllFolderAndFileOnDirByUrl` @0x5ee9,
    /// @0x5c4b..0x5ee4, @0x646a..0x65f1): pass 1 the selected directories in the given order, each
    /// pre-order (the dir itself, then its subdirectories recursively, then its regular files);
    /// pass 2 the selected regular files. Inside a directory the entries are sorted by name (byte
    /// order; the app uses readdir order). Only directories and regular files (lstat: symlinks,
    /// devices, FIFOs and sockets are skipped, selected ones too); `.DS_Store` is skipped like the
    /// app, other hidden files are included. Entries that cannot be opened are skipped and counted
    /// (the app checks access(R_OK)). Wire name = the path relative to the parent of the selected
    /// item with `/` -> `\` and a leading `\` (@0x6548..0x6591); folders also get a trailing `\`
    /// (@0x15ab5). Names that are not valid UTF-8, longer than `packet.max_name_units`, or contain
    /// `\` or a control character (they would change meaning on the receiver, deviation from the
    /// app) are skipped and counted; a skipped folder is skipped with all its contents.
    /// error.FileNotFound if a selected path does not exist; error.BadPath if one is not absolute,
    /// is `/` or has a `.` or `..` component; error.TooManyEntries above `max_entries`.
    pub fn init(gpa: Allocator, paths: []const []const u8) !Offer {
        return initLimit(gpa, paths, max_entries);
    }

    fn initLimit(gpa: Allocator, paths: []const []const u8, limit: usize) !Offer {
        var self: Offer = .{ .gpa = gpa, .entries = .empty, .total = 0, .files = 0, .skipped = 0, .limit = limit };
        errdefer self.deinit();
        const infos = try gpa.alloc(?Info, paths.len);
        defer gpa.free(infos);
        for (paths, infos) |p, *info| {
            const t = try trimPath(p);
            const z = try gpa.dupeZ(u8, t);
            defer gpa.free(z);
            var st: linux.Statx = undefined;
            info.* = switch (statxAt(linux.AT.FDCWD, z, linux.AT.SYMLINK_NOFOLLOW, &st)) {
                .SUCCESS => infoOf(&st),
                .NOENT, .NOTDIR => return error.FileNotFound,
                else => null,
            };
            if (info.* == null or info.*.?.kind == null) self.skipped += 1;
        }
        // Pass 1: the selected directories; pass 2: the selected files (@0x5ee9..0x6259).
        for ([_]Entry.Kind{ .dir, .file }) |pass| {
            for (paths, infos) |p, info| {
                const i = info orelse continue;
                if (i.kind != pass) continue;
                const t = trimPath(p) catch unreachable;
                const parent_len = t.len - std.fs.path.basename(t).len;
                switch (pass) {
                    .dir => try self.walkDir(t, parent_len, i),
                    .file => try self.addFile(t, parent_len, i),
                }
            }
        }
        return self;
    }

    pub fn deinit(self: *Offer) void {
        for (self.entries.items) |e| {
            self.gpa.free(e.path);
            self.gpa.free(e.name);
        }
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    fn trimPath(p: []const u8) ![]const u8 {
        const t = std.mem.trimRight(u8, p, "/");
        if (p.len == 0 or p[0] != '/' or t.len == 0) return error.BadPath;
        // `.` and `..` would end up in the wire names (the app's receiver follows them, files-re 4.2).
        var it = std.mem.splitScalar(u8, t, '/');
        while (it.next()) |c| if (std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return error.BadPath;
        return t;
    }

    /// The wire name of `rel` (path below the selection's parent), or null if it cannot be sent.
    fn wireName(self: *Offer, rel: []const u8, dir: bool) !?[]u16 {
        for (rel) |b| if (b == '\\' or b < 0x20) return null;
        const n = std.unicode.calcUtf16LeLen(rel) catch return null; // also rejects invalid UTF-8
        const total = 1 + n + @intFromBool(dir);
        if (total > packet.max_name_units) return null;
        const out = try self.gpa.alloc(u16, total);
        out[0] = '\\';
        _ = std.unicode.utf8ToUtf16Le(out[1..], rel) catch unreachable;
        for (out) |*u| if (u.* == '/') {
            u.* = '\\';
        };
        if (dir) out[total - 1] = '\\';
        return out;
    }

    fn push(self: *Offer, kind: Entry.Kind, path: []const u8, name: []u16, info: Info) !void {
        errdefer self.gpa.free(name);
        if (self.entries.items.len >= self.limit) return error.TooManyEntries;
        const owned = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned);
        try self.entries.append(self.gpa, .{ .kind = kind, .path = owned, .name = name, .size = info.size, .times = info.times });
        if (kind == .file) {
            self.total +|= info.size;
            self.files += 1;
        }
    }

    fn addFile(self: *Offer, path: []const u8, parent_len: usize, info: Info) !void {
        const z = try self.gpa.dupeZ(u8, path);
        defer self.gpa.free(z);
        var fd: fd_t = undefined;
        if (openAt(linux.AT.FDCWD, z, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0, &fd) != .SUCCESS) {
            self.skipped += 1;
            return;
        }
        closeFd(fd);
        const name = (try self.wireName(path[parent_len..], false)) orelse {
            self.skipped += 1;
            return;
        };
        try self.push(.file, path, name, info);
    }

    fn walkDir(self: *Offer, path: []const u8, parent_len: usize, info: Info) !void {
        const z = try self.gpa.dupeZ(u8, path);
        defer self.gpa.free(z);
        var fd: fd_t = undefined;
        if (openAt(linux.AT.FDCWD, z, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0, &fd) != .SUCCESS) {
            self.skipped += 1;
            return;
        }
        var fd_open = true;
        defer if (fd_open) closeFd(fd);
        const name = (try self.wireName(path[parent_len..], true)) orelse {
            self.skipped += 1;
            return;
        };
        try self.push(.dir, path, name, info);

        var kids: std.ArrayList(Child) = .empty;
        defer {
            for (kids.items) |k| self.gpa.free(k.name);
            kids.deinit(self.gpa);
        }
        self.listDir(fd, &kids) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadDir => self.skipped += 1,
        };
        closeFd(fd); // one open directory at a time, whatever the depth
        fd_open = false;
        std.mem.sort(Child, kids.items, {}, childLess);
        // Subdirectories first (recursively), then the files (@0x5c4b..0x5ee4).
        for ([_]Entry.Kind{ .dir, .file }) |pass| {
            for (kids.items) |k| {
                if (k.info.kind != pass) continue;
                const child = try std.mem.concat(self.gpa, u8, &.{ path, "/", k.name });
                defer self.gpa.free(child);
                switch (pass) {
                    .dir => try self.walkDir(child, parent_len, k.info),
                    .file => try self.addFile(child, parent_len, k.info),
                }
            }
        }
    }

    /// Directories and regular files of `fd` (readdir d_type 4/8 only, @0x646a..0x65f1; we lstat
    /// each name), without `.`, `..`, `.DS_Store`.
    noinline fn listDir(self: *Offer, fd: fd_t, kids: *std.ArrayList(Child)) error{ OutOfMemory, ReadDir }!void {
        const buf = try self.gpa.alignedAlloc(u8, .@"8", 16 * 1024);
        defer self.gpa.free(buf);
        while (true) {
            const rc = linux.getdents64(fd, buf.ptr, buf.len);
            switch (errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.ReadDir,
            }
            if (rc == 0) return;
            var off: usize = 0;
            while (off < rc) {
                const d: *align(1) const linux.dirent64 = @ptrCast(&buf[off]);
                off += d.reclen;
                const nz: [*:0]const u8 = @ptrCast(&d.name);
                const name = std.mem.sliceTo(nz, 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                if (std.mem.eql(u8, name, ".DS_Store")) continue;
                var st: linux.Statx = undefined;
                if (statxAt(fd, nz, linux.AT.SYMLINK_NOFOLLOW, &st) != .SUCCESS) {
                    self.skipped += 1;
                    continue;
                }
                const info = infoOf(&st);
                if (info.kind == null) continue; // symlink, device, FIFO, socket
                const owned = try self.gpa.dupe(u8, name);
                errdefer self.gpa.free(owned);
                try kids.append(self.gpa, .{ .name = owned, .info = info });
            }
        }
    }
};

/// Builds the packets of one send job (`SendfilesProcess` @0x132d7..0x13660). The caller
/// transmits each packet and feeds back the peer's 0x85 codes (`skipFile`, `cancel`).
pub const Sender = struct {
    offer: *const Offer,
    chunk: u32,
    /// The last packet built (for `again`), and the read buffer of the next 0x88.
    last: []u8,
    last_len: usize = 0,
    name_buf: []u8,
    phase: Phase = .header,
    idx: usize = 0,
    fd: ?fd_t = null,
    remaining: u64 = 0,
    end_status: packet.FileEndStatus = .ok,
    cancelled: bool = false,
    // Progress, read by the daemon.
    files_done: u32 = 0,
    bytes_done: u64 = 0,
    /// UTF-8 relative name (`Top/a.txt`) of the entry of the last packet; valid until the next call.
    current: []const u8 = "",
    /// True once the job is over (after the 0x07 or a cancelled packet).
    done: bool = false,
    /// Status of the 0x07 sent (`FileCopyStatusStru+0x10`, @0x1592f).
    status: packet.FileEndStatus = .ok,

    const Phase = enum { header, entries, data, end, over };

    /// `chunk`: data bytes per 0x88 (the peer's max packet size - 0x18), 1 ..= max_len - 0x18.
    /// Deviation from the requested signature: returns an error union, because it allocates the
    /// packet copy for `again` (error.OutOfMemory) and checks `chunk` (error.InvalidChunk).
    pub fn init(offer: *const Offer, chunk: u32) !Sender {
        if (chunk == 0 or chunk > packet.max_len - packet.data_offset) return error.InvalidChunk;
        const last = try offer.gpa.alloc(u8, packet.roundUp(chunk + packet.data_offset));
        errdefer offer.gpa.free(last);
        const name_buf = try offer.gpa.alloc(u8, 3 * packet.max_name_units);
        return .{ .offer = offer, .chunk = chunk, .last = last, .name_buf = name_buf };
    }

    /// Closes the open file.
    pub fn deinit(self: *Sender) void {
        self.closeFile();
        self.offer.gpa.free(self.last);
        self.offer.gpa.free(self.name_buf);
        self.* = undefined;
    }

    fn closeFile(self: *Sender) void {
        if (self.fd) |fd| closeFd(fd);
        self.fd = null;
    }

    /// Length of the 0x88 that carries the next `min(chunk, left)` bytes (@0x15c15..0x15c58,
    /// @0x15f18..0x15f4c).
    fn dataLen(self: *const Sender, left: u64) u32 {
        const n: u32 = @intCast(@min(@as(u64, self.chunk), left));
        return packet.roundUp(n + packet.data_offset);
    }

    /// Build the next packet of the job into `buf` (at least `packet.roundUp(chunk + 0x18)`
    /// bytes) with StreamId `stream` and TxSeq `seq` (the 0x44 always has TxSeq 1, @0x56e3).
    /// Returns null when the job is over. Order (files-re 2): 0x44 -> per entry 0x87, or 0x86 and
    /// its 0x88s -> 0x07 status 0; [0x04] as files-re 2.6. A file that cannot be opened, or that
    /// reads short, ends the job with 0x07 status 2 (@0x16014, @0x16084, @0x160bb).
    pub fn next(self: *Sender, buf: []u8, stream: u32, seq: u8) ?[]u8 {
        const p = self.build(buf, stream, seq) orelse {
            self.closeFile();
            self.phase = .over;
            self.done = true;
            return null;
        };
        @memcpy(self.last[0..p.len], p);
        self.last_len = p.len;
        return p;
    }

    /// The packet of the last `next` call again, byte for byte (resend after a failed transmit);
    /// null before the first packet.
    pub fn again(self: *Sender, buf: []u8) ?[]u8 {
        if (self.last_len == 0) return null;
        @memcpy(buf[0..self.last_len], self.last[0..self.last_len]);
        return buf[0..self.last_len];
    }

    /// 0x85 code 1 on a 0x88: no more data of the current file, go on with the next entry
    /// (`TransmitDataWithResp` @0x16dc5, FileCopyStatus+4). The file counts as done.
    pub fn skipFile(self: *Sender) void {
        if (self.phase != .data) return;
        self.closeFile();
        self.files_done += 1;
        self.bytes_done += self.remaining;
        self.remaining = 0;
        self.idx += 1;
        self.phase = .entries;
    }

    /// Cancel (files-re 2.7, `getJobCancel` before each 0x87/0x86/0x88 @0x15b42, @0x15d31,
    /// @0x15f51): the next packet built gets flags 0x03 and [0x04] 0 and is the last one (no 0x07,
    /// `MAC_checkJobCancel` @0x160c6). If the next packet is the 0x07 anyway, the job just ends
    /// with it; if nothing was sent yet, `next` returns null.
    pub fn cancel(self: *Sender) void {
        self.cancelled = true;
    }

    fn put(buf: []u8, p: *const packet.Packet) []u8 {
        @memcpy(buf[0..packet.min_len], p);
        return buf[0..packet.min_len];
    }

    fn setCurrent(self: *Sender, name: []const u16) void {
        const n = std.unicode.utf16LeToUtf8(self.name_buf, name) catch 0;
        var s = self.name_buf[0..n];
        if (s.len > 0 and s[0] == '\\') s = s[1..];
        if (s.len > 0 and s[s.len - 1] == '\\') s = s[0 .. s.len - 1];
        for (s) |*c| if (c.* == '\\') {
            c.* = '/';
        };
        self.current = s;
    }

    fn endPacket(self: *Sender, buf: []u8, stream: u32, seq: u8) []u8 {
        self.closeFile();
        self.phase = .over;
        self.done = true;
        self.status = self.end_status;
        return put(buf, &packet.fileEnd(stream, seq, self.end_status));
    }

    /// After a packet built while cancelled: the job is over.
    fn endIfCancelled(self: *Sender, was_cancelled: bool) void {
        if (!was_cancelled) return;
        self.closeFile();
        self.phase = .over;
        self.done = true;
    }

    fn build(self: *Sender, buf: []u8, stream: u32, seq: u8) ?[]u8 {
        const entries = self.offer.entries.items;
        const cancelling = self.cancelled;
        switch (self.phase) {
            .over => return null,
            .header => {
                if (cancelling) return null;
                // Nothing to send: 0x44 {0, 0} then 0x07 status 1 (@0x13582, @0x135ad..0x135f2).
                if (entries.len == 0) {
                    self.phase = .end;
                    self.end_status = .not_found;
                } else self.phase = .entries;
                return put(buf, &packet.sendFiles(stream, self.offer.total, self.offer.files));
            },
            .end => return self.endPacket(buf, stream, seq),
            .entries => {
                if (self.idx >= entries.len) return self.endPacket(buf, stream, seq);
                const e = &entries[self.idx];
                self.setCurrent(e.name);
                switch (e.kind) {
                    .dir => {
                        self.idx += 1;
                        defer self.endIfCancelled(cancelling);
                        return put(buf, &packet.folderInfo(stream, seq, e.name, cancelling));
                    },
                    .file => {
                        if (!cancelling) {
                            const z = self.offer.gpa.dupeZ(u8, e.path) catch null;
                            defer if (z) |s| self.offer.gpa.free(s);
                            var fd: fd_t = undefined;
                            if (z == null or openAt(linux.AT.FDCWD, z.?, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0, &fd) != .SUCCESS) {
                                self.end_status = .read_error;
                                return self.endPacket(buf, stream, seq);
                            }
                            // Swapped for something else since the walk (O_NONBLOCK: a FIFO does
                            // not block the open).
                            var st: linux.Statx = undefined;
                            if (statxFd(fd, &st) != .SUCCESS or !isReg(&st)) {
                                closeFd(fd);
                                self.end_status = .read_error;
                                return self.endPacket(buf, stream, seq);
                            }
                            if (e.size > 0) {
                                self.fd = fd;
                                self.remaining = e.size;
                                self.phase = .data;
                            } else {
                                closeFd(fd);
                                self.files_done += 1;
                                self.idx += 1;
                            }
                        }
                        defer self.endIfCancelled(cancelling);
                        // Zero-size file: 0x86 only, [0x04] 0x800 (@0x15e69).
                        const next_len = if (e.size > 0) self.dataLen(e.size) else packet.min_len;
                        return put(buf, &packet.fileInfo(stream, seq, e.size, e.times, e.name, next_len, cancelling));
                    },
                }
            },
            .data => {
                const e = &entries[self.idx];
                self.setCurrent(e.name);
                const n: usize = @intCast(@min(@as(u64, self.chunk), self.remaining));
                const dst = self.last[packet.data_offset..][0..n];
                if (readFull(self.fd.?, dst) != n) {
                    // The file shrank since the walk (`fread` != planned n, @0x15ee4): status 2.
                    self.end_status = .read_error;
                    return self.endPacket(buf, stream, seq);
                }
                self.remaining -= n;
                self.bytes_done += n;
                // Not the last chunk: the next 0x88's length; the last: 0x800 (@0x15f18..0x15f4c).
                const next_len = if (self.remaining > 0) self.dataLen(self.remaining) else packet.min_len;
                const p = packet.fileData(buf, stream, seq, dst, next_len, cancelling);
                if (self.remaining == 0) {
                    self.closeFile();
                    self.files_done += 1;
                    self.idx += 1;
                    self.phase = .entries;
                }
                self.endIfCancelled(cancelling);
                return p;
            },
        }
    }

    fn readFull(fd: fd_t, dst: []u8) usize {
        var got: usize = 0;
        while (got < dst.len) {
            const rc = linux.read(fd, dst[got..].ptr, dst.len - got);
            switch (errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return got,
            }
            if (rc == 0) return got;
            got += rc;
        }
        return got;
    }
};

// ---- receiver ----------------------------------------------------------------------------------

pub const Reason = enum { no_space, too_large, bad_name, unsafe_path, name_too_long, open_error, write_error, unexpected, sender_error };

/// What the daemon does after a packet: go on, the job is over, or cancel it (0x85 code 2,
/// files-re 4.5).
pub const Action = union(enum) { ok, done, cancel: Reason };

const Fail = error{ no_space, too_large, bad_name, unsafe_path, name_too_long, open_error, write_error, unexpected, sender_error };

fn reasonOf(e: Fail) Reason {
    return switch (e) {
        inline else => |x| @field(Reason, @errorName(x)),
    };
}

const Remap = struct { from: []u8, to: []u8 };

const OpenFile = struct {
    fd: fd_t,
    /// The directory holding the file (owned), to remove a partial file by name.
    dir: fd_t,
    name: [name_max + 1]u8,
    name_len: usize,
    ino: u64,
    dev_major: u32,
    dev_minor: u32,
    size: u64,
    written: u64,
    times: packet.FileTimes,
};

/// Most UTF-16 units of a received name after the skipped prefix (a longer one cannot give a
/// path of at most PATH_MAX - 1 bytes plus a trailing `\`).
const max_units: usize = path_max + 1;

/// Writes a received job below a target directory (`PasteFilesProcess` @0x12bcc), safely.
pub const Receiver = struct {
    gpa: Allocator,
    root: fd_t,
    policy: Policy,
    /// The target is on vfat/msdos: files of 4 GiB or more cancel the job (@0x13b78..0x13ba8).
    fat: bool,
    units: []u16,
    text: []u8,
    /// The decoded name as sent (`a/b/c`), and after the folder renames (`rel`).
    orig: []u8,
    orig_len: usize = 0,
    rel: []u8,
    rel_len: usize = 0,
    remaps: std.ArrayList(Remap) = .empty,
    begun: bool = false,
    over: bool = false,
    failed: ?Reason = null,
    skip: u16 = 0,
    file: ?OpenFile = null,
    /// The current file is being skipped (policy ignore): its 0x88s are discarded. The daemon may
    /// answer its data with 0x85 code 1 (files-re 4.5).
    skipping: bool = false,
    // Progress (`FilePasteStatusStru`, files-re 7).
    files_total: u32 = 0,
    files_done: u32 = 0,
    bytes_total: u64 = 0,
    bytes_done: u64 = 0,
    /// UTF-8 relative name of the current entry (as written); valid until the next call.
    current: []const u8 = "",
    /// Status byte of the sender's 0x07 (0 OK, 1 nothing found, 2 read error).
    sender_status: u8 = 0,
    skipped_existing: u32 = 0,
    renamed: u32 = 0,

    /// Open `target_dir`, an existing directory (a symlink is followed for this root only).
    pub fn init(gpa: Allocator, target_dir: []const u8, policy: Policy) !Receiver {
        const z = try gpa.dupeZ(u8, target_dir);
        defer gpa.free(z);
        var root: fd_t = undefined;
        switch (openAt(linux.AT.FDCWD, z, .{ .DIRECTORY = true, .CLOEXEC = true }, 0, &root)) {
            .SUCCESS => {},
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .ACCES, .PERM => return error.AccessDenied,
            else => return error.OpenFailed,
        }
        errdefer closeFd(root);
        var sf: Statfs = undefined;
        const fat = fstatfs(root, &sf) == .SUCCESS and sf.f_type == msdos_magic;
        const units = try gpa.alloc(u16, max_units);
        errdefer gpa.free(units);
        const text = try gpa.alloc(u8, 3 * max_units);
        errdefer gpa.free(text);
        const orig = try gpa.alloc(u8, path_max + 1);
        errdefer gpa.free(orig);
        const rel = try gpa.alloc(u8, path_max + 1);
        return .{ .gpa = gpa, .root = root, .policy = policy, .fat = fat, .units = units, .text = text, .orig = orig, .rel = rel };
    }

    /// Closes every fd; removes a partially written file.
    pub fn deinit(self: *Receiver) void {
        self.removePartial();
        closeFd(self.root);
        for (self.remaps.items) |m| {
            self.gpa.free(m.from);
            self.gpa.free(m.to);
        }
        self.remaps.deinit(self.gpa);
        self.gpa.free(self.units);
        self.gpa.free(self.text);
        self.gpa.free(self.orig);
        self.gpa.free(self.rel);
        self.* = undefined;
    }

    fn fail(self: *Receiver, e: Fail) Action {
        self.removePartial();
        self.skipping = false;
        const r = reasonOf(e);
        self.failed = r;
        return .{ .cancel = r };
    }

    /// 0x44 (`getFileListSize` @0x13786, `getFileSysInfo` @0x13741): the prefix to skip must be
    /// 1; the target's free space must be > total, strictly (@0x12d43..0x12d50).
    pub fn begin(self: *Receiver, info: packet.JobInfo) Action {
        if (self.failed) |r| return .{ .cancel = r };
        if (self.begun or self.over) return self.fail(error.unexpected);
        if (info.skip != packet.name_skip) return self.fail(error.unexpected);
        var sf: Statfs = undefined;
        if (fstatfs(self.root, &sf) != .SUCCESS) return self.fail(error.open_error);
        if (!enoughSpace(freeBytes(&sf), info.total)) return self.fail(error.no_space);
        self.begun = true;
        self.skip = info.skip;
        self.files_total = info.files;
        self.bytes_total = info.total;
        return .ok;
    }

    /// 0x87 (`folder`) or 0x86, as parsed by `packet.parseEntry` (`MAC_getFileName` @0x13808,
    /// `MAC_CreateFileFunc` @0x13b1a).
    pub fn entry(self: *Receiver, folder: bool, e: packet.EntryInfo) Action {
        if (self.failed) |r| return .{ .cancel = r };
        if (!self.begun or self.over) return self.fail(error.unexpected);
        // A new entry while the current file still waits for data.
        if (self.file != null) return self.fail(error.unexpected);
        self.skipping = false;
        self.decodeName(e.name) catch |err| return self.fail(err);
        self.current = self.rel[0..self.rel_len];
        if (folder) {
            self.makeFolder() catch |err| return self.fail(err);
        } else {
            self.makeFile(e) catch |err| return self.fail(err);
        }
        return .ok;
    }

    /// One 0x88 payload (`packet.dataPayload`) of the current file. Discarded for a skipped file.
    pub fn data(self: *Receiver, bytes: []const u8) Action {
        if (self.failed) |r| return .{ .cancel = r };
        if (self.skipping) return .ok;
        const f = &(self.file orelse return self.fail(error.unexpected));
        if (bytes.len > f.size - f.written) return self.fail(error.unexpected);
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = linux.write(f.fd, bytes[off..].ptr, bytes.len - off);
            switch (errno(rc)) {
                .SUCCESS => off += rc,
                .INTR => {},
                .NOSPC, .DQUOT => return self.fail(error.no_space),
                else => return self.fail(error.write_error),
            }
        }
        f.written += bytes.len;
        self.bytes_done += bytes.len;
        if (f.written == f.size) self.finishFile();
        return .ok;
    }

    /// 0x07 with its status byte: the job is over; an incomplete file is removed. A status other
    /// than 0 is kept in `sender_status` for the log.
    pub fn end(self: *Receiver, status: u8) Action {
        self.removePartial();
        self.skipping = false;
        self.sender_status = status;
        self.over = true;
        return .done;
    }

    /// Cancelled by us or the link: remove the partial file.
    pub fn abort(self: *Receiver) void {
        self.removePartial();
        self.skipping = false;
        self.over = true;
    }

    /// Close the complete file and apply its times (`CloseFileFunc` @0x142f6 -> `setFileStat`
    /// @0x14352: atime = [0x20], mtime = [0x28], seconds only; Linux cannot set a birth time).
    fn finishFile(self: *Receiver) void {
        const f = &self.file.?;
        const ts = unixTimes(f.times);
        _ = linux.futimens(f.fd, &ts);
        closeFd(f.fd);
        closeFd(f.dir);
        self.file = null;
        self.files_done += 1;
    }

    /// Remove the open, incomplete file, but only if the name still refers to the file we wrote.
    fn removePartial(self: *Receiver) void {
        const f = &(self.file orelse return);
        const name = f.name[0..f.name_len :0];
        var st: linux.Statx = undefined;
        if (statxAt(f.dir, name, linux.AT.SYMLINK_NOFOLLOW, &st) == .SUCCESS and st.ino == f.ino and
            st.dev_major == f.dev_major and st.dev_minor == f.dev_minor)
        {
            _ = linux.unlinkat(f.dir, name, 0);
        }
        closeFd(f.fd);
        closeFd(f.dir);
        self.file = null;
    }

    /// Decode and check a received name into `orig` and (after the folder renames) `rel`.
    /// The app does none of this (files-re 4.2, `AppendFileName` @0x1520a).
    fn decodeName(self: *Receiver, name: []const u8) Fail!void {
        if (name.len % 2 != 0) return error.bad_name;
        const n = name.len / 2;
        if (self.skip > n) return error.bad_name;
        const count = n - self.skip;
        if (count > max_units) return error.name_too_long;
        for (0..count) |i| self.units[i] = std.mem.readInt(u16, name[2 * (self.skip + i) ..][0..2], .little);
        const len = std.unicode.utf16LeToUtf8(self.text, self.units[0..count]) catch return error.bad_name;
        var out: usize = 0;
        var it = std.mem.splitScalar(u8, self.text[0..len], '\\');
        while (it.next()) |c| {
            if (c.len == 0) continue;
            if (std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return error.unsafe_path;
            for (c) |b| {
                if (b == '/') return error.unsafe_path;
                if (b < 0x20) return error.bad_name;
            }
            if (c.len > name_max) return error.name_too_long;
            const sep = @intFromBool(out > 0);
            if (out + sep + c.len > path_max) return error.name_too_long;
            if (sep == 1) self.orig[out] = '/';
            @memcpy(self.orig[out + sep ..][0..c.len], c);
            out += sep + c.len;
        }
        if (out == 0) return error.bad_name;
        self.orig_len = out;
        // Folder renames (`ReplaceFolderName` @0x1533c): the longest matching prefix, the latest
        // on a tie.
        const path = self.orig[0..out];
        var best: ?*const Remap = null;
        for (self.remaps.items) |*m| {
            if (!isPathPrefix(m.from, path)) continue;
            if (best == null or m.from.len >= best.?.from.len) best = m;
        }
        if (best) |m| {
            const rest = path[m.from.len..];
            if (m.to.len + rest.len > path_max) return error.name_too_long;
            @memcpy(self.rel[0..m.to.len], m.to);
            @memcpy(self.rel[m.to.len..][0..rest.len], rest);
            self.rel_len = m.to.len + rest.len;
        } else {
            @memcpy(self.rel[0..out], path);
            self.rel_len = out;
        }
    }

    fn isPathPrefix(prefix: []const u8, path: []const u8) bool {
        return std.mem.startsWith(u8, path, prefix) and (path.len == prefix.len or path[prefix.len] == '/');
    }

    fn splitRel(self: *const Receiver) struct { parent: []const u8, last: []const u8 } {
        const rel = self.rel[0..self.rel_len];
        if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| return .{ .parent = rel[0..i], .last = rel[i + 1 ..] };
        return .{ .parent = "", .last = rel };
    }

    /// One directory level below `dir`, never through a symlink; created (0755) if missing.
    fn openDir(dir: fd_t, c: []const u8) Fail!fd_t {
        var zb: [name_max + 1]u8 = undefined;
        const z = zName(&zb, c);
        var created = false;
        while (true) {
            var fd: fd_t = undefined;
            switch (openAt(dir, z, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0, &fd)) {
                .SUCCESS => return fd,
                .NOENT => {
                    if (created) return error.open_error;
                    created = true;
                    switch (errno(linux.mkdirat(dir, z, 0o755))) {
                        .SUCCESS, .EXIST => {},
                        .NOSPC, .DQUOT => return error.no_space,
                        .NAMETOOLONG => return error.name_too_long,
                        else => return error.open_error,
                    }
                },
                .LOOP, .NOTDIR => return error.unsafe_path,
                .NAMETOOLONG => return error.name_too_long,
                else => return error.open_error,
            }
        }
    }

    /// The directory `parent` (components joined by `/`) below the root, as an owned fd.
    fn walk(self: *Receiver, parent: []const u8) Fail!fd_t {
        var cur: fd_t = undefined;
        if (openAt(self.root, ".", .{ .DIRECTORY = true, .CLOEXEC = true }, 0, &cur) != .SUCCESS) return error.open_error;
        var it = std.mem.splitScalar(u8, parent, '/');
        while (it.next()) |c| {
            if (c.len == 0) continue;
            const nfd = openDir(cur, c) catch |err| {
                closeFd(cur);
                return err;
            };
            closeFd(cur);
            cur = nfd;
        }
        return cur;
    }

    /// 0x87 (`MAC_CreateFileFunc` @0x13bec..0x13d23): an existing folder is merged (ignore,
    /// overwrite) or a new `Name(0001)` is made (rename) and later entries below it are remapped.
    /// A non-folder in the way: renamed folder (rename), else cancelled (unsafe).
    fn makeFolder(self: *Receiver) Fail!void {
        const s = self.splitRel();
        const dir = try self.walk(s.parent);
        defer closeFd(dir);
        var zb: [name_max + 1]u8 = undefined;
        const z = zName(&zb, s.last);
        switch (errno(linux.mkdirat(dir, z, 0o755))) {
            .SUCCESS => return,
            .EXIST => {},
            .NOSPC, .DQUOT => return error.no_space,
            .NAMETOOLONG => return error.name_too_long,
            else => return error.open_error,
        }
        var st: linux.Statx = undefined;
        const is_dir = statxAt(dir, z, linux.AT.SYMLINK_NOFOLLOW, &st) == .SUCCESS and isDir(&st);
        if (self.policy != .rename) {
            if (is_dir) return; // merge
            return error.unsafe_path;
        }
        if (self.remaps.items.len >= max_remaps) return error.unexpected;
        // Number the name as sent (a folder sent again after a rename gives `Name(0002)`).
        const orig = self.orig[0..self.orig_len];
        const base = if (std.mem.lastIndexOfScalar(u8, orig, '/')) |i| orig[i + 1 ..] else orig;
        var nb: [name_max + 1]u8 = undefined;
        var n: u32 = 1;
        while (n <= max_copy) : (n += 1) {
            const nn = std.fmt.bufPrint(nb[0..name_max], "{s}({d:0>4})", .{ base, n }) catch return error.name_too_long;
            if (s.parent.len + 1 + nn.len > path_max) return error.name_too_long;
            nb[nn.len] = 0;
            switch (errno(linux.mkdirat(dir, nb[0..nn.len :0], 0o755))) {
                .SUCCESS => {},
                .EXIST => continue,
                .NOSPC, .DQUOT => return error.no_space,
                else => return error.open_error,
            }
            self.renamed += 1;
            const from = self.gpa.dupe(u8, self.orig[0..self.orig_len]) catch return error.open_error;
            const to = (if (s.parent.len > 0)
                std.mem.concat(self.gpa, u8, &.{ s.parent, "/", nn })
            else
                self.gpa.dupe(u8, nn)) catch {
                self.gpa.free(from);
                return error.open_error;
            };
            self.remaps.append(self.gpa, .{ .from = from, .to = to }) catch {
                self.gpa.free(from);
                self.gpa.free(to);
                return error.open_error;
            };
            return;
        }
        return error.open_error;
    }

    /// 0x86 (`MAC_CreateFileFunc` @0x13d6a..0x14020).
    fn makeFile(self: *Receiver, e: packet.EntryInfo) Fail!void {
        if (self.fat and e.size >= fat_limit) return error.too_large;
        const s = self.splitRel();
        const dir = try self.walk(s.parent);
        var keep_dir = false;
        defer if (!keep_dir) closeFd(dir);
        var zb: [name_max + 1]u8 = undefined;
        var name: [:0]const u8 = zName(&zb, s.last);
        var st: linux.Statx = undefined;
        var fd: fd_t = undefined;
        switch (statxAt(dir, name, linux.AT.SYMLINK_NOFOLLOW, &st)) {
            .NOENT => fd = try createExcl(dir, name) orelse return error.open_error,
            .SUCCESS => {
                if (self.policy == .ignore) {
                    // Skip (@0x13d6a..0x13d99): counted as done, its data discarded.
                    self.skipping = true;
                    self.files_done += 1;
                    self.bytes_done += e.size;
                    self.skipped_existing += 1;
                    return;
                }
                if (isReg(&st) and self.policy == .overwrite) {
                    fd = try openTrunc(dir, name);
                } else {
                    // Rename, also for anything that is not a regular file (never replace it).
                    fd = try renameFile(dir, s.last, &zb);
                    name = zb[0..std.mem.indexOfScalar(u8, &zb, 0).? :0];
                    self.renamed += 1;
                }
            },
            .NAMETOOLONG => return error.name_too_long,
            .LOOP, .NOTDIR => return error.unsafe_path,
            else => return error.open_error,
        }
        if (statxFd(fd, &st) != .SUCCESS) {
            closeFd(fd);
            return error.open_error;
        }
        keep_dir = true;
        var f: OpenFile = .{
            .fd = fd,
            .dir = dir,
            .name = undefined,
            .name_len = name.len,
            .ino = st.ino,
            .dev_major = st.dev_major,
            .dev_minor = st.dev_minor,
            .size = e.size,
            .written = 0,
            .times = e.times,
        };
        @memcpy(f.name[0 .. name.len + 1], name.ptr[0 .. name.len + 1]);
        self.file = f;
        // Zero-size file: done at once.
        if (e.size == 0) self.finishFile();
    }

    /// Create a new file (0644) that must not exist; null if it does.
    fn createExcl(dir: fd_t, name: [*:0]const u8) Fail!?fd_t {
        var fd: fd_t = undefined;
        return switch (openAt(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644, &fd)) {
            .SUCCESS => fd,
            .EXIST => null,
            .NOSPC, .DQUOT => error.no_space,
            .NAMETOOLONG => error.name_too_long,
            else => error.open_error,
        };
    }

    /// Overwrite an existing regular file (`fopen "w"` @0x13fc0), never through a symlink.
    fn openTrunc(dir: fd_t, name: [*:0]const u8) Fail!fd_t {
        var fd: fd_t = undefined;
        switch (openAt(dir, name, .{ .ACCMODE = .WRONLY, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0, &fd)) {
            .SUCCESS => {},
            .LOOP, .NXIO => return error.unsafe_path,
            .NOSPC, .DQUOT => return error.no_space,
            else => return error.open_error,
        }
        var st: linux.Statx = undefined;
        if (statxFd(fd, &st) != .SUCCESS or !isReg(&st)) {
            closeFd(fd);
            return error.unsafe_path;
        }
        return fd;
    }

    /// `name(0001).ext`, the number before the last `.` (@0x13df5..0x13fbb): `a.tar.gz` ->
    /// `a.tar(0001).gz`, `.bashrc` -> `(0001).bashrc`, no dot -> `name(0001)`. The first free
    /// of 0001..9999 (created with O_EXCL); all taken -> open_error (the app reuses 9999).
    /// The new name is left NUL-terminated in `out`.
    fn renameFile(dir: fd_t, last: []const u8, out: *[name_max + 1]u8) Fail!fd_t {
        var orig: [name_max]u8 = undefined;
        @memcpy(orig[0..last.len], last);
        const base = orig[0..last.len];
        const dot = std.mem.lastIndexOfScalar(u8, base, '.');
        var n: u32 = 1;
        while (n <= max_copy) : (n += 1) {
            const nn = (if (dot) |d|
                std.fmt.bufPrint(out[0..name_max], "{s}({d:0>4}){s}", .{ base[0..d], n, base[d..] })
            else
                std.fmt.bufPrint(out[0..name_max], "{s}({d:0>4})", .{ base, n })) catch return error.name_too_long;
            out[nn.len] = 0;
            if (try createExcl(dir, out[0..nn.len :0])) |fd| return fd;
        }
        return error.open_error;
    }
};

// ---- tests -------------------------------------------------------------------------------------

const testing = std.testing;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

fn ascii(comptime s: []const u8) [s.len]u16 {
    @setEvalBranchQuota(10_000);
    var out: [s.len]u16 = undefined;
    for (s, 0..) |c, i| out[i] = c;
    return out;
}

fn tmpPath(tmp: *testing.TmpDir, sub: []const u8) ![]u8 {
    const base = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(base);
    if (sub.len == 0) return testing.allocator.dupe(u8, base);
    return std.fs.path.join(testing.allocator, &.{ base, sub });
}

fn writeFile(dir: std.fs.Dir, path: []const u8, data_: []const u8, mtime_s: i64) !void {
    try dir.writeFile(.{ .sub_path = path, .data = data_ });
    var f = try dir.openFile(path, .{ .mode = .read_write });
    defer f.close();
    try f.updateTimes(@as(i128, mtime_s - 50) * std.time.ns_per_s, @as(i128, mtime_s) * std.time.ns_per_s);
}

fn expectNames(offer: *const Offer, expected: []const []const u8) !void {
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    for (offer.entries.items) |e| {
        var b: [4096]u8 = undefined;
        const n = try std.unicode.utf16LeToUtf8(&b, e.name);
        try got.appendSlice(testing.allocator, b[0..n]);
        try got.append(testing.allocator, '|');
    }
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    for (expected) |s| {
        try want.appendSlice(testing.allocator, s);
        try want.append(testing.allocator, '|');
    }
    try testing.expectEqualStrings(want.items, got.items);
}

test "Offer: the app's walk order (GetAllFolderAndFileOnDirByUrl @0x5ee9) and wire names" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.makePath("Top/Sub/Deep");
    try d.makePath("Top/Abc");
    try d.makePath("Other");
    try writeFile(d, "Top/z.txt", "zz", 1_600_000_000);
    try writeFile(d, "Top/a.txt", "aaa", 1_600_000_100);
    try writeFile(d, "Top/.hidden", "h", 1_600_000_200);
    try writeFile(d, "Top/.DS_Store", "junk", 1_600_000_200);
    try writeFile(d, "Top/Sub/b.txt", "bbbb", 1_600_000_300);
    try writeFile(d, "Top/Sub/Deep/c", "", 1_600_000_400);
    try writeFile(d, "Other/o", "o", 1_600_000_400);
    try writeFile(d, "b", "bb", 1_600_000_500);
    try d.symLink("a.txt", "Top/link", .{});
    try d.symLink("Sub", "Top/dirlink", .{});
    try d.symLink("Top", "toplink", .{});
    try testing.expectEqual(linux.E.SUCCESS, errno(linux.mknodat(d.fd, "Top/fifo", linux.S.IFIFO | 0o644, 0)));
    const paths = [_][]const u8{
        try tmpPath(&tmp, "b"), try tmpPath(&tmp, "Top/"), try tmpPath(&tmp, "toplink"), try tmpPath(&tmp, "Other"),
    };
    defer for (paths) |p| testing.allocator.free(p);
    var offer = try Offer.init(testing.allocator, &paths);
    defer offer.deinit();
    try expectNames(&offer, &.{
        "\\Top\\",        "\\Top\\Abc\\", "\\Top\\Sub\\", "\\Top\\Sub\\Deep\\", "\\Top\\Sub\\Deep\\c", "\\Top\\Sub\\b.txt",
        "\\Top\\.hidden", "\\Top\\a.txt", "\\Top\\z.txt", "\\Other\\",          "\\Other\\o",          "\\b",
    });
    try testing.expectEqual(@as(u32, 7), offer.files);
    try testing.expectEqual(@as(u64, 2 + 3 + 1 + 4 + 0 + 1 + 2), offer.total);
    try testing.expectEqual(@as(u32, 1), offer.skipped); // the selected symlink
    const e = offer.entries.items[7]; // \Top\a.txt
    try testing.expectEqual(Entry.Kind.file, e.kind);
    try testing.expectEqual(@as(u64, 3), e.size);
    try testing.expect(std.mem.endsWith(u8, e.path, "/Top/a.txt"));
    try testing.expect(e.path[0] == '/');
    try testing.expectEqual(packet.filetime(1_600_000_100), e.times.change); // mtime, not ctime
    try testing.expectEqual(packet.filetime(1_600_000_050), e.times.access);
    try testing.expectEqual(Entry.Kind.dir, offer.entries.items[0].kind);
    try testing.expectEqual(@as(u64, 0), offer.entries.items[0].size);
    // A missing selection.
    const missing = try tmpPath(&tmp, "nope");
    defer testing.allocator.free(missing);
    try testing.expectError(error.FileNotFound, Offer.init(testing.allocator, &.{missing}));
    try testing.expectError(error.BadPath, Offer.init(testing.allocator, &.{"relative/path"}));
    const dotdot = try tmpPath(&tmp, "Top/..");
    defer testing.allocator.free(dotdot);
    try testing.expectError(error.BadPath, Offer.init(testing.allocator, &.{dotdot}));
    // The entry limit: 12 entries fit exactly, 11 do not.
    var exact = try Offer.initLimit(testing.allocator, &paths, 12);
    exact.deinit();
    try testing.expectError(error.TooManyEntries, Offer.initLimit(testing.allocator, &paths, 11));
}

test "Offer: names that cannot go on the wire and unreadable entries are skipped and counted" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.makePath("T");
    try writeFile(d, "T/ok", "1", 1_600_000_000);
    try writeFile(d, "T/bad\xff", "1", 1_600_000_000); // invalid UTF-8
    try writeFile(d, "T/back\\slash", "1", 1_600_000_000);
    try writeFile(d, "T/ctl\x01", "1", 1_600_000_000);
    // A folder whose wire name exceeds max_name_units (with its contents).
    const long = "x" ** 250;
    try d.makePath("T/" ++ long ++ "/" ++ long ++ "/" ++ long ++ "/" ++ long);
    try writeFile(d, "T/" ++ long ++ "/f", "22", 1_600_000_000);
    const root = linux.getuid() == 0;
    if (!root) {
        try writeFile(d, "T/secret", "1", 1_600_000_000);
        try d.makePath("T/closed");
        try testing.expectEqual(linux.E.SUCCESS, errno(linux.fchmodat(d.fd, "T/secret", 0, 0)));
        try testing.expectEqual(linux.E.SUCCESS, errno(linux.fchmodat(d.fd, "T/closed", 0, 0)));
    }
    defer if (!root) {
        _ = linux.fchmodat(d.fd, "T/closed", 0o755, 0);
    };
    const p = try tmpPath(&tmp, "T");
    defer testing.allocator.free(p);
    var offer = try Offer.init(testing.allocator, &.{p});
    defer offer.deinit();
    const deep = "\\T\\" ++ long ++ "\\" ++ long ++ "\\" ++ long ++ "\\";
    try expectNames(&offer, &.{ "\\T\\", "\\T\\" ++ long ++ "\\", "\\T\\" ++ long ++ "\\" ++ long ++ "\\", deep, "\\T\\" ++ long ++ "\\f", "\\T\\ok" });
    try testing.expectEqual(@as(u32, if (root) 4 else 6), offer.skipped);
    try testing.expectEqual(@as(u32, 2), offer.files);
}

fn packetsEqual(want: []const u8, got: []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    try testing.expectEqualSlices(u8, want, got);
    try packet.checkOutbound(got);
}

const TestTree = struct {
    tmp: testing.TmpDir,
    offer: Offer,

    /// Top/ with e0 (0 bytes), f5 (5), g12 (12).
    fn init() !TestTree {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.makePath("Top");
        try writeFile(tmp.dir, "Top/e0", "", 1_650_000_000);
        try writeFile(tmp.dir, "Top/f5", "hello", 1_650_000_001);
        try writeFile(tmp.dir, "Top/g12", "0123456789ab", 1_650_000_002);
        const p = try tmpPath(&tmp, "Top");
        defer testing.allocator.free(p);
        return .{ .tmp = tmp, .offer = try Offer.init(testing.allocator, &.{p}) };
    }

    fn deinit(self: *TestTree) void {
        self.offer.deinit();
        self.tmp.cleanup();
    }

    fn e(self: *TestTree, i: usize) *const Entry {
        return &self.offer.entries.items[i];
    }
};

test "Sender: packet sequence, NextPacketSize chain and chunking (files-re 2.6)" {
    var t = try TestTree.init();
    defer t.deinit();
    var s = try Sender.init(&t.offer, 5);
    defer s.deinit();
    var buf: [0x800]u8 = undefined;
    var wbuf: [0x800]u8 = undefined;
    const S: u32 = 42;
    try testing.expect(s.again(&buf) == null);

    try packetsEqual(&packet.sendFiles(S, 17, 3), s.next(&buf, S, 1).?);
    try testing.expectEqual(@as(u8, 1), buf[0x0F]);
    try packetsEqual(&packet.folderInfo(S, 2, L("\\Top\\"), false), s.next(&buf, S, 2).?);
    try testing.expectEqualStrings("Top", s.current);
    try packetsEqual(&packet.fileInfo(S, 3, 0, t.e(1).times, L("\\Top\\e0"), 0x800, false), s.next(&buf, S, 3).?);
    try testing.expectEqual(@as(u32, 1), s.files_done);
    try packetsEqual(&packet.fileInfo(S, 4, 5, t.e(2).times, L("\\Top\\f5"), 0x800, false), s.next(&buf, S, 4).?);
    try testing.expectEqualStrings("Top/f5", s.current);
    try packetsEqual(packet.fileData(&wbuf, S, 5, "hello", 0x800, false), s.next(&buf, S, 5).?);
    try testing.expectEqual(@as(u32, 2), s.files_done);
    try packetsEqual(&packet.fileInfo(S, 6, 12, t.e(3).times, L("\\Top\\g12"), 0x800, false), s.next(&buf, S, 6).?);
    try packetsEqual(packet.fileData(&wbuf, S, 7, "01234", 0x800, false), s.next(&buf, S, 7).?);
    try packetsEqual(packet.fileData(&wbuf, S, 8, "56789", 0x800, false), s.next(&buf, S, 8).?);
    try packetsEqual(packet.fileData(&wbuf, S, 9, "ab", 0x800, false), s.next(&buf, S, 9).?);
    try testing.expectEqual(@as(u64, 17), s.bytes_done);
    try testing.expect(!s.done);
    try packetsEqual(&packet.fileEnd(S, 10, .ok), s.next(&buf, S, 10).?);
    try testing.expect(s.done);
    try testing.expectEqual(packet.FileEndStatus.ok, s.status);
    try testing.expectEqual(@as(u32, 3), s.files_done);
    try testing.expect(s.next(&buf, S, 11) == null);
}

test "Sender: [0x04] follows the length of the next 0x88 (chunk 0x1000, file 0x2800 bytes)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var content: [0x2800]u8 = undefined;
    for (&content, 0..) |*c, i| c.* = @truncate(i *% 7 +% 1);
    try writeFile(tmp.dir, "big", &content, 1_650_000_000);
    const p = try tmpPath(&tmp, "big");
    defer testing.allocator.free(p);
    var offer = try Offer.init(testing.allocator, &.{p});
    defer offer.deinit();
    var s = try Sender.init(&offer, 0x1000);
    defer s.deinit();
    const buf = try testing.allocator.alloc(u8, 0x1800);
    defer testing.allocator.free(buf);
    const wbuf = try testing.allocator.alloc(u8, 0x1800);
    defer testing.allocator.free(wbuf);
    try packetsEqual(&packet.sendFiles(3, 0x2800, 1), s.next(buf, 3, 77).?); // the 0x44 always has TxSeq 1
    try packetsEqual(&packet.fileInfo(3, 2, 0x2800, offer.entries.items[0].times, L("\\big"), 0x1800, false), s.next(buf, 3, 2).?);
    try packetsEqual(packet.fileData(wbuf, 3, 3, content[0..0x1000], 0x1800, false), s.next(buf, 3, 3).?);
    try packetsEqual(packet.fileData(wbuf, 3, 4, content[0x1000..0x2000], 0x1000, false), s.next(buf, 3, 4).?);
    try packetsEqual(packet.fileData(wbuf, 3, 5, content[0x2000..], 0x800, false), s.next(buf, 3, 5).?);
    try packetsEqual(&packet.fileEnd(3, 6, .ok), s.next(buf, 3, 6).?);
    try testing.expect(s.next(buf, 3, 7) == null);
    try testing.expectError(error.InvalidChunk, Sender.init(&offer, 0));
    try testing.expectError(error.InvalidChunk, Sender.init(&offer, packet.max_len - packet.data_offset + 1));
}

test "Sender: skipFile after a 0x85 code 1 goes on with the next entry" {
    var t = try TestTree.init();
    defer t.deinit();
    var s = try Sender.init(&t.offer, 5);
    defer s.deinit();
    var buf: [0x800]u8 = undefined;
    for (1..6) |i| _ = s.next(&buf, 1, @intCast(i)).?; // 44 87 86(e0) 86(f5) 88(hello)
    s.skipFile(); // no effect between files
    try testing.expectEqual(@as(u32, 2), s.files_done);
    try testing.expectEqual(@as(u8, 0x86), s.next(&buf, 1, 6).?[0x0C]); // g12
    try testing.expectEqual(@as(u8, 0x88), s.next(&buf, 1, 7).?[0x0C]);
    s.skipFile();
    try testing.expectEqual(@as(u32, 3), s.files_done);
    try testing.expectEqual(@as(u64, 17), s.bytes_done);
    try packetsEqual(&packet.fileEnd(1, 8, .ok), s.next(&buf, 1, 8).?);
}

test "Sender: cancel marks the next packet (flags 0x03, [0x04] 0) and ends the job" {
    var t = try TestTree.init();
    defer t.deinit();
    var buf: [0x800]u8 = undefined;
    var wbuf: [0x800]u8 = undefined;
    // Cancel before anything: nothing at all.
    {
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        s.cancel();
        try testing.expect(s.next(&buf, 1, 1) == null);
        try testing.expect(s.done);
    }
    // On a 0x87.
    {
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        _ = s.next(&buf, 1, 1).?;
        s.cancel();
        try packetsEqual(&packet.folderInfo(1, 2, L("\\Top\\"), true), s.next(&buf, 1, 2).?);
        try testing.expect(s.done);
        try testing.expect(s.next(&buf, 1, 3) == null);
    }
    // On a 0x86.
    {
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        for (1..3) |i| _ = s.next(&buf, 1, @intCast(i)).?;
        s.cancel();
        try packetsEqual(&packet.fileInfo(1, 3, 0, t.e(1).times, L("\\Top\\e0"), 0, true), s.next(&buf, 1, 3).?);
        try testing.expect(s.next(&buf, 1, 4) == null);
    }
    // In the middle of a file's data.
    {
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        for (1..8) |i| _ = s.next(&buf, 1, @intCast(i)).?; // ... 86(g12) 88(01234)
        s.cancel();
        const p = s.next(&buf, 1, 8).?;
        try packetsEqual(packet.fileData(&wbuf, 1, 8, "56789", 0, true), p);
        try testing.expectEqual(@as(u8, 0x03), p[0x0E]);
        try testing.expect(s.done);
        try testing.expect(s.next(&buf, 1, 9) == null);
        try testing.expect(s.fd == null);
    }
    // When the next packet is the 0x07 anyway: a normal 0x07.
    {
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        for (1..10) |i| _ = s.next(&buf, 1, @intCast(i)).?;
        s.cancel();
        try packetsEqual(&packet.fileEnd(1, 10, .ok), s.next(&buf, 1, 10).?);
        try testing.expect(s.next(&buf, 1, 11) == null);
    }
}

test "Sender: empty offer -> 0x44 {0, 0} then 0x07 status 1 (@0x13582)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.symLink("nowhere", "ln", .{});
    const p = try tmpPath(&tmp, "ln");
    defer testing.allocator.free(p);
    var offer = try Offer.init(testing.allocator, &.{p});
    defer offer.deinit();
    try testing.expectEqual(@as(usize, 0), offer.entries.items.len);
    var s = try Sender.init(&offer, 5);
    defer s.deinit();
    var buf: [0x800]u8 = undefined;
    try packetsEqual(&packet.sendFiles(9, 0, 0), s.next(&buf, 9, 1).?);
    try packetsEqual(&packet.fileEnd(9, 2, .not_found), s.next(&buf, 9, 2).?);
    try testing.expectEqual(packet.FileEndStatus.not_found, s.status);
    try testing.expect(s.next(&buf, 9, 3) == null);
}

test "Sender: a file that shrank or vanished after the walk ends the job with 0x07 status 2" {
    var buf: [0x800]u8 = undefined;
    var wbuf: [0x800]u8 = undefined;
    {
        var t = try TestTree.init();
        defer t.deinit();
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        try t.tmp.dir.writeFile(.{ .sub_path = "Top/g12", .data = "0123456" }); // 7 of 12 bytes
        for (1..6) |i| _ = s.next(&buf, 1, @intCast(i)).?;
        try testing.expectEqual(@as(u8, 0x86), s.next(&buf, 1, 6).?[0x0C]);
        try packetsEqual(packet.fileData(&wbuf, 1, 7, "01234", 0x800, false), s.next(&buf, 1, 7).?);
        try packetsEqual(&packet.fileEnd(1, 8, .read_error), s.next(&buf, 1, 8).?);
        try testing.expectEqual(packet.FileEndStatus.read_error, s.status);
        try testing.expect(s.next(&buf, 1, 9) == null);
    }
    {
        var t = try TestTree.init();
        defer t.deinit();
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        try t.tmp.dir.deleteFile("Top/f5");
        for (1..4) |i| _ = s.next(&buf, 1, @intCast(i)).?;
        try packetsEqual(&packet.fileEnd(1, 4, .read_error), s.next(&buf, 1, 4).?);
        try testing.expect(s.next(&buf, 1, 5) == null);
    }
    {
        // A file replaced by a FIFO after the walk: no hang, status 2.
        var t = try TestTree.init();
        defer t.deinit();
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        try t.tmp.dir.deleteFile("Top/f5");
        try testing.expectEqual(linux.E.SUCCESS, errno(linux.mknodat(t.tmp.dir.fd, "Top/f5", linux.S.IFIFO | 0o644, 0)));
        for (1..4) |i| _ = s.next(&buf, 1, @intCast(i)).?;
        try packetsEqual(&packet.fileEnd(1, 4, .read_error), s.next(&buf, 1, 4).?);
    }
    {
        // A file replaced by a symlink after the walk is not read through it.
        var t = try TestTree.init();
        defer t.deinit();
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        try t.tmp.dir.deleteFile("Top/f5");
        try t.tmp.dir.symLink("g12", "Top/f5", .{});
        for (1..4) |i| _ = s.next(&buf, 1, @intCast(i)).?;
        try packetsEqual(&packet.fileEnd(1, 4, .read_error), s.next(&buf, 1, 4).?);
    }
    {
        // A file that grew: only the walk-time size is sent.
        var t = try TestTree.init();
        defer t.deinit();
        var s = try Sender.init(&t.offer, 5);
        defer s.deinit();
        try t.tmp.dir.writeFile(.{ .sub_path = "Top/f5", .data = "hello world" });
        for (1..5) |i| _ = s.next(&buf, 1, @intCast(i)).?;
        try packetsEqual(packet.fileData(&wbuf, 1, 5, "hello", 0x800, false), s.next(&buf, 1, 5).?);
        try testing.expectEqual(@as(u8, 0x86), s.next(&buf, 1, 6).?[0x0C]);
    }
}

test "Sender: again() rebuilds the last packet byte for byte" {
    var t = try TestTree.init();
    defer t.deinit();
    var s = try Sender.init(&t.offer, 5);
    defer s.deinit();
    var buf: [0x800]u8 = undefined;
    var copy: [0x800]u8 = undefined;
    var again_buf: [0x800]u8 = undefined;
    var seq: u8 = 1;
    while (s.next(&buf, 7, seq)) |p| : (seq += 1) {
        @memcpy(copy[0..p.len], p);
        @memset(&buf, 0xAA);
        const a = s.again(&again_buf).?;
        try testing.expectEqualSlices(u8, copy[0..p.len], a);
    }
    try testing.expectEqual(@as(u8, 11), seq);
}

// -- receiver tests --

fn feed(r: *Receiver, p: []const u8) Action {
    const h = packet.parseHeader(p).?;
    return switch (h.ty) {
        .send_files => r.begin(packet.parseSendFiles(p).?),
        .folder_info => r.entry(true, packet.parseEntry(p).?),
        .file_info => r.entry(false, packet.parseEntry(p).?),
        .data => r.data(packet.dataPayload(p).?),
        .file_end => r.end(p[0x10]),
        else => unreachable,
    };
}

fn readAll(dir: std.fs.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(testing.allocator, path, 1 << 20);
}

fn mtimeOf(dir: std.fs.Dir, path: []const u8) !i128 {
    const st = try dir.statFile(path);
    return st.mtime;
}

test "Receiver: round trip from a Sender gives the same tree, contents and mtimes" {
    var src = testing.tmpDir(.{ .iterate = true });
    defer src.cleanup();
    var dst = testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    try src.dir.makePath("Top/Sub/Empty");
    var big: [100]u8 = undefined;
    for (&big, 0..) |*c, i| c.* = @truncate(i * 3);
    try writeFile(src.dir, "Top/Sub/big", &big, 1_500_000_000);
    try writeFile(src.dir, "Top/e", "", 1_500_000_100);
    try writeFile(src.dir, "Top/x.txt", "seven!!", 1_500_000_200);
    try writeFile(src.dir, "one", "1", 1_500_000_300);
    const paths = [_][]const u8{ try tmpPath(&src, "Top"), try tmpPath(&src, "one") };
    defer for (paths) |p| testing.allocator.free(p);
    var offer = try Offer.init(testing.allocator, &paths);
    defer offer.deinit();
    var s = try Sender.init(&offer, 7);
    defer s.deinit();
    const target = try tmpPath(&dst, "");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .rename);
    defer r.deinit();
    var buf: [0x800]u8 = undefined;
    var seq: u8 = 1;
    var last: Action = .ok;
    while (s.next(&buf, 5, seq)) |p| : (seq +%= 1) {
        last = feed(&r, p);
        if (last != .ok) break;
    }
    try testing.expectEqual(Action.done, last);
    try testing.expectEqual(@as(u32, 4), r.files_done);
    try testing.expectEqual(@as(u32, 4), r.files_total);
    try testing.expectEqual(@as(u64, 108), r.bytes_done);
    try testing.expectEqual(@as(u64, 108), r.bytes_total);
    try testing.expectEqual(@as(u8, 0), r.sender_status);
    for ([_][]const u8{ "Top/Sub/big", "Top/e", "Top/x.txt", "one" }) |f| {
        const a = try readAll(src.dir, f);
        defer testing.allocator.free(a);
        const b = try readAll(dst.dir, f);
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, a, b);
        try testing.expectEqual(try mtimeOf(src.dir, f), try mtimeOf(dst.dir, f));
    }
    var empty = try dst.dir.openDir("Top/Sub/Empty", .{});
    empty.close();
}

fn beginJob(r: *Receiver) !void {
    try testing.expectEqual(Action.ok, r.begin(.{ .total = 100, .files = 1, .skip = 1 }));
}

const times0 = packet.FileTimes{ .birth = packet.filetime(1_400_000_000), .access = packet.filetime(1_400_000_001), .change = packet.filetime(1_400_000_002) };

fn fileEntry(r: *Receiver, name: []const u16, size: u64) Action {
    const p = packet.fileInfo(1, 2, size, times0, name, 0x800, false);
    return r.entry(false, packet.parseEntry(&p).?);
}

fn folderEntry(r: *Receiver, name: []const u16) Action {
    const p = packet.folderInfo(1, 2, name, false);
    return r.entry(true, packet.parseEntry(&p).?);
}

fn putFile(r: *Receiver, name: []const u16, content: []const u8) Action {
    const a = fileEntry(r, name, content.len);
    if (a != .ok or content.len == 0) return a;
    return r.data(content);
}

/// The names in `dir` (sorted, joined by `|`).
fn listing(dir: std.fs.Dir) ![]u8 {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| testing.allocator.free(n);
        names.deinit(testing.allocator);
    }
    var it = dir.iterate();
    while (try it.next()) |e| try names.append(testing.allocator, try testing.allocator.dupe(u8, e.name));
    std.mem.sort([]u8, names.items, {}, struct {
        fn f(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.f);
    var out: std.ArrayList(u8) = .empty;
    for (names.items, 0..) |n, i| {
        if (i > 0) try out.append(testing.allocator, '|');
        try out.appendSlice(testing.allocator, n);
    }
    return out.toOwnedSlice(testing.allocator);
}

fn expectListing(dir: std.fs.Dir, want: []const u8) !void {
    const got = try listing(dir);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "Receiver: path traversal attempts are cancelled and write nothing outside the target" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.makePath("out/a");
    const target = try tmpPath(&tmp, "out");
    defer testing.allocator.free(target);
    const Case = struct { name: []const u16, folder: bool, want: Reason };
    const nul = [_]u16{ '\\', 'x', 0, 'y' };
    const ctl = [_]u16{ '\\', 'x', 0x1F };
    const lone = [_]u16{ '\\', 'x', 0xD800 };
    const cases = [_]Case{
        .{ .name = L("\\..\\x"), .folder = false, .want = .unsafe_path },
        .{ .name = L("\\a\\..\\..\\x"), .folder = false, .want = .unsafe_path },
        .{ .name = L("\\..\\"), .folder = true, .want = .unsafe_path },
        .{ .name = L("\\a\\..\\..\\y\\"), .folder = true, .want = .unsafe_path },
        .{ .name = L("\\.\\x"), .folder = false, .want = .unsafe_path },
        .{ .name = L("\\a/../../x"), .folder = false, .want = .unsafe_path },
        .{ .name = L("\\../x"), .folder = false, .want = .unsafe_path },
        .{ .name = L("\\a/../../y\\"), .folder = true, .want = .unsafe_path },
        .{ .name = &nul, .folder = false, .want = .bad_name },
        .{ .name = &ctl, .folder = false, .want = .bad_name },
        .{ .name = &lone, .folder = false, .want = .bad_name },
        .{ .name = L("\\"), .folder = true, .want = .bad_name },
        .{ .name = L("\\\\\\"), .folder = false, .want = .bad_name },
    };
    for (cases) |c| for ([_]Policy{ .ignore, .overwrite, .rename }) |pol| {
        var r = try Receiver.init(testing.allocator, target, pol);
        defer r.deinit();
        try beginJob(&r);
        const a = if (c.folder) folderEntry(&r, c.name) else putFile(&r, c.name, "evil");
        try testing.expectEqual(Action{ .cancel = c.want }, a);
        // Cancelled jobs stay cancelled.
        try testing.expectEqual(Action{ .cancel = c.want }, r.data("more"));
    };
    try expectListing(tmp.dir, "out");
    var out = try tmp.dir.openDir("out", .{ .iterate = true });
    defer out.close();
    try expectListing(out, "a");
    var a = try tmp.dir.openDir("out/a", .{ .iterate = true });
    defer a.close();
    try expectListing(a, "");
}

test "Receiver: name checks (skip, component and path length)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    {
        // skip larger than the name.
        var r = try Receiver.init(testing.allocator, target, .ignore);
        defer r.deinit();
        try testing.expectEqual(Action.ok, r.begin(.{ .total = 0, .files = 1, .skip = 1 }));
        r.skip = 3;
        try testing.expectEqual(Action{ .cancel = .bad_name }, fileEntry(&r, L("\\a"), 0));
    }
    {
        var r = try Receiver.init(testing.allocator, target, .ignore);
        defer r.deinit();
        try beginJob(&r);
        const c255 = ascii("\\" ++ "c" ** 255);
        try testing.expectEqual(Action.ok, fileEntry(&r, &c255, 0));
        const c256 = ascii("\\" ++ "c" ** 256);
        try testing.expectEqual(Action{ .cancel = .name_too_long }, fileEntry(&r, &c256, 0));
    }
    {
        // A whole path above 4095 bytes (built from a long raw entry).
        var r = try Receiver.init(testing.allocator, target, .ignore);
        defer r.deinit();
        try beginJob(&r);
        var raw: [2 * 4200]u8 = undefined;
        var n: usize = 0;
        while (n < 4200) : (n += 1) {
            const u: u16 = if (n % 200 == 0) '\\' else 'd';
            std.mem.writeInt(u16, raw[2 * n ..][0..2], u, .little);
        }
        try testing.expectEqual(Action{ .cancel = .name_too_long }, r.entry(false, .{ .size = 0, .times = times0, .name = &raw }));
        var r2 = try Receiver.init(testing.allocator, target, .ignore);
        defer r2.deinit();
        try beginJob(&r2);
        try testing.expectEqual(Action{ .cancel = .name_too_long }, r2.entry(false, .{ .size = 0, .times = times0, .name = raw[0 .. 2 * 4097 + 2] }));
    }
    {
        // Exactly 4095 bytes pass, 4096 do not: 15 components of 255, then 128 and 126 or 127.
        for ([_]usize{ 126, 127 }) |last| {
            var r = try Receiver.init(testing.allocator, target, .ignore);
            defer r.deinit();
            try beginJob(&r);
            var raw: [2 * 4200]u8 = undefined;
            var n: usize = 0;
            const lens = [_]usize{255} ** 15 ++ [_]usize{ 128, last };
            for (lens, 0..) |len, k| {
                std.mem.writeInt(u16, raw[2 * n ..][0..2], '\\', .little);
                n += 1;
                for (0..len) |_| {
                    std.mem.writeInt(u16, raw[2 * n ..][0..2], 'a' + @as(u16, @intCast(k)), .little);
                    n += 1;
                }
            }
            const a = r.entry(false, .{ .size = 0, .times = times0, .name = raw[0 .. 2 * n] });
            try testing.expectEqual(if (last == 126) Action.ok else Action{ .cancel = .name_too_long }, a);
            if (last == 126) try testing.expectEqual(@as(usize, 4095), r.current.len);
        }
        try tmp.dir.deleteTree("a" ** 255);
    }
    try expectListing(tmp.dir, "c" ** 255);
}

test "Receiver: symlinks planted in the target are never followed, for any policy" {
    for ([_]Policy{ .ignore, .overwrite, .rename }) |pol| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.makePath("out");
        try tmp.dir.makePath("outside");
        try tmp.dir.writeFile(.{ .sub_path = "outside/secret", .data = "keep" });
        try tmp.dir.symLink("../outside", "out/evil", .{});
        try tmp.dir.symLink("../outside/secret", "out/f.txt", .{});
        const target = try tmpPath(&tmp, "out");
        defer testing.allocator.free(target);
        // A folder entry on the dir symlink, then a file below it.
        {
            var r = try Receiver.init(testing.allocator, target, pol);
            defer r.deinit();
            try beginJob(&r);
            const a = folderEntry(&r, L("\\evil\\"));
            if (pol == .rename) {
                try testing.expectEqual(Action.ok, a);
                try testing.expectEqual(Action.ok, putFile(&r, L("\\evil\\x"), "data"));
                const got = try readAll(tmp.dir, "out/evil(0001)/x");
                defer testing.allocator.free(got);
                try testing.expectEqualStrings("data", got);
            } else {
                try testing.expectEqual(Action{ .cancel = .unsafe_path }, a);
            }
        }
        // A file below the dir symlink without its folder entry.
        {
            var r = try Receiver.init(testing.allocator, target, pol);
            defer r.deinit();
            try beginJob(&r);
            try testing.expectEqual(Action{ .cancel = .unsafe_path }, putFile(&r, L("\\evil\\y"), "data"));
            try testing.expectEqual(Action{ .cancel = .unsafe_path }, folderEntry(&r, L("\\evil\\sub\\")));
        }
        // The file symlink.
        {
            var r = try Receiver.init(testing.allocator, target, pol);
            defer r.deinit();
            try beginJob(&r);
            try testing.expectEqual(Action.ok, putFile(&r, L("\\f.txt"), "evil"));
            if (pol == .ignore) {
                try testing.expectEqual(@as(u32, 1), r.skipped_existing);
                try testing.expect(r.skipping);
            } else {
                const got = try readAll(tmp.dir, "out/f(0001).txt");
                defer testing.allocator.free(got);
                try testing.expectEqualStrings("evil", got);
                try testing.expectEqual(@as(u32, 1), r.renamed);
            }
        }
        var outside = try tmp.dir.openDir("outside", .{ .iterate = true });
        defer outside.close();
        try expectListing(outside, "secret");
        const secret = try readAll(tmp.dir, "outside/secret");
        defer testing.allocator.free(secret);
        try testing.expectEqualStrings("keep", secret);
        var lb: [64]u8 = undefined;
        try testing.expectEqualStrings("../outside/secret", try tmp.dir.readLink("out/f.txt", &lb));
        try testing.expectEqualStrings("../outside", try tmp.dir.readLink("out/evil", &lb));
    }
}

fn expectContent(dir: std.fs.Dir, path: []const u8, want: []const u8) !void {
    const got = try readAll(dir, path);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

fn setupExisting(tmp: *testing.TmpDir) !void {
    try tmp.dir.makePath("Dir");
    try tmp.dir.writeFile(.{ .sub_path = "a.tar.gz", .data = "old-tgz" });
    try tmp.dir.writeFile(.{ .sub_path = ".bashrc", .data = "old-rc" });
    try tmp.dir.writeFile(.{ .sub_path = "noext", .data = "old-noext-long" });
    try tmp.dir.writeFile(.{ .sub_path = "Dir/old", .data = "old" });
}

test "Receiver: policy ignore skips existing files (counted) and merges folders" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try setupExisting(&tmp);
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .ignore);
    defer r.deinit();
    try beginJob(&r);
    try testing.expectEqual(Action.ok, fileEntry(&r, L("\\a.tar.gz"), 10));
    try testing.expect(r.skipping);
    try testing.expectEqual(Action.ok, r.data("new-conten"));
    try testing.expectEqual(Action.ok, r.data("discarded too"));
    try testing.expectEqual(@as(u32, 1), r.skipped_existing);
    try testing.expectEqual(@as(u32, 1), r.files_done);
    try testing.expectEqual(@as(u64, 10), r.bytes_done);
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Dir\\")));
    try testing.expect(!r.skipping);
    try testing.expectEqual(Action.ok, putFile(&r, L("\\Dir\\new"), "N"));
    try testing.expectEqual(Action.done, r.end(0));
    try expectContent(tmp.dir, "a.tar.gz", "old-tgz");
    try expectContent(tmp.dir, "Dir/new", "N");
    try expectListing(tmp.dir, ".bashrc|Dir|a.tar.gz|noext");
}

test "Receiver: policy overwrite truncates existing files and merges folders" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try setupExisting(&tmp);
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .overwrite);
    defer r.deinit();
    try beginJob(&r);
    try testing.expectEqual(Action.ok, putFile(&r, L("\\noext"), "short"));
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Dir\\")));
    try testing.expectEqual(Action.ok, putFile(&r, L("\\Dir\\old"), "replaced"));
    try testing.expectEqual(@as(u32, 0), r.skipped_existing);
    try testing.expectEqual(@as(u32, 0), r.renamed);
    try expectContent(tmp.dir, "noext", "short");
    try expectContent(tmp.dir, "Dir/old", "replaced");
    try expectListing(tmp.dir, ".bashrc|Dir|a.tar.gz|noext");
}

test "Receiver: policy rename, exact names and the folder remap" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try setupExisting(&tmp);
    try tmp.dir.makePath("Dir/Sub");
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .rename);
    defer r.deinit();
    try beginJob(&r);
    try testing.expectEqual(Action.ok, putFile(&r, L("\\a.tar.gz"), "n1"));
    try testing.expectEqual(Action.ok, putFile(&r, L("\\a.tar.gz"), "n2"));
    try testing.expectEqual(Action.ok, putFile(&r, L("\\.bashrc"), "n3"));
    try testing.expectEqual(Action.ok, putFile(&r, L("\\noext"), "n4"));
    try testing.expectEqualStrings("noext", r.current);
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Dir\\")));
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Dir\\Sub\\")));
    try testing.expectEqual(Action.ok, putFile(&r, L("\\Dir\\Sub\\f"), "n5"));
    try testing.expectEqualStrings("Dir(0001)/Sub/f", r.current);
    // The same folder again: renamed inside the renamed parent; the longer remap wins.
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Dir\\Sub\\")));
    try testing.expectEqual(Action.ok, putFile(&r, L("\\Dir\\Sub\\g"), "n8"));
    try testing.expectEqualStrings("Dir(0001)/Sub(0001)/g", r.current);
    try testing.expectEqual(Action.ok, putFile(&r, L("\\Dir\\old"), "n6"));
    // A name that only starts like the renamed folder is not remapped.
    try testing.expectEqual(Action.ok, putFile(&r, L("\\Dirt"), "n7"));
    // A folder sent twice: the latest rename wins for what follows.
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Twice\\")));
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Twice\\")));
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Twice\\")));
    try testing.expectEqual(Action.ok, putFile(&r, L("\\Twice\\t"), "n9"));
    try testing.expectEqualStrings("Twice(0002)/t", r.current);
    try testing.expectEqual(@as(u32, 8), r.renamed);
    try expectContent(tmp.dir, "a.tar(0001).gz", "n1");
    try expectContent(tmp.dir, "a.tar(0002).gz", "n2");
    try expectContent(tmp.dir, "(0001).bashrc", "n3");
    try expectContent(tmp.dir, "noext(0001)", "n4");
    try expectContent(tmp.dir, "Dir(0001)/Sub/f", "n5");
    try expectContent(tmp.dir, "Dir(0001)/old", "n6");
    try expectContent(tmp.dir, "Dirt", "n7");
    try expectContent(tmp.dir, "a.tar.gz", "old-tgz");
    try expectContent(tmp.dir, "Dir/old", "old");
    try expectListing(tmp.dir, "(0001).bashrc|.bashrc|Dir|Dir(0001)|Dirt|Twice|Twice(0001)|Twice(0002)|a.tar(0001).gz|a.tar(0002).gz|a.tar.gz|noext|noext(0001)");
    var d = try tmp.dir.openDir("Dir", .{ .iterate = true });
    defer d.close();
    try expectListing(d, "Sub|old");
}

test "Receiver: rename gives up after 9999 copies" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "n", .data = "" });
    var nb: [16]u8 = undefined;
    for (1..10000) |i| {
        const name = try std.fmt.bufPrint(&nb, "n({d:0>4})", .{i});
        if (i != 9999) (try tmp.dir.createFile(name, .{})).close();
    }
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .rename);
    defer r.deinit();
    try beginJob(&r);
    try testing.expectEqual(Action.ok, putFile(&r, L("\\n"), "last"));
    try expectContent(tmp.dir, "n(9999)", "last");
    try testing.expectEqual(Action{ .cancel = .open_error }, putFile(&r, L("\\n"), "none"));
}

test "Receiver: begin checks the skip prefix and the free space (strictly greater)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    {
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try testing.expectEqual(Action{ .cancel = .no_space }, r.begin(.{ .total = std.math.maxInt(u64), .files = 1, .skip = 1 }));
        try testing.expectEqual(Action{ .cancel = .no_space }, fileEntry(&r, L("\\a"), 0));
    }
    {
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try testing.expectEqual(Action{ .cancel = .unexpected }, r.begin(.{ .total = 1, .files = 1, .skip = 0 }));
    }
    {
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try testing.expectEqual(Action{ .cancel = .unexpected }, fileEntry(&r, L("\\a"), 0)); // before 0x44
    }
    {
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action{ .cancel = .unexpected }, r.begin(.{ .total = 1, .files = 1, .skip = 1 })); // a second 0x44
    }
    try testing.expect(enoughSpace(11, 10));
    try testing.expect(!enoughSpace(10, 10));
    try testing.expect(!enoughSpace(9, 10));
    try expectListing(tmp.dir, "");
    try testing.expectError(error.FileNotFound, Receiver.init(testing.allocator, "/nonexistent-files-zig-test", .ignore));
    // The target itself may be a symlink to a directory (followed for the root only).
    try tmp.dir.makePath("real");
    try tmp.dir.symLink("real", "via", .{});
    const via = try tmpPath(&tmp, "via");
    defer testing.allocator.free(via);
    var rv = try Receiver.init(testing.allocator, via, .ignore);
    defer rv.deinit();
    try beginJob(&rv);
    try testing.expectEqual(Action.ok, putFile(&rv, L("\\in"), "x"));
    try expectContent(tmp.dir, "real/in", "x");
    try tmp.dir.writeFile(.{ .sub_path = "plain", .data = "" });
    const plain = try tmpPath(&tmp, "plain");
    defer testing.allocator.free(plain);
    try testing.expectError(error.NotDir, Receiver.init(testing.allocator, plain, .ignore));
}

test "Receiver: overwrite never opens a symlink or a non-regular file swapped in after the check" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "real", .data = "keep" });
    try tmp.dir.symLink("real", "ln", .{});
    try testing.expectEqual(linux.E.SUCCESS, errno(linux.mknodat(tmp.dir.fd, "fifo", linux.S.IFIFO | 0o644, 0)));
    try tmp.dir.makePath("dir");
    try testing.expectError(error.unsafe_path, Receiver.openTrunc(tmp.dir.fd, "ln"));
    try testing.expectError(error.unsafe_path, Receiver.openTrunc(tmp.dir.fd, "fifo"));
    try testing.expectError(error.open_error, Receiver.openTrunc(tmp.dir.fd, "dir"));
    // A FIFO with a reader opens fine for writing: the regular-file check after open refuses it.
    var reader: fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, openAt(tmp.dir.fd, "fifo", .{ .NONBLOCK = true, .CLOEXEC = true }, 0, &reader));
    defer closeFd(reader);
    try testing.expectError(error.unsafe_path, Receiver.openTrunc(tmp.dir.fd, "fifo"));
    try expectContent(tmp.dir, "real", "keep");
    // O_EXCL creation: an existing name, even a dangling symlink, is never opened.
    try tmp.dir.symLink("missing", "dangling", .{});
    try testing.expect((try Receiver.createExcl(tmp.dir.fd, "dangling")) == null);
    try testing.expect((try Receiver.createExcl(tmp.dir.fd, "ln")) == null);
    try expectListing(tmp.dir, "dangling|dir|fifo|ln|real");
    const fd = (try Receiver.createExcl(tmp.dir.fd, "new")).?;
    closeFd(fd);
    const st = try tmp.dir.statFile("new");
    try testing.expectEqual(@as(u32, 0), @as(u32, @intCast(st.mode)) & 0o111);
}

test "Receiver: FAT target refuses files of 4 GiB or more (@0x13b78)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .rename);
    defer r.deinit();
    try testing.expect(!r.fat);
    r.fat = true;
    try beginJob(&r);
    try testing.expectEqual(Action.ok, fileEntry(&r, L("\\fits"), fat_limit - 1));
    r.abort();
    r.over = false;
    try testing.expectEqual(Action{ .cancel = .too_large }, fileEntry(&r, L("\\big"), fat_limit));
    try expectListing(tmp.dir, "");
}

test "Receiver: unexpected data and entries, partial files removed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    {
        // Data with no file open.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action{ .cancel = .unexpected }, r.data("x"));
    }
    {
        // Data after a complete file.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, putFile(&r, L("\\done"), "ab"));
        try testing.expectEqual(Action{ .cancel = .unexpected }, r.data("x"));
        try expectContent(tmp.dir, "done", "ab");
        try tmp.dir.deleteFile("done");
    }
    {
        // More bytes than announced: cancelled, partial file removed.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try testing.expectEqual(Action.ok, r.data("ab"));
        try expectListing(tmp.dir, "p");
        try testing.expectEqual(Action{ .cancel = .unexpected }, r.data("cde"));
        try expectListing(tmp.dir, "");
    }
    {
        // A new entry while a file is incomplete.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try testing.expectEqual(Action.ok, r.data("ab"));
        try testing.expectEqual(Action{ .cancel = .unexpected }, fileEntry(&r, L("\\q"), 1));
        try expectListing(tmp.dir, "");
    }
    {
        // abort() removes the partial file.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try testing.expectEqual(Action.ok, r.data("ab"));
        r.abort();
        try expectListing(tmp.dir, "");
    }
    {
        // end() with an incomplete file removes it; a non-zero status is kept.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, putFile(&r, L("\\keep"), "k"));
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try testing.expectEqual(Action.ok, r.data("ab"));
        try testing.expectEqual(Action.done, r.end(2));
        try testing.expectEqual(@as(u8, 2), r.sender_status);
        try expectListing(tmp.dir, "keep");
        try testing.expectEqual(Action{ .cancel = .unexpected }, fileEntry(&r, L("\\late"), 0)); // after the 0x07
    }
    {
        // A partial file replaced by someone else is not removed (the name no longer is ours).
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try tmp.dir.rename("p", "moved");
        try tmp.dir.writeFile(.{ .sub_path = "p", .data = "theirs" });
        r.abort();
        try expectContent(tmp.dir, "p", "theirs");
        try tmp.dir.deleteFile("p");
        try tmp.dir.deleteFile("moved");
    }
    {
        // deinit() removes the partial file too.
        var r = try Receiver.init(testing.allocator, target, .rename);
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        r.deinit();
        try expectListing(tmp.dir, "keep");
    }
    {
        // A zero-size file is complete at once, with its times.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\zero"), 0));
        try testing.expectEqual(@as(u32, 1), r.files_done);
        try testing.expect(r.file == null);
        try testing.expectEqual(@as(i128, 1_400_000_002) * std.time.ns_per_s, try mtimeOf(tmp.dir, "zero"));
        try testing.expectEqual(Action.done, r.end(0));
        try expectListing(tmp.dir, "keep|zero");
    }
}
