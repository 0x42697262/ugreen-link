// SPDX-License-Identifier: GPL-3.0-or-later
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
//! through or replace a symlink. Every file is written to a temporary `.<name>.ugreen-part-<n>`
//! next to its final name and published with a rename only when it is complete, so a cancel, a
//! lost link or an error never truncates or deletes an existing file (overwrite is an atomic
//! replace of the directory entry, never a write through a hard link).
//!
//! The sender opens every file again when it sends it, relative to the parent directory of the
//! selected item (pinned by an fd when the offer is made) without following any symlink
//! (`openat2(RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH)`, or an `O_NOFOLLOW` walk).
//!
//! No libc: only `std.os.linux` syscalls (the binary is a static build without libc).

const std = @import("std");
const packet = @import("packet.zig");
const linux = std.os.linux;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const fd_t = posix.fd_t;
const builtin = @import("builtin");
const file_reader = @import("file_reader.zig");
const throttle = @import("throttle.zig");
const limits = @import("limits.zig");
const env_paths = @import("paths.zig");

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
/// Free space a file must leave on its filesystem (checked per file, on top of the job check).
const space_margin: u64 = 1 << 20;
/// Temporary name of a file being received: `.<name>.ugreen-part-<n>`, n = 1..max_copy.
const part_suffix = ".ugreen-part-";
/// Bytes of the final name kept in the temporary name (NAME_MAX minus `.`, suffix, 4 digits).
const part_keep: usize = name_max - 1 - part_suffix.len - 4;

/// Most components in a received name (`a/b/c` is 3). Deeper names cancel the job
/// (`name_too_long`, ours, gate P3 F2-2).
const max_depth: usize = 64;
/// Free inodes a filesystem must keep before we create a file or folder on it (ours, F2-2).
const inode_margin: u64 = 1024;
/// Written bytes after which writeback of a received file is started (`sync_file_range`), so
/// the fsync at its end has little left to do (ours, F2-7), and dirty pages never pile up into a
/// burst that stalls the desktop (docs/files.md "Throttling"). Also the step in which the sender
/// drops the pages it has read.
pub const range_sync_step: u64 = 4 << 20;
const sync_file_range_write: usize = 2; // SYNC_FILE_RANGE_WRITE (never the WAIT flags)
/// A received file's pages are dropped from the page cache (POSIX_FADV_DONTNEED) this many steps
/// behind the writeback start: written back by then, so the drop frees them without waiting.
const drop_behind_steps: u64 = 2;
/// A temporary file renamed onto a name that appeared meanwhile: decided again this many times.
const max_rename_tries = 3;
/// UTF-8 bytes per UTF-16 code unit, at most (a BMP character takes 3; a surrogate pair, 4 for 2).
const utf8_per_unit = 3;
/// A UTF-8 continuation byte: 10xxxxxx.
const utf8_continuation_mask: u8 = 0xC0;
const utf8_continuation: u8 = 0x80;

/// Tests: every writeback / page-cache call is reported here (it still runs).
pub const FsCall = struct { op: enum { sync_range, fadvise }, fd: fd_t, off: u64, len: u64, flag: usize };
var test_fs_hook: ?*const fn (c: FsCall) void = null;

/// posix_fadvise through the raw fadvise64 syscall (no libc); errors are ignored (it is advice).
pub fn fadvise(fd: fd_t, off: u64, len: u64, advice: usize) void {
    if (builtin.is_test) if (test_fs_hook) |h| h(.{ .op = .fadvise, .fd = fd, .off = off, .len = len, .flag = advice });
    _ = linux.fadvise(fd, @intCast(off), @intCast(len), advice);
}

fn syncRange(fd: fd_t, off: u64, len: u64) usize {
    if (builtin.is_test) if (test_fs_hook) |h| h(.{ .op = .sync_range, .fd = fd, .off = off, .len = len, .flag = sync_file_range_write });
    return linux.syscall4(.sync_file_range, @bitCast(@as(isize, fd)), off, len, sync_file_range_write);
}

/// Test hooks (read only in test builds): use the fallbacks of kernels or filesystems without
/// openat2 / renameat2(RENAME_NOREPLACE) / hard links. `test_openat2_errno`: openat2 is not
/// called and "returns" this error instead. `test_inodes`: f_files and f_ffree of every statfs
/// taken before a creation.
var test_openat2_errno: ?linux.E = null;
var test_rename_fallback: u2 = 0;
var test_inodes: ?[2]u64 = null;

/// Characters a file name may not contain (both directions): C0 controls, DEL, C1 controls and
/// the bidi embedding / override / isolate controls (they make a name look like another one).
fn forbiddenChar(cp: u21) bool {
    return cp < c0_end or cp == del or (cp >= c1_first and cp <= c1_last) or
        (cp >= bidi_embedding_first and cp <= bidi_embedding_last) or (cp >= bidi_isolate_first and cp <= bidi_isolate_last);
}

/// The code points `forbiddenChar` refuses (Unicode): C0 controls below 0x20, DEL, C1 controls,
/// LRE..RLO (embedding and override) and LRI..PDI (isolates).
const c0_end = 0x20;
const del = 0x7F;
const c1_first = 0x80;
const c1_last = 0x9F;
const bidi_embedding_first = 0x202A;
const bidi_embedding_last = 0x202E;
const bidi_isolate_first = 0x2066;
const bidi_isolate_last = 0x2069;

// ---- syscall helpers ---------------------------------------------------------------------------

/// A raw syscall result in -4095..-1 is an error number (the kernel's MAX_ERRNO).
const max_errno = 4096;

fn errno(rc: usize) linux.E {
    const s: isize = @bitCast(rc);
    return if (s > -max_errno and s < 0) @enumFromInt(-s) else .SUCCESS;
}

pub fn closeFd(fd: fd_t) void {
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

/// `struct open_how` of openat2(2).
const OpenHow = extern struct { flags: u64, mode: u64, resolve: u64 };
const resolve_no_magiclinks: u64 = 0x02;
const resolve_no_symlinks: u64 = 0x04;
const resolve_beneath: u64 = 0x08;

/// Open `rel` (components joined by `/`, none of them `.`, `..` or empty) below the directory
/// `root` without following any symlink, in any component: openat2 with RESOLVE_NO_SYMLINKS |
/// RESOLVE_BENEATH; where openat2 is missing (ENOSYS, before Linux 5.6), refused by a seccomp
/// filter (EPERM) or does not know a flag (EINVAL), one `O_NOFOLLOW` component at a time, with
/// `.` and `..` refused (EXDEV) like RESOLVE_BENEATH. A symlink anywhere gives ELOOP (or EXDEV /
/// ENOTDIR).
fn openBeneath(root: fd_t, rel: []const u8, flags: linux.O, out: *fd_t) linux.E {
    var zb: [path_max + 1]u8 = undefined;
    if (rel.len == 0 or rel.len > path_max) return .NAMETOOLONG;
    @memcpy(zb[0..rel.len], rel);
    zb[rel.len] = 0;
    var f = flags;
    f.NOFOLLOW = true;
    f.CLOEXEC = true;
    const e2: linux.E = if (builtin.is_test and test_openat2_errno != null) test_openat2_errno.? else blk: {
        const how: OpenHow = .{
            .flags = @as(u32, @bitCast(f)),
            .mode = 0,
            .resolve = resolve_no_symlinks | resolve_beneath | resolve_no_magiclinks,
        };
        while (true) {
            const rc = linux.syscall4(.openat2, @bitCast(@as(isize, root)), @intFromPtr(&zb), @intFromPtr(&how), @sizeOf(OpenHow));
            const e = errno(rc);
            switch (e) {
                .INTR => continue,
                .SUCCESS => out.* = @intCast(rc),
                else => {},
            }
            break :blk e;
        }
    };
    switch (e2) {
        .NOSYS, .PERM, .INVAL => {},
        else => return e2,
    }
    // Fallback: every directory with O_NOFOLLOW, then the last component with O_NOFOLLOW.
    var cur = root;
    defer if (cur != root) closeFd(cur);
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, zb[0..rel.len], start, '/')) |slash| {
        if (slash == start or slash - start > name_max) return .NOENT;
        if (dotName(zb[start..slash])) return .XDEV;
        zb[slash] = 0;
        var nfd: fd_t = undefined;
        const e = openAt(cur, zb[start..slash :0], .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0, &nfd);
        zb[slash] = '/';
        if (e != .SUCCESS) return e;
        if (cur != root) closeFd(cur);
        cur = nfd;
        start = slash + 1;
    }
    if (start == rel.len) return .NOENT;
    if (dotName(zb[start..rel.len])) return .XDEV;
    return openAt(cur, zb[start..rel.len :0], f, 0, out);
}

/// The directory itself and its parent, as path components.
const cur_dir_name = ".";
const parent_dir_name = "..";

fn dotName(c: []const u8) bool {
    return std.mem.eql(u8, c, cur_dir_name) or std.mem.eql(u8, c, parent_dir_name);
}

/// Finder's per-folder metadata file: not offered.
const finder_metadata_name = ".DS_Store";

const rename_noreplace: u32 = 1; // RENAME_NOREPLACE

