// SPDX-License-Identifier: GPL-3.0-or-later
//! Minimal non-blocking D-Bus client: session bus address parsing, SASL EXTERNAL with unix fd
//! negotiation, message marshalling (little-endian out, both byte orders in), a value `Reader`
//! and `Builder`, and a connection (`Conn`) driven by a single-threaded poll loop. `TestServer`
//! is a fake bus daemon plus fake service on a socketpair, for tests.
//! Reference: the D-Bus specification, "Message Protocol" and "Authentication Protocol".
//!
//! Poll loop usage:
//!   var conn = try Conn.connect(gpa, &try sessionAddress(e.dbus_session_bus_address, e.xdg_runtime_dir), .{});
//!   poll(conn.fd, POLLIN | (if (conn.wantWrite()) POLLOUT else 0))
//!   on POLLIN: try conn.onReadable(); while (try conn.nextMessage()) |m| { ...; m.deinit(); }
//!   on POLLOUT, and after queueing calls or draining messages: try conn.flush();
//! Draining may queue automatic replies (Peer.Ping, UnknownMethod), hence the flush after it.
//! `conn.isReady()` turns true once the Hello reply arrived; calls are accepted from the moment
//! BEGIN is queued (`state == .hello`), so a caller can also simply wait for `isReady()`.
//! Any error returned by `flush`, `onReadable` or `nextMessage` is fatal: the state becomes
//! `.failed` and the connection must be dropped.
//!
//! Fail-soft limits (a bus peer must not be able to end our connection):
//! - An incoming message longer than `Options.max_message` is skipped by its declared length
//!   (which must be within the protocol maximum of 128 MiB, else the connection fails); its
//!   bytes are discarded as they arrive, never buffered, and fds that came with them are closed.
//! - A message with more than `max_fds` fds is dropped and its fds are closed; a single read
//!   with more than `max_fds` fds (up to SCM_MAX_FD) has them closed on arrival.
//! - Automatic replies to incoming method calls are dropped (not queued) while the unsent
//!   output is at or above half of `Options.max_out`, so a call flood cannot fill the output.
//! - `onReadable` reads at most `Options.max_read_per_call` bytes; the rest stays in the
//!   socket (which stays readable) for the next poll round.
//! Dropped messages are counted in `Conn.dropped_messages`, dropped replies in
//! `Conn.dropped_replies`. If a dropped message was a reply to one of our calls, that call
//! never completes (callers needing a bound must time out). Missing fds, fds during the
//! handshake or without negotiation, and more than `max_pending_fds` waiting fds stay fatal:
//! they are framing errors of the bus itself.
//!
//! Fds: `Builder.fd` borrows the caller's fd; `Conn.send` duplicates it (F_DUPFD_CLOEXEC) and
//! closes the duplicate once sent. Received fds (MSG_CMSG_CLOEXEC) belong to their `Message`;
//! `takeFd` transfers one to the caller, `Message.deinit` closes the rest. Senders attach the
//! fds to the first byte of their message and the kernel delivers them with that byte, so a
//! message only gets fds that arrived in the read that delivered its first byte; fds whose
//! bytes were all consumed without a message claiming them are closed.
//! Memory: buffers come from the caller's allocator and are bounded by `Options`.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const native_endian = @import("builtin").cpu.arch.endian();

const kib = 1024;
const mib = 1024 * kib;

/// Hard limits from the specification.
pub const max_message_size: u32 = 128 * mib;
pub const max_array_size: u32 = 64 * mib;
pub const max_signature_len = 255;
/// Longest bus name.
pub const max_name_len = 255;
pub const max_depth = 64;
pub const max_array_depth = 32;
pub const max_struct_depth = 32;
/// Unix fds per message (the bus allows more; portals pass at most one).
pub const max_fds = 16;
/// Received fds not yet claimed by a complete message.
pub const max_pending_fds = 64;
/// SCM_MAX_FD: the most fds one sendmsg carries. The receive control buffer holds that many,
/// so the kernel never truncates the fds of one send.
const max_fds_per_read = 253;
const max_auth_line = 512;
/// Room for the decimal text of a uid.
const uid_text_len = 16;
/// Room for the client's AUTH line: NUL, `AUTH EXTERNAL `, the uid text in hex, line end.
const auth_line_len = 64;
/// Hex digits that encode one byte.
const hex_digits_per_byte = 2;
const recv_chunk = 64 * kib;

/// Words of the SASL handshake (specification, "Authentication Protocol").
const sasl = struct {
    /// The client sends one NUL byte before its first line.
    const initial_nul: u8 = 0;
    const line_end = "\r\n";
    const auth_external = "AUTH EXTERNAL ";
    /// What the client sends first: the NUL byte and the start of its AUTH line.
    const client_start = [_]u8{initial_nul} ++ auth_external;
    const ok = "OK ";
    const rejected_external = "REJECTED EXTERNAL";
    const negotiate_unix_fd = "NEGOTIATE_UNIX_FD";
    const agree_unix_fd = "AGREE_UNIX_FD";
    const err = "ERROR";
    const begin = "BEGIN";
    /// Length of the server GUID (hex digits).
    const guid_len = 32;
    /// The server GUID `TestServer` sends.
    const test_guid = "0123456789abcdef0123456789abcdef";
};

pub const bus_name = "org.freedesktop.DBus";
pub const bus_path = "/org/freedesktop/DBus";
pub const bus_interface = "org.freedesktop.DBus";
pub const peer_interface = "org.freedesktop.DBus.Peer";
pub const error_unknown_method = "org.freedesktop.DBus.Error.UnknownMethod";
/// Methods of the bus that this module calls or `TestServer` answers.
pub const bus_method = struct {
    pub const hello = "Hello";
    pub const add_match = "AddMatch";
    pub const remove_match = "RemoveMatch";
    pub const start_service_by_name = "StartServiceByName";
    pub const get_name_owner = "GetNameOwner";
};
/// The method of `peer_interface` that gets an automatic reply.
pub const peer_ping = "Ping";
/// Text of the error reply to any other incoming method call.
const unknown_method_text = "No such method";
/// StartServiceByName result DBUS_START_REPLY_ALREADY_RUNNING.
pub const start_reply_already_running: u32 = 2;

/// Marshalling and parsing errors.
pub const Error = error{
    OutOfMemory,
    Truncated,
    TooLarge,
    TooDeep,
    InvalidSignature,
    SignatureMismatch,
    EndOfContainer,
    InvalidPadding,
    InvalidBool,
    InvalidString,
    InvalidObjectPath,
    InvalidLength,
    InvalidHeader,
    MissingField,
    InvalidFdIndex,
    TooManyFds,
    Unbalanced,
    Unsupported,
};

/// Connection errors. All of them except `NotReady`, `OutputFull`, `FdsNotSupported` and the
/// marshalling errors of a `send` are fatal.
pub const ConnError = Error || error{
    Disconnected,
    AuthFailed,
    NotReady,
    OutputFull,
    FdsNotSupported,
    ProtocolError,
    Timeout,
    ConnectFailed,
    BadFd,
};

// ---------------------------------------------------------------------------------------------
// Addresses

pub const AddressError = error{ NoUnixAddress, NameTooLong, InvalidAddress };

/// Syntax of a D-Bus server address list (specification, "Server Addresses").
const address_syntax = struct {
    const entry_sep = ';';
    const unix_prefix = "unix:";
    const pair_sep = ',';
    const key_sep = '=';
    const key_path = "path";
    const key_abstract = "abstract";
    /// `%` and two hex digits stand for one byte.
    const escape = '%';
    const escape_len = 3;
    const escape_base = 16;
};
/// The session bus socket inside $XDG_RUNTIME_DIR.
const runtime_bus_socket = "bus";
/// Length of `sockaddr_un.sun_path`.
const sun_path_len = @typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len;

/// A unix socket address. `abstract` sockets have a leading NUL in `path`.
pub const Address = struct {
    path: [sun_path_len]u8 = [_]u8{0} ** sun_path_len,
    /// Bytes used in `path`, including the leading NUL of an abstract name.
    len: usize = 0,
    abstract: bool = false,

    /// The file system path or the abstract name (without the leading NUL).
    pub fn name(self: *const Address) []const u8 {
        return if (self.abstract) self.path[1..self.len] else self.path[0..self.len];
    }

    pub fn sockaddr(self: *const Address) posix.sockaddr.un {
        return .{ .family = posix.AF.UNIX, .path = self.path };
    }

    /// Abstract names are length-delimited (trailing zeros would be part of the name).
    pub fn sockaddrLen(self: *const Address) posix.socklen_t {
        if (self.abstract) return @intCast(@offsetOf(posix.sockaddr.un, "path") + self.len);
        return @sizeOf(posix.sockaddr.un);
    }
};

/// First `unix:path=` or `unix:abstract=` entry of a `;`-separated D-Bus address list.
/// Values may be %-escaped. Other transports and unix entries without either key are skipped.
pub fn parseAddress(s: []const u8) AddressError!Address {
    var entries = std.mem.splitScalar(u8, s, address_syntax.entry_sep);
    while (entries.next()) |entry| {
        if (!std.mem.startsWith(u8, entry, address_syntax.unix_prefix)) continue;
        var kvs = std.mem.splitScalar(u8, entry[address_syntax.unix_prefix.len..], address_syntax.pair_sep);
        while (kvs.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, address_syntax.key_sep) orelse continue;
            const key = kv[0..eq];
            const abstract = std.mem.eql(u8, key, address_syntax.key_abstract);
            if (!abstract and !std.mem.eql(u8, key, address_syntax.key_path)) continue;
            var a = Address{ .abstract = abstract };
            var n: usize = @intFromBool(abstract);
            var i: usize = eq + 1;
            while (i < kv.len) : (n += 1) {
                if (n >= a.path.len - @intFromBool(!abstract)) return error.NameTooLong;
                if (kv[i] == address_syntax.escape) {
                    if (kv.len - i < address_syntax.escape_len) return error.InvalidAddress;
                    a.path[n] = std.fmt.parseInt(u8, kv[i + 1 .. i + address_syntax.escape_len], address_syntax.escape_base) catch return error.InvalidAddress;
                    i += address_syntax.escape_len;
                } else {
                    a.path[n] = kv[i];
                    i += 1;
                }
            }
            if (n == @intFromBool(abstract)) return error.InvalidAddress;
            a.len = n;
            return a;
        }
    }
    return error.NoUnixAddress;
}

/// Session bus address from the values of $DBUS_SESSION_BUS_ADDRESS and $XDG_RUNTIME_DIR
/// (passed in, so it is testable): the variable when set and non-empty, else `<runtime>/bus`.
pub fn sessionAddress(bus_address: ?[]const u8, runtime_dir: ?[]const u8) AddressError!Address {
    if (bus_address) |s| if (s.len > 0) return parseAddress(s);
    const dir = runtime_dir orelse return error.NoUnixAddress;
    if (dir.len == 0) return error.NoUnixAddress;
    var a = Address{};
    const p = std.fmt.bufPrint(a.path[0 .. a.path.len - 1], "{s}/" ++ runtime_bus_socket, .{dir}) catch return error.NameTooLong;
    a.len = p.len;
    return a;
}

// ---------------------------------------------------------------------------------------------
// Signatures

/// Type codes of the D-Bus type system (specification, "Type System").
pub const type_code = struct {
    pub const byte: u8 = 'y';
    pub const boolean: u8 = 'b';
    pub const int16: u8 = 'n';
    pub const uint16: u8 = 'q';
    pub const int32: u8 = 'i';
    pub const uint32: u8 = 'u';
    pub const int64: u8 = 'x';
    pub const uint64: u8 = 't';
    pub const double: u8 = 'd';
    pub const string: u8 = 's';
    pub const object_path: u8 = 'o';
    pub const signature: u8 = 'g';
    pub const unix_fd: u8 = 'h';
    pub const array: u8 = 'a';
    pub const variant: u8 = 'v';
    pub const struct_open: u8 = '(';
    pub const struct_close: u8 = ')';
    pub const dict_open: u8 = '{';
    pub const dict_close: u8 = '}';
};

/// Signatures of one type code, and the compound signatures this module writes or expects.
pub const type_sig = struct {
    pub const byte: []const u8 = &.{type_code.byte};
    pub const boolean: []const u8 = &.{type_code.boolean};
    pub const int16: []const u8 = &.{type_code.int16};
    pub const uint16: []const u8 = &.{type_code.uint16};
    pub const int32: []const u8 = &.{type_code.int32};
    pub const uint32: []const u8 = &.{type_code.uint32};
    pub const int64: []const u8 = &.{type_code.int64};
    pub const uint64: []const u8 = &.{type_code.uint64};
    pub const double: []const u8 = &.{type_code.double};
    pub const string: []const u8 = &.{type_code.string};
    pub const object_path: []const u8 = &.{type_code.object_path};
    pub const signature: []const u8 = &.{type_code.signature};
    pub const variant: []const u8 = &.{type_code.variant};
    pub const struct_open: []const u8 = &.{type_code.struct_open};
    pub const struct_close: []const u8 = &.{type_code.struct_close};
    /// One entry of a vardict.
    pub const vardict_entry = "{sv}";
    /// A vardict: string keys, variant values.
    pub const vardict = "a{sv}";
    /// One header field: its code and its value.
    pub const header_field = "(yv)";
    /// The header fields array.
    pub const header_fields = "a(yv)";
};

/// Structs and dict entries start on an 8-byte boundary.
const struct_align = 8;
/// An array starts with its length in bytes.
const array_len_size = @sizeOf(u32);

fn isBasic(c: u8) bool {
    return switch (c) {
        type_code.byte, type_code.boolean, type_code.int16, type_code.uint16, type_code.int32,
        type_code.uint32, type_code.int64, type_code.uint64, type_code.double, type_code.string,
        type_code.object_path, type_code.signature, type_code.unix_fd => true,
        else => false,
    };
}

/// Alignment of a value whose type starts with `c`.
pub fn alignOf(c: u8) usize {
    return switch (c) {
        type_code.int16, type_code.uint16 => @sizeOf(u16),
        type_code.boolean, type_code.int32, type_code.uint32, type_code.unix_fd => @sizeOf(u32),
        type_code.string, type_code.object_path, type_code.array => array_len_size,
        type_code.int64, type_code.uint64, type_code.double => @sizeOf(u64),
        type_code.struct_open, type_code.dict_open => struct_align,
        else => 1, // y g v
    };
}

/// Index just past the single complete type at `sig[i]`. A dict entry `{..}` is only accepted
/// where `dict_ok` (directly as an array element). `arrays`/`structs` count enclosing containers.
fn parseType(sig: []const u8, i: usize, arrays: u32, structs: u32, dict_ok: bool) Error!usize {
    if (i >= sig.len) return error.InvalidSignature;
    switch (sig[i]) {
        type_code.byte, type_code.boolean, type_code.int16, type_code.uint16, type_code.int32,
        type_code.uint32, type_code.int64, type_code.uint64, type_code.double, type_code.string,
        type_code.object_path, type_code.signature, type_code.unix_fd, type_code.variant => return i + 1,
        type_code.array => {
            if (arrays + 1 > max_array_depth) return error.TooDeep;
            return parseType(sig, i + 1, arrays + 1, structs, true);
        },
        type_code.dict_open => {
            if (!dict_ok) return error.InvalidSignature;
            if (structs + 1 > max_struct_depth) return error.TooDeep;
            const key = i + 1;
            if (key >= sig.len or !isBasic(sig[key])) return error.InvalidSignature;
            const j = try parseType(sig, key + 1, arrays, structs + 1, false);
            if (j >= sig.len or sig[j] != type_code.dict_close) return error.InvalidSignature;
            return j + 1;
        },
        type_code.struct_open => {
            if (structs + 1 > max_struct_depth) return error.TooDeep;
            var j = i + 1;
            if (j < sig.len and sig[j] == type_code.struct_close) return error.InvalidSignature; // empty struct
            while (true) {
                if (j >= sig.len) return error.InvalidSignature;
                if (sig[j] == type_code.struct_close) return j + 1;
                j = try parseType(sig, j, arrays, structs + 1, false);
            }
        },
        else => return error.InvalidSignature,
    }
}

/// End of the complete type at `sig[i]` of an already validated signature (or element signature).
fn typeEnd(sig: []const u8, i: usize) Error!usize {
    return parseType(sig, i, 0, 0, true);
}

/// A message or body signature: zero or more complete types, at most 255 bytes.
pub fn validateSignature(sig: []const u8) Error!void {
    if (sig.len > max_signature_len) return error.InvalidSignature;
    var i: usize = 0;
    while (i < sig.len) i = try parseType(sig, i, 0, 0, false);
}

/// Exactly one complete type (a variant's signature). Dict entries only when `dict_ok`.
fn validateSingle(sig: []const u8, dict_ok: bool) Error!void {
    if (sig.len == 0 or sig.len > max_signature_len) return error.InvalidSignature;
    if (try parseType(sig, 0, 0, 0, dict_ok) != sig.len) return error.InvalidSignature;
}

/// Object paths are `/`-separated elements of `[A-Za-z0-9_]` (specification, "Valid Object Paths").
const object_path_sep = '/';
const object_path_extra_char = '_';

pub fn validObjectPath(p: []const u8) bool {
    if (p.len == 0 or p[0] != object_path_sep) return false;
    if (p.len == 1) return true;
    if (p[p.len - 1] == object_path_sep) return false;
    var prev: u8 = object_path_sep;
    for (p[1..]) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == object_path_extra_char or c == object_path_sep;
        if (!ok or (c == object_path_sep and prev == object_path_sep)) return false;
        prev = c;
    }
    return true;
}

fn validString(s: []const u8) bool {
    return std.mem.indexOfScalar(u8, s, 0) == null and std.unicode.utf8ValidateSlice(s);
}

// ---------------------------------------------------------------------------------------------
// Reader

