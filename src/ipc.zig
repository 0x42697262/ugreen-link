// SPDX-License-Identifier: GPL-3.0-or-later
//! Local control socket: path, listen, connect, error codes.
//! Wire format: one JSON object per line, request `{"id":1,"cmd":"…","args":{…}}`, reply
//! `{"id":1,"ok":true,"result":{…}}` or `{"id":1,"ok":false,"error":{"code":"…","message":"…"}}`.

const std = @import("std");
const builtin = @import("builtin");
const Env = @import("env.zig").Env;
const paths = @import("paths.zig");
const posix = std.posix;
const linux = std.os.linux;
const limits = @import("limits.zig");
const Exit = @import("exit.zig").Code;

const sun_path_bytes = @typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len;

/// Error codes in replies, with the CLI exit code each maps to.
pub const ErrorCode = enum(u8) {
    @"error" = Exit.failed.int(),
    usage = Exit.usage.int(),
    no_daemon = Exit.no_daemon.int(),
    no_device = Exit.no_device.int(),
    permission = Exit.permission.int(),
    not_linked = Exit.not_linked.int(),
    busy = Exit.busy.int(),
    timeout = Exit.timeout.int(),
    refused = Exit.refused.int(),
    canceled = Exit.canceled.int(),
    mismatch = Exit.mismatch.int(),
    /// The config file cannot be used (a newer or broken version, invalid values).
    config = Exit.config.int(),

    pub fn exitCode(self: ErrorCode) u8 {
        return @intFromEnum(self);
    }

    pub fn parse(s: []const u8) ErrorCode {
        inline for (@typeInfo(ErrorCode).@"enum".fields) |f| {
            if (std.mem.eql(u8, s, f.name)) return @enumFromInt(f.value);
        }
        return .@"error";
    }
};

/// Socket path: `--socket` > $UGREEN_LINK_SOCKET > $XDG_RUNTIME_DIR/ugreen-link/control.sock >
/// /tmp/ugreen-link-$UID/control.sock (`paths.controlSocket`).
pub fn socketPath(buf: []u8, override: ?[]const u8, e: Env) ![]const u8 {
    if (override) |o| return std.fmt.bufPrint(buf, "{s}", .{o});
    return paths.controlSocket(e, buf, linux.getuid());
}

fn sockaddr(path: []const u8) error{NameTooLong}!posix.sockaddr.un {
    var a = posix.sockaddr.un{ .family = posix.AF.UNIX, .path = [_]u8{0} ** sun_path_bytes };
    if (path.len >= a.path.len) return error.NameTooLong;
    @memcpy(a.path[0..path.len], path);
    return a;
}

pub const ConnectError = error{ NoDaemon, NameTooLong, NotOurDaemon, Timeout, Unexpected };

/// Blocking connection to the daemon. `NoDaemon` when the socket is missing or refuses.
/// `NotOurDaemon` when the process on the other end runs as another user (SO_PEERCRED).
pub fn connect(path: []const u8) ConnectError!posix.fd_t {
    return connectAs(path, linux.getuid(), 0);
}

/// `connect`, where the connect and every later `writeAll` and `LineReader.next` on the
/// connection wait at most `timeout_ms` (0: no limit), then fail with `error.Timeout`.
pub fn connectWithin(path: []const u8, timeout_ms: u64) ConnectError!posix.fd_t {
    return connectAs(path, linux.getuid(), timeout_ms);
}

/// How long a read on `fd` waits (0: no limit); `LineReader.next` then fails with `error.Timeout`.
pub fn setReceiveTimeout(fd: posix.fd_t, timeout_ms: u64) error{Unexpected}!void {
    setTimeout(fd, posix.SO.RCVTIMEO, timeout_ms) catch return error.Unexpected;
}

fn setTimeout(fd: posix.fd_t, which: u32, timeout_ms: u64) posix.SetSockOptError!void {
    const tv = posix.timeval{
        .sec = @intCast(timeout_ms / std.time.ms_per_s),
        .usec = @intCast((timeout_ms % std.time.ms_per_s) * std.time.us_per_ms),
    };
    try posix.setsockopt(fd, posix.SOL.SOCKET, which, std.mem.asBytes(&tv));
}

const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

pub fn peerUid(fd: posix.fd_t) ?u32 {
    var cred: Ucred = undefined;
    var len: posix.socklen_t = @sizeOf(Ucred);
    const rc = linux.getsockopt(fd, posix.SOL.SOCKET, posix.SO.PEERCRED, @ptrCast(&cred), &len);
    if (linux.E.init(rc) != .SUCCESS or len != @sizeOf(Ucred)) return null;
    return cred.uid;
}