/// Rename `old` to `new` in `dir` only if `new` does not exist (EEXIST otherwise).
/// renameat2(RENAME_NOREPLACE); on filesystems without it (EINVAL, e.g. some FUSE) linkat +
/// unlink, which fails with EEXIST the same way; without hard links either (EPERM, EOPNOTSUPP,
/// EMLINK) a check, then a plain rename (a name created between the two is replaced).
fn renameNoReplace(dir: fd_t, old: [*:0]const u8, new: [*:0]const u8) linux.E {
    const level: u2 = if (builtin.is_test) test_rename_fallback else 0;
    if (level == 0) {
        const e = errno(linux.renameat2(dir, old, dir, new, rename_noreplace));
        if (e != .INVAL and e != .NOSYS) return e;
    }
    if (level <= 1) {
        const e = errno(linux.linkat(dir, old, dir, new, 0));
        switch (e) {
            .SUCCESS => {
                _ = linux.unlinkat(dir, old, 0);
                return .SUCCESS;
            },
            .PERM, .OPNOTSUPP, .MLINK => {},
            else => return e,
        }
    }
    var st: linux.Statx = undefined;
    return switch (statxAt(dir, new, linux.AT.SYMLINK_NOFOLLOW, &st)) {
        .SUCCESS => .EXIST,
        .NOENT => errno(linux.renameat(dir, old, dir, new)),
        else => |e| e,
    };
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

/// fstatfs of the directory something is about to be created in (`test_inodes` applied).
fn createStatfs(fd: fd_t, out: *Statfs) linux.E {
    const e = fstatfs(fd, out);
    if (builtin.is_test) if (test_inodes) |t| {
        out.f_files = t[0];
        out.f_ffree = t[1];
    };
    return e;
}

/// One more file or folder may be created: more than `inode_margin` free inodes (ours, F2-2).
/// A filesystem that reports no inode count (f_files 0: btrfs, vfat, many FUSE filesystems)
/// allocates inodes as it goes and passes; its free space is checked instead.
fn enoughInodes(st: *const Statfs) bool {
    return enoughInodesPct(st, 0);
}

const percent = 100;

/// The same with a reserve of `pct` percent of all inodes (automatic pastes, gate P3 r3 G3-F3).
fn enoughInodesPct(st: *const Statfs, pct: u8) bool {
    if (st.f_files == 0) return true;
    return st.f_ffree > @max(inode_margin, st.f_files / percent * pct);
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

/// The per-file check (ours): the file must leave `space_margin` + `reserve` bytes free.
fn fileFits(free: u64, size: u64, reserve: u64) bool {
    return enoughSpace(free, size +| space_margin +| reserve);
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
    /// Index into `Offer.roots`: the parent directory of the selected item the entry belongs to.
    root: u32,
    /// `path[rel..]` is the path below that directory (`Top/Sub/a.txt`); the entry is opened
    /// through it, never through `path`.
    rel: usize,
};

/// The parent directory of selected items, opened (O_PATH) when the offer is made.
pub const Root = struct { fd: fd_t, path: []u8 };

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
    /// The parent directories of the selected items (one fd each, closed by `deinit`).
    roots: std.ArrayList(Root) = .empty,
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
    /// `\`, a control character (C0, DEL, C1) or a bidi control (U+202A..U+202E, U+2066..U+2069)
    /// (they would change meaning or look on the receiver, deviation from the app) are skipped and
    /// counted; a skipped folder is skipped with all its contents.
    /// The parent directory of each selected item is opened now and kept (`roots`); the walk and
    /// the later sends open every entry below it without following symlinks (`openBeneath`), so a
    /// folder of the tree swapped for a symlink after the offer cannot leak another file.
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
        const roots = try gpa.alloc(u32, paths.len);
        defer gpa.free(roots);
        for (paths, infos, roots) |p, *info, *root| {
            const t = try trimPath(p);
            const parent_len = t.len - std.fs.path.basename(t).len;
            info.* = null;
            root.* = (try self.openRoot(t[0..parent_len])) orelse {
                self.skipped += 1;
                continue;
            };
            const z = try gpa.dupeZ(u8, t[parent_len..]);
            defer gpa.free(z);
            var st: linux.Statx = undefined;
            info.* = switch (statxAt(self.roots.items[root.*].fd, z, linux.AT.SYMLINK_NOFOLLOW, &st)) {
                .SUCCESS => infoOf(&st),
                .NOENT, .NOTDIR => return error.FileNotFound,
                else => null,
            };
            if (info.* == null or info.*.?.kind == null) self.skipped += 1;
        }
        // Pass 1: the selected directories; pass 2: the selected files (@0x5ee9..0x6259).
        for ([_]Entry.Kind{ .dir, .file }) |pass| {
            for (paths, infos, roots) |p, info, root| {
                const i = info orelse continue;
                if (i.kind != pass) continue;
                const t = trimPath(p) catch unreachable;
                const parent_len = t.len - std.fs.path.basename(t).len;
                switch (pass) {
                    .dir => try self.walkDir(root, t, parent_len, i),
                    .file => try self.addFile(root, t, parent_len, i),
                }
            }
        }
        return self;
    }

    /// The index of the root for the directory `path` (with its trailing `/`), opened once.
    /// null if it cannot be opened for another reason than not existing.
    fn openRoot(self: *Offer, path: []const u8) !?u32 {
        for (self.roots.items, 0..) |r, i| if (std.mem.eql(u8, r.path, path)) return @intCast(i);
        const z = try self.gpa.dupeZ(u8, path);
        defer self.gpa.free(z);
        var fd: fd_t = undefined;
        switch (openAt(linux.AT.FDCWD, z, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0, &fd)) {
            .SUCCESS => {},
            .NOENT, .NOTDIR => return error.FileNotFound,
            else => return null,
        }
        errdefer closeFd(fd);
        const owned = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned);
        try self.roots.append(self.gpa, .{ .fd = fd, .path = owned });
        return @intCast(self.roots.items.len - 1);
    }

    pub fn deinit(self: *Offer) void {
        for (self.entries.items) |e| {
            self.gpa.free(e.path);
            self.gpa.free(e.name);
        }
        self.entries.deinit(self.gpa);
        for (self.roots.items) |r| {
            closeFd(r.fd);
            self.gpa.free(r.path);
        }
        self.roots.deinit(self.gpa);
        self.* = undefined;
    }

    fn trimPath(p: []const u8) ![]const u8 {
        const t = std.mem.trimRight(u8, p, "/");
        if (p.len == 0 or p[0] != '/' or t.len == 0) return error.BadPath;
        // `.` and `..` would end up in the wire names (the app's receiver follows them, files-re 4.2).
        var it = std.mem.splitScalar(u8, t, '/');
        while (it.next()) |c| if (dotName(c)) return error.BadPath;
        return t;
    }

    /// The wire name of `rel` (path below the selection's parent), or null if it cannot be sent.
    fn wireName(self: *Offer, rel: []const u8, dir: bool) !?[]u16 {
        if (!std.unicode.utf8ValidateSlice(rel)) return null;
        var cps = std.unicode.Utf8View.initUnchecked(rel).iterator();
        while (cps.nextCodepoint()) |cp| if (cp == '\\' or forbiddenChar(cp)) return null;
        const n = std.unicode.calcUtf16LeLen(rel) catch return null;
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

    fn push(self: *Offer, kind: Entry.Kind, root: u32, path: []const u8, parent_len: usize, name: []u16, info: Info) !void {
        errdefer self.gpa.free(name);
        if (self.entries.items.len >= self.limit) return error.TooManyEntries;
        const owned = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned);
        try self.entries.append(self.gpa, .{ .kind = kind, .path = owned, .name = name, .size = info.size, .times = info.times, .root = root, .rel = parent_len });
        if (kind == .file) {
            self.total +|= info.size;
            self.files += 1;
        }
    }

    fn addFile(self: *Offer, root: u32, path: []const u8, parent_len: usize, info: Info) !void {
        var fd: fd_t = undefined;
        if (openBeneath(self.roots.items[root].fd, path[parent_len..], .{ .NONBLOCK = true }, &fd) != .SUCCESS) {
            self.skipped += 1;
            return;
        }
        closeFd(fd);
        const name = (try self.wireName(path[parent_len..], false)) orelse {
            self.skipped += 1;
            return;
        };
        try self.push(.file, root, path, parent_len, name, info);
    }

    fn walkDir(self: *Offer, root: u32, path: []const u8, parent_len: usize, info: Info) !void {
        var fd: fd_t = undefined;
        if (openBeneath(self.roots.items[root].fd, path[parent_len..], .{ .DIRECTORY = true }, &fd) != .SUCCESS) {
            self.skipped += 1;
            return;
        }
        var fd_open = true;
        defer if (fd_open) closeFd(fd);
        const name = (try self.wireName(path[parent_len..], true)) orelse {
            self.skipped += 1;
            return;
        };
        try self.push(.dir, root, path, parent_len, name, info);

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
                    .dir => try self.walkDir(root, child, parent_len, k.info),
                    .file => try self.addFile(root, child, parent_len, k.info),
                }
            }
        }
    }

    /// Directories and regular files of `fd` (readdir d_type 4/8 only, @0x646a..0x65f1; we lstat
    /// each name), without `.`, `..`, `.DS_Store`.
    noinline fn listDir(self: *Offer, fd: fd_t, kids: *std.ArrayList(Child)) error{ OutOfMemory, ReadDir }!void {
        const buf = try self.gpa.alignedAlloc(u8, .@"8", limits.dir_read_bytes);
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
                if (dotName(name)) continue;
                if (std.mem.eql(u8, name, finder_metadata_name)) continue;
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

/// Opens the entry `e` of `offer` for reading: below its pinned parent, no symlink in any
/// component (F-5), and still a regular file (O_NONBLOCK: a FIFO swapped in does not block the
/// open). Null when it cannot be opened or is something else now.
pub fn openEntry(offer: *const Offer, e: *const Entry) ?fd_t {
    const root = offer.roots.items[e.root].fd;
    var fd: fd_t = undefined;
    if (openBeneath(root, e.path[e.rel..], .{ .NONBLOCK = true }, &fd) != .SUCCESS) return null;
    var st: linux.Statx = undefined;
    if (statxFd(fd, &st) != .SUCCESS or !isReg(&st)) {
        closeFd(fd);
        return null;
    }
    return fd;
}

/// Reads until `dst` is full, the file ends or a read fails; returns the bytes read.
pub fn readFull(fd: fd_t, dst: []u8) usize {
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

/// Builds the packets of one send job (`SendfilesProcess` @0x132d7..0x13660). The caller
/// transmits each packet and feeds back the peer's 0x85 codes (`skipFile`, `cancel`). The files
/// are read ahead by a `file_reader.FileReader` (its thread, or inline); the packets are built
/// from its chunks and never wait for the disk (`step` says `.wait` instead).
pub const Sender = struct {
    offer: *const Offer,
    chunk: u32,
    /// Opens and reads the files ahead (the daemon's, or our own inline one).
    reader: *file_reader.FileReader,
    own_reader: bool = false,
    /// The last packet built (for `again`).
    last: []u8,
    last_len: usize = 0,
    name_buf: []u8,
    phase: Phase = .header,
    idx: usize = 0,
    remaining: u64 = 0,
    end_status: packet.FileEndStatus = .ok,
    cancelled: bool = false,
    /// `giveUp` was called: the next packet ends the job with status 2.
    gave_up: bool = false,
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

    /// What `step` built: a packet, nothing yet (the reader has not read its file or chunk), or
    /// the end of the job.
    pub const Next = union(enum) { pkt: []u8, wait, over };

    /// `chunk`: data bytes per 0x88 (the peer's max packet size - 0x18), 1 ..= max_len - 0x18.
    /// Deviation from the requested signature: returns an error union, because it allocates the
    /// packet copy for `again` (error.OutOfMemory) and checks `chunk` (error.InvalidChunk). Reads
    /// inline, in the caller (`next`), at its own I/O priority.
    pub fn init(offer: *const Offer, chunk: u32) !Sender {
        if (chunk == 0 or chunk > packet.max_len - packet.data_offset) return error.InvalidChunk;
        const r = try offer.gpa.create(file_reader.FileReader);
        errdefer offer.gpa.destroy(r);
        r.* = file_reader.FileReader.init(offer.gpa, chunk);
        r.mode = .@"inline";
        errdefer r.deinit();
        var s = try initWith(offer, chunk, r, .normal);
        s.own_reader = true;
        return s;
    }

    /// The same with `reader` (its slots at least `chunk` bytes), which reads at `level`.
    pub fn initWith(offer: *const Offer, chunk: u32, reader: *file_reader.FileReader, level: throttle.IoLevel) !Sender {
        if (chunk == 0 or chunk > packet.max_len - packet.data_offset) return error.InvalidChunk;
        const last = try offer.gpa.alloc(u8, packet.roundUp(chunk + packet.data_offset));
        errdefer offer.gpa.free(last);
        const name_buf = try offer.gpa.alloc(u8, utf8_per_unit * packet.max_name_units);
        errdefer offer.gpa.free(name_buf);
        try reader.start(offer, chunk, level);
        return .{ .offer = offer, .chunk = chunk, .reader = reader, .last = last, .name_buf = name_buf };
    }

    /// Stops the reading (the reader closes its file).
    pub fn deinit(self: *Sender) void {
        self.reader.stop();
        if (self.own_reader) {
            self.reader.deinit();
            self.offer.gpa.destroy(self.reader);
        }
        self.offer.gpa.free(self.last);
        self.offer.gpa.free(self.name_buf);
        self.* = undefined;
    }

    /// Length of the 0x88 that carries the next `min(chunk, left)` bytes (@0x15c15..0x15c58,
    /// @0x15f18..0x15f4c).
    fn dataLen(self: *const Sender, left: u64) u32 {
        const n: u32 = @intCast(@min(@as(u64, self.chunk), left));
        return packet.roundUp(n + packet.data_offset);
    }

    /// Build the next packet of the job into `buf` (at least `packet.roundUp(chunk + 0x18)`
    /// bytes) with StreamId `stream` and TxSeq `seq` (the 0x44 always has TxSeq 1, @0x56e3).
    /// Never waits: `.wait` while the reader has not read what the packet needs (call again with
    /// the same `seq`). Order (files-re 2): 0x44 -> per entry 0x87, or 0x86 and its 0x88s -> 0x07
    /// status 0; [0x04] as files-re 2.6. A file that cannot be opened, or that reads short, ends
    /// the job with 0x07 status 2 (@0x16014, @0x16084, @0x160bb).
    pub fn step(self: *Sender, buf: []u8, stream: u32, seq: u8) Next {
        const r = self.build(buf, stream, seq);
        switch (r) {
            .pkt => |p| {
                @memcpy(self.last[0..p.len], p);
                self.last_len = p.len;
            },
            .over => {
                self.reader.stop();
                self.phase = .over;
                self.done = true;
            },
            .wait => {},
        }
        return r;
    }

    /// `step` for callers that may wait for the disk (tests, a lone sender): null when the job is
    /// over.
    pub fn next(self: *Sender, buf: []u8, stream: u32, seq: u8) ?[]u8 {
        while (true) switch (self.step(buf, stream, seq)) {
            .pkt => |p| return p,
            .over => return null,
            .wait => std.Thread.sleep(std.time.ns_per_ms),
        };
    }

    /// The packet of the last `next` call again, byte for byte (resend after a failed transmit);
    /// null before the first packet.
    pub fn again(self: *Sender, buf: []u8) ?[]u8 {
        if (self.last_len == 0) return null;
        @memcpy(buf[0..self.last_len], self.last[0..self.last_len]);
        return buf[0..self.last_len];
    }

    /// 0x85 code 1 on a 0x88: no more data of the current file, go on with the next entry
    /// (`TransmitDataWithResp` @0x16dc5, FileCopyStatus+4). The file counts as done; the reader
    /// drops what it read of it and reads no more of it.
    pub fn skipFile(self: *Sender) void {
        if (self.phase != .data) return;
        self.reader.skip(self.idx);
        self.files_done += 1;
        self.bytes_done +|= self.remaining;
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

    /// The disk did not deliver in time (session `job_stall_ms`): the next packet is the 0x07 with
    /// status 2, as for a file that shrank after its length was announced (@0x15ee4).
    pub fn giveUp(self: *Sender) void {
        self.gave_up = true;
    }

    /// The packets that follow can be built without waiting for the disk: they carry at least
    /// `want` data bytes, or they reach the end of the job, or the reader cannot read further
    /// ahead (its ring is full, or its reading is over).
    pub fn ready(self: *Sender, want: u64) bool {
        var items: [file_reader.item_count]file_reader.Item = undefined;
        const q = self.reader.peek(&items);
        if (q.stuck or self.cancelled) return true;
        const entries = self.offer.entries.items;
        var phase = self.phase;
        var idx = self.idx;
        var left = self.remaining;
        var bytes: u64 = 0;
        var i: usize = 0;
        while (bytes < want) switch (phase) {
            .over, .end => return true,
            .header => phase = if (entries.len == 0) .end else .entries,
            .entries => {
                if (idx >= entries.len) return true;
                const e = &entries[idx];
                if (e.kind == .dir) {
                    idx += 1;
                    continue;
                }
                if (i == q.n) return false;
                const it = items[i];
                i += 1;
                if (it.kind != .opened) return true;
                if (e.size > 0) {
                    phase = .data;
                    left = e.size;
                } else idx += 1;
            },
            .data => {
                if (i == q.n) return false;
                const it = items[i];
                i += 1;
                if (it.kind != .data) return true;
                bytes += it.len;
                left -|= it.len;
                if (left == 0) {
                    idx += 1;
                    phase = .entries;
                }
            },
        };
        return true;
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

    fn endPacket(self: *Sender, buf: []u8, stream: u32, seq: u8) Next {
        self.reader.stop();
        self.phase = .over;
        self.done = true;
        self.status = self.end_status;
        return .{ .pkt = put(buf, &packet.fileEnd(stream, seq, self.end_status)) };
    }

    /// After a packet built while cancelled: the job is over.
    fn endIfCancelled(self: *Sender, was_cancelled: bool) void {
        if (!was_cancelled) return;
        self.reader.stop();
        self.phase = .over;
        self.done = true;
    }

    /// The reader's next item, which must belong to the current entry; null while it is not read
    /// yet. `gone`: nothing will come (the reading is over), or the item is not this entry's.
    fn item(self: *Sender, gone: *bool) ?file_reader.View {
        const v = self.reader.front() orelse {
            gone.* = self.reader.exhausted();
            return null;
        };
        if (v.item.idx != self.idx) {
            gone.* = true;
            return null;
        }
        return v;
    }

    /// The file's next item is not there: wait for it, or end the job with status 2 when it never
    /// comes.
    fn missing(self: *Sender, gone: bool, buf: []u8, stream: u32, seq: u8) Next {
        if (!gone) return .wait;
        self.end_status = .read_error;
        return self.endPacket(buf, stream, seq);
    }

    fn build(self: *Sender, buf: []u8, stream: u32, seq: u8) Next {
        if (self.gave_up and self.phase != .over) {
            self.end_status = .read_error;
            return self.endPacket(buf, stream, seq);
        }
        const entries = self.offer.entries.items;
        const cancelling = self.cancelled;
        switch (self.phase) {
            .over => return .over,
            .header => {
                if (cancelling) return .over;
                // Nothing to send: 0x44 {0, 0} then 0x07 status 1 (@0x13582, @0x135ad..0x135f2).
                if (entries.len == 0) {
                    self.phase = .end;
                    self.end_status = .not_found;
                } else self.phase = .entries;
                return .{ .pkt = put(buf, &packet.sendFiles(stream, self.offer.total, self.offer.files)) };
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
                        return .{ .pkt = put(buf, &packet.folderInfo(stream, seq, e.name, cancelling)) };
                    },
                    .file => {
                        if (!cancelling) {
                            // Opened by the reader below the pinned parent, no symlink in any
                            // component (F-5), still a regular file (`openEntry`).
                            var gone = false;
                            const v = self.item(&gone) orelse return self.missing(gone, buf, stream, seq);
                            self.reader.pop();
                            if (v.item.kind != .opened) {
                                self.end_status = .read_error;
                                return self.endPacket(buf, stream, seq);
                            }
                            if (e.size > 0) {
                                self.remaining = e.size;
                                self.phase = .data;
                            } else {
                                self.files_done += 1;
                                self.idx += 1;
                            }
                        }
                        defer self.endIfCancelled(cancelling);
                        // Zero-size file: 0x86 only, [0x04] 0x800 (@0x15e69).
                        const next_len = if (e.size > 0) self.dataLen(e.size) else packet.min_len;
                        return .{ .pkt = put(buf, &packet.fileInfo(stream, seq, e.size, e.times, e.name, next_len, cancelling)) };
                    },
                }
            },
            .data => {
                const e = &entries[self.idx];
                self.setCurrent(e.name);
                const n: usize = @intCast(@min(@as(u64, self.chunk), self.remaining));
                var gone = false;
                const v = self.item(&gone) orelse return self.missing(gone, buf, stream, seq);
                if (v.item.kind != .data or v.data.len != n) {
                    // The file shrank since the walk (`fread` != planned n, @0x15ee4): status 2.
                    self.reader.pop();
                    self.end_status = .read_error;
                    return self.endPacket(buf, stream, seq);
                }
                self.remaining -= n;
                self.bytes_done +|= n;
                // Not the last chunk: the next 0x88's length; the last: 0x800 (@0x15f18..0x15f4c).
                const next_len = if (self.remaining > 0) self.dataLen(self.remaining) else packet.min_len;
                const p = packet.fileData(buf, stream, seq, v.data, next_len, cancelling);
                self.reader.pop();
                if (self.remaining == 0) {
                    self.files_done += 1;
                    self.idx += 1;
                    self.phase = .entries;
                }
                self.endIfCancelled(cancelling);
                return .{ .pkt = p };
            },
        }
    }
};

// ---- receiver ----------------------------------------------------------------------------------

/// Why a received job is cancelled. `over_declared`: the entries exceed what the 0x44 announced
/// (more files, a larger sum of sizes) or `max_entries` (ours, F-2). `sender_error` also covers a
/// job that ends (0x07) before all announced files arrived.
pub const Reason = enum { no_space, too_large, bad_name, unsafe_path, name_too_long, open_error, write_error, unexpected, sender_error, over_declared };

/// What the daemon does after a packet: go on, the job is over, or cancel it (0x85 code 2,
/// files-re 4.5).
pub const Action = union(enum) { ok, done, cancel: Reason };

const Fail = error{ no_space, too_large, bad_name, unsafe_path, name_too_long, open_error, write_error, unexpected, sender_error, over_declared };

fn reasonOf(e: Fail) Reason {
    return switch (e) {
        inline else => |x| @field(Reason, @errorName(x)),
    };
}

const Remap = struct { from: []u8, to: []u8 };

/// A file being received: written to the temporary `tmp` in `dir`, renamed to `final` when it is
/// complete (`Receiver.publish`).
const OpenFile = struct {
    /// The temporary file; -1 once closed.
    fd: fd_t,
    /// The directory holding both names (owned).
    dir: fd_t,
    tmp: [name_max + 1]u8,
    tmp_len: usize,
    /// The name it gets when complete (as sent, after the folder renames).
    final: [name_max + 1]u8,
    final_len: usize,
    /// The temporary file's inode, to touch `tmp` only while it is ours.
    ino: u64,
    dev_major: u32,
    dev_minor: u32,
    size: u64,
    written: u64,
    /// Bytes whose writeback was started (`Receiver.rangeSync`), a multiple of `range_sync_step`.
    synced: u64 = 0,
    /// Bytes dropped from the page cache (`drop_behind_steps` behind `synced`).
    dropped: u64 = 0,
    times: packet.FileTimes,

    fn tmpName(f: *const OpenFile) [:0]const u8 {
        return f.tmp[0..f.tmp_len :0];
    }

    fn finalName(f: *const OpenFile) [:0]const u8 {
        return f.final[0..f.final_len :0];
    }

    /// `tmp` still names the file we created.
    fn tmpIsOurs(f: *const OpenFile) bool {
        var st: linux.Statx = undefined;
        return statxAt(f.dir, f.tmpName(), linux.AT.SYMLINK_NOFOLLOW, &st) == .SUCCESS and st.ino == f.ino and
            st.dev_major == f.dev_major and st.dev_minor == f.dev_minor;
    }

    /// Remove the temporary file, but only if the name still refers to it.
    fn dropTmp(f: *const OpenFile) void {
        if (f.tmpIsOurs()) _ = linux.unlinkat(f.dir, f.tmpName(), 0);
    }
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
    /// `max_entries` (smaller in tests): most 0x87 + 0x86 in one job.
    limit: usize = max_entries,
    /// Bytes that must stay free on top of the checks (the daemon sets it for automatic pastes,
    /// gate P3 F2-3): the job needs free > total + min_free, each file free > size + 1 MiB +
    /// min_free.
    min_free: u64 = 0,
    /// Keep this percentage of the filesystem's inodes free (automatic pastes: 5).
    inode_reserve_pct: u8 = 0,
    /// `sync_file_range` calls issued (one per `range_sync_step` of a file), and whether the
    /// kernel or filesystem refused it (ENOSYS / EINVAL / ESPIPE: not tried again in this job).
    range_syncs: u32 = 0,
    range_sync_off: bool = false,
    /// POSIX_FADV_DONTNEED calls on received files (behind the writeback, and the rest after the
    /// final fsync of a file of at least one step).
    range_drops: u32 = 0,
    /// Entries, files and announced file bytes so far, checked against the 0x44 (F-2).
    entries_seen: usize = 0,
    files_seen: u32 = 0,
    bytes_seen: u64 = 0,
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
        const text = try gpa.alloc(u8, utf8_per_unit * max_units);
        errdefer gpa.free(text);
        const orig = try gpa.alloc(u8, path_max + 1);
        errdefer gpa.free(orig);
        const rel = try gpa.alloc(u8, path_max + 1);
        return .{ .gpa = gpa, .root = root, .policy = policy, .fat = fat, .units = units, .text = text, .orig = orig, .rel = rel };
    }

    /// Closes every fd; removes the temporary file of an incomplete file.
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
    /// 1; the target's free space must be > total, strictly (@0x12d43..0x12d50), plus `min_free`
    /// (ours).
    pub fn begin(self: *Receiver, info: packet.JobInfo) Action {
        if (self.failed) |r| return .{ .cancel = r };
        if (self.begun or self.over) return self.fail(error.unexpected);
        if (info.skip != packet.name_skip) return self.fail(error.unexpected);
        var sf: Statfs = undefined;
        if (fstatfs(self.root, &sf) != .SUCCESS) return self.fail(error.open_error);
        if (!enoughSpace(freeBytes(&sf), info.total +| self.min_free)) return self.fail(error.no_space);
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
        self.countEntry(folder, e.size) catch |err| return self.fail(err);
        self.decodeName(e.name) catch |err| return self.fail(err);
        self.current = self.rel[0..self.rel_len];
        if (folder) {
            self.makeFolder() catch |err| return self.fail(err);
        } else {
            self.makeFile(e) catch |err| return self.fail(err);
        }
        return .ok;
    }

    /// A job may not hold more entries than `limit`, more files than its 0x44 announced, or
    /// files whose sizes add up to more than its total (ours, F-2: the app checks neither).
    fn countEntry(self: *Receiver, folder: bool, size: u64) Fail!void {
        self.entries_seen +|= 1;
        if (self.entries_seen > self.limit) return error.over_declared;
        if (folder) return;
        self.files_seen +|= 1;
        self.bytes_seen +|= size;
        if (self.files_seen > self.files_total or self.bytes_seen > self.bytes_total) return error.over_declared;
    }

    /// One 0x88 payload (`packet.dataPayload`) of the current file. Discarded for a skipped file.
    pub fn data(self: *Receiver, bytes: []const u8) Action {
        if (self.failed) |r| return .{ .cancel = r };
        if (self.skipping) return .ok;
        const f = if (self.file) |*p| p else return self.fail(error.unexpected);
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
        self.bytes_done +|= bytes.len;
        self.rangeSync(f);
        if (f.written == f.size) self.finishFile() catch |err| return self.fail(err);
        return .ok;
    }

    /// Start the writeback of every complete `range_sync_step` written since the last call
    /// (`sync_file_range(SYNC_FILE_RANGE_WRITE)`, which does not wait for it), so the fsync of
    /// `finishFile` does not have to write a whole large file while it holds the event loop (F2-7).
    /// Errors are ignored: the final fsync reports a real write error.
    fn rangeSync(self: *Receiver, f: *OpenFile) void {
        while (f.written - f.synced >= range_sync_step) {
            if (!self.range_sync_off) {
                self.range_syncs +|= 1;
                const rc = syncRange(f.fd, f.synced, range_sync_step);
                switch (errno(rc)) {
                    .NOSYS, .INVAL, .SPIPE => self.range_sync_off = true,
                    else => {},
                }
            }
            // The step written back two steps ago leaves the page cache (DONTNEED starts writeback
            // of anything still dirty without waiting, then drops the clean pages).
            if (f.synced >= drop_behind_steps * range_sync_step) {
                const off = f.synced - drop_behind_steps * range_sync_step;
                fadvise(f.fd, off, range_sync_step, linux.POSIX_FADV.DONTNEED);
                self.range_drops +|= 1;
                f.dropped = off + range_sync_step;
            }
            f.synced += range_sync_step;
        }
    }

    /// 0x07 with its status byte: the job is over. A status other than 0 is kept in
    /// `sender_status` for the log. A file still incomplete, or fewer files done than the 0x44
    /// announced (skipped existing files count as done), is not a success: the temporary file
    /// is removed and the result is `.cancel = .sender_error` (F-7); likewise the reason of an
    /// earlier cancel.
    pub fn end(self: *Receiver, status: u8) Action {
        const incomplete = self.file != null;
        self.removePartial();
        self.skipping = false;
        self.sender_status = status;
        self.over = true;
        if (self.failed) |r| return .{ .cancel = r };
        if (incomplete or self.files_done < self.files_total) {
            self.failed = .sender_error;
            return .{ .cancel = .sender_error };
        }
        return .done;
    }

    /// Cancelled by us or the link: remove the temporary file (an existing file is untouched).
    pub fn abort(self: *Receiver) void {
        self.removePartial();
        self.skipping = false;
        self.over = true;
    }

    /// The file is complete: apply its times (`CloseFileFunc` @0x142f6 -> `setFileStat` @0x14352:
    /// atime = [0x20], mtime = [0x28], seconds only; Linux cannot set a birth time), flush it to
    /// disk, close it and publish it under its final name.
    fn finishFile(self: *Receiver) Fail!void {
        const f = &self.file.?;
        const ts = unixTimes(f.times);
        _ = linux.futimens(f.fd, &ts);
        while (true) switch (errno(linux.fsync(f.fd))) {
            .SUCCESS => break,
            .INTR => {},
            .NOSPC, .DQUOT => return error.no_space,
            else => return error.write_error,
        };
        // All clean now: a large file leaves the page cache, from offset 0 (len 0 = to the end).
        // Not from `dropped`: a drop behind skips pages still under writeback (a disk slower than
        // the link), and those would otherwise stay cached.
        if (f.size >= range_sync_step) {
            fadvise(f.fd, 0, 0, linux.POSIX_FADV.DONTNEED);
            self.range_drops +|= 1;
        }
        closeFd(f.fd);
        f.fd = -1;
        try self.publish(f);
        closeFd(f.dir);
        self.file = null;
        self.files_done +|= 1;
    }

    /// Give the complete temporary file its final name, by the policy decided against that name
    /// now (it may have appeared since the 0x86):
    /// - free: renameat2(RENAME_NOREPLACE), so a name that appears meanwhile is not replaced;
    /// - taken, ignore: the temporary file is dropped (counted in `skipped_existing`);
    /// - taken by a regular file, overwrite: renameat over it, an atomic replace of the directory
    ///   entry (never a write through a symlink or into a hard-linked inode);
    /// - else (rename, or overwrite of anything else): the first free `name(000n).ext`.
    fn publish(self: *Receiver, f: *OpenFile) Fail!void {
        if (!f.tmpIsOurs()) return error.open_error;
        const tmp = f.tmpName();
        const final = f.finalName();
        var st: linux.Statx = undefined;
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            switch (statxAt(f.dir, final, linux.AT.SYMLINK_NOFOLLOW, &st)) {
                .SUCCESS => break,
                .NOENT => {},
                .NAMETOOLONG => return error.name_too_long,
                else => return error.open_error,
            }
            switch (renameNoReplace(f.dir, tmp, final)) {
                .SUCCESS => return,
                .EXIST => if (tries >= max_rename_tries) return error.open_error, // appeared meanwhile: decide again
                else => |e| return renameError(e),
            }
        }
        switch (self.policy) {
            .ignore => {
                f.dropTmp();
                self.skipped_existing +|= 1;
                return;
            },
            .overwrite => if (isReg(&st)) switch (errno(linux.renameat(f.dir, tmp, f.dir, final))) {
                .SUCCESS => return,
                .ISDIR, .NOTEMPTY, .EXIST => {}, // became a directory meanwhile: keep it
                else => |e| return renameError(e),
            },
            .rename => {},
        }
        var nb: [name_max + 1]u8 = undefined;
        var n: u32 = 1;
        while (n <= max_copy) : (n += 1) {
            switch (renameNoReplace(f.dir, tmp, try copyName(final, n, &nb))) {
                .SUCCESS => {
                    self.renamed +|= 1;
                    return;
                },
                .EXIST => {},
                else => |e| return renameError(e),
            }
        }
        return error.open_error;
    }

    fn renameError(e: linux.E) Fail {
        return switch (e) {
            .NOSPC, .DQUOT => error.no_space,
            .NAMETOOLONG => error.name_too_long,
            else => error.open_error,
        };
    }

    /// Remove the temporary file of the current file (if the name still refers to it).
    fn removePartial(self: *Receiver) void {
        const f = if (self.file) |*p| p else return;
        f.dropTmp();
        if (f.fd >= 0) closeFd(f.fd);
        closeFd(f.dir);
        self.file = null;
    }

    /// Decode and check a received name into `orig` and (after the folder renames) `rel`.
    /// The app does none of this (files-re 4.2, `AppendFileName` @0x1520a).
    fn decodeName(self: *Receiver, name: []const u8) Fail!void {
        if (name.len % @sizeOf(u16) != 0) return error.bad_name;
        const n = name.len / @sizeOf(u16);
        if (self.skip > n) return error.bad_name;
        const count = n - self.skip;
        if (count > max_units) return error.name_too_long;
        for (0..count) |i| self.units[i] = std.mem.readInt(u16, name[@sizeOf(u16) * (self.skip + i) ..][0..2], .little);
        // Controls and bidi overrides (all in the BMP, outside the surrogates: a unit is a
        // character).
        for (self.units[0..count]) |u| if (forbiddenChar(u)) return error.bad_name;
        const len = std.unicode.utf16LeToUtf8(self.text, self.units[0..count]) catch return error.bad_name;
        var out: usize = 0;
        var depth: usize = 0;
        var it = std.mem.splitScalar(u8, self.text[0..len], '\\');
        while (it.next()) |c| {
            if (c.len == 0) continue;
            depth += 1;
            if (depth > max_depth) return error.name_too_long;
            if (dotName(c)) return error.unsafe_path;
            if (std.mem.indexOfScalar(u8, c, '/') != null) return error.unsafe_path;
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

    /// One existing directory level below `dir`, never through a symlink. A missing one is
    /// `unexpected`: the app sends a folder's 0x87 before anything inside it (files-re 3), so
    /// parents are never created implicitly (gate P3 F2-2: one entry could make ~490 folders).
    fn openDir(dir: fd_t, c: []const u8) Fail!fd_t {
        var zb: [name_max + 1]u8 = undefined;
        const z = zName(&zb, c);
        var fd: fd_t = undefined;
        return switch (openAt(dir, z, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0, &fd)) {
            .SUCCESS => fd,
            .NOENT => error.unexpected,
            .LOOP, .NOTDIR => error.unsafe_path,
            .NAMETOOLONG => error.name_too_long,
            else => error.open_error,
        };
    }

    /// The free space and inodes of `dir`, where one file or folder is about to be created.
    fn creatable(dir: fd_t, out: *Statfs, pct: u8) Fail!void {
        if (createStatfs(dir, out) != .SUCCESS) return error.open_error;
        if (!enoughInodesPct(out, pct)) return error.no_space;
    }

    /// The existing directory `parent` (components joined by `/`) below the root, as an owned fd
    /// (created by an earlier 0x87 of the job, or already in the target: a merge).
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
    /// A non-folder in the way: renamed folder (rename), else cancelled (unsafe). Exactly one
    /// folder is created; its parent must exist (`walk`).
    fn makeFolder(self: *Receiver) Fail!void {
        const s = self.splitRel();
        const dir = try self.walk(s.parent);
        defer closeFd(dir);
        var sf: Statfs = undefined;
        try creatable(dir, &sf, self.inode_reserve_pct);
        // A folder costs space too (btrfs and others report no inode count): keep the reserve
        // (gate P3 r4 G4-F1).
        if (!fileFits(freeBytes(&sf), 0, self.min_free)) return error.no_space;
        var zb: [name_max + 1]u8 = undefined;
        const z = zName(&zb, s.last);
        switch (errno(linux.mkdirat(dir, z, env_paths.dir_public))) {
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
            switch (errno(linux.mkdirat(dir, nb[0..nn.len :0], env_paths.dir_public))) {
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

    /// 0x86 (`MAC_CreateFileFunc` @0x13d6a..0x14020). An existing name with policy ignore is
    /// skipped now (@0x13d6a..0x13d99: counted as done, its data discarded). Otherwise the data
    /// goes to a new temporary file, published by `finishFile` (the existing file is untouched
    /// until then). The free space of the file's folder must exceed its size plus `space_margin`
    /// plus `min_free`, and it must have more than `inode_margin` free inodes. The folder must
    /// exist (`walk`).
    fn makeFile(self: *Receiver, e: packet.EntryInfo) Fail!void {
        if (self.fat and e.size >= fat_limit) return error.too_large;
        const s = self.splitRel();
        const dir = try self.walk(s.parent);
        var keep_dir = false;
        defer if (!keep_dir) closeFd(dir);
        var zb: [name_max + 1]u8 = undefined;
        const name = zName(&zb, s.last);
        var st: linux.Statx = undefined;
        switch (statxAt(dir, name, linux.AT.SYMLINK_NOFOLLOW, &st)) {
            .NOENT => {},
            .SUCCESS => if (self.policy == .ignore) {
                self.skipping = true;
                self.files_done +|= 1;
                self.bytes_done +|= e.size;
                self.skipped_existing +|= 1;
                return;
            },
            .NAMETOOLONG => return error.name_too_long,
            .LOOP, .NOTDIR => return error.unsafe_path,
            else => return error.open_error,
        }
        // The filesystem of this folder (a mount below the target may differ).
        var sf: Statfs = undefined;
        try creatable(dir, &sf, self.inode_reserve_pct);
        if (sf.f_type == msdos_magic and e.size >= fat_limit) return error.too_large;
        if (!fileFits(freeBytes(&sf), e.size, self.min_free)) return error.no_space;
        var f: OpenFile = .{
            .fd = -1,
            .dir = dir,
            .tmp = undefined,
            .tmp_len = 0,
            .final = undefined,
            .final_len = s.last.len,
            .ino = 0,
            .dev_major = 0,
            .dev_minor = 0,
            .size = e.size,
            .written = 0,
            .times = e.times,
        };
        f.fd = try createTemp(dir, s.last, &f.tmp, &f.tmp_len);
        if (statxFd(f.fd, &st) != .SUCCESS) {
            closeFd(f.fd);
            _ = linux.unlinkat(dir, f.tmpName(), 0);
            return error.open_error;
        }
        f.ino = st.ino;
        f.dev_major = st.dev_major;
        f.dev_minor = st.dev_minor;
        @memcpy(f.final[0..s.last.len], s.last);
        f.final[s.last.len] = 0;
        keep_dir = true;
        self.file = f;
        // Zero-size file: complete at once.
        if (e.size == 0) try self.finishFile();
    }

    /// Create a new file (0644) that must not exist; null if it does.
    fn createExcl(dir: fd_t, name: [*:0]const u8) Fail!?fd_t {
        var fd: fd_t = undefined;
        return switch (openAt(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, env_paths.file_public, &fd)) {
            .SUCCESS => fd,
            .EXIST => null,
            .NOSPC, .DQUOT => error.no_space,
            .NAMETOOLONG => error.name_too_long,
            else => error.open_error,
        };
    }

    /// The temporary file for `last` in `dir`: `.<last>.ugreen-part-<n>` (`last` cut to
    /// `part_keep` bytes at a UTF-8 character boundary), the first free n of 1..9999, created with
    /// O_EXCL. Its name is left NUL-terminated in `out`, its length in `out_len`.
    fn createTemp(dir: fd_t, last: []const u8, out: *[name_max + 1]u8, out_len: *usize) Fail!fd_t {
        var keep = @min(last.len, part_keep);
        while (keep > 0 and keep < last.len and (last[keep] & utf8_continuation_mask) == utf8_continuation) keep -= 1;
        var n: u32 = 1;
        while (n <= max_copy) : (n += 1) {
            const nn = std.fmt.bufPrint(out[0..name_max], ".{s}" ++ part_suffix ++ "{d}", .{ last[0..keep], n }) catch return error.name_too_long;
            out[nn.len] = 0;
            if (try createExcl(dir, out[0..nn.len :0])) |fd| {
                out_len.* = nn.len;
                return fd;
            }
        }
        return error.open_error;
    }

    /// `name(000n).ext`, the number before the last `.` (@0x13df5..0x13fbb): `a.tar.gz` ->
    /// `a.tar(0001).gz`, `.bashrc` -> `(0001).bashrc`, no dot -> `name(0001)`; NUL-terminated in
    /// `out` (which must not hold `last`). The caller tries 1..9999 (the app reuses 9999).
    fn copyName(last: []const u8, n: u32, out: *[name_max + 1]u8) Fail![:0]const u8 {
        const nn = (if (std.mem.lastIndexOfScalar(u8, last, '.')) |d|
            std.fmt.bufPrint(out[0..name_max], "{s}({d:0>4}){s}", .{ last[0..d], n, last[d..] })
        else
            std.fmt.bufPrint(out[0..name_max], "{s}({d:0>4})", .{ last, n })) catch return error.name_too_long;
        out[nn.len] = 0;
        return out[0..nn.len :0];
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
    try testing.expectEqualStrings("Top/a.txt", e.path[e.rel..]);
    try testing.expectEqual(@as(usize, 1), offer.roots.items.len); // one parent, opened once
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

test "Sender: giveUp (gate P3 r11 G11-S2) makes the next packet the 0x07 with status 2 and ends the job" {
    var t = try TestTree.init();
    defer t.deinit();
    var s = try Sender.init(&t.offer, 5);
    defer s.deinit();
    var buf: [0x800]u8 = undefined;
    const S: u32 = 42;
    _ = s.next(&buf, S, 1).?; // 0x44
    _ = s.next(&buf, S, 2).?; // 0x87
    _ = s.next(&buf, S, 3).?; // 0x86 e0
    _ = s.next(&buf, S, 4).?; // 0x86 f5 (announces its 0x88)
    s.giveUp();
    try packetsEqual(&packet.fileEnd(S, 5, .read_error), s.next(&buf, S, 5).?);
    try testing.expect(s.done);
    try testing.expectEqual(packet.FileEndStatus.read_error, s.status);
    try testing.expect(s.next(&buf, S, 6) == null);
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
        try testing.expect(s.reader.cur.fd == null);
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

/// Begin a job of `files` files and 1 MiB.
fn beginN(r: *Receiver, files: u32) !void {
    try testing.expectEqual(Action.ok, r.begin(.{ .total = 1 << 20, .files = files, .skip = 1 }));
}

fn beginJob(r: *Receiver) !void {
    try beginN(r, 1000);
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
        // The 16 parent folders exist already (merge).
        var pb: [4096]u8 = undefined;
        var pn: usize = 0;
        for ([_]usize{255} ** 15 ++ [_]usize{128}, 0..) |len, k| {
            if (k > 0) {
                pb[pn] = '/';
                pn += 1;
            }
            @memset(pb[pn..][0..len], 'a' + @as(u8, @intCast(k)));
            pn += len;
        }
        try tmp.dir.makePath(pb[0..pn]);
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
    try beginN(&r, 2);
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

test "Receiver: policy overwrite replaces existing files and merges folders" {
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

test "Receiver: publishing never replaces a symlink, FIFO or folder; O_EXCL never opens an existing name" {
    for ([_]Policy{ .overwrite, .rename }) |pol| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(.{ .sub_path = "real", .data = "keep" });
        try tmp.dir.symLink("real", "ln", .{});
        try testing.expectEqual(linux.E.SUCCESS, errno(linux.mknodat(tmp.dir.fd, "fifo", linux.S.IFIFO | 0o644, 0)));
        try tmp.dir.makePath("dir");
        const target = try tmpPath(&tmp, "");
        defer testing.allocator.free(target);
        var r = try Receiver.init(testing.allocator, target, pol);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, putFile(&r, L("\\ln"), "L"));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\fifo"), "F"));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\dir"), "D"));
        try testing.expectEqual(@as(u32, 3), r.renamed);
        try expectContent(tmp.dir, "ln(0001)", "L");
        try expectContent(tmp.dir, "fifo(0001)", "F");
        try expectContent(tmp.dir, "dir(0001)", "D");
        try expectContent(tmp.dir, "real", "keep");
        var lb: [16]u8 = undefined;
        try testing.expectEqualStrings("real", try tmp.dir.readLink("ln", &lb));
        var st: linux.Statx = undefined;
        try testing.expectEqual(linux.E.SUCCESS, statxAt(tmp.dir.fd, "fifo", linux.AT.SYMLINK_NOFOLLOW, &st));
        try testing.expect(linux.S.ISFIFO(st.mode));
        try expectListing(tmp.dir, "dir|dir(0001)|fifo|fifo(0001)|ln|ln(0001)|real");
    }
    // O_EXCL creation: an existing name, even a dangling symlink, is never opened.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "real", .data = "keep" });
    try tmp.dir.symLink("real", "ln", .{});
    try tmp.dir.symLink("missing", "dangling", .{});
    try testing.expect((try Receiver.createExcl(tmp.dir.fd, "dangling")) == null);
    try testing.expect((try Receiver.createExcl(tmp.dir.fd, "ln")) == null);
    try expectListing(tmp.dir, "dangling|ln|real");
    const fd = (try Receiver.createExcl(tmp.dir.fd, "new")).?;
    closeFd(fd);
    const st = try tmp.dir.statFile("new");
    try testing.expectEqual(@as(u32, 0), @as(u32, @intCast(st.mode)) & 0o111);
    try expectContent(tmp.dir, "real", "keep");
}

test "Receiver: the policy is applied again at publish time (a name created or changed meanwhile)" {
    for ([_]u2{ 0, 1, 2 }) |level| {
        test_rename_fallback = level;
        defer test_rename_fallback = 0;
        for ([_]Policy{ .ignore, .overwrite, .rename }) |pol| {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            const target = try tmpPath(&tmp, "");
            defer testing.allocator.free(target);
            var r = try Receiver.init(testing.allocator, target, pol);
            defer r.deinit();
            try beginJob(&r);
            // New at the 0x86, created by another program before the last 0x88.
            try testing.expectEqual(Action.ok, fileEntry(&r, L("\\n"), 2));
            try testing.expectEqual(Action.ok, r.data("a"));
            try tmp.dir.writeFile(.{ .sub_path = "n", .data = "theirs" });
            try testing.expectEqual(Action.ok, r.data("b"));
            try testing.expectEqual(@as(u32, 1), r.files_done);
            switch (pol) {
                .ignore => {
                    try expectContent(tmp.dir, "n", "theirs");
                    try testing.expectEqual(@as(u32, 1), r.skipped_existing);
                    try expectListing(tmp.dir, "n");
                },
                .overwrite => {
                    try expectContent(tmp.dir, "n", "ab");
                    try expectListing(tmp.dir, "n");
                },
                .rename => {
                    try expectContent(tmp.dir, "n", "theirs");
                    try expectContent(tmp.dir, "n(0001)", "ab");
                    try testing.expectEqual(@as(u32, 1), r.renamed);
                    try expectListing(tmp.dir, "n|n(0001)");
                },
            }
            if (pol == .ignore) continue;
            // A taken copy name is skipped (rename), never replaced.
            try testing.expectEqual(Action.ok, putFile(&r, L("\\n"), "c"));
            if (pol == .rename) {
                try expectContent(tmp.dir, "n(0001)", "ab");
                try expectContent(tmp.dir, "n(0002)", "c");
            } else try expectContent(tmp.dir, "n", "c");
            // An existing file that became a folder meanwhile: the folder is kept.
            try tmp.dir.writeFile(.{ .sub_path = "d", .data = "old" });
            try testing.expectEqual(Action.ok, fileEntry(&r, L("\\d"), 1));
            try tmp.dir.deleteFile("d");
            try tmp.dir.makePath("d");
            try testing.expectEqual(Action.ok, r.data("x"));
            try expectContent(tmp.dir, "d(0001)", "x");
            var d = try tmp.dir.openDir("d", .{});
            d.close();
            // A free name is never replaced (RENAME_NOREPLACE or its fallbacks).
            try testing.expectEqual(Action.ok, putFile(&r, L("\\fresh"), "f"));
            try expectContent(tmp.dir, "fresh", "f");
        }
    }
}

const Ending = enum { abort, cancel, early_end, deinit, complete };

test "Receiver: overwrite is atomic: the original survives abort, cancel, an early 0x07 and deinit (F-3)" {
    for (std.enums.values(Ending)) |ending| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(.{ .sub_path = "orig", .data = "ORIGINAL" });
        const target = try tmpPath(&tmp, "");
        defer testing.allocator.free(target);
        var r = try Receiver.init(testing.allocator, target, .overwrite);
        var live = true;
        defer if (live) r.deinit();
        try beginN(&r, 1);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\orig"), 10));
        try testing.expectEqual(Action.ok, r.data("abcd"));
        // The partial data is never visible under the final name.
        try expectContent(tmp.dir, "orig", "ORIGINAL");
        try expectListing(tmp.dir, ".orig.ugreen-part-1|orig");
        try expectContent(tmp.dir, ".orig.ugreen-part-1", "abcd");
        switch (ending) {
            .abort => r.abort(),
            .cancel => try testing.expectEqual(Action{ .cancel = .unexpected }, r.data("0123456789")),
            .early_end => try testing.expectEqual(Action{ .cancel = .sender_error }, r.end(0)),
            .deinit => {
                r.deinit();
                live = false;
            },
            .complete => {
                try testing.expectEqual(Action.ok, r.data("efghij"));
                try testing.expectEqual(Action.done, r.end(0));
            },
        }
        try expectContent(tmp.dir, "orig", if (ending == .complete) "abcdefghij" else "ORIGINAL");
        try expectListing(tmp.dir, "orig");
    }
    // A zero-size file replaces the original the same way.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "orig", .data = "ORIGINAL" });
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .overwrite);
    defer r.deinit();
    try beginN(&r, 1);
    try testing.expectEqual(Action.ok, fileEntry(&r, L("\\orig"), 0));
    try expectContent(tmp.dir, "orig", "");
    try expectListing(tmp.dir, "orig");
}

test "Receiver: overwrite never writes into a hard-linked file outside the target (F-3)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.makePath("out");
    try tmp.dir.makePath("outside");
    try tmp.dir.writeFile(.{ .sub_path = "outside/x", .data = "outside" });
    try testing.expectEqual(linux.E.SUCCESS, errno(linux.linkat(tmp.dir.fd, "outside/x", tmp.dir.fd, "out/a", 0)));
    const target = try tmpPath(&tmp, "out");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .overwrite);
    defer r.deinit();
    try beginN(&r, 1);
    try testing.expectEqual(Action.ok, putFile(&r, L("\\a"), "new"));
    try testing.expectEqual(Action.done, r.end(0));
    try expectContent(tmp.dir, "out/a", "new");
    try expectContent(tmp.dir, "outside/x", "outside");
    var out = try tmp.dir.openDir("out", .{ .iterate = true });
    defer out.close();
    try expectListing(out, "a");
}

test "Receiver: temporary names fit NAME_MAX, cut at a character boundary, and skip taken numbers" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    const long = "\u{e9}" ** 127 ++ "x"; // 255 bytes, a 2-byte character across byte 237
    {
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\" ++ long), 2));
        try testing.expectEqual(Action.ok, r.data("a"));
        var it = tmp.dir.iterate();
        const e = (try it.next()).?;
        try testing.expect((try it.next()) == null);
        try testing.expect(e.name.len <= name_max);
        try testing.expect(std.unicode.utf8ValidateSlice(e.name));
        try testing.expect(std.mem.startsWith(u8, e.name, "." ++ "\u{e9}" ** 118 ++ part_suffix));
        try testing.expectEqual(Action.ok, r.data("b"));
        try expectContent(tmp.dir, long, "ab");
        try expectListing(tmp.dir, long);
    }
    {
        // A leftover temporary name is never reused (O_EXCL) nor removed.
        try tmp.dir.writeFile(.{ .sub_path = ".q.ugreen-part-1", .data = "stale" });
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\q"), 2));
        try testing.expectEqual(Action.ok, r.data("a"));
        try expectListing(tmp.dir, ".q.ugreen-part-1|.q.ugreen-part-2|" ++ long);
        r.abort();
        try expectListing(tmp.dir, ".q.ugreen-part-1|" ++ long);
        try expectContent(tmp.dir, ".q.ugreen-part-1", "stale");
    }
}