/// Walks marshalled values. Alignment is relative to `data[0]` (the message start or the body
/// start, which is 8-aligned in a message). Every read checks the signature and the bounds; after
/// an error the Reader is in an unspecified (but memory-safe) state and should be discarded.
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,
    /// Readable limit: `data.len` at the top level, the array end inside an array.
    end: usize,
    /// Signature of this level: the body signature, an array's element type, a struct's members
    /// or a variant's single type.
    sig: []const u8,
    sig_pos: usize = 0,
    endian: Endian = .little,
    kind: Kind = .top,
    depth: u8 = 0,
    arrays: u8 = 0,
    structs: u8 = 0,
    /// Number of fds attached to the message, for validating `h` indexes.
    n_fds: u32 = 0,

    pub const Kind = enum { top, array, structure, variant };

    /// Reader over `data` with the given top-level signature.
    pub fn init(data: []const u8, sig: []const u8, endian: Endian, n_fds: u32) Error!Reader {
        try validateSignature(sig);
        return .{ .data = data, .end = data.len, .sig = sig, .endian = endian, .n_fds = n_fds };
    }

    /// The signature of this level; for a variant reader, the variant's contained type.
    pub fn signature(self: *const Reader) []const u8 {
        return self.sig;
    }

    pub fn atEnd(self: *const Reader) bool {
        return switch (self.kind) {
            .array => self.pos >= self.end,
            else => self.sig_pos >= self.sig.len,
        };
    }

    /// Type code of the next value, null at the end of this level.
    pub fn peekType(self: *const Reader) ?u8 {
        if (self.atEnd()) return null;
        if (self.kind == .array and self.sig_pos >= self.sig.len) return self.sig[0];
        return self.sig[self.sig_pos];
    }

    /// Complete type of the next value.
    pub fn peekSig(self: *const Reader) Error![]const u8 {
        if (self.atEnd()) return error.EndOfContainer;
        const start = if (self.kind == .array and self.sig_pos >= self.sig.len) 0 else self.sig_pos;
        return self.sig[start..try typeEnd(self.sig, start)];
    }

    /// Consume the next complete type, which must start with `code`.
    fn takeSig(self: *Reader, code: u8) Error![]const u8 {
        const t = try self.peekSig();
        if (t[0] != code) return error.SignatureMismatch;
        if (self.kind == .array and self.sig_pos >= self.sig.len) self.sig_pos = 0;
        self.sig_pos += t.len;
        return t;
    }

    fn alignTo(self: *Reader, a: usize) Error!void {
        const p = std.mem.alignForward(usize, self.pos, a);
        if (p > self.end) return error.Truncated;
        for (self.data[self.pos..p]) |b| if (b != 0) return error.InvalidPadding;
        self.pos = p;
    }

    fn bytes(self: *Reader, n: usize) Error![]const u8 {
        if (n > self.end - self.pos) return error.Truncated;
        defer self.pos += n;
        return self.data[self.pos..][0..n];
    }

    fn rawInt(self: *Reader, comptime T: type) Error!T {
        try self.alignTo(@sizeOf(T));
        const b = try self.bytes(@sizeOf(T));
        return std.mem.readInt(T, b[0..@sizeOf(T)], self.endian);
    }

    fn basic(self: *Reader, code: u8, comptime T: type) Error!T {
        _ = try self.takeSig(code);
        return self.rawInt(T);
    }

    pub fn readByte(self: *Reader) Error!u8 {
        _ = try self.takeSig(type_code.byte);
        return (try self.bytes(1))[0];
    }
    pub fn readBool(self: *Reader) Error!bool {
        return switch (try self.basic(type_code.boolean, u32)) {
            0 => false,
            1 => true,
            else => error.InvalidBool,
        };
    }
    pub fn readI16(self: *Reader) Error!i16 {
        return self.basic(type_code.int16, i16);
    }
    pub fn readU16(self: *Reader) Error!u16 {
        return self.basic(type_code.uint16, u16);
    }
    pub fn readI32(self: *Reader) Error!i32 {
        return self.basic(type_code.int32, i32);
    }
    pub fn readU32(self: *Reader) Error!u32 {
        return self.basic(type_code.uint32, u32);
    }
    pub fn readI64(self: *Reader) Error!i64 {
        return self.basic(type_code.int64, i64);
    }
    pub fn readU64(self: *Reader) Error!u64 {
        return self.basic(type_code.uint64, u64);
    }
    pub fn readDouble(self: *Reader) Error!f64 {
        return @bitCast(try self.basic(type_code.double, u64));
    }
    /// Index into the message's fd list (`Message.takeFd`).
    pub fn readFdIndex(self: *Reader) Error!u32 {
        const i = try self.basic(type_code.unix_fd, u32);
        if (i >= self.n_fds) return error.InvalidFdIndex;
        return i;
    }

    fn rawString(self: *Reader) Error![]const u8 {
        const n = try self.rawInt(u32);
        // Not `n + 1`: that overflows a 32-bit usize for n = 0xffffffff.
        if (n >= self.end - self.pos) return error.Truncated;
        const b = try self.bytes(@as(usize, n) + 1);
        if (b[n] != 0 or !validString(b[0..n])) return error.InvalidString;
        return b[0..n];
    }

    fn rawSignature(self: *Reader) Error![]const u8 {
        const n = (try self.bytes(1))[0];
        const b = try self.bytes(@as(usize, n) + 1);
        if (b[n] != 0) return error.InvalidString;
        try validateSignature(b[0..n]);
        return b[0..n];
    }

    pub fn readString(self: *Reader) Error![]const u8 {
        _ = try self.takeSig(type_code.string);
        return self.rawString();
    }
    pub fn readObjectPath(self: *Reader) Error![]const u8 {
        _ = try self.takeSig(type_code.object_path);
        const p = try self.rawString();
        if (!validObjectPath(p)) return error.InvalidObjectPath;
        return p;
    }
    pub fn readSignature(self: *Reader) Error![]const u8 {
        _ = try self.takeSig(type_code.signature);
        return self.rawSignature();
    }
    /// A string, object path or signature.
    pub fn readStr(self: *Reader) Error![]const u8 {
        return switch (self.peekType() orelse return error.EndOfContainer) {
            type_code.object_path => self.readObjectPath(),
            type_code.signature => self.readSignature(),
            else => self.readString(),
        };
    }

    fn child(self: *const Reader, kind: Kind, sig: []const u8) Error!Reader {
        var c = self.*;
        c.kind = kind;
        c.sig = sig;
        c.sig_pos = 0;
        c.depth += 1;
        switch (kind) {
            .array => c.arrays += 1,
            .structure => c.structs += 1,
            else => {},
        }
        if (c.depth > max_depth or c.arrays > max_array_depth or c.structs > max_struct_depth) return error.TooDeep;
        return c;
    }

    /// Reader over the elements of the array at the position; the parent moves past the array.
    /// Iterate with `while (!sub.atEnd())`.
    pub fn enterArray(self: *Reader) Error!Reader {
        const t = try self.takeSig(type_code.array);
        const elem = t[1..];
        const n = try self.rawInt(u32);
        if (n > max_array_size) return error.TooLarge;
        try self.alignTo(alignOf(elem[0])); // present even when the array is empty
        if (n > self.end - self.pos) return error.Truncated;
        var sub = try self.child(.array, elem);
        sub.end = self.pos + n;
        self.pos = sub.end;
        return sub;
    }

    fn enterGroup(self: *Reader, open: u8) Error!Reader {
        const t = try self.takeSig(open);
        try self.alignTo(struct_align);
        const sub = try self.child(.structure, t[1 .. t.len - 1]);
        var probe = sub;
        while (!probe.atEnd()) try probe.skip();
        self.pos = probe.pos;
        return sub;
    }

    /// Reader over the members of the struct at the position (validated in full).
    pub fn enterStruct(self: *Reader) Error!Reader {
        return self.enterGroup(type_code.struct_open);
    }

    /// Reader over the key and value of the dict entry at the position.
    pub fn enterDictEntry(self: *Reader) Error!Reader {
        return self.enterGroup(type_code.dict_open);
    }

    /// Reader over the variant's value; `signature()` of the result is the contained type.
    pub fn enterVariant(self: *Reader) Error!Reader {
        _ = try self.takeSig(type_code.variant);
        const sig = try self.rawSignature();
        try validateSingle(sig, false);
        const sub = try self.child(.variant, sig);
        var probe = sub;
        try probe.skip();
        self.pos = probe.pos;
        return sub;
    }

    /// Skip (and validate) one complete value.
    pub fn skip(self: *Reader) Error!void {
        switch (self.peekType() orelse return error.EndOfContainer) {
            type_code.byte => _ = try self.readByte(),
            type_code.boolean => _ = try self.readBool(),
            type_code.int16, type_code.uint16 => _ = try self.basic(self.peekType().?, u16),
            type_code.int32, type_code.uint32 => _ = try self.basic(self.peekType().?, u32),
            type_code.int64, type_code.uint64, type_code.double => _ = try self.basic(self.peekType().?, u64),
            type_code.unix_fd => _ = try self.readFdIndex(),
            type_code.string => _ = try self.readString(),
            type_code.object_path => _ = try self.readObjectPath(),
            type_code.signature => _ = try self.readSignature(),
            type_code.array => {
                var sub = try self.enterArray();
                if (std.mem.eql(u8, sub.sig, type_sig.byte)) return; // bytes need no per-element check
                while (!sub.atEnd()) try sub.skip();
            },
            type_code.struct_open => _ = try self.enterStruct(),
            type_code.dict_open => _ = try self.enterDictEntry(),
            type_code.variant => _ = try self.enterVariant(),
            else => return error.InvalidSignature,
        }
    }

    /// Decode a value of a Zig type: u8 (y), bool (b), i16 (n), u16 (q), i32 (i), u32 (u),
    /// i64 (x), u64 (t), f64 (d), []const u8 (s, o or g), or a struct of those (a D-Bus struct,
    /// fields in order; e.g. `struct { w: u32, h: u32, x: i32, y: i32 }` for `(uuii)`).
    pub fn read(self: *Reader, comptime T: type) Error!T {
        switch (T) {
            u8 => return self.readByte(),
            bool => return self.readBool(),
            i16 => return self.readI16(),
            u16 => return self.readU16(),
            i32 => return self.readI32(),
            u32 => return self.readU32(),
            i64 => return self.readI64(),
            u64 => return self.readU64(),
            f64 => return self.readDouble(),
            []const u8 => return self.readStr(),
            else => {},
        }
        const info = @typeInfo(T).@"struct";
        var sub = try self.enterStruct();
        var out: T = undefined;
        inline for (info.fields) |f| @field(out, f.name) = try sub.read(f.type);
        if (!sub.atEnd()) return error.SignatureMismatch;
        return out;
    }

    /// Iterator over the `a{sv}` at the position (the parent moves past it).
    pub fn enterVardict(self: *Reader) Error!Vardict {
        const t = try self.peekSig();
        if (!std.mem.eql(u8, t, type_sig.vardict)) return error.SignatureMismatch;
        const arr = try self.enterArray();
        return .{ .start = arr, .cur = arr };
    }
};

/// One `a{sv}` entry: the key and a reader positioned in the variant.
pub const Entry = struct { key: []const u8, value: Reader };

/// Iterator over an `a{sv}` (from `Reader.enterVardict`).
pub const Vardict = struct {
    start: Reader,
    cur: Reader,

    pub fn next(self: *Vardict) Error!?Entry {
        if (self.cur.atEnd()) return null;
        var e = try self.cur.enterDictEntry();
        const key = try e.readString();
        return .{ .key = key, .value = try e.enterVariant() };
    }

    pub fn reset(self: *Vardict) void {
        self.cur = self.start;
    }

    /// Reader in the variant of `key` (first match), or null. Does not move the iterator.
    pub fn find(self: *const Vardict, key: []const u8) Error!?Reader {
        var it = Vardict{ .start = self.start, .cur = self.start };
        while (try it.next()) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
        return null;
    }

    /// The value of `key` decoded as `T` (see `Reader.read`); null when absent,
    /// `SignatureMismatch` when it has another type.
    pub fn get(self: *const Vardict, key: []const u8, comptime T: type) Error!?T {
        var v = (try self.find(key)) orelse return null;
        const value = try v.read(T);
        if (!v.atEnd()) return error.SignatureMismatch;
        return value;
    }
};

// ---------------------------------------------------------------------------------------------
// Builder