fn connectAs(path: []const u8, uid: u32, timeout_ms: u64) ConnectError!posix.fd_t {
    const addr = try sockaddr(path);
    const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0) catch return error.Unexpected;
    errdefer posix.close(fd);
    if (timeout_ms > 0) {
        setTimeout(fd, posix.SO.SNDTIMEO, timeout_ms) catch return error.Unexpected;
        setTimeout(fd, posix.SO.RCVTIMEO, timeout_ms) catch return error.Unexpected;
    }
    posix.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)) catch |e| return switch (e) {
        error.FileNotFound, error.ConnectionRefused, error.AccessDenied, error.PermissionDenied => error.NoDaemon,
        error.WouldBlock => error.Timeout,
        else => error.Unexpected,
    };
    const peer = peerUid(fd) orelse return error.Unexpected;
    if (peer != uid) return error.NotOurDaemon;
    return fd;
}

pub const ListenError = error{ AlreadyRunning, NameTooLong, DirectoryInsecure, NotASocket, Unexpected };

fn openPrivateDir(dir: []const u8) ListenError!posix.fd_t {
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&zbuf, "{s}", .{dir}) catch return error.NameTooLong;
    var created = false;
    switch (linux.E.init(linux.mkdir(z, paths.dir_private))) {
        .SUCCESS => created = true,
        .EXIST => {},
        .NOENT => {
            if (std.fs.path.dirname(dir)) |parent| std.fs.cwd().makePath(parent) catch return error.Unexpected;
            switch (linux.E.init(linux.mkdir(z, paths.dir_private))) {
                .SUCCESS => created = true,
                .EXIST => {},
                else => return error.Unexpected,
            }
        },
        else => return error.Unexpected,
    }
    const rc = linux.open(z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    switch (linux.E.init(rc)) {
        .SUCCESS => {},
        .LOOP, .NOTDIR => return error.DirectoryInsecure,
        else => return error.Unexpected,
    }
    const fd: posix.fd_t = @intCast(rc);
    errdefer posix.close(fd);
    var st: linux.Stat = undefined;
    if (linux.E.init(linux.fstat(fd, &st)) != .SUCCESS) return error.Unexpected;
    if (st.uid != linux.getuid()) return error.DirectoryInsecure;
    if (st.mode & paths.group_other_bits != 0) {
        if (!created) return error.DirectoryInsecure;
        if (linux.E.init(linux.fchmod(fd, paths.dir_private)) != .SUCCESS) return error.DirectoryInsecure;
    }
    return fd;
}

/// Create the directory (0700) or check it is private, refuse if another daemon answers, remove a
/// stale socket, bind (0600) and listen, all after the directory check through the directory fd.
/// Non-blocking, close-on-exec.
pub fn listen(path: []const u8) ListenError!posix.fd_t {
    _ = try sockaddr(path);
    const dir = std.fs.path.dirname(path) orelse ".";
    const name = std.fs.path.basename(path);
    if (name.len == 0 or name.len > limits.socket_name_max) return error.NameTooLong;
    const dfd = try openPrivateDir(dir);
    defer posix.close(dfd);
    var pbuf: [sun_path_bytes]u8 = undefined;
    const via = std.fmt.bufPrint(&pbuf, "/proc/self/fd/{d}/{s}", .{ dfd, name }) catch return error.NameTooLong;
    const addr = try sockaddr(via);
    var nbuf: [limits.socket_name_max + 1]u8 = undefined;
    const zname = std.fmt.bufPrintZ(&nbuf, "{s}", .{name}) catch return error.NameTooLong;

    var st: linux.Stat = undefined;
    switch (linux.E.init(linux.fstatat(dfd, zname, &st, linux.AT.SYMLINK_NOFOLLOW))) {
        .SUCCESS => {
            if (st.mode & linux.S.IFMT != linux.S.IFSOCK) return error.NotASocket;
            if (connect(via)) |fd| {
                posix.close(fd);
                return error.AlreadyRunning;
            } else |e| switch (e) {
                error.NoDaemon => {},
                else => return error.Unexpected,
            }
            _ = linux.unlinkat(dfd, zname, 0);
        },
        .NOENT => {},
        else => return error.Unexpected,
    }
    const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0) catch return error.Unexpected;
    errdefer posix.close(fd);
    const old_umask = linux.syscall1(.umask, paths.socket_umask);
    const bound = posix.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
    _ = linux.syscall1(.umask, old_umask);
    bound catch return error.Unexpected;
    posix.listen(fd, limits.socket_backlog) catch return error.Unexpected;
    return fd;
}

