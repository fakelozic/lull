//! Thin wrappers over Linux system calls, made directly (libc is linked only for dlopen).
//!
//! Zig errors carry no data, so the errno of the last failure is kept here for logs, per thread.

const std = @import("std");
pub const linux = std.os.linux;

pub const fd_t = linux.fd_t;

pub const Error = error{ NotFound, WouldBlock, Interrupted, AlreadyExists, Failed };

/// What the last failed call said, for logs.
pub threadlocal var last: linux.E = .SUCCESS;

/// The result of a raw syscall, or an error.
pub fn check(rc: usize) Error!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    last = e;
    return switch (e) {
        .NOENT => error.NotFound,
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        .EXIST => error.AlreadyExists,
        else => error.Failed,
    };
}

/// Words for an error in a log line: the errno's name when it was a system call.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.Failed => @tagName(last),
        else => @errorName(err),
    };
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    return check(linux.read(fd, buf.ptr, buf.len));
}

pub fn write(fd: fd_t, bytes: []const u8) Error!usize {
    return check(linux.write(fd, bytes.ptr, bytes.len));
}

/// Writes everything, retrying after signals. A nonblocking fd may still fail with WouldBlock.
pub fn writeAll(fd: fd_t, bytes: []const u8) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        done += write(fd, bytes[done..]) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
    }
}

/// A path as the kernel wants it: NUL-terminated, in a buffer on the stack.
pub const Path = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,

    pub fn from(text: []const u8) error{NameTooLong}!Path {
        var p: Path = .{};
        if (text.len >= p.buf.len) return error.NameTooLong;
        @memcpy(p.buf[0..text.len], text);
        p.buf[text.len] = 0;
        p.len = text.len;
        return p;
    }

    pub fn join(parts: []const []const u8) error{NameTooLong}!Path {
        var p: Path = .{};
        for (parts, 0..) |part, i| {
            const sep: usize = if (i == 0) 0 else 1;
            if (p.len + sep + part.len >= p.buf.len) return error.NameTooLong;
            if (sep == 1) {
                p.buf[p.len] = '/';
                p.len += 1;
            }
            @memcpy(p.buf[p.len..][0..part.len], part);
            p.len += part.len;
        }
        p.buf[p.len] = 0;
        return p;
    }

    pub fn z(p: *const Path) [*:0]const u8 {
        return p.buf[0..p.len :0].ptr;
    }

    pub fn slice(p: *const Path) []const u8 {
        return p.buf[0..p.len];
    }

    /// The folder part, or null without one.
    pub fn parent(p: *const Path) ?[]const u8 {
        const slash = std.mem.findScalarLast(u8, p.slice(), '/') orelse return null;
        return p.buf[0..@max(slash, 1)];
    }
};

pub const Kind = enum { file, directory, link, other };

pub const Stat = struct { kind: Kind, size: u64, mode: u32 };

fn statOf(s: *const linux.Statx) Stat {
    const mode: u32 = s.mode;
    const kind: Kind = switch (mode & linux.S.IFMT) {
        linux.S.IFREG => .file,
        linux.S.IFDIR => .directory,
        linux.S.IFLNK => .link,
        else => .other,
    };
    return .{ .kind = kind, .size = s.size, .mode = mode };
}

pub fn fstat(fd: fd_t) Error!Stat {
    var s: linux.Statx = undefined;
    _ = try check(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .SIZE = true }, &s));
    return statOf(&s);
}

/// Like `stat`, or `lstat` with `follow` false.
pub fn stat(path: [*:0]const u8, follow: bool) Error!Stat {
    var s: linux.Statx = undefined;
    const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
    _ = try check(linux.statx(linux.AT.FDCWD, path, flags, .{ .TYPE = true, .MODE = true, .SIZE = true }, &s));
    return statOf(&s);
}