/// Writes a message body (little-endian) and its signature. Top-level values append to the
/// signature; values inside an array, variant or dict entry are checked against the declared
/// type. Fds written with `fd` are borrowed (never closed by the Builder or `Conn`; `Conn.send`
/// duplicates them). After an error the Builder content is unspecified; `reset` or `deinit` it.
pub const Builder = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    sig: std.ArrayList(u8) = .empty,
    fds: std.ArrayList(posix.fd_t) = .empty,
    frames: [max_depth]Frame = undefined,
    n_frames: usize = 0,
    expect_store: std.ArrayList(u8) = .empty,

    const Kind = enum { array, structure, dict_entry, variant };
    const Frame = struct {
        kind: Kind,
        /// false: a struct at the top level, whose members append to the signature.
        check: bool,
        exp_start: usize = 0,
        exp_len: usize = 0,
        cursor: usize = 0,
        len_pos: usize = 0,
        data_start: usize = 0,
        sig_start: usize = 0,
    };

    pub fn init(gpa: Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Builder) void {
        self.buf.deinit(self.gpa);
        self.sig.deinit(self.gpa);
        self.fds.deinit(self.gpa);
        self.expect_store.deinit(self.gpa);
    }

    pub fn reset(self: *Builder) void {
        self.buf.clearRetainingCapacity();
        self.sig.clearRetainingCapacity();
        self.fds.clearRetainingCapacity();
        self.expect_store.clearRetainingCapacity();
        self.n_frames = 0;
    }

    pub fn body(self: *const Builder) []const u8 {
        return self.buf.items;
    }

    pub fn signature(self: *const Builder) []const u8 {
        return self.sig.items;
    }

    /// Reader over what was written (for tests and round-trips).
    pub fn reader(self: *const Builder) Error!Reader {
        return Reader.init(self.buf.items, self.sig.items, .little, @intCast(self.fds.items.len));
    }

    fn top(self: *Builder) ?*Frame {
        return if (self.n_frames == 0) null else &self.frames[self.n_frames - 1];
    }

    fn expected(self: *const Builder, f: *const Frame) []const u8 {
        return self.expect_store.items[f.exp_start..][0..f.exp_len];
    }

    fn appendMode(self: *Builder) bool {
        const f = self.top() orelse return true;
        return !f.check;
    }

    /// Account for the complete type `t` in the signature.
    fn consume(self: *Builder, t: []const u8) Error!void {
        if (self.appendMode()) {
            if (self.sig.items.len + t.len > max_signature_len) return error.InvalidSignature;
            try self.sig.appendSlice(self.gpa, t);
            return;
        }
        const f = self.top().?;
        const exp = self.expected(f);
        if (f.kind == .array and f.cursor == exp.len) f.cursor = 0;
        if (exp.len - f.cursor < t.len or !std.mem.eql(u8, exp[f.cursor..][0..t.len], t)) return error.SignatureMismatch;
        f.cursor += t.len;
    }

    fn push(self: *Builder, frame: Frame, exp: []const u8) Error!void {
        if (self.n_frames >= max_depth) return error.TooDeep;
        var arrays: usize = @intFromBool(frame.kind == .array);
        var structs: usize = @intFromBool(frame.kind == .structure or frame.kind == .dict_entry);
        for (self.frames[0..self.n_frames]) |f| switch (f.kind) {
            .array => arrays += 1,
            .structure, .dict_entry => structs += 1,
            .variant => {},
        };
        if (arrays > max_array_depth or structs > max_struct_depth) return error.TooDeep;
        // `exp` may point into expect_store, which may move while growing.
        var tmp: [max_signature_len]u8 = undefined;
        @memcpy(tmp[0..exp.len], exp);
        var f = frame;
        f.exp_start = self.expect_store.items.len;
        f.exp_len = exp.len;
        try self.expect_store.appendSlice(self.gpa, tmp[0..exp.len]);
        self.frames[self.n_frames] = f;
        self.n_frames += 1;
    }

    fn pop(self: *Builder) void {
        const f = self.frames[self.n_frames - 1];
        self.expect_store.shrinkRetainingCapacity(f.exp_start);
        self.n_frames -= 1;
    }

    fn topKind(self: *Builder, kind: Kind) Error!*Frame {
        const f = self.top() orelse return error.Unbalanced;
        if (f.kind != kind) return error.Unbalanced;
        return f;
    }

    fn pad(self: *Builder, a: usize) Error!void {
        const n = std.mem.alignForward(usize, self.buf.items.len, a) - self.buf.items.len;
        try self.buf.appendNTimes(self.gpa, 0, n);
    }

    fn rawInt(self: *Builder, comptime T: type, v: T) Error!void {
        try self.pad(@sizeOf(T));
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        try self.buf.appendSlice(self.gpa, &b);
    }

    fn basic(self: *Builder, code: u8, comptime T: type, v: T) Error!void {
        try self.consume(&.{code});
        try self.rawInt(T, v);
    }

    pub fn byte(self: *Builder, v: u8) Error!void {
        try self.consume(type_sig.byte);
        try self.buf.append(self.gpa, v);
    }
    pub fn boolean(self: *Builder, v: bool) Error!void {
        return self.basic(type_code.boolean, u32, @intFromBool(v));
    }
    pub fn int16(self: *Builder, v: i16) Error!void {
        return self.basic(type_code.int16, i16, v);
    }
    pub fn uint16(self: *Builder, v: u16) Error!void {
        return self.basic(type_code.uint16, u16, v);
    }
    pub fn int32(self: *Builder, v: i32) Error!void {
        return self.basic(type_code.int32, i32, v);
    }
    pub fn uint32(self: *Builder, v: u32) Error!void {
        return self.basic(type_code.uint32, u32, v);
    }
    pub fn int64(self: *Builder, v: i64) Error!void {
        return self.basic(type_code.int64, i64, v);
    }
    pub fn uint64(self: *Builder, v: u64) Error!void {
        return self.basic(type_code.uint64, u64, v);
    }
    pub fn double(self: *Builder, v: f64) Error!void {
        return self.basic(type_code.double, u64, @bitCast(v));
    }

    fn rawString(self: *Builder, s: []const u8) Error!void {
        if (s.len > max_array_size) return error.TooLarge;
        try self.rawInt(u32, @intCast(s.len));
        try self.buf.appendSlice(self.gpa, s);
        try self.buf.append(self.gpa, 0);
    }

    pub fn string(self: *Builder, s: []const u8) Error!void {
        if (!validString(s)) return error.InvalidString;
        try self.consume(type_sig.string);
        try self.rawString(s);
    }
    pub fn objectPath(self: *Builder, p: []const u8) Error!void {
        if (!validObjectPath(p)) return error.InvalidObjectPath;
        try self.consume(type_sig.object_path);
        try self.rawString(p);
    }
    pub fn signatureValue(self: *Builder, g: []const u8) Error!void {
        try validateSignature(g);
        try self.consume(type_sig.signature);
        try self.rawSig(g);
    }
    fn rawSig(self: *Builder, g: []const u8) Error!void {
        try self.buf.append(self.gpa, @intCast(g.len));
        try self.buf.appendSlice(self.gpa, g);
        try self.buf.append(self.gpa, 0);
    }
    /// Unix fd (`h`): the value is the index in this body's fd list. `fd` is borrowed.
    pub fn fd(self: *Builder, f: posix.fd_t) Error!void {
        if (self.fds.items.len >= max_fds) return error.TooManyFds;
        try self.basic(type_code.unix_fd, u32, @intCast(self.fds.items.len));
        try self.fds.append(self.gpa, f);
    }

    /// Start an array of `elem` (one complete type, e.g. "u", "{sv}", "(uuii)", "a{sv}").
    pub fn beginArray(self: *Builder, elem: []const u8) Error!void {
        if (elem.len >= max_signature_len) return error.InvalidSignature;
        try validateSingle(elem, true);
        var t: [max_signature_len]u8 = undefined;
        t[0] = type_code.array;
        @memcpy(t[1..][0..elem.len], elem);
        try self.consume(t[0 .. elem.len + 1]);
        try self.pad(array_len_size);
        const len_pos = self.buf.items.len;
        try self.buf.appendNTimes(self.gpa, 0, array_len_size);
        try self.pad(alignOf(elem[0])); // even for an empty array
        try self.push(.{ .kind = .array, .check = true, .len_pos = len_pos, .data_start = self.buf.items.len }, elem);
    }

    pub fn endArray(self: *Builder) Error!void {
        const f = try self.topKind(.array);
        if (f.cursor != 0 and f.cursor != f.exp_len) return error.Unbalanced;
        const n = self.buf.items.len - f.data_start; // excludes the padding after the length
        if (n > max_array_size) return error.TooLarge;
        std.mem.writeInt(u32, self.buf.items[f.len_pos..][0..array_len_size], @intCast(n), .little);
        self.pop();
    }

    fn beginGroup(self: *Builder, kind: Kind, open: u8) Error!void {
        if (self.appendMode()) {
            if (kind == .dict_entry) return error.SignatureMismatch; // only as an array element
            try self.consume(type_sig.struct_open);
            try self.pad(struct_align);
            try self.push(.{ .kind = kind, .check = false, .sig_start = self.sig.items.len }, "");
            return;
        }
        const f = self.top().?;
        const exp = self.expected(f);
        if (f.kind == .array and f.cursor == exp.len) f.cursor = 0;
        if (f.cursor >= exp.len or exp[f.cursor] != open) return error.SignatureMismatch;
        const end = try typeEnd(exp, f.cursor);
        const inner = exp[f.cursor + 1 .. end - 1];
        f.cursor = end;
        try self.pad(struct_align);
        try self.push(.{ .kind = kind, .check = true }, inner);
    }

    fn endGroup(self: *Builder, kind: Kind) Error!void {
        const f = try self.topKind(kind);
        if (f.check) {
            if (f.cursor != f.exp_len) return error.Unbalanced;
        } else {
            if (self.sig.items.len == f.sig_start) return error.InvalidSignature; // empty struct
            self.pop();
            return self.consume(type_sig.struct_close);
        }
        self.pop();
    }

    pub fn beginStruct(self: *Builder) Error!void {
        return self.beginGroup(.structure, type_code.struct_open);
    }
    pub fn endStruct(self: *Builder) Error!void {
        return self.endGroup(.structure);
    }
    /// Only inside an array of dict entries.
    pub fn beginDictEntry(self: *Builder) Error!void {
        return self.beginGroup(.dict_entry, type_code.dict_open);
    }
    pub fn endDictEntry(self: *Builder) Error!void {
        return self.endGroup(.dict_entry);
    }

    /// Start a variant holding one value of type `inner`.
    pub fn beginVariant(self: *Builder, inner: []const u8) Error!void {
        try validateSingle(inner, false);
        try self.consume(type_sig.variant);
        try self.rawSig(inner);
        try self.push(.{ .kind = .variant, .check = true }, inner);
    }
    pub fn endVariant(self: *Builder) Error!void {
        const f = try self.topKind(.variant);
        if (f.cursor != f.exp_len) return error.Unbalanced;
        self.pop();
    }

    /// D-Bus signature of a Zig type accepted by `put` / `Reader.read`.
    pub fn sigOf(comptime T: type) []const u8 {
        return comptime switch (T) {
            u8 => type_sig.byte,
            bool => type_sig.boolean,
            i16 => type_sig.int16,
            u16 => type_sig.uint16,
            i32 => type_sig.int32,
            u32 => type_sig.uint32,
            i64 => type_sig.int64,
            u64 => type_sig.uint64,
            f64 => type_sig.double,
            []const u8, []u8 => type_sig.string,
            else => switch (@typeInfo(T)) {
                .pointer => |p| if (@typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8) type_sig.string else @compileError("unsupported type " ++ @typeName(T)),
                .@"struct" => |s| blk: {
                    var r: []const u8 = type_sig.struct_open;
                    for (s.fields) |f| r = r ++ sigOf(f.type);
                    break :blk r ++ type_sig.struct_close;
                },
                else => @compileError("unsupported type " ++ @typeName(T)),
            },
        };
    }

    /// Write a value of a Zig type (see `sigOf`; strings as `s`, structs as D-Bus structs).
    pub fn put(self: *Builder, value: anytype) Error!void {
        const T = @TypeOf(value);
        switch (T) {
            u8 => return self.byte(value),
            bool => return self.boolean(value),
            i16 => return self.int16(value),
            u16 => return self.uint16(value),
            i32 => return self.int32(value),
            u32 => return self.uint32(value),
            i64 => return self.int64(value),
            u64 => return self.uint64(value),
            f64 => return self.double(value),
            []const u8, []u8 => return self.string(value),
            else => {},
        }
        switch (@typeInfo(T)) {
            .pointer => return self.string(value),
            .@"struct" => |s| {
                try self.beginStruct();
                inline for (s.fields) |f| try self.put(@field(value, f.name));
                return self.endStruct();
            },
            else => @compileError("unsupported type " ++ @typeName(T)),
        }
    }

    /// `a{sv}` helpers: beginVardict, then entry/entryObjectPath/beginEntry..endEntry, endVardict.
    pub fn beginVardict(self: *Builder) Error!void {
        return self.beginArray(type_sig.vardict_entry);
    }
    pub fn endVardict(self: *Builder) Error!void {
        return self.endArray();
    }
    /// Open an entry whose variant holds `variant_sig`; write the value, then `endEntry`.
    pub fn beginEntry(self: *Builder, key: []const u8, variant_sig: []const u8) Error!void {
        try self.beginDictEntry();
        try self.string(key);
        try self.beginVariant(variant_sig);
    }
    pub fn endEntry(self: *Builder) Error!void {
        try self.endVariant();
        try self.endDictEntry();
    }
    pub fn entry(self: *Builder, key: []const u8, value: anytype) Error!void {
        try self.beginEntry(key, comptime sigOf(@TypeOf(value)));
        try self.put(value);
        try self.endEntry();
    }
    pub fn entryObjectPath(self: *Builder, key: []const u8, path: []const u8) Error!void {
        try self.beginEntry(key, type_sig.object_path);
        try self.objectPath(path);
        try self.endEntry();
    }

    /// Copy one complete value from `r` (any byte order), e.g. to keep an opaque variant like
    /// `restore_data` and send it back later. Fds (`h`) are not supported.
    pub fn appendFrom(self: *Builder, r: *Reader) Error!void {
        switch (r.peekType() orelse return error.EndOfContainer) {
            type_code.byte => try self.byte(try r.readByte()),
            type_code.boolean => try self.boolean(try r.readBool()),
            type_code.int16 => try self.int16(try r.readI16()),
            type_code.uint16 => try self.uint16(try r.readU16()),
            type_code.int32 => try self.int32(try r.readI32()),
            type_code.uint32 => try self.uint32(try r.readU32()),
            type_code.int64 => try self.int64(try r.readI64()),
            type_code.uint64 => try self.uint64(try r.readU64()),
            type_code.double => try self.double(try r.readDouble()),
            type_code.string => try self.string(try r.readString()),
            type_code.object_path => try self.objectPath(try r.readObjectPath()),
            type_code.signature => try self.signatureValue(try r.readSignature()),
            type_code.unix_fd => return error.Unsupported,
            type_code.array => {
                const t = try r.peekSig();
                var sub = try r.enterArray();
                try self.beginArray(t[1..]);
                while (!sub.atEnd()) try self.appendFrom(&sub);
                try self.endArray();
            },
            type_code.struct_open, type_code.dict_open => |c| {
                var sub = try r.enterGroup(c);
                try self.beginGroup(if (c == type_code.struct_open) .structure else .dict_entry, c);
                while (!sub.atEnd()) try self.appendFrom(&sub);
                try self.endGroup(if (c == type_code.struct_open) .structure else .dict_entry);
            },
            type_code.variant => {
                var sub = try r.enterVariant();
                try self.beginVariant(sub.sig);
                try self.appendFrom(&sub);
                try self.endVariant();
            },
            else => return error.InvalidSignature,
        }
    }
};

// ---------------------------------------------------------------------------------------------
// Messages

pub const MessageType = enum(u8) {
    method_call = 1,
    method_return = 2,
    @"error" = 3,
    signal = 4,
    _,
};

pub const flag_no_reply_expected: u8 = 0x1;
pub const flag_no_auto_start: u8 = 0x2;
pub const flag_allow_interactive_authorization: u8 = 0x4;

/// Byte offsets in the fixed part of the message header (specification, "Message Format").
const fixed_header = struct {
    const endianness = 0;
    const message_type = 1;
    const flags = 2;
    const version = 3;
    const body_len = 4;
    const serial = 8;
    /// Length of the header fields array, which follows the fixed part.
    const fields_len = 12;
    /// Length of the fixed part.
    const len = 16;
};

/// Endianness marks of the fixed header.
const endian_little: u8 = 'l';
const endian_big: u8 = 'B';
/// The major protocol version this codec speaks.
const protocol_version: u8 = 1;
/// The message type no message may have.
const message_type_invalid: u8 = 0;
/// The header ends with padding to this boundary; the body starts there.
const body_align = 8;

/// A u32 of the fixed header at offset `off`.
fn fixedU32(head: []const u8, off: usize, endian: Endian) u32 {
    return std.mem.readInt(u32, head[off..][0..@sizeOf(u32)], endian);
}

const FieldCode = enum(u8) {
    /// Not a field; never valid.
    invalid = 0,
    path = 1,
    interface = 2,
    member = 3,
    error_name = 4,
    reply_serial = 5,
    destination = 6,
    sender = 7,
    signature = 8,
    unix_fds = 9,
};

/// Header of a message to send. The serial is assigned by `Conn.send`.
pub const Header = struct {
    type: MessageType,
    flags: u8 = 0,
    serial: u32 = 0,
    path: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    member: ?[]const u8 = null,
    error_name: ?[]const u8 = null,
    reply_serial: ?u32 = null,
    destination: ?[]const u8 = null,
    sender: ?[]const u8 = null,
};

fn headerField(hb: *Builder, code: FieldCode, sig: []const u8, value: []const u8) Error!void {
    try hb.beginStruct();
    try hb.byte(@intFromEnum(code));
    try hb.beginVariant(sig);
    switch (sig[0]) {
        type_code.object_path => try hb.objectPath(value),
        type_code.signature => try hb.signatureValue(value),
        else => try hb.string(value),
    }
    try hb.endVariant();
    try hb.endStruct();
}

fn headerU32(hb: *Builder, code: FieldCode, value: u32) Error!void {
    try hb.beginStruct();
    try hb.byte(@intFromEnum(code));
    try hb.beginVariant(type_sig.uint32);
    try hb.uint32(value);
    try hb.endVariant();
    try hb.endStruct();
}

/// Append the little-endian encoding of a message to `out`. Fields are written in code order.
pub fn encodeMessage(gpa: Allocator, out: *std.ArrayList(u8), h: Header, body: ?*const Builder) Error!void {
    const sig: []const u8 = if (body) |b| b.sig.items else "";
    const data: []const u8 = if (body) |b| b.buf.items else "";
    const n_fds: usize = if (body) |b| b.fds.items.len else 0;
    if (body) |b| if (b.n_frames != 0) return error.Unbalanced;
    try validateSignature(sig);
    if (h.serial == 0) return error.InvalidHeader;
    const ok = switch (h.type) {
        .method_call => h.path != null and h.member != null,
        .method_return => h.reply_serial != null,
        .@"error" => h.error_name != null and h.reply_serial != null,
        .signal => h.path != null and h.interface != null and h.member != null,
        _ => return error.InvalidHeader,
    };
    if (!ok) return error.MissingField;
    if (data.len > max_message_size) return error.TooLarge;

    var hb = Builder.init(gpa);
    defer hb.deinit();
    try hb.byte(endian_little);
    try hb.byte(@intFromEnum(h.type));
    try hb.byte(h.flags);
    try hb.byte(protocol_version);
    try hb.uint32(@intCast(data.len));
    try hb.uint32(h.serial);
    try hb.beginArray(type_sig.header_field);
    if (h.path) |v| try headerField(&hb, .path, type_sig.object_path, v);
    if (h.interface) |v| try headerField(&hb, .interface, type_sig.string, v);
    if (h.member) |v| try headerField(&hb, .member, type_sig.string, v);
    if (h.error_name) |v| try headerField(&hb, .error_name, type_sig.string, v);
    if (h.reply_serial) |v| try headerU32(&hb, .reply_serial, v);
    if (h.destination) |v| try headerField(&hb, .destination, type_sig.string, v);
    if (h.sender) |v| try headerField(&hb, .sender, type_sig.string, v);
    if (sig.len > 0) try headerField(&hb, .signature, type_sig.signature, sig);
    if (n_fds > 0) try headerU32(&hb, .unix_fds, @intCast(n_fds));
    try hb.endArray();

    const head_len = std.mem.alignForward(usize, hb.buf.items.len, body_align);
    if (head_len + data.len > max_message_size) return error.TooLarge;
    try out.ensureUnusedCapacity(gpa, head_len + data.len);
    out.appendSliceAssumeCapacity(hb.buf.items);
    out.appendNTimesAssumeCapacity(0, head_len - hb.buf.items.len);
    out.appendSliceAssumeCapacity(data);
}

/// Total length of the message starting with `head` (needs 16 bytes; null when fewer), checked
/// against `limit` and the protocol maximum.
pub fn messageLength(head: []const u8, limit: u32) Error!?usize {
    if (head.len < fixed_header.len) return null;
    const endian: Endian = switch (head[fixed_header.endianness]) {
        endian_little => .little,
        endian_big => .big,
        else => return error.InvalidHeader,
    };
    const body_len = fixedU32(head, fixed_header.body_len, endian);
    const fields_len = fixedU32(head, fixed_header.fields_len, endian);
    if (fields_len > max_array_size) return error.TooLarge;
    const total = std.mem.alignForward(u64, fixed_header.len + @as(u64, fields_len), body_align) + body_len;
    if (total > limit or total > max_message_size) return error.TooLarge;
    return @intCast(total);
}

/// A parsed message. String fields are slices of `data`. Owned messages (from `Conn`) own
/// `data` and their fds: `deinit` frees the data and closes every fd not taken with `takeFd`.
/// Do not copy a Message and deinit both copies.
pub const Message = struct {
    data: []const u8,
    allocator: ?Allocator = null,
    endian: Endian,
    type: MessageType,
    flags: u8,
    serial: u32,
    path: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    member: ?[]const u8 = null,
    error_name: ?[]const u8 = null,
    reply_serial: ?u32 = null,
    destination: ?[]const u8 = null,
    sender: ?[]const u8 = null,
    signature: []const u8 = "",
    /// The UNIX_FDS header field (at most `max_fds` in a parsed message).
    unix_fds: u32 = 0,
    body_offset: usize,
    fds: [max_fds]posix.fd_t = [_]posix.fd_t{-1} ** max_fds,
    n_fds: u8 = 0,

    /// Parse and fully validate one message (exactly `data.len` bytes, either byte order).
    /// Borrows `data`. Unknown header fields are skipped. More than `max_fds` fds: TooManyFds.
    pub fn parse(data: []const u8) Error!Message {
        const m = try parseAnyFds(data);
        if (m.unix_fds > max_fds) return error.TooManyFds;
        return m;
    }

    /// `parse` without the `max_fds` bound (the caller must check `unix_fds`).
    fn parseAnyFds(data: []const u8) Error!Message {
        const total = (try messageLength(data, max_message_size)) orelse return error.Truncated;
        if (data.len < total) return error.Truncated;
        if (data.len > total) return error.InvalidLength;
        const endian: Endian = if (data[fixed_header.endianness] == endian_little) .little else .big;
        if (data[fixed_header.message_type] == message_type_invalid or data[fixed_header.version] != protocol_version) return error.InvalidHeader;
        const fields_end = fixed_header.len + @as(usize, fixedU32(data, fixed_header.fields_len, endian));
        var m = Message{
            .data = data,
            .endian = endian,
            .type = @enumFromInt(data[fixed_header.message_type]),
            .flags = data[fixed_header.flags],
            .serial = fixedU32(data, fixed_header.serial, endian),
            .body_offset = std.mem.alignForward(usize, fields_end, body_align),
        };
        if (m.serial == 0) return error.InvalidHeader;

        var r = Reader{ .data = data[0..fields_end], .pos = fixed_header.fields_len, .end = fields_end, .sig = type_sig.header_fields, .endian = endian };
        var arr = try r.enterArray();
        while (!arr.atEnd()) {
            var st = try arr.enterStruct();
            const code = try st.readByte();
            var v = try st.enterVariant();
            switch (code) {
                @intFromEnum(FieldCode.invalid) => return error.InvalidHeader,
                @intFromEnum(FieldCode.path) => m.path = try v.readObjectPath(),
                @intFromEnum(FieldCode.interface) => m.interface = try v.readString(),
                @intFromEnum(FieldCode.member) => m.member = try v.readString(),
                @intFromEnum(FieldCode.error_name) => m.error_name = try v.readString(),
                @intFromEnum(FieldCode.reply_serial) => m.reply_serial = try v.readU32(),
                @intFromEnum(FieldCode.destination) => m.destination = try v.readString(),
                @intFromEnum(FieldCode.sender) => m.sender = try v.readString(),
                @intFromEnum(FieldCode.signature) => m.signature = try v.readSignature(),
                @intFromEnum(FieldCode.unix_fds) => m.unix_fds = try v.readU32(),
                else => {},
            }
        }
        for (data[fields_end..m.body_offset]) |b| if (b != 0) return error.InvalidPadding;
        const ok = switch (m.type) {
            .method_call => m.path != null and m.member != null,
            .method_return => m.reply_serial != null,
            .@"error" => m.error_name != null and m.reply_serial != null,
            .signal => m.path != null and m.interface != null and m.member != null,
            _ => true, // unknown types are ignored by Conn
        };
        if (!ok) return error.MissingField;

        var b = m.body();
        while (!b.atEnd()) try b.skip();
        if (b.pos != b.end) return error.InvalidLength;
        return m;
    }

    /// Reader over the body.
    pub fn body(self: *const Message) Reader {
        return .{
            .data = self.data[self.body_offset..],
            .end = self.data.len - self.body_offset,
            .sig = self.signature,
            .endian = self.endian,
            .n_fds = self.unix_fds,
        };
    }

    /// Take ownership of attached fd `index` (from `Reader.readFdIndex`); null when absent or
    /// already taken.
    pub fn takeFd(self: *Message, index: u32) ?posix.fd_t {
        if (index >= self.n_fds or self.fds[index] < 0) return null;
        defer self.fds[index] = -1;
        return self.fds[index];
    }

    pub fn isReplyTo(self: *const Message, serial: u32) bool {
        return (self.type == .method_return or self.type == .@"error") and self.reply_serial == serial;
    }

    /// Signal (or call) with this interface and member.
    pub fn is(self: *const Message, interface: []const u8, member: []const u8) bool {
        const i = self.interface orelse return false;
        const m = self.member orelse return false;
        return std.mem.eql(u8, i, interface) and std.mem.eql(u8, m, member);
    }

    /// First string argument of an error reply, when present.
    pub fn errorText(self: *const Message) ?[]const u8 {
        if (self.type != .@"error" or self.signature.len == 0 or self.signature[0] != type_code.string) return null;
        var r = self.body();
        return r.readString() catch null;
    }

    pub fn deinit(self: *Message) void {
        for (self.fds[0..self.n_fds]) |*f| if (f.* >= 0) {
            closeFd(f.*);
            f.* = -1;
        };
        if (self.allocator) |a| a.free(self.data);
        self.allocator = null;
    }
};