/// Write all of `data` to a blocking fd. `error.Timeout` past the fd's send timeout
/// (`connectWithin`).
pub fn writeAll(fd: posix.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = posix.write(fd, data[off..]) catch |e| return asTimeout(e);
        if (n == 0) return error.BrokenPipe;
        off += n;
    }
}

/// Line reader over a blocking fd (client side).
pub const LineReader = struct {
    fd: posix.fd_t,
    buf: [limits.socket_line_max]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    /// Next line without the newline; null at EOF. `error.Timeout` when a read waits past the
    /// fd's receive timeout (`connectWithin`, `setReceiveTimeout`).
    pub fn next(self: *LineReader) !?[]const u8 {
        while (true) {
            if (std.mem.indexOfScalar(u8, self.buf[self.start..self.end], '\n')) |i| {
                const line = self.buf[self.start .. self.start + i];
                self.start += i + 1;
                return line;
            }
            if (self.start > 0) {
                std.mem.copyForwards(u8, &self.buf, self.buf[self.start..self.end]);
                self.end -= self.start;
                self.start = 0;
            }
            if (self.end == self.buf.len) return error.LineTooLong;
            const n = posix.read(self.fd, self.buf[self.end..]) catch |e| return asTimeout(e);
            if (n == 0) return null;
            self.end += n;
        }
    }
};

fn asTimeout(e: anytype) (@TypeOf(e) || error{Timeout}) {
    return switch (e) {
        error.WouldBlock => error.Timeout,
        else => e,
    };
}

/// Helpers for the tests of the socket's users (test builds only).
pub const test_util = if (builtin.is_test) struct {
    const accept_wait_ms = 5000;

    /// Accept on the non-blocking socket of `listen`, waiting at most `accept_wait_ms` for the
    /// client.
    pub fn acceptWait(fd: posix.fd_t) !posix.fd_t {
        var pfd = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&pfd, accept_wait_ms) == 0) return error.Timeout;
        return posix.accept(fd, null, null, posix.SOCK.CLOEXEC);
    }

    /// Connect to `path` without blocking until its listen backlog is full, so the next connect
    /// waits; the connections go to `fds`. Returns their number.
    pub fn fillBacklog(path: []const u8, fds: []posix.fd_t) !usize {
        const addr = try sockaddr(path);
        var n: usize = 0;
        errdefer for (fds[0..n]) |c| posix.close(c);
        while (n < fds.len) {
            const c = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
            posix.connect(c, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)) catch |e| {
                posix.close(c);
                if (e == error.WouldBlock) return n;
                return e;
            };
            fds[n] = c;
            n += 1;
        }
        return error.BacklogNeverFull;
    }
} else struct {};

/// Bytes a string takes as a JSON string body (std.json's escaping: `\"`, `\\`, `\n`-style
/// escapes for \b \f \n \r \t, `\u00XX` for other control bytes; UTF-8 as is).
pub fn jsonStringLen(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| n += switch (c) {
        '"', '\\', 0x08, 0x0C, '\n', '\r', '\t' => 2,
        0...0x07, 0x0B, 0x0E...0x1F => 6,
        else => 1,
    };
    return n;
}

const testing = std.testing;

test "socket path precedence" {
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("/x/y.sock", try socketPath(&b, "/x/y.sock", .{ .ugreen_link_socket = "/e.sock" }));
    try testing.expectEqualStrings("/e.sock", try socketPath(&b, null, .{ .ugreen_link_socket = "/e.sock" }));
    try testing.expectEqualStrings("/r/ugreen-link/control.sock", try socketPath(&b, null, .{ .xdg_runtime_dir = "/r" }));
    const p = try socketPath(&b, null, .{});
    try testing.expect(std.mem.startsWith(u8, p, "/tmp/ugreen-link-"));
}

test "listen refuses a second daemon, replaces a stale socket, and connect reports no daemon" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var sbuf: [std.fs.max_path_bytes]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sbuf, "{s}/d/control.sock", .{root});
    try testing.expectError(error.NoDaemon, connect(sock));
    const fd = try listen(sock);
    try testing.expectError(error.AlreadyRunning, listen(sock));
    const c = try connect(sock);
    posix.close(c);
    posix.close(fd);
    // The socket file is still there but nobody listens: stale, replaced.
    const fd2 = try listen(sock);
    posix.close(fd2);
    // Directory and socket modes.
    var st: linux.Stat = undefined;
    var zb: [std.fs.max_path_bytes]u8 = undefined;
    _ = linux.stat(try std.fmt.bufPrintZ(&zb, "{s}/d", .{root}), &st);
    try testing.expectEqual(@as(u32, 0o700), st.mode & 0o777);
    _ = linux.stat(try std.fmt.bufPrintZ(&zb, "{s}", .{sock}), &st);
    try testing.expectEqual(@as(u32, 0o600), st.mode & 0o777);
}