test "Receiver: FAT refuses files of 4 GiB or more (@0x13b78), other filesystems do not" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    const Case = struct { fat: bool, size: u64, too_large: bool };
    for ([_]Case{
        .{ .fat = false, .size = fat_limit, .too_large = false },
        .{ .fat = false, .size = fat_limit * 4, .too_large = false },
        .{ .fat = true, .size = fat_limit - 1, .too_large = false },
        .{ .fat = true, .size = fat_limit, .too_large = true },
    }) |c| {
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try testing.expect(!r.fat);
        r.fat = c.fat;
        try beginJob(&r);
        r.bytes_total = std.math.maxInt(u64);
        // Not refused for its size: it starts, or the free space is too small for it.
        const a = fileEntry(&r, L("\\big"), c.size);
        if (c.too_large) {
            try testing.expectEqual(Action{ .cancel = .too_large }, a);
        } else {
            try testing.expect(a == .ok or std.meta.eql(a, Action{ .cancel = .no_space }));
        }
    }
    try expectListing(tmp.dir, "");
}

test "Receiver: unexpected data and entries, temporary files removed" {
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
        // More bytes than announced: cancelled, temporary file removed.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try testing.expectEqual(Action.ok, r.data("ab"));
        try expectListing(tmp.dir, ".p.ugreen-part-1");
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
        // abort() removes the temporary file.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try testing.expectEqual(Action.ok, r.data("ab"));
        r.abort();
        try expectListing(tmp.dir, "");
    }
    {
        // end() with an incomplete file removes it, keeps the complete one and the status, and
        // is not a success (F-7).
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, putFile(&r, L("\\keep"), "k"));
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try testing.expectEqual(Action.ok, r.data("ab"));
        try testing.expectEqual(Action{ .cancel = .sender_error }, r.end(2));
        try testing.expectEqual(@as(u8, 2), r.sender_status);
        try expectListing(tmp.dir, "keep");
        try testing.expectEqual(Action{ .cancel = .sender_error }, fileEntry(&r, L("\\late"), 0)); // after the 0x07
    }
    {
        // A temporary file replaced by someone else is not removed (the name no longer is ours).
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try tmp.dir.rename(".p.ugreen-part-1", "moved");
        try tmp.dir.writeFile(.{ .sub_path = ".p.ugreen-part-1", .data = "theirs" });
        r.abort();
        try expectContent(tmp.dir, ".p.ugreen-part-1", "theirs");
        try tmp.dir.deleteFile(".p.ugreen-part-1");
        try tmp.dir.deleteFile("moved");
    }
    {
        // ... nor published.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 1));
        try tmp.dir.rename(".p.ugreen-part-1", "moved");
        try tmp.dir.writeFile(.{ .sub_path = ".p.ugreen-part-1", .data = "theirs" });
        try testing.expectEqual(Action{ .cancel = .open_error }, r.data("x"));
        try expectContent(tmp.dir, ".p.ugreen-part-1", "theirs");
        try expectListing(tmp.dir, ".p.ugreen-part-1|keep|moved");
        try tmp.dir.deleteFile(".p.ugreen-part-1");
        try tmp.dir.deleteFile("moved");
    }
    {
        // deinit() removes the temporary file too.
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
        try beginN(&r, 1);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\zero"), 0));
        try testing.expectEqual(@as(u32, 1), r.files_done);
        try testing.expect(r.file == null);
        try testing.expectEqual(@as(i128, 1_400_000_002) * std.time.ns_per_s, try mtimeOf(tmp.dir, "zero"));
        try testing.expectEqual(Action.done, r.end(0));
        try expectListing(tmp.dir, "keep|zero");
    }
}