// ---------------------------------------------------------------------------------------------
// Fd passing

const SCM_RIGHTS: i32 = 1;
const F_DUPFD_CLOEXEC: i32 = 1030;
const cmsg_align = @sizeOf(usize);
/// struct cmsghdr { size_t cmsg_len; int cmsg_level; int cmsg_type; }
const cmsg_level_off = @sizeOf(usize);
const cmsg_type_off = cmsg_level_off + @sizeOf(i32);
const cmsg_hdr_len = std.mem.alignForward(usize, cmsg_type_off + @sizeOf(i32), cmsg_align);
/// Bytes of one fd in an SCM_RIGHTS payload.
const fd_size = @sizeOf(i32);

fn cmsgSpace(n: usize) usize {
    return cmsg_hdr_len + std.mem.alignForward(usize, n, cmsg_align);
}

fn closeFd(f: posix.fd_t) void {
    _ = linux.close(f);
}

fn dupFd(f: posix.fd_t) error{BadFd}!posix.fd_t {
    const rc = linux.fcntl(f, F_DUPFD_CLOEXEC, 0);
    if (linux.E.init(rc) != .SUCCESS) return error.BadFd;
    return @intCast(rc);
}

/// Build an SCM_RIGHTS control message for `fds` into `buf`; returns its length.
fn buildRights(buf: []u8, fds: []const posix.fd_t) usize {
    const space = cmsgSpace(fds.len * fd_size);
    @memset(buf[0..space], 0);
    std.mem.writeInt(usize, buf[0..@sizeOf(usize)], cmsg_hdr_len + fds.len * fd_size, native_endian);
    std.mem.writeInt(i32, buf[cmsg_level_off..][0..@sizeOf(i32)], linux.SOL.SOCKET, native_endian);
    std.mem.writeInt(i32, buf[cmsg_type_off..][0..@sizeOf(i32)], SCM_RIGHTS, native_endian);
    for (fds, 0..) |f, i| std.mem.writeInt(i32, buf[cmsg_hdr_len + i * fd_size ..][0..fd_size], f, native_endian);
    return space;
}

/// Collect the fds of SCM_RIGHTS messages in `control` into `out`, returning how many were
/// stored. Fds that do not fit are closed; malformed headers end the walk.
pub fn collectFds(control: []const u8, out: []posix.fd_t) usize {
    var n: usize = 0;
    var off: usize = 0;
    while (control.len - off >= cmsg_hdr_len) {
        const len = std.mem.readInt(usize, control[off..][0..@sizeOf(usize)], native_endian);
        const level = std.mem.readInt(i32, control[off + cmsg_level_off ..][0..@sizeOf(i32)], native_endian);
        const kind = std.mem.readInt(i32, control[off + cmsg_type_off ..][0..@sizeOf(i32)], native_endian);
        if (len < cmsg_hdr_len or len > control.len - off) break;
        if (level == linux.SOL.SOCKET and kind == SCM_RIGHTS) {
            const payload = control[off + cmsg_hdr_len .. off + len];
            var i: usize = 0;
            while (i + fd_size <= payload.len) : (i += fd_size) {
                const f = std.mem.readInt(i32, payload[i..][0..fd_size], native_endian);
                if (n < out.len) {
                    out[n] = f;
                    n += 1;
                } else closeFd(f);
            }
        }
        const step = std.mem.alignForward(usize, len, cmsg_align);
        if (step > control.len - off) break;
        off += step;
    }
    return n;
}

