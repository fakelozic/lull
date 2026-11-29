//! Small files of our own, opened so that a pipe, link or huge file left in their place can't hang
//! startup, redirect a write or eat memory.

const std = @import("std");
const sys = @import("sys.zig");

pub const ReadError = sys.Error || error{ NotAFile, TooLarge };

/// Reads a regular file of at most `buf.len` bytes, without ever waiting on a pipe.
pub fn read(path: [*:0]const u8, buf: []u8) ReadError![]u8 {
    const fd = try sys.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true }, 0);
    defer sys.close(fd);
    if ((try sys.fstat(fd)).kind != .file) return error.NotAFile;
    var len: usize = 0;
    while (true) {
        // One byte more than wanted shows a file that is too large.
        var extra: [1]u8 = undefined;
        const into = if (len < buf.len) buf[len..] else extra[0..];
        const got = sys.read(fd, into) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        if (got == 0) return buf[0..len];
        if (len >= buf.len) return error.TooLarge;
        len += got;
    }
}

/// Replaces `path` so that a power cut leaves all of the old or all of the new.
/// Writes only a file it has just created, so it can't write through a link.
pub fn replace(path: []const u8, bytes: []const u8) (sys.Error || error{NameTooLong})!void {
    const target = try sys.Path.from(path);
    const folder = try sys.Path.from(target.parent() orelse return error.Failed);
    var temp_path = try sys.Path.from(path);
    if (temp_path.len + 4 >= temp_path.buf.len) return error.NameTooLong;
    @memcpy(temp_path.buf[temp_path.len..][0..4], ".tmp");
    temp_path.len += 4;
    temp_path.buf[temp_path.len] = 0;

    try sys.removeIfThere(temp_path.z());
    const fd = try sys.open(temp_path.z(), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    // A failed write or rename must not leave the new contents lying in the temporary file.
    errdefer sys.removeIfThere(temp_path.z()) catch {};
    {
        defer sys.close(fd);
        try sys.writeAll(fd, bytes);
        try sys.fsync(fd);
    }
    try sys.rename(temp_path.z(), target.z());
    // The rename is only durable once the folder is synced.
    const dir = try sys.open(folder.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    defer sys.close(dir);
    try sys.fsync(dir);
}

/// Opens or creates a file to lock.
pub fn forLock(path: [*:0]const u8) (sys.Error || error{NotAFile})!sys.fd_t {
    const fd = try sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .NOFOLLOW = true, .NONBLOCK = true }, 0o600);
    errdefer sys.close(fd);
    if ((try sys.fstat(fd)).kind != .file) return error.NotAFile;
    return fd;
}

pub const testing_dir = struct {
    /// A fresh folder for a test, under /tmp, named after the test and this process.
    pub fn make(name: []const u8) !sys.Path {
        var buf: [64]u8 = undefined;
        const leaf = try std.fmt.bufPrint(&buf, "lull-zig-{s}-{d}", .{ name, std.os.linux.getpid() });
        const p = try sys.Path.join(&.{ "/tmp", leaf });
        try removeTree(p.slice());
        try sys.makePath(p.slice(), 0o700);
        return p;
    }

    /// Removes a test folder and everything in it, the folder itself included.
    /// A folder that is already gone is fine; anything left behind is an error.
    pub fn removeTree(path: []const u8) !void {
        const p = try sys.Path.from(path);
        const dir = sys.open(p.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        defer sys.close(dir);
        var buf: [4096]u8 align(8) = undefined;
        while (true) {
            const n = try sys.check(std.os.linux.getdents64(dir, &buf, buf.len));
            if (n == 0) break;
            var at: usize = 0;
            while (at < n) {
                const entry: *align(1) std.os.linux.dirent64 = @ptrCast(&buf[at]);
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[at + @offsetOf(std.os.linux.dirent64, "name")])), 0);
                at += entry.reclen;
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const child = try sys.Path.join(&.{ path, name });
                // The inner call removes the subfolder itself, so it must not be removed again here.
                if (entry.type == std.os.linux.DT.DIR) try removeTree(child.slice()) else try sys.unlink(child.z());
            }
        }
        _ = try sys.check(std.os.linux.unlinkat(std.os.linux.AT.FDCWD, p.z(), std.os.linux.AT.REMOVEDIR));
    }
};

test "test folders are removed with what is in them" {
    const folder = try testing_dir.make("remove-tree");
    const inner = try sys.Path.join(&.{ folder.slice(), "a", "b" });
    try sys.makePath(inner.slice(), 0o700);
    for ([_][]const u8{ "first", "a/second", "a/b/third", "last" }) |leaf| {
        const file = try sys.Path.join(&.{ folder.slice(), leaf });
        try replace(file.slice(), "x");
    }
    try testing_dir.removeTree(folder.slice());
    try std.testing.expectError(error.NotFound, sys.open(folder.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0));
    try testing_dir.removeTree(folder.slice());
}

test "links, pipes and huge files are harmless" {
    const folder = try testing_dir.make("private-file");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const victim = try sys.Path.join(&.{ folder.slice(), "victim" });
    const state = try sys.Path.join(&.{ folder.slice(), "state" });
    const state_tmp = try sys.Path.join(&.{ folder.slice(), "state.tmp" });
    try replace(victim.slice(), "untouched");
    _ = try sys.check(std.os.linux.symlinkat(victim.z(), std.os.linux.AT.FDCWD, state_tmp.z()));
    try replace(state.slice(), "new");
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("new", try read(state.z(), buf[0..10]));
    try std.testing.expectEqualStrings("untouched", try read(victim.z(), buf[0..16]));
    try std.testing.expectError(error.TooLarge, read(victim.z(), buf[0..4]));
    const pipe = try sys.Path.join(&.{ folder.slice(), "pipe" });
    _ = try sys.check(std.os.linux.mknodat(std.os.linux.AT.FDCWD, pipe.z(), std.os.linux.S.IFIFO | 0o600, 0));
    try std.testing.expectError(error.NotAFile, read(pipe.z(), buf[0..10]));
    // No reader, so the kernel refuses to open it at all: any error will do.
    if (forLock(pipe.z())) |fd| {
        sys.close(fd);
        return error.TestUnexpectedResult;
    } else |_| {}
}