test "Receiver: a 0x07 before every announced file arrived is a failure, not done (F-7)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    {
        // 1 of 2 files, nothing open.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginN(&r, 2);
        try testing.expectEqual(Action.ok, putFile(&r, L("\\a"), "x"));
        try testing.expectEqual(Action{ .cancel = .sender_error }, r.end(0));
        try testing.expectEqual(@as(?Reason, .sender_error), r.failed);
        try expectListing(tmp.dir, "a");
    }
    {
        // The only file still open: removed.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginN(&r, 1);
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\p"), 4));
        try testing.expectEqual(Action.ok, r.data("ab"));
        try testing.expectEqual(Action{ .cancel = .sender_error }, r.end(0));
        try expectListing(tmp.dir, "a");
    }
    {
        // Skipped existing files count as done.
        var r = try Receiver.init(testing.allocator, target, .ignore);
        defer r.deinit();
        try beginN(&r, 2);
        try testing.expectEqual(Action.ok, putFile(&r, L("\\a"), "zz"));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\b"), "y"));
        try testing.expectEqual(Action.done, r.end(0));
        try expectContent(tmp.dir, "a", "x");
        try expectListing(tmp.dir, "a|b");
    }
    {
        // After a cancel the 0x07 keeps the reason.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginN(&r, 0);
        try testing.expectEqual(Action{ .cancel = .unexpected }, r.data("x"));
        try testing.expectEqual(Action{ .cancel = .unexpected }, r.end(0));
    }
}