/// sendmsg with MSG_NOSIGNAL; null when the socket is full.
fn sendChunk(fd: posix.fd_t, data: []const u8, fds: []const posix.fd_t) ConnError!?usize {
    var iov = [1]posix.iovec_const{.{ .base = data.ptr, .len = data.len }};
    var cbuf: [cmsgSpace(max_fds * fd_size)]u8 align(@alignOf(usize)) = undefined;
    var mh = linux.msghdr_const{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
    if (fds.len > 0) {
        mh.control = &cbuf;
        mh.controllen = buildRights(&cbuf, fds);
    }
    while (true) {
        const rc = linux.sendmsg(fd, &mh, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        switch (linux.E.init(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            .AGAIN, .NOBUFS => return null,
            else => return error.Disconnected,
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Connection

pub const Options = struct {
    /// Largest incoming message accepted; longer ones (up to the protocol maximum of 128 MiB)
    /// are skipped.
    max_message: u32 = 16 * mib,
    /// Largest amount of unsent output. Automatic replies stop at half of it.
    max_out: usize = 16 * mib,
    /// Bytes read per `onReadable` call (at least one read is attempted).
    max_read_per_call: usize = 256 * kib,
    /// Parsed messages waiting for `nextMessage`; reading pauses when either limit is reached.
    max_inbox: usize = 256,
    max_inbox_bytes: usize = 16 * mib,
};

/// Automatic replies stop while the unsent output is at or above `max_out` divided by this.
const auto_reply_out_divisor = 2;

pub const State = enum { auth, hello, ready, failed };
pub const Role = enum { client, server };

const FdBatch = struct { at: u64, fds: [max_fds]posix.fd_t, n: u8 };
/// A received fd and the stream range [at, end) of the read that delivered it. `fd` is -1 for
/// a read whose fds (more than `max_fds`) were closed on arrival.
const InFd = struct { at: u64, end: u64, fd: posix.fd_t };

/// A D-Bus connection over a non-blocking unix socket, driven by `onReadable`/`flush`.
pub const Conn = struct {
    gpa: Allocator,
    fd: posix.fd_t,
    opts: Options,
    role: Role = .client,
    state: State = .auth,
    auth_step: AuthStep = .want_ok,
    /// Unix fd passing negotiated (AGREE_UNIX_FD).
    unix_fds: bool = false,
    guid_buf: [sasl.guid_len]u8 = undefined,
    guid_len: u8 = 0,
    name_buf: [max_name_len]u8 = undefined,
    name_len: u8 = 0,
    next_serial: u32 = 1,
    hello_serial: u32 = 0,
    out: std.ArrayList(u8) = .empty,
    out_head: usize = 0,
    /// Stream offset of out.items[0].
    out_base: u64 = 0,
    /// Duplicated fds to send with the first byte of the message at stream offset `at`.
    out_fds: std.ArrayList(FdBatch) = .empty,
    in: std.ArrayList(u8) = .empty,
    in_head: usize = 0,
    /// Stream offset of in.items[0].
    in_base: u64 = 0,
    /// Received fds not yet given to a message, in stream order.
    in_fds: std.ArrayList(InFd) = .empty,
    /// Bytes of an oversized message still to discard.
    skip_left: u64 = 0,
    inbox: std.ArrayList(Message) = .empty,
    inbox_bytes: usize = 0,
    /// Incoming messages dropped (too long, too many fds).
    dropped_messages: u32 = 0,
    /// Automatic replies not sent because the output was backed up.
    dropped_replies: u32 = 0,

    const AuthStep = enum { want_ok, want_agree, want_nul, want_auth, want_begin };

    /// Connect (non-blocking; a unix connect completes at once or fails) and start the SASL
    /// handshake. The socket is SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK.
    pub fn connect(gpa: Allocator, addr: *const Address, opts: Options) ConnError!Conn {
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (linux.E.init(rc) != .SUCCESS) return error.ConnectFailed;
        const fd: posix.fd_t = @intCast(rc);
        errdefer closeFd(fd);
        const sa = addr.sockaddr();
        while (true) switch (linux.E.init(linux.connect(fd, &sa, addr.sockaddrLen()))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.ConnectFailed,
        };
        return fromFd(gpa, fd, opts);
    }

    /// Client on an already connected socket (made non-blocking here). Takes ownership of `fd`
    /// on success. Queues the AUTH line; call `flush`.
    pub fn fromFd(gpa: Allocator, fd: posix.fd_t, opts: Options) ConnError!Conn {
        var c = try initFd(gpa, fd, opts, .client);
        errdefer c.out.deinit(gpa);
        var dec: [uid_text_len]u8 = undefined;
        const uid = std.fmt.bufPrint(&dec, "{d}", .{linux.getuid()}) catch unreachable;
        var line: [auth_line_len]u8 = undefined;
        var n: usize = 0;
        for (sasl.client_start) |ch| {
            line[n] = ch;
            n += 1;
        }
        for (uid) |ch| {
            const h = std.fmt.hex(ch);
            @memcpy(line[n..][0..h.len], &h);
            n += h.len;
        }
        @memcpy(line[n..][0..sasl.line_end.len], sasl.line_end);
        try c.queueRaw(line[0 .. n + sasl.line_end.len]);
        return c;
    }

    /// Bus side of the handshake, for `TestServer`. Takes ownership of `fd` on success.
    pub fn serverFromFd(gpa: Allocator, fd: posix.fd_t, opts: Options) ConnError!Conn {
        var c = try initFd(gpa, fd, opts, .server);
        c.auth_step = .want_nul;
        return c;
    }

    fn initFd(gpa: Allocator, fd: posix.fd_t, opts: Options, role: Role) ConnError!Conn {
        const fl = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.E.init(fl) != .SUCCESS) return error.BadFd;
        const nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
        if (linux.E.init(linux.fcntl(fd, linux.F.SETFL, fl | nonblock)) != .SUCCESS) return error.BadFd;
        return .{ .gpa = gpa, .fd = fd, .opts = opts, .role = role };
    }

    /// Close the socket, every fd still held (queued, received, in unread messages), free buffers.
    pub fn deinit(self: *Conn) void {
        closeFd(self.fd);
        for (self.out_fds.items) |b| for (b.fds[0..b.n]) |f| closeFd(f);
        for (self.in_fds.items) |e| if (e.fd >= 0) closeFd(e.fd);
        for (self.inbox.items) |*m| m.deinit();
        self.out.deinit(self.gpa);
        self.out_fds.deinit(self.gpa);
        self.in.deinit(self.gpa);
        self.in_fds.deinit(self.gpa);
        self.inbox.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn isReady(self: *const Conn) bool {
        return self.state == .ready;
    }

    /// Unique bus name from the Hello reply.
    pub fn uniqueName(self: *const Conn) ?[]const u8 {
        return if (self.name_len == 0) null else self.name_buf[0..self.name_len];
    }

    pub fn guid(self: *const Conn) []const u8 {
        return self.guid_buf[0..self.guid_len];
    }

    /// Output is pending: poll for POLLOUT and call `flush`.
    pub fn wantWrite(self: *const Conn) bool {
        return self.out_head < self.out.items.len;
    }

    fn compactOut(self: *Conn) void {
        if (self.out_head == 0) return;
        const rest = self.out.items.len - self.out_head;
        std.mem.copyForwards(u8, self.out.items[0..rest], self.out.items[self.out_head..]);
        self.out.shrinkRetainingCapacity(rest);
        self.out_base += self.out_head;
        self.out_head = 0;
    }

    fn queueRaw(self: *Conn, data: []const u8) ConnError!void {
        self.compactOut();
        if (self.out.items.len + data.len > self.opts.max_out) return error.OutputFull;
        try self.out.appendSlice(self.gpa, data);
    }

    /// Write as much pending output as the socket takes. Fds go with the first byte of their
    /// message (SCM_RIGHTS); the duplicates are closed once sent.
    pub fn flush(self: *Conn) ConnError!void {
        if (self.state == .failed) return error.Disconnected;
        errdefer self.state = .failed;
        while (self.out_head < self.out.items.len) {
            const pos = self.out_base + self.out_head;
            var stop = self.out.items.len;
            var fds: []const posix.fd_t = &.{};
            if (self.out_fds.items.len > 0) {
                const b = &self.out_fds.items[0];
                if (b.at == pos) {
                    fds = b.fds[0..b.n];
                    if (self.out_fds.items.len > 1) stop = @intCast(self.out_fds.items[1].at - self.out_base);
                } else stop = @intCast(b.at - self.out_base);
            }
            const n = (try sendChunk(self.fd, self.out.items[self.out_head..stop], fds)) orelse return;
            if (fds.len > 0) {
                for (fds) |f| closeFd(f);
                _ = self.out_fds.orderedRemove(0);
            }
            self.out_head += n;
        }
        self.compactOut();
    }

    fn takeSerial(self: *Conn) u32 {
        const s = self.next_serial;
        self.next_serial +%= 1;
        if (self.next_serial == 0) self.next_serial = 1;
        return s;
    }

    /// Queue a message (the serial in `h` is replaced); returns its serial. The body's fds are
    /// duplicated, so the caller keeps (and closes) its own. Call `flush` afterwards.
    pub fn send(self: *Conn, h: Header, body: ?*const Builder) ConnError!u32 {
        if (self.state != .hello and self.state != .ready) return error.NotReady;
        const fds: []const posix.fd_t = if (body) |b| b.fds.items else &.{};
        if (fds.len > 0 and !self.unix_fds) return error.FdsNotSupported;
        self.compactOut();
        var hh = h;
        hh.serial = self.takeSerial();
        const start = self.out.items.len;
        errdefer self.out.shrinkRetainingCapacity(start);
        try encodeMessage(self.gpa, &self.out, hh, body);
        if (self.out.items.len > self.opts.max_out) return error.OutputFull;
        if (fds.len > 0) {
            var batch = FdBatch{ .at = self.out_base + start, .fds = undefined, .n = 0 };
            errdefer for (batch.fds[0..batch.n]) |f| closeFd(f);
            for (fds) |f| {
                batch.fds[batch.n] = try dupFd(f);
                batch.n += 1;
            }
            try self.out_fds.append(self.gpa, batch);
        }
        return hh.serial;
    }

    /// Queue a method call; match the reply with `Message.isReplyTo(serial)`.
    pub fn call(self: *Conn, destination: ?[]const u8, path: []const u8, interface: ?[]const u8, member: []const u8, body: ?*const Builder) ConnError!u32 {
        return self.send(.{ .type = .method_call, .destination = destination, .path = path, .interface = interface, .member = member }, body);
    }

    /// org.freedesktop.DBus.AddMatch(rule); returns the call serial.
    pub fn addMatch(self: *Conn, rule: []const u8) ConnError!u32 {
        var b = Builder.init(self.gpa);
        defer b.deinit();
        try b.string(rule);
        return self.call(bus_name, bus_path, bus_interface, bus_method.add_match, &b);
    }

    pub fn reply(self: *Conn, to: *const Message, body: ?*const Builder) ConnError!u32 {
        return self.send(.{ .type = .method_return, .reply_serial = to.serial, .destination = to.sender }, body);
    }

    pub fn replyError(self: *Conn, to: *const Message, name: []const u8, text: []const u8) ConnError!u32 {
        var b = Builder.init(self.gpa);
        defer b.deinit();
        try b.string(text);
        return self.send(.{ .type = .@"error", .error_name = name, .reply_serial = to.serial, .destination = to.sender }, &b);
    }

    /// Read what the socket has (at most `Options.max_read_per_call` bytes; the socket stays
    /// readable for the rest), run the handshake and parse complete messages into the inbox
    /// (auto-replying to method calls). Then drain with `nextMessage` and `flush`.
    pub fn onReadable(self: *Conn) ConnError!void {
        if (self.state == .failed) return error.Disconnected;
        errdefer self.state = .failed;
        try self.process();
        var budget = @max(self.opts.max_read_per_call, 1);
        while (budget > 0 and !self.inboxFull()) {
            const n = (try self.recvSome(budget)) orelse break;
            budget -= n;
            try self.process();
        }
    }

    /// Next parsed message (method returns, errors, signals; method calls only for the server
    /// role). The caller owns it: `deinit` it.
    pub fn nextMessage(self: *Conn) ConnError!?Message {
        if (self.inbox.items.len == 0 and self.state != .failed) {
            errdefer self.state = .failed;
            try self.process();
        }
        if (self.inbox.items.len == 0) return null;
        const m = self.inbox.orderedRemove(0);
        self.inbox_bytes -= m.data.len;
        return m;
    }

    fn inboxFull(self: *const Conn) bool {
        return self.inbox.items.len >= self.opts.max_inbox or self.inbox_bytes >= self.opts.max_inbox_bytes;
    }

    /// One recvmsg of at most `limit` bytes; the byte count, or null when nothing is pending.
    fn recvSome(self: *Conn, limit: usize) ConnError!?usize {
        if (self.in_head > 0) {
            const rest = self.in.items.len - self.in_head;
            std.mem.copyForwards(u8, self.in.items[0..rest], self.in.items[self.in_head..]);
            self.in.shrinkRetainingCapacity(rest);
            self.in_base += self.in_head;
            self.in_head = 0;
        }
        try self.in.ensureUnusedCapacity(self.gpa, recv_chunk);
        const buf = self.in.unusedCapacitySlice();
        var iov = [1]posix.iovec{.{ .base = buf.ptr, .len = @min(buf.len, recv_chunk, limit) }};
        var cbuf: [cmsgSpace(max_fds_per_read * fd_size)]u8 align(@alignOf(usize)) = undefined;
        var mh = linux.msghdr{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &cbuf, .controllen = cbuf.len, .flags = 0 };
        const rc = while (true) {
            const rc = linux.recvmsg(self.fd, &mh, linux.MSG.CMSG_CLOEXEC | linux.MSG.DONTWAIT);
            switch (linux.E.init(rc)) {
                .SUCCESS => break rc,
                .INTR => continue,
                .AGAIN => return null,
                else => return error.Disconnected,
            }
        };
        var got: [max_fds_per_read]posix.fd_t = undefined;
        const nf = collectFds(cbuf[0..@min(mh.controllen, cbuf.len)], &got);
        var kept: usize = 0;
        defer for (got[kept..nf]) |f| closeFd(f);
        if (mh.flags & linux.MSG.CTRUNC != 0) return error.ProtocolError; // fds were dropped
        if (rc == 0) return error.Disconnected;
        if (nf > 0) {
            if (!self.unix_fds or self.state == .auth) return error.ProtocolError;
            const at = self.in_base + self.in.items.len;
            if (nf > max_fds) {
                // No message we accept carries this many: close them now (the defer does), and
                // leave a marker so the message they came with is dropped.
                if (self.in_fds.items.len + 1 > max_pending_fds) return error.ProtocolError;
                try self.in_fds.append(self.gpa, .{ .at = at, .end = at + rc, .fd = -1 });
            } else {
                if (self.in_fds.items.len + nf > max_pending_fds) return error.ProtocolError;
                try self.in_fds.ensureUnusedCapacity(self.gpa, nf);
                for (got[0..nf]) |f| self.in_fds.appendAssumeCapacity(.{ .at = at, .end = at + rc, .fd = f });
                kept = nf;
            }
        }
        self.in.items.len += rc;
        return rc;
    }

    /// Close the received fds whose read lies entirely before stream offset `off`: every message
    /// starting in that read has been handled, so nothing can claim them any more.
    fn closeFdsBefore(self: *Conn, off: u64) void {
        var n: usize = 0;
        while (n < self.in_fds.items.len and self.in_fds.items[n].end <= off) : (n += 1) {
            if (self.in_fds.items[n].fd >= 0) closeFd(self.in_fds.items[n].fd);
        }
        if (n == 0) return;
        const rest = self.in_fds.items.len - n;
        std.mem.copyForwards(InFd, self.in_fds.items[0..rest], self.in_fds.items[n..]);
        self.in_fds.shrinkRetainingCapacity(rest);
    }

    /// Move up to `want` fds that arrived in the read that delivered stream offset `start` (the
    /// first byte of a message) into `out` (null: close them). Returns how many were found and
    /// whether a marker (fds closed on arrival) was among them.
    fn claimFds(self: *Conn, start: u64, want: u32, out: ?[]posix.fd_t) struct { n: u32, lost: bool } {
        var n: u32 = 0;
        var lost = false;
        // In stream order, so the candidates are a prefix.
        while (n < want and self.in_fds.items.len > 0 and self.in_fds.items[0].at <= start) {
            const e = self.in_fds.orderedRemove(0);
            if (e.end <= start) {
                if (e.fd >= 0) closeFd(e.fd);
                continue;
            }
            if (e.fd < 0) {
                lost = true;
                continue;
            }
            if (out) |o| o[n] = e.fd else closeFd(e.fd);
            n += 1;
        }
        return .{ .n = n, .lost = lost };
    }

    /// Discard buffered bytes of a skipped message; true once it is gone.
    fn skipSome(self: *Conn) bool {
        const n: usize = @intCast(@min(self.skip_left, self.in.items.len - self.in_head));
        self.in_head += n;
        self.skip_left -= n;
        self.closeFdsBefore(self.in_base + self.in_head);
        return self.skip_left == 0;
    }

    fn process(self: *Conn) ConnError!void {
        while (true) {
            const more = switch (self.state) {
                .auth => try self.authLine(),
                .hello, .ready => try self.parseOne(),
                .failed => return error.Disconnected,
            };
            if (!more) return;
        }
    }

    fn authLine(self: *Conn) ConnError!bool {
        const avail = self.in.items[self.in_head..];
        if (self.auth_step == .want_nul) {
            if (avail.len == 0) return false;
            if (avail[0] != sasl.initial_nul) return error.AuthFailed;
            self.in_head += 1;
            self.auth_step = .want_auth;
            return true;
        }
        const nl = std.mem.indexOf(u8, avail, sasl.line_end) orelse {
            if (avail.len > max_auth_line) return error.AuthFailed;
            return false;
        };
        if (nl > max_auth_line) return error.AuthFailed;
        const line = avail[0..nl];
        self.in_head += nl + sasl.line_end.len;
        switch (self.auth_step) {
            .want_ok => {
                if (!std.mem.startsWith(u8, line, sasl.ok)) return error.AuthFailed;
                const g = line[sasl.ok.len..];
                if (g.len == 0 or g.len > self.guid_buf.len) return error.AuthFailed;
                @memcpy(self.guid_buf[0..g.len], g);
                self.guid_len = @intCast(g.len);
                try self.queueRaw(sasl.negotiate_unix_fd ++ sasl.line_end);
                self.auth_step = .want_agree;
            },
            .want_agree => {
                if (std.mem.eql(u8, line, sasl.agree_unix_fd)) {
                    self.unix_fds = true;
                } else if (!std.mem.startsWith(u8, line, sasl.err)) return error.AuthFailed;
                try self.queueRaw(sasl.begin ++ sasl.line_end);
                self.state = .hello;
                self.hello_serial = try self.call(bus_name, bus_path, bus_interface, bus_method.hello, null);
            },
            .want_auth => {
                if (std.mem.startsWith(u8, line, sasl.auth_external) and hexIsUid(line[sasl.auth_external.len..])) {
                    try self.queueRaw(sasl.ok ++ sasl.test_guid ++ sasl.line_end);
                    self.auth_step = .want_begin;
                } else try self.queueRaw(sasl.rejected_external ++ sasl.line_end);
            },
            .want_begin => {
                if (std.mem.eql(u8, line, sasl.negotiate_unix_fd)) {
                    self.unix_fds = true;
                    try self.queueRaw(sasl.agree_unix_fd ++ sasl.line_end);
                } else if (std.mem.eql(u8, line, sasl.begin)) {
                    self.state = .ready;
                } else try self.queueRaw(sasl.err ++ sasl.line_end);
            },
            .want_nul => return error.AuthFailed,
        }
        return true;
    }

    fn parseOne(self: *Conn) ConnError!bool {
        if (self.skip_left > 0) return self.skipSome();
        if (self.inboxFull()) return false;
        const avail = self.in.items[self.in_head..];
        // The declared length must be within the protocol maximum; a longer one cannot be
        // skipped safely (the header itself is suspect), so it fails the connection.
        const total = (try messageLength(avail, max_message_size)) orelse return false;
        const start = self.in_base + self.in_head;
        if (total > self.opts.max_message) {
            // Fail-soft: skip it by its declared length without buffering it.
            self.dropped_messages += 1;
            self.skip_left = total;
            return self.skipSome();
        }
        if (avail.len < total) return false;
        const data = try self.gpa.dupe(u8, avail[0..total]);
        var msg = Message.parseAnyFds(data) catch |e| {
            self.gpa.free(data);
            return e;
        };
        msg.allocator = self.gpa;
        self.in_head += total;
        defer self.closeFdsBefore(start + total);
        if (msg.unix_fds > max_fds) {
            // Fail-soft: drop the message and close its fds (the bus may allow more than we do).
            _ = self.claimFds(start, msg.unix_fds, null);
            msg.deinit();
            self.dropped_messages += 1;
            return true;
        }
        const got = self.claimFds(start, msg.unix_fds, &msg.fds);
        msg.n_fds = @intCast(got.n);
        if (got.lost) {
            // Its fds were more than max_fds and closed on arrival: drop it like above.
            msg.deinit();
            self.dropped_messages += 1;
            return true;
        }
        if (got.n < msg.unix_fds) {
            msg.deinit();
            return error.ProtocolError; // fds travel with the first byte of their message
        }
        try self.dispatch(&msg);
        return true;
    }

    /// Hello reply and incoming method calls are handled here; the rest goes to the inbox.
    fn dispatch(self: *Conn, msg: *Message) ConnError!void {
        var keep = false;
        defer if (!keep) msg.deinit();
        switch (msg.type) {
            .method_call, .method_return, .@"error", .signal => {},
            _ => return, // ignored, as the spec requires
        }
        if (self.role == .client) {
            if (self.state == .hello and msg.isReplyTo(self.hello_serial)) {
                if (msg.type != .method_return or !std.mem.eql(u8, msg.signature, type_sig.string)) return error.AuthFailed;
                var r = msg.body();
                const n = try r.readString();
                if (n.len == 0 or n.len > self.name_buf.len) return error.ProtocolError;
                @memcpy(self.name_buf[0..n.len], n);
                self.name_len = @intCast(n.len);
                self.state = .ready;
                return;
            }
            if (msg.type == .method_call) {
                if (msg.flags & flag_no_reply_expected != 0) return;
                // Fail-soft: a call flood must not fill the output (OutputFull here would fail
                // the connection). Drop the reply while the unsent output is at or above the
                // high-water mark (half of max_out), which keeps room for our own calls.
                if (self.out.items.len - self.out_head >= self.opts.max_out / auto_reply_out_divisor) {
                    self.dropped_replies += 1;
                    return;
                }
                const ping = std.mem.eql(u8, msg.member.?, peer_ping) and
                    (msg.interface == null or std.mem.eql(u8, msg.interface.?, peer_interface));
                const sent = if (ping) self.reply(msg, null) else self.replyError(msg, error_unknown_method, unknown_method_text);
                _ = sent catch |e| switch (e) {
                    error.OutputFull => self.dropped_replies += 1,
                    else => return e,
                };
                return;
            }
        }
        try self.inbox.append(self.gpa, msg.*);
        self.inbox_bytes += msg.data.len;
        keep = true;
    }

    /// Blocking helper (for tools and tests): drive the handshake until `isReady` or timeout.
    pub fn waitReady(self: *Conn, timeout_ms: u32) ConnError!void {
        const deadline = std.time.milliTimestamp() + timeout_ms;
        while (self.state != .ready) {
            try self.flush();
            const left = deadline - std.time.milliTimestamp();
            if (left <= 0) return error.Timeout;
            var pfd = [1]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN | @as(i16, if (self.wantWrite()) posix.POLL.OUT else 0), .revents = 0 }};
            _ = posix.poll(&pfd, @intCast(left)) catch return error.Disconnected;
            if (pfd[0].revents != 0) try self.onReadable();
        }
    }
};

fn hexIsUid(hex: []const u8) bool {
    var dec: [uid_text_len]u8 = undefined;
    const uid = std.fmt.bufPrint(&dec, "{d}", .{linux.getuid()}) catch return false;
    if (hex.len != uid.len * hex_digits_per_byte) return false;
    var got: [uid_text_len]u8 = undefined;
    const raw = std.fmt.hexToBytes(&got, hex) catch return false;
    return std.mem.eql(u8, raw, uid);
}

// ---------------------------------------------------------------------------------------------
// Test helpers

/// Connected non-blocking, close-on-exec unix stream socket pair.
pub fn socketPair() error{SystemResources}![2]posix.fd_t {
    var fds: [2]i32 = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &fds);
    if (linux.E.init(rc) != .SUCCESS) return error.SystemResources;
    return fds;
}

/// Fake bus daemon and fake service on one end of a socket pair. Accepts the SASL handshake
/// (with NEGOTIATE_UNIX_FD), answers Hello with `unique_name`, records and answers AddMatch /
/// RemoveMatch; every other message from the client is queued for `nextMessage`. Replies and
/// signals come from `service_name`. Single-threaded: `serve` (or `pump`) processes whatever is
/// readable and flushes.
pub const TestServer = struct {
    conn: Conn,
    unique_name: []const u8 = ":1.42",
    service_name: []const u8 = ":1.7",
    received: std.ArrayList(Message) = .empty,
    match_rules: std.ArrayList([]u8) = .empty,
    hello_count: u32 = 0,
    service_starts: u32 = 0,

    /// Takes ownership of `fd` on success.
    pub fn init(gpa: Allocator, fd: posix.fd_t) ConnError!TestServer {
        return .{ .conn = try Conn.serverFromFd(gpa, fd, .{}) };
    }

    pub fn deinit(self: *TestServer) void {
        const gpa = self.conn.gpa;
        for (self.received.items) |*m| m.deinit();
        self.received.deinit(gpa);
        for (self.match_rules.items) |r| gpa.free(r);
        self.match_rules.deinit(gpa);
        self.conn.deinit();
    }

    pub fn serve(self: *TestServer) ConnError!void {
        try self.conn.flush();
        try self.conn.onReadable();
        while (try self.conn.nextMessage()) |m| {
            var msg = m;
            try self.handle(&msg);
        }
        try self.conn.flush();
    }

    fn handle(self: *TestServer, msg: *Message) ConnError!void {
        const gpa = self.conn.gpa;
        const to_bus = msg.type == .method_call and msg.destination != null and std.mem.eql(u8, msg.destination.?, bus_name);
        if (to_bus) {
            defer msg.deinit();
            const m = msg.member.?;
            if (std.mem.eql(u8, m, bus_method.hello)) {
                self.hello_count += 1;
                var b = Builder.init(gpa);
                defer b.deinit();
                try b.string(self.unique_name);
                _ = try self.conn.send(.{ .type = .method_return, .reply_serial = msg.serial, .destination = self.unique_name, .sender = bus_name }, &b);
            } else if (std.mem.eql(u8, m, bus_method.start_service_by_name)) {
                self.service_starts += 1;
                var b = Builder.init(gpa);
                defer b.deinit();
                try b.uint32(start_reply_already_running);
                _ = try self.conn.send(.{ .type = .method_return, .reply_serial = msg.serial, .destination = self.unique_name, .sender = bus_name }, &b);
            } else if (std.mem.eql(u8, m, bus_method.get_name_owner)) {
                // Every well-known name is owned by the fake service.
                var b = Builder.init(gpa);
                defer b.deinit();
                try b.string(self.service_name);
                _ = try self.conn.send(.{ .type = .method_return, .reply_serial = msg.serial, .destination = self.unique_name, .sender = bus_name }, &b);
            } else if (std.mem.eql(u8, m, bus_method.add_match) or std.mem.eql(u8, m, bus_method.remove_match)) {
                if (std.mem.eql(u8, m, bus_method.add_match)) {
                    var r = msg.body();
                    const rule = try gpa.dupe(u8, try r.readString());
                    errdefer gpa.free(rule);
                    try self.match_rules.append(gpa, rule);
                }
                _ = try self.conn.send(.{ .type = .method_return, .reply_serial = msg.serial, .destination = self.unique_name, .sender = bus_name }, null);
            } else {
                _ = try self.conn.send(.{ .type = .@"error", .error_name = error_unknown_method, .reply_serial = msg.serial, .destination = self.unique_name, .sender = bus_name }, null);
            }
            return;
        }
        self.received.append(gpa, msg.*) catch |e| {
            msg.deinit();
            return e;
        };
    }

    /// Next message the client sent (other than Hello/AddMatch/RemoveMatch); caller deinits it.
    pub fn nextMessage(self: *TestServer) ?Message {
        if (self.received.items.len == 0) return null;
        return self.received.orderedRemove(0);
    }

    /// Method return to `to`, with an optional body (and the body's fds).
    pub fn reply(self: *TestServer, to: *const Message, body: ?*const Builder) ConnError!void {
        _ = try self.conn.send(.{ .type = .method_return, .reply_serial = to.serial, .destination = self.unique_name, .sender = self.service_name }, body);
        try self.conn.flush();
    }

    pub fn replyError(self: *TestServer, to: *const Message, name: []const u8, text: []const u8) ConnError!void {
        var b = Builder.init(self.conn.gpa);
        defer b.deinit();
        try b.string(text);
        _ = try self.conn.send(.{ .type = .@"error", .error_name = name, .reply_serial = to.serial, .destination = self.unique_name, .sender = self.service_name }, &b);
        try self.conn.flush();
    }

    pub fn signal(self: *TestServer, path: []const u8, interface: []const u8, member: []const u8, body: ?*const Builder) ConnError!void {
        _ = try self.conn.send(.{ .type = .signal, .path = path, .interface = interface, .member = member, .sender = self.service_name }, body);
        try self.conn.flush();
    }

    /// A signal from another sender than the service (spoofing tests).
    pub fn signalFrom(self: *TestServer, sender: []const u8, path: []const u8, interface: []const u8, member: []const u8, body: ?*const Builder) ConnError!void {
        _ = try self.conn.send(.{ .type = .signal, .path = path, .interface = interface, .member = member, .sender = sender }, body);
        try self.conn.flush();
    }

    /// Method call to the client (e.g. Peer.Ping); returns its serial.
    pub fn callClient(self: *TestServer, path: []const u8, interface: ?[]const u8, member: []const u8, flags: u8, body: ?*const Builder) ConnError!u32 {
        const s = try self.conn.send(.{ .type = .method_call, .flags = flags, .path = path, .interface = interface, .member = member, .destination = self.unique_name, .sender = self.service_name }, body);
        try self.conn.flush();
        return s;
    }
};

/// Rounds of `pump`: enough for the handshake and a call with its reply.
const pump_rounds = 8;

/// Run client and server until both are idle (a fixed number of rounds; all I/O is non-blocking).
pub fn pump(client: *Conn, server: *TestServer) ConnError!void {
    for (0..pump_rounds) |_| {
        try client.flush();
        try server.serve();
        try client.onReadable();
        try client.flush();
    }
}

// ---------------------------------------------------------------------------------------------

const testing = std.testing;

const hello_golden =
    "l\x01\x00\x01" ++ "\x00\x00\x00\x00" ++ "\x01\x00\x00\x00" ++ "\x6d\x00\x00\x00" ++
    "\x01\x01o\x00" ++ "\x15\x00\x00\x00" ++ "/org/freedesktop/DBus\x00" ++ "\x00\x00" ++
    "\x02\x01s\x00" ++ "\x14\x00\x00\x00" ++ "org.freedesktop.DBus\x00" ++ "\x00\x00\x00" ++
    "\x03\x01s\x00" ++ "\x05\x00\x00\x00" ++ "Hello\x00" ++ "\x00\x00" ++
    "\x06\x01s\x00" ++ "\x14\x00\x00\x00" ++ "org.freedesktop.DBus\x00" ++ "\x00\x00\x00";

/// Signal /a b.c.D(u 0x01020304), big-endian, serial 5 (hand-assembled from the spec).
const be_signal =
    "B\x04\x00\x01" ++ "\x00\x00\x00\x04" ++ "\x00\x00\x00\x05" ++ "\x00\x00\x00\x37" ++
    "\x01\x01o\x00" ++ "\x00\x00\x00\x02" ++ "/a\x00" ++ "\x00\x00\x00\x00\x00" ++
    "\x02\x01s\x00" ++ "\x00\x00\x00\x03" ++ "b.c\x00" ++ "\x00\x00\x00\x00" ++
    "\x03\x01s\x00" ++ "\x00\x00\x00\x01" ++ "D\x00" ++ "\x00\x00\x00\x00\x00\x00" ++
    "\x08\x01g\x00" ++ "\x01u\x00" ++ "\x00" ++
    "\x01\x02\x03\x04";

fn expectBody(b: *const Builder, sig: []const u8, bytes: []const u8) !void {
    try testing.expectEqualStrings(sig, b.signature());
    try testing.expectEqualSlices(u8, bytes, b.body());
}

test "golden: Hello method call" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeMessage(testing.allocator, &out, .{ .type = .method_call, .serial = 1, .path = bus_path, .interface = bus_interface, .member = "Hello", .destination = bus_name }, null);
    try testing.expectEqual(@as(usize, 128), hello_golden.len);
    try testing.expectEqualSlices(u8, hello_golden, out.items);
    const m = try Message.parse(out.items);
    try testing.expectEqual(MessageType.method_call, m.type);
    try testing.expectEqualStrings("Hello", m.member.?);
    try testing.expectEqualStrings(bus_name, m.destination.?);
    try testing.expectEqual(@as(usize, 128), m.body_offset);
}

test "golden: every basic fixed type with alignment padding" {
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.byte(1);
    try b.boolean(true);
    try b.int16(-2);
    try b.uint16(3);
    try b.int32(-4);
    try b.uint32(5);
    try b.int64(-6);
    try b.uint64(7);
    try b.double(1.5);
    try expectBody(&b, "ybnqiuxtd", "\x01\x00\x00\x00" ++ "\x01\x00\x00\x00" ++ "\xfe\xff" ++ "\x03\x00" ++
        "\xfc\xff\xff\xff" ++ "\x05\x00\x00\x00" ++ "\x00\x00\x00\x00" ++
        "\xfa\xff\xff\xff\xff\xff\xff\xff" ++ "\x07\x00\x00\x00\x00\x00\x00\x00" ++
        "\x00\x00\x00\x00\x00\x00\xf8\x3f");
    var r = try b.reader();
    try testing.expectEqual(@as(u8, 1), try r.readByte());
    try testing.expectEqual(true, try r.readBool());
    try testing.expectEqual(@as(i16, -2), try r.readI16());
    try testing.expectEqual(@as(u16, 3), try r.readU16());
    try testing.expectEqual(@as(i32, -4), try r.readI32());
    try testing.expectEqual(@as(u32, 5), try r.readU32());
    try testing.expectEqual(@as(i64, -6), try r.readI64());
    try testing.expectEqual(@as(u64, 7), try r.readU64());
    try testing.expectEqual(@as(f64, 1.5), try r.readDouble());
    try testing.expect(r.atEnd());
}

test "golden: string, object path, signature" {
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.string("ab");
    try b.objectPath("/");
    try b.signatureValue("a{sv}");
    try expectBody(&b, "sog", "\x02\x00\x00\x00ab\x00" ++ "\x00" ++ "\x01\x00\x00\x00/\x00" ++ "\x05a{sv}\x00");
    var r = try b.reader();
    try testing.expectEqualStrings("ab", try r.readString());
    try testing.expectEqualStrings("/", try r.readObjectPath());
    try testing.expectEqualStrings("a{sv}", try r.readSignature());
}

test "golden: a{sv} with a nested variant" {
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginVardict();
    try b.entry("k", @as(u32, 7));
    try b.beginEntry("v", "v");
    try b.beginVariant("s");
    try b.string("x");
    try b.endVariant();
    try b.endEntry();
    try b.endVardict();
    try expectBody(&b, "a{sv}", "\x22\x00\x00\x00" ++ "\x00\x00\x00\x00" ++
        "\x01\x00\x00\x00k\x00" ++ "\x01u\x00" ++ "\x00\x00\x00" ++ "\x07\x00\x00\x00" ++
        "\x01\x00\x00\x00v\x00" ++ "\x01v\x00" ++ "\x01s\x00" ++ "\x01\x00\x00\x00x\x00");
    var r = try b.reader();
    var d = try r.enterVardict();
    try testing.expectEqual(@as(?u32, 7), try d.get("k", u32));
    var v = (try d.find("v")).?;
    try testing.expectEqualStrings("v", v.signature());
    var inner = try v.enterVariant();
    try testing.expectEqualStrings("s", inner.signature());
    try testing.expectEqualStrings("x", try inner.readString());
    try testing.expectEqual(@as(?u32, null), try d.get("missing", u32));
    try testing.expectError(error.SignatureMismatch, d.get("k", []const u8));
}

test "golden: struct (dd) after a byte is 8-aligned" {
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.byte(9);
    try b.put(.{ @as(f64, 1.0), @as(f64, -2.0) });
    try expectBody(&b, "y(dd)", "\x09" ++ "\x00" ** 7 ++ "\x00\x00\x00\x00\x00\x00\xf0\x3f" ++ "\x00\x00\x00\x00\x00\x00\x00\xc0");
    var r = try b.reader();
    _ = try r.readByte();
    const p = try r.read(struct { x: f64, y: f64 });
    try testing.expectEqual(@as(f64, -2.0), p.y);
}

test "golden: empty array keeps the element padding; length excludes it" {
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginArray("x");
    try b.endArray();
    try b.byte(0xff);
    try expectBody(&b, "axy", "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\xff");
    var r = try b.reader();
    var a = try r.enterArray();
    try testing.expect(a.atEnd());
    try testing.expectEqual(@as(u8, 0xff), try r.readByte());

    b.reset();
    try b.beginArray("x");
    try b.int64(1);
    try b.endArray();
    try expectBody(&b, "ax", "\x08\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x01\x00\x00\x00\x00\x00\x00\x00");
    r = try b.reader();
    a = try r.enterArray();
    try testing.expectEqual(@as(i64, 1), try a.readI64());
    try testing.expect(a.atEnd());
}

test "round trip: portal-shaped bodies a(uuii), aa{sv}, au, (o s a{sv})" {
    const Zone = struct { w: u32, h: u32, x: i32, y: i32 };
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.uint32(0);
    try b.beginVardict();
    try b.beginEntry("zones", "a(uuii)");
    try b.beginArray("(uuii)");
    try b.put(Zone{ .w = 1920, .h = 1080, .x = 0, .y = 0 });
    try b.put(Zone{ .w = 2560, .h = 1440, .x = 1920, .y = -10 });
    try b.endArray();
    try b.endEntry();
    try b.entry("zone_set", @as(u32, 3));
    try b.beginEntry("failed_barriers", "au");
    try b.beginArray("u");
    try b.uint32(4);
    try b.endArray();
    try b.endEntry();
    try b.entry("cursor_position", .{ @as(f64, 10.5), @as(f64, 20.25) });
    try b.entryObjectPath("session_handle", "/org/freedesktop/portal/desktop/session/1_42/x");
    try b.entry("restore_token", "tok");
    try b.endVardict();
    try b.beginArray("a{sv}");
    try b.beginVardict();
    try b.entry("barrier_id", @as(u32, 1));
    try b.beginEntry("position", "(iiii)");
    try b.put(.{ @as(i32, 0), @as(i32, 0), @as(i32, 0), @as(i32, 1079) });
    try b.endEntry();
    try b.endVardict();
    try b.endArray();
    try testing.expectEqualStrings("ua{sv}aa{sv}", b.signature());

    var r = try b.reader();
    try testing.expectEqual(@as(u32, 0), try r.readU32());
    var d = try r.enterVardict();
    try testing.expectEqual(@as(?u32, 3), try d.get("zone_set", u32));
    try testing.expectEqualStrings("tok", (try d.get("restore_token", []const u8)).?);
    try testing.expectEqualStrings("/org/freedesktop/portal/desktop/session/1_42/x", (try d.get("session_handle", []const u8)).?);
    const cp = (try d.get("cursor_position", struct { x: f64, y: f64 })).?;
    try testing.expectEqual(@as(f64, 20.25), cp.y);
    var zr = (try d.find("zones")).?;
    var zones = try zr.enterArray();
    const z0 = try zones.read(Zone);
    const z1 = try zones.read(Zone);
    try testing.expect(zones.atEnd());
    try testing.expectEqual(@as(u32, 1920), z0.w);
    try testing.expectEqual(@as(i32, -10), z1.y);
    var fb = (try d.find("failed_barriers")).?;
    var fa = try fb.enterArray();
    try testing.expectEqual(@as(u32, 4), try fa.readU32());
    try testing.expect(fa.atEnd());
    var keys: usize = 0;
    while (try d.next()) |_| keys += 1;
    try testing.expectEqual(@as(usize, 6), keys);
    var outer = try r.enterArray();
    var bd = try outer.enterVardict();
    try testing.expectEqual(@as(?u32, 1), try bd.get("barrier_id", u32));
    try testing.expect(outer.atEnd());
    try testing.expect(r.atEnd());
}

test "big-endian message parses" {
    const m = try Message.parse(be_signal);
    try testing.expectEqual(Endian.big, m.endian);
    try testing.expectEqual(MessageType.signal, m.type);
    try testing.expectEqual(@as(u32, 5), m.serial);
    try testing.expectEqualStrings("/a", m.path.?);
    try testing.expectEqualStrings("b.c", m.interface.?);
    try testing.expectEqualStrings("D", m.member.?);
    var r = m.body();
    try testing.expectEqual(@as(u32, 0x01020304), try r.readU32());
    // The same signal encoded little-endian carries the same content.
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.uint32(0x01020304);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeMessage(testing.allocator, &out, .{ .type = .signal, .serial = 5, .path = "/a", .interface = "b.c", .member = "D" }, &b);
    try testing.expectEqual(be_signal.len, out.items.len);
    try testing.expectEqual(@as(u8, 'l'), out.items[0]);
    const l = try Message.parse(out.items);
    try testing.expectEqualStrings("D", l.member.?);
    try testing.expectEqual(be_signal[16..].len, out.items[16..].len);
}

test "Builder copies an opaque value (restore_data) from a big-endian body" {
    // a{sv}-free BE body "v" = <(su) ("x", 258)>.
    const body = "\x04(su)\x00" ++ "\x00\x00" ++ "\x00\x00\x00\x01x\x00" ++ "\x00\x00" ++ "\x00\x00\x01\x02";
    var r = try Reader.init(body, "v", .big, 0);
    var saved = Builder.init(testing.allocator);
    defer saved.deinit();
    try saved.appendFrom(&r);
    try testing.expect(r.atEnd());
    try expectBody(&saved, "v", "\x04(su)\x00" ++ "\x00\x00" ++ "\x01\x00\x00\x00x\x00" ++ "\x00\x00" ++ "\x02\x01\x00\x00");
    var again = try saved.reader();
    var v = try again.enterVariant();
    const t = try v.read(struct { s: []const u8, u: u32 });
    try testing.expectEqual(@as(u32, 258), t.u);
}

test "Builder rejects type errors and unbalanced containers" {
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginArray("u");
    try testing.expectError(error.SignatureMismatch, b.string("x"));
    try testing.expectError(error.Unbalanced, b.endStruct());
    try b.endArray();
    try testing.expectError(error.SignatureMismatch, b.beginDictEntry());
    try testing.expectError(error.InvalidSignature, b.beginArray("{sv}x"));
    try testing.expectError(error.InvalidSignature, b.beginVariant("ss"));
    try testing.expectError(error.InvalidSignature, b.beginArray("{vs}"));
    try b.beginVariant("i");
    try testing.expectError(error.Unbalanced, b.endVariant());
    try b.int32(1);
    try testing.expectError(error.SignatureMismatch, b.int32(2));
    try b.endVariant();
    try b.beginStruct();
    try testing.expectError(error.InvalidSignature, b.endStruct());
    b.reset();
    try b.beginArray("(us)");
    try b.beginStruct();
    try b.uint32(1);
    try testing.expectError(error.Unbalanced, b.endStruct());
    try b.string("s");
    try b.endStruct();
    try b.endArray();
    try testing.expectEqualStrings("a(us)", b.signature());
    try testing.expectError(error.InvalidString, b.string("a\x00b"));
    try testing.expectError(error.InvalidObjectPath, b.objectPath("/a//b"));
    try testing.expectError(error.InvalidObjectPath, b.objectPath("a"));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    b.reset();
    try b.beginStruct();
    try testing.expectError(error.Unbalanced, encodeMessage(testing.allocator, &out, .{ .type = .signal, .serial = 1, .path = "/", .interface = "a.b", .member = "C" }, &b));
    try testing.expectError(error.MissingField, encodeMessage(testing.allocator, &out, .{ .type = .signal, .serial = 1, .path = "/" }, null));
}

test "Builder: fd values are indexes into the body's fd list" {
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.byte(0);
    try b.fd(7);
    try b.fd(3);
    try expectBody(&b, "yhh", "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x01\x00\x00\x00");
    try testing.expectEqualSlices(posix.fd_t, &.{ 7, 3 }, b.fds.items);
    var r = try b.reader();
    _ = try r.readByte();
    try testing.expectEqual(@as(u32, 0), try r.readFdIndex());
    try testing.expectEqual(@as(u32, 1), try r.readFdIndex());
}

test "signature validation" {
    try validateSignature("");
    try validateSignature("ua{sv}aa{sv}(dd)a(uuii)vh");
    for ([_][]const u8{ "(", ")", "()", "a", "{sv}", "a{vs}", "a{s}", "a{svv}", "(a)", "z", "a{sv", "aa" }) |s|
        try testing.expectError(error.InvalidSignature, validateSignature(s));
    try testing.expectError(error.TooDeep, validateSignature("a" ** 33 ++ "y"));
    try validateSignature("a" ** 32 ++ "y");
    try testing.expectError(error.TooDeep, validateSignature("(" ** 33 ++ "y" ++ ")" ** 33));
    try validateSignature("(" ** 32 ++ "y" ++ ")" ** 32);
    try testing.expectError(error.InvalidSignature, validateSignature("y" ** 256));
}

fn nestedVariants(buf: []u8, n: usize) []const u8 {
    var i: usize = 0;
    for (0..n) |_| {
        @memcpy(buf[i..][0..3], "\x01v\x00");
        i += 3;
    }
    @memcpy(buf[i..][0..4], "\x01y\x00\x05");
    return buf[0 .. i + 4];
}

test "malformed: nesting depth through variants is bounded" {
    var buf: [4096]u8 = undefined;
    var r = try Reader.init(nestedVariants(&buf, 63), "v", .little, 0);
    try r.skip();
    r = try Reader.init(nestedVariants(&buf, 64), "v", .little, 0);
    try testing.expectError(error.TooDeep, r.skip());
}

test "malformed bodies are rejected" {
    const R = struct {
        fn skipAll(data: []const u8, sig: []const u8) Error!void {
            var r = try Reader.init(data, sig, .little, 0);
            while (!r.atEnd()) try r.skip();
            if (r.pos != data.len) return error.InvalidLength;
        }
    };
    try R.skipAll("\x02\x00\x00\x00ab\x00", "s");
    try testing.expectError(error.InvalidString, R.skipAll("\x02\x00\x00\x00abc", "s")); // no NUL
    try testing.expectError(error.Truncated, R.skipAll("\x02\x00\x00\x00ab", "s"));
    try testing.expectError(error.InvalidString, R.skipAll("\x02\x00\x00\x00a\x00\x00", "s")); // interior NUL
    try testing.expectError(error.InvalidString, R.skipAll("\x02\x00\x00\x00\xff\xfe\x00", "s")); // UTF-8
    try testing.expectError(error.Truncated, R.skipAll("\xff\xff\xff\xff", "s"));
    try testing.expectError(error.InvalidBool, R.skipAll("\x02\x00\x00\x00", "b"));
    try testing.expectError(error.InvalidPadding, R.skipAll("\x01\xff\x00\x00\x05\x00\x00\x00", "yu"));
    try testing.expectError(error.InvalidObjectPath, R.skipAll("\x02\x00\x00\x00a/\x00", "o"));
    try testing.expectError(error.InvalidSignature, R.skipAll("\x01(\x00", "g"));
    try testing.expectError(error.InvalidSignature, R.skipAll("\x02uu\x00\x00\x00\x00\x00\x00\x00\x00\x00", "v"));
    try testing.expectError(error.TooLarge, R.skipAll("\xf0\xff\xff\xff", "ay"));
    try testing.expectError(error.Truncated, R.skipAll("\x10\x00\x00\x00\x01", "ay"));
    // Array length cutting an element in half.
    try testing.expectError(error.Truncated, R.skipAll("\x06\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00", "au"));
    // Element padding missing after the length of an empty array of 8-aligned elements.
    try testing.expectError(error.Truncated, R.skipAll("\x00\x00\x00\x00", "at"));
    try testing.expectError(error.InvalidFdIndex, R.skipAll("\x00\x00\x00\x00", "h"));
    try testing.expectError(error.SignatureMismatch, blk: {
        var r = try Reader.init("\x01\x00\x00\x00", "u", .little, 0);
        break :blk r.readString();
    });
}

test "malformed messages are rejected" {
    var m: [hello_golden.len]u8 = hello_golden.*;
    _ = try Message.parse(&m);
    for (0..hello_golden.len) |n| try testing.expect(std.meta.isError(Message.parse(hello_golden[0..n])));
    m[0] = 'x';
    try testing.expectError(error.InvalidHeader, Message.parse(&m));
    m = hello_golden.*;
    m[3] = 2; // protocol version
    try testing.expectError(error.InvalidHeader, Message.parse(&m));
    m = hello_golden.*;
    m[8] = 0; // serial 0
    try testing.expectError(error.InvalidHeader, Message.parse(&m));
    m = hello_golden.*;
    m[4] = 1; // body length beyond the data
    try testing.expectError(error.Truncated, Message.parse(&m));
    m = hello_golden.*;
    m[7] = 0x10; // 256 MiB body
    try testing.expectError(error.TooLarge, Message.parse(&m));
    m = hello_golden.*;
    m[127] = 1; // header padding must be zero
    try testing.expectError(error.InvalidPadding, Message.parse(&m));
    m = hello_golden.*;
    m[18] = 's'; // PATH field with the wrong variant type
    try testing.expectError(error.SignatureMismatch, Message.parse(&m));
    m = hello_golden.*;
    m[80] = 9; // MEMBER becomes UNIX_FDS with type s: wrong
    try testing.expectError(error.SignatureMismatch, Message.parse(&m));
    m = hello_golden.*;
    m[80] = 0x7f; // unknown field code: skipped, but then the method call lacks a member
    try testing.expectError(error.MissingField, Message.parse(&m));
    var big: [hello_golden.len + 8]u8 = undefined;
    @memcpy(big[0..hello_golden.len], hello_golden);
    @memset(big[hello_golden.len..], 0);
    try testing.expectError(error.InvalidLength, Message.parse(&big));
    big[4] = 4; // body of 4 bytes but no signature
    try testing.expectError(error.InvalidLength, Message.parse(big[0 .. hello_golden.len + 4]));
}

test "fuzz: mutated messages never crash the parser" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginVardict();
    try b.entry("zone_set", @as(u32, 3));
    try b.entry("cursor_position", .{ @as(f64, 1), @as(f64, 2) });
    try b.endVardict();
    try b.beginArray("(uuii)");
    try b.put(.{ @as(u32, 1), @as(u32, 2), @as(i32, 3), @as(i32, 4) });
    try b.endArray();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeMessage(testing.allocator, &out, .{ .type = .method_return, .serial = 9, .reply_serial = 3 }, &b);
    const seeds = [_][]const u8{ hello_golden, be_signal, out.items };
    var buf: [512]u8 = undefined;
    var accepted: usize = 0;
    for (seeds) |seed| {
        for (0..4000) |_| {
            const data = buf[0..seed.len];
            @memcpy(data, seed);
            for (0..rand.intRangeAtMost(usize, 1, 4)) |_| data[rand.uintLessThan(usize, data.len)] = rand.int(u8);
            const cut = if (rand.boolean()) data.len else rand.uintLessThan(usize, data.len + 1);
            if (Message.parse(data[0..cut])) |msg| {
                var r = msg.body();
                while (!r.atEnd()) r.skip() catch break;
                accepted += 1;
            } else |_| {}
        }
    }
    try testing.expect(accepted > 0);
}

test "address parsing" {
    var a = try parseAddress("unix:path=/run/user/1000/bus");
    try testing.expectEqualStrings("/run/user/1000/bus", a.name());
    try testing.expect(!a.abstract);
    try testing.expectEqual(@as(posix.socklen_t, @sizeOf(posix.sockaddr.un)), a.sockaddrLen());
    a = try parseAddress("unix:path=/tmp/b%2cus,guid=0123abcd");
    try testing.expectEqualStrings("/tmp/b,us", a.name());
    a = try parseAddress("unix:abstract=/tmp/dbus-XYZ,guid=1");
    try testing.expect(a.abstract);
    try testing.expectEqual(@as(u8, 0), a.path[0]);
    try testing.expectEqualStrings("/tmp/dbus-XYZ", a.name());
    try testing.expectEqual(@as(posix.socklen_t, @intCast(@offsetOf(posix.sockaddr.un, "path") + 1 + 13)), a.sockaddrLen());
    a = try parseAddress("tcp:host=localhost,port=1;unix:runtime=yes;unix:guid=x,path=/second");
    try testing.expectEqualStrings("/second", a.name());
    try testing.expectError(error.NoUnixAddress, parseAddress("tcp:host=x"));
    try testing.expectError(error.InvalidAddress, parseAddress("unix:path=/a%2"));
    try testing.expectError(error.InvalidAddress, parseAddress("unix:path="));
    try testing.expectError(error.NameTooLong, parseAddress("unix:path=/" ++ "x" ** 107));
    _ = try parseAddress("unix:path=/" ++ "x" ** 106);
    a = try sessionAddress(null, "/run/user/7");
    try testing.expectEqualStrings("/run/user/7/bus", a.name());
    a = try sessionAddress("", "/run/user/7");
    try testing.expectEqualStrings("/run/user/7/bus", a.name());
    a = try sessionAddress("unix:path=/x", "/run/user/7");
    try testing.expectEqualStrings("/x", a.name());
    try testing.expectError(error.NoUnixAddress, sessionAddress(null, null));
}

test "cmsg parsing: SCM_RIGHTS fds in order, other messages skipped" {
    var buf: [256]u8 align(@alignOf(usize)) = [_]u8{0} ** 256;
    // A non-rights message (SCM_CREDENTIALS, 12 bytes of data) first, then rights with 2 fds.
    std.mem.writeInt(usize, buf[0..@sizeOf(usize)], cmsg_hdr_len + 12, native_endian);
    std.mem.writeInt(i32, buf[@sizeOf(usize)..][0..4], linux.SOL.SOCKET, native_endian);
    std.mem.writeInt(i32, buf[@sizeOf(usize) + 4 ..][0..4], 2, native_endian);
    const off = cmsgSpace(12);
    const fake = [_]posix.fd_t{ 1000, 1001 };
    const n = buildRights(buf[off..], &fake);
    var out: [4]posix.fd_t = undefined;
    try testing.expectEqual(@as(usize, 2), collectFds(buf[0 .. off + n], &out));
    try testing.expectEqualSlices(posix.fd_t, &fake, out[0..2]);
    // A header claiming more than the buffer holds ends the walk.
    std.mem.writeInt(usize, buf[0..@sizeOf(usize)], 4096, native_endian);
    try testing.expectEqual(@as(usize, 0), collectFds(buf[0 .. off + n], &out));
    try testing.expectEqual(@as(usize, 0), collectFds(buf[0..3], &out));
}

fn readAvail(fd: posix.fd_t, buf: []u8) []u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.read(fd, buf[n..].ptr, buf.len - n);
        if (linux.E.init(rc) != .SUCCESS or rc == 0) break;
        n += rc;
    }
    return buf[0..n];
}