pub fn open(path: [*:0]const u8, flags: linux.O, mode: linux.mode_t) Error!fd_t {
    var o = flags;
    o.CLOEXEC = true;
    while (true) {
        const rc = check(linux.openat(linux.AT.FDCWD, path, o, mode)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        return @intCast(rc);
    }
}

pub fn unlink(path: [*:0]const u8) Error!void {
    _ = try check(linux.unlinkat(linux.AT.FDCWD, path, 0));
}

/// Removes a file; one that is already gone is fine.
pub fn removeIfThere(path: [*:0]const u8) Error!void {
    unlink(path) catch |err| switch (err) {
        error.NotFound => {},
        else => return err,
    };
}

pub fn rename(from: [*:0]const u8, to: [*:0]const u8) Error!void {
    _ = try check(linux.renameat(linux.AT.FDCWD, from, linux.AT.FDCWD, to));
}

pub fn fsync(fd: fd_t) Error!void {
    _ = try check(linux.fsync(fd));
}

/// Creates a folder and its parents, owner-only. Ones already there are fine.
pub fn makePath(path: []const u8, mode: linux.mode_t) Error!void {
    var p = Path.from(path) catch return error.Failed;
    var i: usize = 1;
    while (i <= p.len) : (i += 1) {
        if (i < p.len and p.buf[i] != '/') continue;
        const keep = p.buf[i];
        p.buf[i] = 0;
        _ = check(linux.mkdirat(linux.AT.FDCWD, p.buf[0..i :0].ptr, mode)) catch |err| switch (err) {
            error.AlreadyExists => {},
            else => {
                p.buf[i] = keep;
                return err;
            },
        };
        p.buf[i] = keep;
    }
    const s = try stat(p.z(), true);
    if (s.kind != .directory) {
        last = .NOTDIR;
        return error.Failed;
    }
}

/// Wall-clock time, in nanoseconds since 1970. Before 1970 counts as 1970.
pub fn wallNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    if (ts.sec < 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Monotonic time, in nanoseconds. Only for measuring waits.
pub fn monoNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn sleepNs(ns: u64) void {
    var ts: linux.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    while (linux.errno(linux.nanosleep(&ts, &ts)) == .INTR) {}
}

/// Waits on `fds` for up to `timeout_ns`. A signal counts as an ordinary wake.
pub fn poll(fds: []linux.pollfd, timeout_ns: u64) Error!void {
    var ts: linux.timespec = .{
        .sec = @intCast(@min(timeout_ns / std.time.ns_per_s, std.math.maxInt(i32))),
        .nsec = @intCast(timeout_ns % std.time.ns_per_s),
    };
    _ = check(linux.ppoll(fds.ptr, fds.len, &ts, null)) catch |err| switch (err) {
        error.Interrupted => {},
        else => return err,
    };
}

pub fn setNonblocking(fd: fd_t, on: bool) Error!void {
    const flags = try check(linux.fcntl(fd, linux.F.GETFL, 0));
    const nonblock: usize = 1 << @bitOffsetOf(linux.O, "NONBLOCK");
    const next = if (on) flags | nonblock else flags & ~nonblock;
    _ = try check(linux.fcntl(fd, linux.F.SETFL, next));
}

/// A pair of connected stream sockets, close-on-exec.
pub fn socketPair() Error![2]fd_t {
    var fds: [2]fd_t = undefined;
    _ = try check(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    return fds;
}

pub fn isTerminal(fd: fd_t) bool {
    var t: linux.termios = undefined;
    return linux.errno(linux.tcgetattr(fd, &t)) == .SUCCESS;
}

/// Bounds a socket's blocking reads or writes (SO_RCVTIMEO / SO_SNDTIMEO).
pub fn setTimeout(fd: fd_t, which: enum { read, write }, ns: u64) Error!void {
    const tv: linux.timeval = .{ .sec = @intCast(ns / std.time.ns_per_s), .usec = @intCast(ns % std.time.ns_per_s / 1000) };
    const opt: u32 = if (which == .read) linux.SO.RCVTIMEO else linux.SO.SNDTIMEO;
    _ = try check(linux.setsockopt(fd, linux.SOL.SOCKET, opt, std.mem.asBytes(&tv), @sizeOf(linux.timeval)));
}

/// A counter descriptor that wakes `poll` when another thread adds to it.
pub fn eventFd() Error!fd_t {
    return @intCast(try check(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK)));
}

/// Wakes whoever polls `fd`.
pub fn wake(fd: fd_t) void {
    const one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one), 8);
}

/// Clears a wake, so the next `poll` sleeps again.
pub fn drain(fd: fd_t) void {
    var count: u64 = 0;
    _ = linux.read(fd, std.mem.asBytes(&count), 8);
}

/// Takes an exclusive lock on an open file without waiting. False if another process holds it.
pub fn tryLock(fd: fd_t) Error!bool {
    _ = check(linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB)) catch |err| switch (err) {
        error.WouldBlock => return false,
        else => return err,
    };
    return true;
}

/// The real path of an open file, from /proc.
pub fn pathOf(fd: fd_t, buf: []u8) Error![]u8 {
    var name: [32]u8 = undefined;
    const proc = std.fmt.bufPrintSentinel(&name, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
    const len = try check(linux.readlinkat(linux.AT.FDCWD, proc.ptr, buf.ptr, buf.len));
    if (len >= buf.len) {
        last = .NAMETOOLONG;
        return error.Failed;
    }
    return buf[0..len];
}

/// A Unix socket address for `path`.
pub fn unixAddress(path: []const u8) error{NameTooLong}!linux.sockaddr.un {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

/// The environment, as the kernel gave it to this process.
pub var environ: [:null]const ?[*:0]const u8 = &.{};

/// An environment variable, or null.
pub fn getenv(name: []const u8) ?[]const u8 {
    for (environ) |maybe| {
        const text = std.mem.span(maybe orelse continue);
        if (text.len > name.len and text[name.len] == '=' and std.mem.eql(u8, text[0..name.len], name)) {
            return text[name.len + 1 ..];
        }
    }
    return null;
}

test "paths join and know their folder" {
    const p = try Path.join(&.{ "/a/b", "c" });
    try std.testing.expectEqualStrings("/a/b/c", p.slice());
    try std.testing.expectEqualStrings("/a/b", p.parent().?);
    try std.testing.expectEqual(@as(u8, 0), p.buf[p.len]);
}