test "Receiver: entries beyond the 0x44's file count or total, or max_entries, cancel the job (F-2)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    {
        // Total 0, no files: the first byte of a file is too much.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try testing.expectEqual(Action.ok, r.begin(.{ .total = 0, .files = 0, .skip = 1 }));
        try testing.expectEqual(Action{ .cancel = .over_declared }, fileEntry(&r, L("\\a"), 4096));
        try testing.expectEqual(Action{ .cancel = .over_declared }, r.data("x"));
        try expectListing(tmp.dir, "");
    }
    {
        // The sizes may add up to the total exactly, not more.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try testing.expectEqual(Action.ok, r.begin(.{ .total = 10, .files = 3, .skip = 1 }));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\a"), "12345"));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\b"), "12345"));
        try testing.expectEqual(Action{ .cancel = .over_declared }, fileEntry(&r, L("\\c"), 1));
        try expectListing(tmp.dir, "a|b");
    }
    {
        // As many files as announced, not more (empty ones too).
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try testing.expectEqual(Action.ok, r.begin(.{ .total = 100, .files = 2, .skip = 1 }));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\e1"), ""));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\e2"), ""));
        try testing.expectEqual(Action{ .cancel = .over_declared }, fileEntry(&r, L("\\e3"), 0));
        try expectListing(tmp.dir, "a|b|e1|e2");
    }
    {
        // Skipped files count too.
        var r = try Receiver.init(testing.allocator, target, .ignore);
        defer r.deinit();
        try testing.expectEqual(Action.ok, r.begin(.{ .total = 5, .files = 2, .skip = 1 }));
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\a"), 5));
        try testing.expect(r.skipping);
        try testing.expectEqual(Action{ .cancel = .over_declared }, fileEntry(&r, L("\\t"), 1));
    }
    {
        // At most `limit` entries, folders included.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        r.limit = 3;
        try beginJob(&r);
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\d1\\")));
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\d2\\")));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\f"), ""));
        try testing.expectEqual(Action{ .cancel = .over_declared }, folderEntry(&r, L("\\d3\\")));
        try expectListing(tmp.dir, "a|b|d1|d2|e1|e2|f");
    }
}