fn writeRaw(fd: posix.fd_t, data: []const u8) !void {
    const rc = linux.write(fd, data.ptr, data.len);
    if (linux.E.init(rc) != .SUCCESS or rc != data.len) return error.WriteFailed;
}

/// Client on one end, raw socket on the other, driven through the handshake by hand.
fn rawHandshake(client: *Conn, peer: posix.fd_t) !void {
    var buf: [512]u8 = undefined;
    try client.flush();
    var dec: [16]u8 = undefined;
    const uid = try std.fmt.bufPrint(&dec, "{d}", .{linux.getuid()});
    var hex: [32]u8 = undefined;
    for (uid, 0..) |c, i| _ = try std.fmt.bufPrint(hex[i * 2 ..][0..2], "{x:0>2}", .{c});
    var want: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "\x00AUTH EXTERNAL {s}\r\n", .{hex[0 .. uid.len * 2]}), readAvail(peer, &buf));
    try writeRaw(peer, "OK 00112233445566778899aabbccddeeff\r\n");
    try client.onReadable();
    try client.flush();
    try testing.expectEqualStrings("NEGOTIATE_UNIX_FD\r\n", readAvail(peer, &buf));
    try testing.expectEqual(State.auth, client.state);
    try writeRaw(peer, "AGREE_UNIX_FD\r\n");
    try client.onReadable();
    try client.flush();
    try testing.expectEqualSlices(u8, "BEGIN\r\n" ++ hello_golden, readAvail(peer, &buf));
    try testing.expectEqual(State.hello, client.state);
    // Hello reply: ":1.9", reply_serial 1.
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.string(":1.9");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeMessage(testing.allocator, &out, .{ .type = .method_return, .serial = 1, .reply_serial = 1, .sender = bus_name }, &b);
    try writeRaw(peer, out.items);
    try client.onReadable();
}