test "error codes map to the CLI exit codes" {
    try testing.expectEqual(@as(u8, 6), ErrorCode.parse("not_linked").exitCode());
    try testing.expectEqual(@as(u8, 4), ErrorCode.parse("no_device").exitCode());
    try testing.expectEqual(@as(u8, 9), ErrorCode.parse("refused").exitCode());
    try testing.expectEqual(@as(u8, 1), ErrorCode.parse("whatever").exitCode());
}

test "socket directory: never follows a symlink, never chmods a directory it did not create" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var zb: [std.fs.max_path_bytes]u8 = undefined;
    var st: linux.Stat = undefined;
    // An existing group/world-readable directory (like $HOME or a project dir): refused, unchanged.
    try tmp.dir.makeDir("open");
    _ = linux.chmod(try std.fmt.bufPrintZ(&zb, "{s}/open", .{root}), 0o755);
    try testing.expectError(error.DirectoryInsecure, listen(try std.fmt.bufPrint(&sb, "{s}/open/x.sock", .{root})));
    _ = linux.stat(try std.fmt.bufPrintZ(&zb, "{s}/open", .{root}), &st);
    try testing.expectEqual(@as(u32, 0o755), st.mode & 0o777);
    // A symlink to a private directory: refused (O_NOFOLLOW), nothing created behind it.
    try tmp.dir.makeDir("priv");
    _ = linux.chmod(try std.fmt.bufPrintZ(&zb, "{s}/priv", .{root}), 0o700);
    try tmp.dir.symLink("priv", "link", .{ .is_directory = true });
    try testing.expectError(error.DirectoryInsecure, listen(try std.fmt.bufPrint(&sb, "{s}/link/x.sock", .{root})));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile("priv/x.sock"));
    // The existing private directory itself is fine; the socket is 0600 whatever the umask.
    const old = linux.syscall1(.umask, 0);
    defer _ = linux.syscall1(.umask, old);
    const fd = try listen(try std.fmt.bufPrint(&sb, "{s}/priv/x.sock", .{root}));
    posix.close(fd);
    _ = linux.stat(try std.fmt.bufPrintZ(&zb, "{s}/priv/x.sock", .{root}), &st);
    try testing.expectEqual(@as(u32, 0o600), st.mode & 0o777);
    // A missing directory is created 0700 even with umask 0.
    const fd2 = try listen(try std.fmt.bufPrint(&sb, "{s}/new/x.sock", .{root}));
    posix.close(fd2);
    _ = linux.stat(try std.fmt.bufPrintZ(&zb, "{s}/new", .{root}), &st);
    try testing.expectEqual(@as(u32, 0o700), st.mode & 0o777);
    // A regular file where the socket goes is never deleted.
    try tmp.dir.writeFile(.{ .sub_path = "priv/f.sock", .data = "keep" });
    try testing.expectError(error.NotASocket, listen(try std.fmt.bufPrint(&sb, "{s}/priv/f.sock", .{root})));
    var rb: [8]u8 = undefined;
    try testing.expectEqualStrings("keep", try tmp.dir.readFile("priv/f.sock", &rb));
}

test "G4: connect only talks to a daemon of the same user (SO_PEERCRED)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pbuf);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sock = try std.fmt.bufPrint(&sb, "{s}/run/x.sock", .{root});
    const lfd = try listen(sock);
    defer posix.close(lfd);
    const c = try connect(sock);
    try testing.expectEqual(@as(?u32, linux.getuid()), peerUid(c));
    posix.close(c);
    // A listener running as another uid (simulated by expecting a different one) is refused.
    try testing.expectError(error.NotOurDaemon, connectAs(sock, linux.getuid() +% 1, 0));
}

test "jsonStringLen matches std.json's escaping" {
    const samples = [_][]const u8{ "plain", "a\"b\\c", "\x01\x1f\x7f", "\n\t\r\x08\x0c", "héllo 😀", "\x0b\x0e" };
    for (samples) |s| {
        var buf: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        var js: std.json.Stringify = .{ .writer = &w };
        try js.write(s);
        try testing.expectEqual(w.buffered().len - 2, jsonStringLen(s));
    }
}