fn statfsOf(bsize: i64, frsize: i64, bfree: u64, bavail: u64) Statfs {
    return .{ .f_type = 0, .f_bsize = bsize, .f_blocks = 1 << 40, .f_bfree = bfree, .f_bavail = bavail, .f_files = 0, .f_ffree = 0, .f_fsid = .{ 0, 0 }, .f_namelen = 255, .f_frsize = frsize, .f_flags = 0, .f_spare = .{ 0, 0, 0, 0 } };
}

test "Receiver: free space is f_bavail blocks, checked per file with a 1 MiB margin" {
    // Pure: what an unprivileged writer may use (f_bavail, not f_bfree), in f_frsize units.
    try testing.expectEqual(@as(u64, 40960), freeBytes(&statfsOf(512, 4096, 100, 10)));
    try testing.expectEqual(@as(u64, 3072), freeBytes(&statfsOf(1024, 0, 9, 3)));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), freeBytes(&statfsOf(4096, 4096, 1 << 62, 1 << 62)));
    try testing.expect(fileFits(space_margin + 11, 10, 0));
    try testing.expect(!fileFits(space_margin + 10, 10, 0));
    try testing.expect(!fileFits(std.math.maxInt(u64), std.math.maxInt(u64) - 1, 0));
    // A file larger than the free space is refused before anything is created.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .overwrite);
    defer r.deinit();
    try beginJob(&r);
    r.bytes_total = std.math.maxInt(u64);
    try testing.expectEqual(Action{ .cancel = .no_space }, fileEntry(&r, L("\\huge"), std.math.maxInt(u64) - 2));
    try expectListing(tmp.dir, "");
}

test "Receiver: peer sizes never overflow a counter (F-4)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "a", .data = "" });
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var r = try Receiver.init(testing.allocator, target, .ignore);
    defer r.deinit();
    try beginJob(&r);
    r.bytes_total = std.math.maxInt(u64);
    try testing.expectEqual(Action.ok, fileEntry(&r, L("\\a"), 0));
    try testing.expectEqual(Action.ok, fileEntry(&r, L("\\a"), 1 << 63));
    try testing.expectEqual(Action.ok, fileEntry(&r, L("\\a"), 1 << 63));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), r.bytes_done);
    try testing.expectEqual(@as(u32, 3), r.files_done);
}

test "Receiver: names with DEL, C1 controls or bidi controls are refused (F-8)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    for ([_]u16{ 0x7F, 0x80, 0x9F, 0x202A, 0x202E, 0x2066, 0x2069 }) |u| {
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action{ .cancel = .bad_name }, putFile(&r, &[_]u16{ '\\', 'x', u, 'y' }, "e"));
    }
    try expectListing(tmp.dir, "");
    var r = try Receiver.init(testing.allocator, target, .rename);
    defer r.deinit();
    try beginJob(&r);
    for ([_]u16{ 0x7E, 0xA0, 0x2029, 0x202F, 0x2065, 0x206A }) |u| {
        try testing.expectEqual(Action.ok, putFile(&r, &[_]u16{ '\\', 'x', u, 'y' }, "e"));
    }
    try testing.expectEqual(@as(u32, 6), r.files_done);
}

test "Offer: names with DEL, C1 controls or bidi controls are skipped (F-8)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.makePath("T");
    const bad = [_][]const u8{ "T/del\x7f", "T/c1\u{80}", "T/c1\u{9f}", "T/lre\u{202a}", "T/rlo\u{202e}txt.sh", "T/lri\u{2066}", "T/pdi\u{2069}" };
    const good = [_][]const u8{ "T/tilde~", "T/nbsp\u{a0}", "T/ps\u{2029}", "T/nnbsp\u{202f}", "T/x\u{2065}", "T/iss\u{206a}" };
    for (bad ++ good) |n| try writeFile(d, n, "1", 1_600_000_000);
    const p = try tmpPath(&tmp, "T");
    defer testing.allocator.free(p);
    var offer = try Offer.init(testing.allocator, &.{p});
    defer offer.deinit();
    try testing.expectEqual(@as(u32, bad.len), offer.skipped);
    try testing.expectEqual(@as(u32, good.len), offer.files);
}

fn umask(mask: u32) u32 {
    return @truncate(linux.syscall1(.umask, mask));
}

fn modeOf(dir: std.fs.Dir, path: [*:0]const u8) !u32 {
    var st: linux.Statx = undefined;
    try testing.expectEqual(linux.E.SUCCESS, statxAt(dir.fd, path, linux.AT.SYMLINK_NOFOLLOW, &st));
    return st.mode & 0o7777;
}

test "Receiver: files are created 0644 and folders 0755 (minus the umask), never from the peer" {
    const old = umask(0);
    defer _ = umask(old);
    for ([_]u32{ 0, 0o022 }) |mask| {
        _ = umask(mask);
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.makePath("D");
        const target = try tmpPath(&tmp, "");
        defer testing.allocator.free(target);
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\D\\"))); // D(0001)
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\E\\"))); // new
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\N\\")));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\N\\f"), "x"));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\z"), "")); // zero-size
        try testing.expectEqual(Action.ok, putFile(&r, L("\\z"), "y")); // z(0001)
        try testing.expectEqual(@as(u32, 0o755), try modeOf(tmp.dir, "D(0001)"));
        try testing.expectEqual(@as(u32, 0o755), try modeOf(tmp.dir, "E"));
        try testing.expectEqual(@as(u32, 0o755), try modeOf(tmp.dir, "N"));
        try testing.expectEqual(@as(u32, 0o644), try modeOf(tmp.dir, "N/f"));
        try testing.expectEqual(@as(u32, 0o644), try modeOf(tmp.dir, "z"));
        try testing.expectEqual(@as(u32, 0o644), try modeOf(tmp.dir, "z(0001)"));
    }
}

/// All packets of a send job, concatenated.
fn runSender(s: *Sender, out: *std.ArrayList(u8)) !void {
    var buf: [0x800]u8 = undefined;
    var seq: u8 = 1;
    while (s.next(&buf, 1, seq)) |p| : (seq +%= 1) try out.appendSlice(testing.allocator, p);
}