test "SASL: exact client bytes, then Hello" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    try testing.expect(c.isReady());
    try testing.expect(c.unix_fds);
    try testing.expectEqualStrings(":1.9", c.uniqueName().?);
    try testing.expectEqualStrings("00112233445566778899aabbccddeeff", c.guid());
}

test "SASL: rejection and an error reply to Hello fail the connection" {
    var sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    try c.flush();
    try writeRaw(sp[1], "REJECTED EXTERNAL\r\n");
    try testing.expectError(error.AuthFailed, c.onReadable());
    try testing.expectEqual(State.failed, c.state);
    try testing.expectError(error.Disconnected, c.flush());
    c.deinit();
    closeFd(sp[1]);

    // Peer without fd support: ERROR to NEGOTIATE_UNIX_FD is fine, then Hello fails.
    sp = try socketPair();
    defer closeFd(sp[1]);
    c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    var buf: [512]u8 = undefined;
    try c.flush();
    _ = readAvail(sp[1], &buf);
    try writeRaw(sp[1], "OK 1234\r\nERROR\r\n");
    try c.onReadable();
    try testing.expect(!c.unix_fds);
    try testing.expectEqual(State.hello, c.state);
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try testing.expectError(error.FdsNotSupported, blk: {
        try b.fd(0);
        break :blk c.call("a.b", "/", null, "M", &b);
    });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeMessage(testing.allocator, &out, .{ .type = .@"error", .serial = 1, .reply_serial = 1, .error_name = "org.freedesktop.DBus.Error.AccessDenied" }, null);
    try writeRaw(sp[1], out.items);
    try testing.expectError(error.AuthFailed, c.onReadable());
}

test "TestServer: handshake, AddMatch, call, reply, error, signal" {
    const sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    var srv = try TestServer.init(testing.allocator, sp[1]);
    defer srv.deinit();
    try testing.expectError(error.NotReady, c.call("a.b", "/", null, "M", null));
    try pump(&c, &srv);
    try testing.expect(c.isReady());
    try testing.expectEqualStrings(":1.42", c.uniqueName().?);
    try testing.expectEqual(@as(u32, 1), srv.hello_count);
    try testing.expect(srv.conn.unix_fds);

    const rule = "type='signal',interface='org.freedesktop.portal.Request'";
    const ms = try c.addMatch(rule);
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.beginVardict();
    try b.entry("handle_token", "t1");
    try b.endVardict();
    const cs = try c.call("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.InputCapture", "CreateSession2", &b);
    try pump(&c, &srv);
    try testing.expectEqual(@as(usize, 1), srv.match_rules.items.len);
    try testing.expectEqualStrings(rule, srv.match_rules.items[0]);
    var m = (try c.nextMessage()).?;
    try testing.expect(m.isReplyTo(ms));
    m.deinit();

    var call_msg = srv.nextMessage().?;
    defer call_msg.deinit();
    try testing.expectEqual(cs, call_msg.serial);
    try testing.expectEqualStrings("CreateSession2", call_msg.member.?);
    try testing.expectEqualStrings("org.freedesktop.portal.InputCapture", call_msg.interface.?);
    try testing.expectEqualStrings("/org/freedesktop/portal/desktop", call_msg.path.?);
    try testing.expectEqualStrings("org.freedesktop.portal.Desktop", call_msg.destination.?);
    var cr = call_msg.body();
    var cd = try cr.enterVardict();
    try testing.expectEqualStrings("t1", (try cd.get("handle_token", []const u8)).?);

    b.reset();
    try b.beginVardict();
    try b.entryObjectPath("session_handle", "/s/1");
    try b.entry("capabilities", @as(u32, 2));
    try b.endVardict();
    try srv.reply(&call_msg, &b);
    try srv.replyError(&call_msg, "org.example.Failed", "nope");
    b.reset();
    try b.uint32(0);
    try b.beginVardict();
    try b.endVardict();
    try srv.signal("/org/freedesktop/portal/desktop/request/1_42/t1", "org.freedesktop.portal.Request", "Response", &b);
    try pump(&c, &srv);

    m = (try c.nextMessage()).?;
    try testing.expect(m.isReplyTo(cs));
    try testing.expectEqual(MessageType.method_return, m.type);
    try testing.expectEqualStrings(":1.7", m.sender.?);
    var rr = m.body();
    var rd = try rr.enterVardict();
    try testing.expectEqualStrings("/s/1", (try rd.get("session_handle", []const u8)).?);
    try testing.expectEqual(@as(?u32, 2), try rd.get("capabilities", u32));
    m.deinit();
    m = (try c.nextMessage()).?;
    try testing.expect(m.isReplyTo(cs));
    try testing.expectEqualStrings("org.example.Failed", m.error_name.?);
    try testing.expectEqualStrings("nope", m.errorText().?);
    m.deinit();
    m = (try c.nextMessage()).?;
    try testing.expect(m.is("org.freedesktop.portal.Request", "Response"));
    var sr = m.body();
    try testing.expectEqual(@as(u32, 0), try sr.readU32());
    m.deinit();
    try testing.expectEqual(@as(?Message, null), try c.nextMessage());
}

test "Peer.Ping gets an automatic reply; other calls get UnknownMethod" {
    const sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    var srv = try TestServer.init(testing.allocator, sp[1]);
    defer srv.deinit();
    try pump(&c, &srv);
    const ping = try srv.callClient("/", peer_interface, "Ping", 0, null);
    const other = try srv.callClient("/x", "org.example.Iface", "Frob", 0, null);
    _ = try srv.callClient("/", peer_interface, "Ping", flag_no_reply_expected, null);
    const ping2 = try srv.callClient("/", null, "Ping", 0, null);
    try pump(&c, &srv);
    try testing.expectEqual(@as(?Message, null), try c.nextMessage()); // calls are not delivered
    var m = srv.nextMessage().?;
    try testing.expect(m.isReplyTo(ping));
    try testing.expectEqual(MessageType.method_return, m.type);
    try testing.expectEqualStrings(":1.7", m.destination.?);
    m.deinit();
    m = srv.nextMessage().?;
    try testing.expect(m.isReplyTo(other));
    try testing.expectEqualStrings(error_unknown_method, m.error_name.?);
    m.deinit();
    m = srv.nextMessage().?;
    try testing.expect(m.isReplyTo(ping2));
    m.deinit();
    try testing.expectEqual(@as(?Message, null), srv.nextMessage());
}

fn pipe() ![2]posix.fd_t {
    var p: [2]i32 = undefined;
    if (linux.E.init(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.PipeFailed;
    return p;
}

test "fd passing: client to service and service to client" {
    const sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    var srv = try TestServer.init(testing.allocator, sp[1]);
    defer srv.deinit();
    try pump(&c, &srv);

    const p = try pipe();
    defer closeFd(p[0]);
    defer closeFd(p[1]);
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.string("first");
    try b.fd(p[1]);
    _ = try c.call("x.y", "/", "x.y", "TakeFd", &b);
    try pump(&c, &srv);
    var m = srv.nextMessage().?;
    defer m.deinit();
    try testing.expectEqual(@as(u32, 1), m.unix_fds);
    var r = m.body();
    try testing.expectEqualStrings("first", try r.readString());
    const idx = try r.readFdIndex();
    const got = m.takeFd(idx).?;
    try testing.expectEqual(@as(?posix.fd_t, null), m.takeFd(idx));
    try testing.expect(got != p[1]);
    // Received with MSG_CMSG_CLOEXEC.
    try testing.expect(linux.fcntl(got, linux.F.GETFD, 0) & linux.FD_CLOEXEC != 0);
    try writeRaw(got, "hi");
    closeFd(got);
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("hi", readAvail(p[0], &buf));
    // The caller's fd stays open.
    try writeRaw(p[1], "x");
    try testing.expectEqualStrings("x", readAvail(p[0], &buf));

    // ConnectToEIS-style reply carrying an fd (h).
    const q = try pipe();
    defer closeFd(q[0]);
    b.reset();
    try b.fd(q[1]);
    try srv.reply(&m, &b);
    closeFd(q[1]);
    try pump(&c, &srv);
    var rep = (try c.nextMessage()).?;
    defer rep.deinit();
    var rb = rep.body();
    const eis = rep.takeFd(try rb.readFdIndex()).?;
    try writeRaw(eis, "eis");
    closeFd(eis);
    try testing.expectEqualStrings("eis", readAvail(q[0], &buf));
}

test "received fds nobody takes are closed" {
    const sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    var srv = try TestServer.init(testing.allocator, sp[1]);
    defer srv.deinit();
    try pump(&c, &srv);
    const p = try pipe();
    defer closeFd(p[0]);
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.fd(p[1]);
    try b.fd(p[1]);
    try srv.signal("/", "a.b", "Fds", &b);
    try srv.signal("/", "a.b", "Fds", &b);
    closeFd(p[1]);
    try pump(&c, &srv);
    var buf: [8]u8 = undefined;
    // Still open somewhere (in the client): read would block, not EOF.
    try testing.expectEqual(@as(usize, @bitCast(@as(isize, -@as(isize, @intFromEnum(linux.E.AGAIN))))), linux.read(p[0], &buf, 1));
    var m = (try c.nextMessage()).?;
    try testing.expectEqual(@as(u8, 2), m.n_fds);
    m.deinit(); // not taken: closed
    // The second message is still unread: Conn.deinit closes its fds.
    c.deinit();
    try testing.expectEqual(@as(usize, 0), linux.read(p[0], &buf, 1));
}

test "messages split across reads and several per read" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeMessage(testing.allocator, &out, .{ .type = .signal, .serial = 2, .path = "/a", .interface = "b.c", .member = "One" }, null);
    try out.appendSlice(testing.allocator, be_signal);
    for (out.items, 0..) |byte_, i| {
        try writeRaw(sp[1], &.{byte_});
        try c.onReadable();
        if (i + 1 < out.items.len - be_signal.len) try testing.expectEqual(@as(usize, 0), c.inbox.items.len);
    }
    var m = (try c.nextMessage()).?;
    try testing.expectEqualStrings("One", m.member.?);
    m.deinit();
    m = (try c.nextMessage()).?;
    try testing.expectEqualStrings("D", m.member.?);
    m.deinit();
    // Several in one read, with a small inbox: nextMessage keeps parsing buffered data.
    var c2_out: std.ArrayList(u8) = .empty;
    defer c2_out.deinit(testing.allocator);
    for (0..5) |_| try c2_out.appendSlice(testing.allocator, be_signal);
    c.opts.max_inbox = 2;
    try writeRaw(sp[1], c2_out.items);
    try c.onReadable();
    try testing.expectEqual(@as(usize, 2), c.inbox.items.len);
    var n: usize = 0;
    while (try c.nextMessage()) |mm| {
        var x = mm;
        x.deinit();
        n += 1;
    }
    try testing.expectEqual(@as(usize, 5), n);
    // The byte limit pauses parsing the same way.
    c.opts.max_inbox = 100;
    c.opts.max_inbox_bytes = 1;
    try writeRaw(sp[1], c2_out.items);
    try c.onReadable();
    try testing.expectEqual(@as(usize, 1), c.inbox.items.len);
    n = 0;
    while (try c.nextMessage()) |mm| {
        var x = mm;
        x.deinit();
        n += 1;
    }
    try testing.expectEqual(@as(usize, 5), n);
    try testing.expectEqual(@as(usize, 0), c.inbox_bytes);
}

test "protocol violations fail the connection" {
    // Longer than the protocol maximum (128 MiB): cannot be skipped.
    var sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{ .max_message = 4096 });
    try rawHandshake(&c, sp[1]);
    var hdr = "l\x04\x00\x01" ++ "\x00\x00\x00\x08" ++ "\x02\x00\x00\x00" ++ "\x00\x00\x00\x00";
    try writeRaw(sp[1], hdr);
    try testing.expectError(error.TooLarge, c.onReadable());
    try testing.expectEqual(State.failed, c.state);
    c.deinit();
    closeFd(sp[1]);

    // UNIX_FDS claims an fd that never came.
    sp = try socketPair();
    c = try Conn.fromFd(testing.allocator, sp[0], .{});
    try rawHandshake(&c, sp[1]);
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.fd(0);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeMessage(testing.allocator, &out, .{ .type = .signal, .serial = 2, .path = "/a", .interface = "b.c", .member = "F" }, &b);
    try writeRaw(sp[1], out.items);
    try testing.expectError(error.ProtocolError, c.onReadable());
    c.deinit();
    closeFd(sp[1]);

    // Garbage, and the peer hanging up.
    sp = try socketPair();
    c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    hdr = "x" ** 16;
    try writeRaw(sp[1], hdr);
    try testing.expectError(error.InvalidHeader, c.onReadable());
    closeFd(sp[1]);
}