test "Sender: a folder of the offer swapped for a symlink later is not followed (F-5)" {
    for ([_]?linux.E{ null, .NOSYS, .PERM, .INVAL }) |forced| {
        test_openat2_errno = forced;
        defer test_openat2_errno = null;
        // Swapped: a subfolder (to a sibling of the selection, inside the parent: RESOLVE_BENEATH
        // alone would allow it), or the selected folder itself.
        for ([_][]const u8{ "Top/sub", "Top" }) |swap| {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            try tmp.dir.makePath("Top/sub");
            try tmp.dir.makePath("Secret/sub");
            try writeFile(tmp.dir, "Top/sub/f", "public", 1_600_000_000);
            try writeFile(tmp.dir, "Secret/f", "SECRET", 1_600_000_000);
            try writeFile(tmp.dir, "Secret/sub/f", "SECRET", 1_600_000_000);
            const p = try tmpPath(&tmp, "Top");
            defer testing.allocator.free(p);
            var offer = try Offer.init(testing.allocator, &.{p});
            defer offer.deinit();
            try expectNames(&offer, &.{ "\\Top\\", "\\Top\\sub\\", "\\Top\\sub\\f" });
            try tmp.dir.rename(swap, "moved");
            try tmp.dir.symLink(if (swap.len == 3) "Secret" else "../Secret", swap, .{ .is_directory = true });
            var s = try Sender.init(&offer, 64);
            defer s.deinit();
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            try runSender(&s, &out);
            try testing.expect(std.mem.indexOf(u8, out.items, "SECRET") == null);
            try testing.expectEqual(packet.FileEndStatus.read_error, s.status);
            // 0x44, two 0x87, then the 0x07 instead of the 0x86.
            try testing.expectEqual(@as(usize, 4 * packet.min_len), out.items.len);
            try packetsEqual(&packet.fileEnd(1, 4, .read_error), out.items[3 * packet.min_len ..]);
        }
    }
}

test "Offer: the walk never follows a symlink swapped in for a folder or file (F-5, M27)" {
    for ([_]?linux.E{ null, .NOSYS, .PERM, .INVAL }) |forced| {
        test_openat2_errno = forced;
        defer test_openat2_errno = null;
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.makePath("Real/sub");
        try writeFile(tmp.dir, "Real/secret", "s", 1_600_000_000);
        try tmp.dir.symLink("Real", "Top", .{ .is_directory = true });
        try tmp.dir.symLink("Real/secret", "lnf", .{});
        const base = try tmpPath(&tmp, "");
        defer testing.allocator.free(base);
        const parent = try std.mem.concat(testing.allocator, u8, &.{ base, "/" });
        defer testing.allocator.free(parent);
        var offer: Offer = .{ .gpa = testing.allocator, .entries = .empty, .total = 0, .files = 0, .skipped = 0 };
        defer offer.deinit();
        const root = (try offer.openRoot(parent)).?;
        try testing.expectEqual(root, (try offer.openRoot(parent)).?); // opened once
        const dir_info: Info = .{ .kind = .dir, .size = 0, .times = times0 };
        const file_info: Info = .{ .kind = .file, .size = 1, .times = times0 };
        // As if statx had seen folders and a file, then they were swapped for symlinks.
        for ([_][]const u8{ "Top", "Top/sub" }) |rel| {
            const path = try std.mem.concat(testing.allocator, u8, &.{ parent, rel });
            defer testing.allocator.free(path);
            try offer.walkDir(root, path, parent.len, dir_info);
        }
        for ([_][]const u8{ "lnf", "Top/secret" }) |rel| {
            const path = try std.mem.concat(testing.allocator, u8, &.{ parent, rel });
            defer testing.allocator.free(path);
            try offer.addFile(root, path, parent.len, file_info);
        }
        try testing.expectEqual(@as(usize, 0), offer.entries.items.len);
        try testing.expectEqual(@as(u32, 4), offer.skipped);
        // The real folder is walked.
        const real = try std.mem.concat(testing.allocator, u8, &.{ parent, "Real" });
        defer testing.allocator.free(real);
        try offer.walkDir(root, real, parent.len, dir_info);
        try expectNames(&offer, &.{ "\\Real\\", "\\Real\\sub\\", "\\Real\\secret" });
        try testing.expectEqualStrings("Real/secret", offer.entries.items[2].path[offer.entries.items[2].rel..]);
    }
}

/// A raw 0x86/0x87 name of `depth` components: `\d00\d01\...`, with a
/// trailing `\` for a folder.
fn deepName(buf: []u16, depth: usize, folder: bool) []u16 {
    var n: usize = 0;
    for (0..depth) |k| {
        buf[n] = '\\';
        buf[n + 1] = 'd';
        buf[n + 2] = '0' + @as(u16, @intCast(k / 10 % 10));
        buf[n + 3] = '0' + @as(u16, @intCast(k % 10));
        n += 4;
    }
    if (folder) {
        buf[n] = '\\';
        n += 1;
    }
    return buf[0..n];
}

fn entryUnits(r: *Receiver, folder: bool, name: []const u16) Action {
    var raw: [2 * 4200]u8 = undefined;
    for (name, 0..) |u, i| std.mem.writeInt(u16, raw[2 * i ..][0..2], u, .little);
    return r.entry(folder, .{ .size = 0, .times = times0, .name = raw[0 .. 2 * name.len] });
}

test "Receiver: missing parent folders are never created, the depth is at most 64 (F2-2)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    {
        // The reviewer's probe: limit 2, two 0x86 named \x\a\a...\a\f with 490 levels.
        var units: [1000]u16 = undefined;
        units[0] = '\\';
        units[1] = 'x';
        var n: usize = 2;
        for (0..488) |_| {
            units[n] = '\\';
            units[n + 1] = 'a';
            n += 2;
        }
        units[n] = '\\';
        units[n + 1] = 'f';
        n += 2;
        var r = try Receiver.init(testing.allocator, target, .overwrite);
        defer r.deinit();
        r.limit = 2;
        try beginJob(&r);
        try testing.expectEqual(Action{ .cancel = .name_too_long }, entryUnits(&r, false, units[0..n]));
        try testing.expectEqual(Action{ .cancel = .name_too_long }, entryUnits(&r, false, units[0..n]));
        try expectListing(tmp.dir, "");
    }
    // A 0x86 or 0x87 below a folder that was neither sent nor exists: cancelled, nothing made.
    for ([_]Policy{ .ignore, .overwrite, .rename }) |pol| {
        var buf: [300]u16 = undefined;
        const Case = struct { folder: bool, name: []const u16 };
        const cases = [_]Case{
            .{ .folder = false, .name = L("\\Top\\Sub\\f") },
            .{ .folder = false, .name = L("\\Top\\f") },
            .{ .folder = true, .name = L("\\Top\\Sub\\") },
            .{ .folder = false, .name = deepName(&buf, 60, false) },
        };
        for (cases) |c| {
            var r = try Receiver.init(testing.allocator, target, pol);
            defer r.deinit();
            try beginJob(&r);
            try testing.expectEqual(Action{ .cancel = .unexpected }, entryUnits(&r, c.folder, c.name));
            try expectListing(tmp.dir, "");
        }
        // Only \Top\ sent: \Top\Sub\f is still refused.
        var r = try Receiver.init(testing.allocator, target, pol);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Top\\")));
        try testing.expectEqual(Action{ .cancel = .unexpected }, putFile(&r, L("\\Top\\Sub\\f"), "x"));
        try tmp.dir.deleteTree("Top");
    }
    {
        // A normal job: each folder's 0x87 first.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Top\\")));
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Top\\Sub\\")));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\Top\\Sub\\f"), "data"));
        try expectContent(tmp.dir, "Top/Sub/f", "data");
        try tmp.dir.deleteTree("Top");
    }
    // Merge: a 0x86 or 0x87 into folders that already exist in the target.
    try tmp.dir.makePath("Pre/In");
    for ([_]Policy{ .ignore, .overwrite, .rename }) |pol| {
        var r = try Receiver.init(testing.allocator, target, pol);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, putFile(&r, L("\\Pre\\In\\f"), "m"));
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\Pre\\In\\New\\")));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\Pre\\In\\New\\g"), "n"));
    }
    try expectContent(tmp.dir, "Pre/In/f", "m");
    try expectContent(tmp.dir, "Pre/In/New/g", "n");
    try tmp.dir.deleteTree("Pre");
    {
        // Depth: 64 folders, one by one, then a 65th folder or file is refused.
        var buf: [300]u16 = undefined;
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        for (1..65) |d| try testing.expectEqual(Action.ok, entryUnits(&r, true, deepName(&buf, d, true)));
        try testing.expectEqual(Action{ .cancel = .name_too_long }, entryUnits(&r, true, deepName(&buf, 65, true)));
        var r2 = try Receiver.init(testing.allocator, target, .rename);
        defer r2.deinit();
        try beginJob(&r2);
        try testing.expectEqual(Action{ .cancel = .name_too_long }, entryUnits(&r2, false, deepName(&buf, 65, false)));
        // A file at depth 64 (63 folders) is fine.
        var r3 = try Receiver.init(testing.allocator, target, .overwrite);
        defer r3.deinit();
        try beginJob(&r3);
        try testing.expectEqual(Action.ok, entryUnits(&r3, false, deepName(&buf, 64, false)));
        var dir = try tmp.dir.openDir("d00", .{});
        defer dir.close();
        var depth: usize = 1;
        var cur = try dir.openDir(".", .{ .iterate = true });
        defer cur.close();
        var name: [3]u8 = undefined;
        while (depth < 64) : (depth += 1) {
            _ = try std.fmt.bufPrint(&name, "d{d:0>2}", .{depth});
            const next = cur.openDir(&name, .{ .iterate = true }) catch break;
            cur.close();
            cur = next;
        }
        try testing.expectEqual(@as(usize, 64), depth); // d00 .. d63 exist (d63 is the file)
        try expectListing(cur, ""); // no d64 below d63
        try tmp.dir.deleteTree("d00");
    }
    try expectListing(tmp.dir, "");
}

test "Receiver: free inodes are checked before each folder and file (F2-2)" {
    var st = statfsOf(4096, 4096, 1 << 20, 1 << 20);
    st.f_files = 1 << 20;
    st.f_ffree = 1025;
    try testing.expect(enoughInodes(&st));
    st.f_ffree = 1024;
    try testing.expect(!enoughInodes(&st));
    st.f_ffree = 0;
    try testing.expect(!enoughInodes(&st));
    st.f_files = 0; // btrfs, vfat: no inode table
    try testing.expect(enoughInodes(&st));

    defer test_inodes = null;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.makePath("D");
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    test_inodes = .{ 1 << 20, 1024 };
    for ([_]bool{ true, false }) |folder| {
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        const a = if (folder) folderEntry(&r, L("\\N\\")) else putFile(&r, L("\\D\\f"), "x");
        try testing.expectEqual(Action{ .cancel = .no_space }, a);
    }
    try expectListing(tmp.dir, "D");
    for ([_][2]u64{ .{ 1 << 20, 1025 }, .{ 0, 0 } }) |t| {
        test_inodes = t;
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        try testing.expectEqual(Action.ok, folderEntry(&r, L("\\N\\")));
        try testing.expectEqual(Action.ok, putFile(&r, L("\\N\\f"), "x"));
    }
    try expectListing(tmp.dir, "D|N|N(0001)");
}

test "Receiver: min_free is kept free on top of the job and per-file checks (F2-3)" {
    try testing.expect(fileFits(space_margin + 16, 10, 5));
    try testing.expect(!fileFits(space_margin + 15, 10, 5));
    try testing.expect(!fileFits(std.math.maxInt(u64), 1, std.math.maxInt(u64)));
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var sf: Statfs = undefined;
    try testing.expectEqual(linux.E.SUCCESS, fstatfs(tmp.dir.fd, &sf));
    const free = freeBytes(&sf);
    try testing.expect(free > 64 << 20);
    {
        // The job: total + min_free must stay below the free space.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        r.min_free = free / 4;
        try testing.expectEqual(Action.ok, r.begin(.{ .total = free / 4, .files = 1, .skip = 1 }));
        var r2 = try Receiver.init(testing.allocator, target, .rename);
        defer r2.deinit();
        r2.min_free = free + free / 4;
        try testing.expectEqual(Action{ .cancel = .no_space }, r2.begin(.{ .total = 1, .files = 1, .skip = 1 }));
        var r3 = try Receiver.init(testing.allocator, target, .rename);
        defer r3.deinit();
        r3.min_free = std.math.maxInt(u64); // saturates
        try testing.expectEqual(Action{ .cancel = .no_space }, r3.begin(.{ .total = 1, .files = 1, .skip = 1 }));
    }
    {
        // Each file: size + 1 MiB + min_free.
        var r = try Receiver.init(testing.allocator, target, .rename);
        defer r.deinit();
        try beginJob(&r);
        r.min_free = free / 2;
        try testing.expectEqual(Action.ok, putFile(&r, L("\\a"), "x"));
        r.min_free = free + free / 4;
        try testing.expectEqual(Action{ .cancel = .no_space }, putFile(&r, L("\\b"), "x"));
    }
    try expectListing(tmp.dir, "a");
}

test "Receiver: writeback is started every 4 MiB of a large file, contents stay exact (F2-7)" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    const chunk = try testing.allocator.alloc(u8, 65536 + 7);
    defer testing.allocator.free(chunk);
    const Case = struct { size: u64, syncs: u32 };
    for ([_]Case{ .{ .size = 40 << 20, .syncs = 10 }, .{ .size = 16 << 20, .syncs = 4 }, .{ .size = (16 << 20) - 1, .syncs = 3 } }) |c| {
        var r = try Receiver.init(testing.allocator, target, .overwrite);
        defer r.deinit();
        try testing.expectEqual(Action.ok, r.begin(.{ .total = c.size, .files = 1, .skip = 1 }));
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\big"), c.size));
        var off: u64 = 0;
        while (off < c.size) {
            const n: usize = @intCast(@min(chunk.len, c.size - off));
            for (chunk[0..n], 0..) |*b, i| b.* = @truncate((off + i) *% 2654435761 >> 13);
            const a = r.data(chunk[0..n]);
            off += n;
            try testing.expectEqual(Action.ok, a);
        }
        try testing.expectEqual(@as(u32, 1), r.files_done);
        try testing.expectEqual(c.syncs, r.range_syncs);
        try testing.expect(!r.range_sync_off);
        const got = try tmp.dir.readFileAlloc(testing.allocator, "big", 64 << 20);
        defer testing.allocator.free(got);
        try testing.expectEqual(c.size, got.len);
        for (got, 0..) |b, i| if (b != @as(u8, @truncate(i *% 2654435761 >> 13))) return error.TestUnexpectedResult;
    }
}

const FsLog = struct {
    var calls: [512]FsCall = undefined;
    var n: usize = 0;
    fn record(c: FsCall) void {
        if (n < calls.len) calls[n] = c;
        n += 1;
    }
    fn start() void {
        n = 0;
        test_fs_hook = record;
    }
    fn stop() void {
        test_fs_hook = null;
    }
};

test "Receiver: writeback every 4 MiB (sync_file_range WRITE only, never WAIT), pages dropped two steps behind with DONTNEED, the whole file again after the final fsync" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    const chunk = try testing.allocator.alloc(u8, 65536 + 7);
    defer testing.allocator.free(chunk);
    @memset(chunk, 0x3C);
    const mib: u64 = 1 << 20;
    FsLog.start();
    defer FsLog.stop();
    for ([_]u64{ 18 * mib + 5, mib }) |size| {
        FsLog.n = 0;
        var r = try Receiver.init(testing.allocator, target, .overwrite);
        defer r.deinit();
        try testing.expectEqual(Action.ok, r.begin(.{ .total = size, .files = 1, .skip = 1 }));
        try testing.expectEqual(Action.ok, fileEntry(&r, L("\\big"), size));
        const fd = r.file.?.fd;
        var off: u64 = 0;
        while (off < size) {
            const n: usize = @intCast(@min(chunk.len, size - off));
            try testing.expectEqual(Action.ok, r.data(chunk[0..n]));
            off += n;
        }
        try testing.expectEqual(@as(u32, 1), r.files_done);
        if (size < range_sync_step) {
            // A small file: no writeback calls, no drops (its fsync does it all).
            try testing.expectEqual(@as(usize, 0), FsLog.n);
            continue;
        }
        const Want = struct { op: @TypeOf(FsLog.calls[0].op), off: u64, len: u64, flag: usize };
        const S = range_sync_step;
        const dn = linux.POSIX_FADV.DONTNEED;
        const want = [_]Want{
            .{ .op = .sync_range, .off = 0, .len = S, .flag = 2 },
            .{ .op = .sync_range, .off = S, .len = S, .flag = 2 },
            .{ .op = .sync_range, .off = 2 * S, .len = S, .flag = 2 },
            .{ .op = .fadvise, .off = 0, .len = S, .flag = dn },
            .{ .op = .sync_range, .off = 3 * S, .len = S, .flag = 2 },
            .{ .op = .fadvise, .off = S, .len = S, .flag = dn },
            .{ .op = .fadvise, .off = 0, .len = 0, .flag = dn },
        };
        try testing.expectEqual(want.len, FsLog.n);
        for (want, FsLog.calls[0..want.len]) |w, c| {
            try testing.expectEqual(w.op, c.op);
            try testing.expectEqual(w.off, c.off);
            try testing.expectEqual(w.len, c.len);
            try testing.expectEqual(w.flag, c.flag);
            try testing.expectEqual(fd, c.fd);
        }
        try testing.expectEqual(@as(u32, 4), r.range_syncs);
        try testing.expectEqual(@as(u32, 3), r.range_drops);
        const got = try tmp.dir.readFileAlloc(testing.allocator, "big", 32 << 20);
        defer testing.allocator.free(got);
        try testing.expectEqual(size, got.len);
        for (got) |b| try testing.expectEqual(@as(u8, 0x3C), b);
    }
}

test "Sender: no POSIX_FADV_SEQUENTIAL (the reader reads ahead itself), DONTNEED behind the read position every 4 MiB and the rest at close; small files no advice" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const mib: usize = 1 << 20;
    const big = try testing.allocator.alloc(u8, 10 * mib + 3);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 7);
    try tmp.dir.writeFile(.{ .sub_path = "big", .data = big });
    try tmp.dir.writeFile(.{ .sub_path = "small", .data = big[0 .. mib / 2] });
    const chunk: u32 = packet.max_len - packet.data_offset;
    const buf = try testing.allocator.alloc(u8, packet.max_len);
    defer testing.allocator.free(buf);
    FsLog.start();
    defer FsLog.stop();
    for ([_][]const u8{ "big", "small" }) |name| {
        const p = try tmpPath(&tmp, name);
        defer testing.allocator.free(p);
        var offer = try Offer.init(testing.allocator, &.{p});
        defer offer.deinit();
        var s = try Sender.init(&offer, chunk);
        defer s.deinit();
        FsLog.n = 0;
        var got: u64 = 0;
        var seq: u8 = 1;
        // The drops never pass the read position (inline, it is the data handed out).
        while (s.next(buf, 1, seq)) |pk| : (seq +%= 1) {
            if (pk[0x0C] == 0x88) got += packet.dataPayload(pk).?.len;
            for (FsLog.calls[0..@min(FsLog.n, FsLog.calls.len)]) |c| if (c.op == .fadvise and c.len != 0) {
                try testing.expect(c.off + c.len <= got);
            };
        }
        const size: u64 = if (name.len == 3) big.len else mib / 2;
        try testing.expectEqual(size, got);
        const calls = FsLog.calls[0..FsLog.n];
        if (size < range_sync_step) {
            try testing.expectEqual(@as(usize, 0), calls.len);
            continue;
        }
        // Contiguous DONTNEED ranges from 0, each at least one step, then the rest to the end.
        var next: u64 = 0;
        for (calls, 0..) |c, i| {
            try testing.expectEqual(FsCall{ .op = .fadvise, .fd = calls[0].fd, .off = next, .len = c.len, .flag = linux.POSIX_FADV.DONTNEED }, c);
            if (i + 1 < calls.len) {
                try testing.expect(c.len >= range_sync_step);
                next += c.len;
            } else try testing.expectEqual(@as(u64, 0), c.len);
        }
        try testing.expectEqual(@as(usize, 3), calls.len); // 2 steps of 9 chunks (4.7 MB), then the rest
        try testing.expect(next < size);
    }
}

test "openBeneath: the O_NOFOLLOW walk is used when openat2 fails with ENOSYS, EPERM or EINVAL, and stays safe (F2-10)" {
    defer test_openat2_errno = null;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.makePath("R/Top/sub");
    try tmp.dir.makePath("Secret/sub");
    try tmp.dir.writeFile(.{ .sub_path = "R/Top/sub/f", .data = "public" });
    try tmp.dir.writeFile(.{ .sub_path = "Secret/sub/f", .data = "SECRET" });
    try tmp.dir.writeFile(.{ .sub_path = "Secret/x", .data = "SECRET" });
    var rootd = try tmp.dir.openDir("R", .{});
    defer rootd.close();
    const root = rootd.fd;
    for ([_]?linux.E{ null, .NOSYS, .PERM, .INVAL }) |forced| {
        test_openat2_errno = forced;
        var fd: fd_t = undefined;
        try testing.expectEqual(linux.E.SUCCESS, openBeneath(root, "Top/sub/f", .{}, &fd));
        var b: [16]u8 = undefined;
        const n = linux.read(fd, &b, b.len);
        closeFd(fd);
        try testing.expectEqualStrings("public", b[0..n]);
        // `..` never leaves the root (RESOLVE_BENEATH: EXDEV); the walk refuses `.` and `..`
        // anywhere (the sender never builds them).
        for ([_][]const u8{ "../Secret/x", "Top/../../Secret/x", "Top/./sub/f", "Top/sub/.." }, 0..) |rel, i| {
            const e = openBeneath(root, rel, .{}, &fd);
            if (e == .SUCCESS) closeFd(fd);
            if (i < 2 or forced != null) try testing.expect(e != .SUCCESS);
            if (forced != null) try testing.expectEqual(linux.E.XDEV, e);
        }
    }
    // A symlink swapped in for a folder or the file is refused by the walk.
    try tmp.dir.rename("R/Top/sub", "R/moved");
    try tmp.dir.symLink("../../Secret/sub", "R/Top/sub", .{ .is_directory = true });
    try tmp.dir.symLink("../../Secret/x", "R/Top/lnf", .{});
    for ([_]?linux.E{ null, .NOSYS, .PERM, .INVAL }) |forced| {
        test_openat2_errno = forced;
        for ([_][]const u8{ "Top/sub/f", "Top/lnf" }) |rel| {
            var fd: fd_t = undefined;
            const e = openBeneath(root, rel, .{}, &fd);
            if (e == .SUCCESS) closeFd(fd);
            try testing.expect(e != .SUCCESS);
        }
    }
    // Other openat2 errors are final (no walk).
    test_openat2_errno = .ACCES;
    var fd: fd_t = undefined;
    try testing.expectEqual(linux.E.ACCES, openBeneath(root, "moved/f", .{}, &fd));
    test_openat2_errno = .NOSYS;
    try testing.expectEqual(linux.E.SUCCESS, openBeneath(root, "moved/f", .{}, &fd));
    closeFd(fd);
}

test "inode reserve (gate P3 r3 G3-F3): a percentage of all inodes stays free when asked" {
    var st = std.mem.zeroes(Statfs);
    st.f_files = 1_000_000;
    st.f_ffree = 40_000;
    try testing.expect(enoughInodesPct(&st, 0));
    try testing.expect(!enoughInodesPct(&st, 5)); // 50 000 must stay free
    st.f_ffree = 50_001;
    try testing.expect(enoughInodesPct(&st, 5));
    st.f_files = 0; // no inode count: passes
    try testing.expect(enoughInodesPct(&st, 5));
}

test "Receiver (gate P3 r4 G4-F1): with no inode count (btrfs), a folder keeps the min_free reserve too" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    var sf: Statfs = undefined;
    try testing.expectEqual(linux.E.SUCCESS, fstatfs(tmp.dir.fd, &sf));
    const free = freeBytes(&sf);
    test_inodes = .{ 0, 0 };
    defer test_inodes = null;
    var r = try Receiver.init(testing.allocator, target, .rename);
    defer r.deinit();
    try beginJob(&r);
    r.min_free = free / 2;
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\d")));
    r.min_free = free + free / 4;
    try testing.expectEqual(Action{ .cancel = .no_space }, folderEntry(&r, L("\\e")));
    try expectListing(tmp.dir, "d");
}

test "Receiver (gate P3 r4 G4-T1, G3-F3): the inode reserve applies to folders and files" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const target = try tmpPath(&tmp, "");
    defer testing.allocator.free(target);
    test_inodes = .{ 1_000_000, 40_000 };
    defer test_inodes = null;
    var r = try Receiver.init(testing.allocator, target, .rename);
    defer r.deinit();
    try beginJob(&r);
    try testing.expectEqual(Action.ok, folderEntry(&r, L("\\d")));
    r.inode_reserve_pct = 5;
    var r2 = try Receiver.init(testing.allocator, target, .rename);
    defer r2.deinit();
    r2.inode_reserve_pct = 5;
    try beginJob(&r2);
    try testing.expectEqual(Action{ .cancel = .no_space }, folderEntry(&r2, L("\\e")));
    var r3 = try Receiver.init(testing.allocator, target, .rename);
    defer r3.deinit();
    r3.inode_reserve_pct = 5;
    try beginJob(&r3);
    try testing.expectEqual(Action{ .cancel = .no_space }, putFile(&r3, L("\\f"), "x"));
    try expectListing(tmp.dir, "d");
}