test "peer hangup is reported" {
    const sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    closeFd(sp[1]);
    try testing.expectError(error.Disconnected, c.onReadable());
}

test "writing to a closed peer reports Disconnected (MSG_NOSIGNAL, no SIGPIPE)" {
    const sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    closeFd(sp[1]);
    // Zig's start code ignores SIGPIPE; restore the default so a missing MSG_NOSIGNAL kills the run.
    const dfl = posix.Sigaction{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    var old: posix.Sigaction = undefined;
    posix.sigaction(posix.SIG.PIPE, &dfl, &old);
    defer posix.sigaction(posix.SIG.PIPE, &old, null);
    _ = try c.call("a.b", "/", null, "M", null);
    try testing.expectError(error.Disconnected, c.flush());
    try testing.expectEqual(State.failed, c.state);
}

/// sendmsg `bytes` with `fds` attached (SCM_RIGHTS on the first byte).
fn sendFds(sock: posix.fd_t, bytes: []const u8, fds: []const posix.fd_t) !void {
    var cbuf: [cmsgSpace(max_fds_per_read * 4)]u8 align(@alignOf(usize)) = undefined;
    const iov = [1]posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const mh = linux.msghdr_const{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &cbuf, .controllen = buildRights(&cbuf, fds), .flags = 0 };
    if (linux.sendmsg(sock, &mh, linux.MSG.NOSIGNAL) != bytes.len) return error.WriteFailed;
}

/// True when every copy of the pipe's write end is closed (read gives EOF, not EAGAIN).
fn pipeClosed(rd: posix.fd_t) bool {
    var buf: [1]u8 = undefined;
    return linux.read(rd, &buf, 1) == 0;
}

/// A signal /a b.c.<member> whose UNIX_FDS field is `n_fds` (no `h` in the body).
fn signalWithFdCount(out: *std.ArrayList(u8), serial: u32, member: []const u8, n_fds: usize) !void {
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.fds.appendNTimes(testing.allocator, -1, n_fds);
    try encodeMessage(testing.allocator, out, .{ .type = .signal, .serial = serial, .path = "/a", .interface = "b.c", .member = member }, &b);
}

test "a read with more than max_fds fds: closed on arrival, its message dropped, connection kept" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    const p = try pipe();
    defer closeFd(p[0]);
    var fds: [max_fds + 4]posix.fd_t = undefined;
    @memset(&fds, p[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try signalWithFdCount(&out, 2, "Many", fds.len);
    // The first byte carries the fds; the rest of the message comes later.
    try sendFds(sp[1], out.items[0..1], &fds);
    closeFd(p[1]);
    try c.onReadable();
    try testing.expect(pipeClosed(p[0])); // closed at once, not held for the message
    try signalWithFdCount(&out, 3, "After", 0);
    try writeRaw(sp[1], out.items[1..]);
    try c.onReadable();
    var m = (try c.nextMessage()).?;
    defer m.deinit();
    try testing.expectEqualStrings("After", m.member.?);
    try testing.expectEqual(@as(u32, 1), c.dropped_messages);
    try testing.expectEqual(State.ready, c.state);
}

test "a message declaring more than max_fds fds is dropped, not fatal" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    const p = try pipe();
    defer closeFd(p[0]);
    var fds: [max_fds]posix.fd_t = undefined;
    @memset(&fds, p[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // UNIX_FDS = 17 with 16 fds attached.
    try signalWithFdCount(&out, 2, "Many", max_fds + 1);
    try testing.expectError(error.TooManyFds, Message.parse(out.items));
    try sendFds(sp[1], out.items, &fds);
    closeFd(p[1]);
    out.clearRetainingCapacity();
    try signalWithFdCount(&out, 3, "After", 0);
    try writeRaw(sp[1], out.items);
    try c.onReadable();
    var m = (try c.nextMessage()).?;
    defer m.deinit();
    try testing.expectEqualStrings("After", m.member.?);
    try testing.expectEqual(@as(u32, 1), c.dropped_messages);
    try testing.expect(pipeClosed(p[0]));
}

test "a message whose fds were closed on arrival is dropped" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    const p = try pipe();
    defer closeFd(p[0]);
    var fds: [max_fds + 1]posix.fd_t = undefined;
    @memset(&fds, p[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try signalWithFdCount(&out, 2, "One", 1); // declares 1, 17 came with it
    try sendFds(sp[1], out.items, &fds);
    closeFd(p[1]);
    out.clearRetainingCapacity();
    try signalWithFdCount(&out, 3, "After", 0);
    try writeRaw(sp[1], out.items);
    try c.onReadable();
    var m = (try c.nextMessage()).?;
    defer m.deinit();
    try testing.expectEqualStrings("After", m.member.?);
    try testing.expectEqual(@as(u32, 1), c.dropped_messages);
}

test "received fds are bounded across reads" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    errdefer c.deinit();
    try rawHandshake(&c, sp[1]);
    const p = try pipe();
    defer closeFd(p[0]);
    var fds: [max_fds]posix.fd_t = undefined;
    @memset(&fds, p[1]);
    // Five partial-message bytes, each with 16 fds: together more than may wait for a message.
    for ([_][]const u8{ "l", "\x04", "\x00", "\x01", "\x00" }) |byte_| try sendFds(sp[1], byte_, &fds);
    closeFd(p[1]);
    try testing.expectError(error.ProtocolError, c.onReadable());
    c.deinit(); // closes the first 64; the last batch was closed when refused
    try testing.expect(pipeClosed(p[0]));
}

test "fds go to the message whose first byte they came with; unclaimed ones are closed" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    const a = try pipe();
    defer closeFd(a[0]);
    const b = try pipe();
    defer closeFd(b[0]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // X declares no fds but carries a; Y declares one and carries b.
    try signalWithFdCount(&out, 2, "X", 0);
    try sendFds(sp[1], out.items, &.{a[1]});
    out.clearRetainingCapacity();
    try signalWithFdCount(&out, 3, "Y", 1);
    try sendFds(sp[1], out.items, &.{b[1]});
    closeFd(a[1]);
    closeFd(b[1]);
    try c.onReadable();
    try testing.expect(pipeClosed(a[0])); // X's stray fd: closed, not given to Y
    var x = (try c.nextMessage()).?;
    try testing.expectEqual(@as(u8, 0), x.n_fds);
    x.deinit();
    var y = (try c.nextMessage()).?;
    defer y.deinit();
    const f = y.takeFd(0).?;
    try writeRaw(f, "b");
    closeFd(f);
    var buf: [4]u8 = undefined;
    try testing.expectEqualStrings("b", readAvail(b[0], &buf));
    try testing.expectEqual(@as(usize, 0), c.in_fds.items.len);

    // Stray fds are closed as their message is handled: they never pile up.
    const e = try pipe();
    defer closeFd(e[0]);
    for (0..max_pending_fds + 8) |i| {
        out.clearRetainingCapacity();
        try signalWithFdCount(&out, @intCast(10 + i), "S", 0);
        try sendFds(sp[1], out.items, &.{e[1]});
        try c.onReadable();
        var s = (try c.nextMessage()).?;
        s.deinit();
    }
    closeFd(e[1]);
    try testing.expectEqual(@as(usize, 0), c.in_fds.items.len);
    try testing.expect(pipeClosed(e[0]));

    // A message declaring an fd that came with an earlier message: protocol error.
    const d = try pipe();
    defer closeFd(d[0]);
    out.clearRetainingCapacity();
    try signalWithFdCount(&out, 4, "X", 0);
    try sendFds(sp[1], out.items, &.{d[1]});
    closeFd(d[1]);
    out.clearRetainingCapacity();
    try signalWithFdCount(&out, 5, "Y", 1);
    try writeRaw(sp[1], out.items);
    try testing.expectError(error.ProtocolError, c.onReadable());
    try testing.expect(pipeClosed(d[0]));
}

test "fds that arrive after the first byte of their message are refused" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    const p = try pipe();
    defer closeFd(p[0]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try signalWithFdCount(&out, 2, "Y", 1);
    try writeRaw(sp[1], out.items[0..8]);
    try c.onReadable();
    try sendFds(sp[1], out.items[8..], &.{p[1]});
    closeFd(p[1]);
    try testing.expectError(error.ProtocolError, c.onReadable());
    try testing.expect(pipeClosed(p[0]));
}

test "a message longer than max_message is skipped by its length; its fds are closed" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{ .max_message = 4096 });
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    const p = try pipe();
    defer closeFd(p[0]);
    var big: [10000]u8 = undefined;
    @memset(&big, 'x');
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.string(&big);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeMessage(testing.allocator, &out, .{ .type = .signal, .serial = 2, .path = "/a", .interface = "b.c", .member = "Big" }, &b);
    try sendFds(sp[1], out.items[0..100], &.{p[1]});
    closeFd(p[1]);
    try c.onReadable();
    try testing.expectEqual(@as(u32, 1), c.dropped_messages);
    try writeRaw(sp[1], out.items[100..]);
    out.clearRetainingCapacity();
    try signalWithFdCount(&out, 3, "After", 0);
    try writeRaw(sp[1], out.items);
    try c.onReadable();
    var m = (try c.nextMessage()).?;
    defer m.deinit();
    try testing.expectEqualStrings("After", m.member.?);
    try testing.expectEqual(@as(?Message, null), try c.nextMessage());
    try testing.expect(pipeClosed(p[0]));
    try testing.expectEqual(@as(u64, 0), c.skip_left);
    try testing.expect(c.in.items.len - c.in_head == 0); // nothing of it was kept
}

test "automatic replies are dropped when the output is backed up" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{ .max_out = 4096 });
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (0..100) |i| try encodeMessage(testing.allocator, &out, .{ .type = .method_call, .serial = @intCast(i + 2), .path = "/", .interface = "x.Y", .member = "Frob", .sender = ":1.5" }, null);
    try writeRaw(sp[1], out.items);
    try c.onReadable(); // never flushed
    try testing.expectEqual(State.ready, c.state);
    try testing.expect(c.dropped_replies > 0);
    // At most one reply above the high-water mark: room is left for our own calls.
    try testing.expect(c.out.items.len - c.out_head < 4096 / 2 + 256);
    _ = try c.call("a.b", "/", "a.b", "M", null);

    // A reply that does not fit at all is dropped too.
    var buf: [8192]u8 = undefined;
    try c.flush();
    _ = readAvail(sp[1], &buf);
    c.opts.max_out = 64;
    c.dropped_replies = 0;
    out.clearRetainingCapacity();
    try encodeMessage(testing.allocator, &out, .{ .type = .method_call, .serial = 500, .path = "/", .interface = "x.Y", .member = "Frob", .sender = ":1.5" }, null);
    try writeRaw(sp[1], out.items);
    try c.onReadable();
    try testing.expectEqual(@as(u32, 1), c.dropped_replies);
    try testing.expectEqual(State.ready, c.state);
}

test "onReadable reads at most max_read_per_call bytes" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{ .max_read_per_call = 4096 });
    defer c.deinit();
    try rawHandshake(&c, sp[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // Calls that need no reply: nothing reaches the inbox, so only the cap stops the reads.
    var n: usize = 0;
    while (out.items.len < 64 * 1024) : (n += 1) try encodeMessage(testing.allocator, &out, .{ .type = .method_call, .flags = flag_no_reply_expected, .serial = @intCast(n + 2), .path = "/", .member = "Frob" }, null);
    try writeRaw(sp[1], out.items);
    try c.onReadable();
    var peek: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), linux.recvfrom(c.fd, &peek, 1, linux.MSG.PEEK | linux.MSG.DONTWAIT, null, null));
    var rounds: usize = 1;
    while (linux.E.init(linux.recvfrom(c.fd, &peek, 1, linux.MSG.PEEK | linux.MSG.DONTWAIT, null, null)) == .SUCCESS) : (rounds += 1) try c.onReadable();
    try testing.expect(rounds >= 16);
    try testing.expectEqual(State.ready, c.state);
    try testing.expectEqual(@as(usize, 0), c.in.items.len - c.in_head);
}

test "string length 0xffffffff is Truncated (no n + 1 overflow on 32-bit)" {
    var r = try Reader.init("\xff\xff\xff\xff" ++ "abcd", "s", .little, 0);
    try testing.expectError(error.Truncated, r.readString());
    r = try Reader.init("\xff\xff\xff\xff", "o", .little, 0);
    try testing.expectError(error.Truncated, r.readObjectPath());
}

test "SASL: auth lines are bounded" {
    var sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    try c.flush();
    // No line end within max_auth_line bytes.
    try writeRaw(sp[1], "OK " ++ "a" ** 600);
    try testing.expectError(error.AuthFailed, c.onReadable());
    c.deinit();
    closeFd(sp[1]);

    // A complete line that is too long (it would otherwise be an acceptable ERROR).
    sp = try socketPair();
    defer closeFd(sp[1]);
    c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    try c.flush();
    try writeRaw(sp[1], "OK 1234\r\n");
    try c.onReadable();
    try writeRaw(sp[1], "ERROR " ++ "a" ** 600 ++ "\r\n");
    try testing.expectError(error.AuthFailed, c.onReadable());
}

test "fds during auth or without fd negotiation fail the connection and are closed" {
    const p = try pipe();
    defer closeFd(p[0]);
    // Client: fds with the server's OK line.
    var sp = try socketPair();
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    try c.flush();
    try sendFds(sp[1], "OK 1234\r\n", &.{p[1]});
    try testing.expectError(error.ProtocolError, c.onReadable());
    c.deinit();
    closeFd(sp[1]);

    // Server role: fd passing negotiated, but fds before BEGIN.
    sp = try socketPair();
    var s = try Conn.serverFromFd(testing.allocator, sp[1], .{});
    var dec: [16]u8 = undefined;
    const uid = try std.fmt.bufPrint(&dec, "{d}", .{linux.getuid()});
    var line: [80]u8 = undefined;
    var n: usize = (try std.fmt.bufPrint(&line, "\x00AUTH EXTERNAL ", .{})).len;
    for (uid) |ch| n += (try std.fmt.bufPrint(line[n..], "{x:0>2}", .{ch})).len;
    try writeRaw(sp[0], line[0..n]);
    try writeRaw(sp[0], "\r\nNEGOTIATE_UNIX_FD\r\n");
    try s.onReadable();
    try testing.expect(s.unix_fds);
    try testing.expectEqual(State.auth, s.state);
    try sendFds(sp[0], "BEGIN\r\n", &.{p[1]});
    try testing.expectError(error.ProtocolError, s.onReadable());
    s.deinit();
    closeFd(sp[0]);

    // Client without fd passing (ERROR to NEGOTIATE_UNIX_FD) receiving an fd later.
    sp = try socketPair();
    defer closeFd(sp[1]);
    c = try Conn.fromFd(testing.allocator, sp[0], .{});
    try c.flush();
    try writeRaw(sp[1], "OK 1234\r\nERROR\r\n");
    try c.onReadable();
    try testing.expectEqual(State.hello, c.state);
    try sendFds(sp[1], "l", &.{p[1]});
    closeFd(p[1]);
    try testing.expectError(error.ProtocolError, c.onReadable());
    c.deinit();
    try testing.expect(pipeClosed(p[0]));
}

test "an empty unique name in the Hello reply fails the connection" {
    const sp = try socketPair();
    defer closeFd(sp[1]);
    var c = try Conn.fromFd(testing.allocator, sp[0], .{});
    defer c.deinit();
    var buf: [512]u8 = undefined;
    try c.flush();
    _ = readAvail(sp[1], &buf);
    try writeRaw(sp[1], "OK 1234\r\nAGREE_UNIX_FD\r\n");
    try c.onReadable();
    try testing.expectEqual(State.hello, c.state);
    var b = Builder.init(testing.allocator);
    defer b.deinit();
    try b.string("");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeMessage(testing.allocator, &out, .{ .type = .method_return, .serial = 1, .reply_serial = 1, .sender = bus_name }, &b);
    try writeRaw(sp[1], out.items);
    try testing.expectError(error.ProtocolError, c.onReadable());
    try testing.expect(!c.isReady());
}

test "lint: no forbidden substrings in this file" {
    const src = @embedFile("dbus.zig");
    inline for (.{ ".bu" ++ "lk(", ".clear" ++ "Halt(", ".massStorage" ++ "Reset(", "linux.io" ++ "ctl(", "usbfs." ++ "Port", ".b" ++ "us." }) |bad|
        try testing.expect(std.mem.indexOf(u8, src, bad) == null);
}

test {
    testing.refAllDeclsRecursive(@This());
}
