//! The log files on disk: one a day, 7 days kept, capped, private to the user.
//! Each line opens, appends and closes, so both processes share the file and a deleted file comes back.

const std = @import("std");
const sys = @import("../sys.zig");
const record = @import("record.zig");
const linux = std.os.linux;

/// Most that one day may take, so a crash loop can't fill the disk. 7 days is 14 MB at worst.
pub const day_limit: u64 = 2 * 1024 * 1024;
/// The last of each day is kept for warnings, errors and shutdowns, so chatter can't crowd out a crash.
const reserved: u64 = 512 * 1024;

pub const Files = struct {
    folder: sys.Path,

    /// Creates the folder if needed.
    pub fn open(folder: []const u8) (sys.Error || error{NameTooLong})!Files {
        try sys.makePath(folder, 0o700);
        return .{ .folder = try sys.Path.from(folder) };
    }

    /// Appends to that day's file. False means the day is full.
    pub fn append(self: *const Files, day: i64, line: []const u8, vital: bool) (sys.Error || error{ NameTooLong, NotAFile })!bool {
        var name: [32]u8 = undefined;
        const path = try sys.Path.join(&.{ self.folder.slice(), record.fileName(&name, day) });
        // Never write through a link to some other file. Nonblocking, so a pipe can't hang Lull.
        const fd = try sys.open(path.z(), .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .NOFOLLOW = true, .NONBLOCK = true }, 0o600);
        defer sys.close(fd);
        const meta = try sys.fstat(fd);
        if (meta.kind != .file) return error.NotAFile;
        const limit = if (vital) day_limit else day_limit - reserved;
        if (meta.size + line.len > limit) return false;
        // One write in append mode, so the two processes' lines can't interleave.
        try sys.writeAll(fd, line);
        return true;
    }

    /// Removes our own files older than the kept days, and nothing else. Returns how many.
    pub fn prune(self: *const Files, today: i64) (sys.Error || error{NameTooLong})!usize {
        const dir = try sys.open(self.folder.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
        defer sys.close(dir);
        var removed: usize = 0;
        var failed: ?sys.Error = null;
        var buf: [4096]u8 align(8) = undefined;
        while (true) {
            const n = try sys.check(linux.getdents64(dir, &buf, buf.len));
            if (n == 0) break;
            var at: usize = 0;
            while (at < n) {
                const entry: *align(1) linux.dirent64 = @ptrCast(&buf[at]);
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[at + @offsetOf(linux.dirent64, "name")])), 0);
                at += entry.reclen;
                // The entry's type doesn't follow links, so only real files are ever removed.
                if (!record.isExpired(name, today) or entry.type != linux.DT.REG) continue;
                const path = try sys.Path.join(&.{ self.folder.slice(), name });
                // One stubborn file must not keep the others.
                if (sys.unlink(path.z())) removed += 1 else |err| failed = err;
            }
        }
        if (failed) |err| return err;
        return removed;
    }
};

const testing_dir = @import("../private_file.zig").testing_dir;

test "prunes only our old files" {
    const folder = try testing_dir.make("log-prune");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const files = try Files.open(folder.slice());
    const today: i64 = 20_779;
    var back: i64 = 0;
    while (back < 10) : (back += 1) try std.testing.expect(try files.append(today - back, "{}\n", false));
    const keep = try sys.Path.join(&.{ folder.slice(), "keep-me.log" });
    try @import("../private_file.zig").replace(keep.slice(), "x");
    var name: [32]u8 = undefined;
    const old_dir = try sys.Path.join(&.{ folder.slice(), record.fileName(&name, today - 40) });
    try sys.makePath(old_dir.slice(), 0o700);
    try std.testing.expectEqual(@as(usize, 3), try files.prune(today));
    try std.testing.expectEqual(@as(usize, 7 + 2), try countEntries(folder));
}

fn countEntries(folder: sys.Path) !usize {
    const dir = try sys.open(folder.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    defer sys.close(dir);
    var count: usize = 0;
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = try sys.check(linux.getdents64(dir, &buf, buf.len));
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const entry: *align(1) linux.dirent64 = @ptrCast(&buf[at]);
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[at + @offsetOf(linux.dirent64, "name")])), 0);
            at += entry.reclen;
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) count += 1;
        }
    }
    return count;
}

test "a day cannot grow past the limit" {
    const folder = try testing_dir.make("log-limit");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const files = try Files.open(folder.slice());
    const line = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(line);
    @memset(line, 'x');
    try std.testing.expect(try files.append(1, line, false));
    try std.testing.expect(!try files.append(1, line, false));
    try std.testing.expect(try files.append(1, line, true));
    try std.testing.expect(!try files.append(1, "one more", true));
}

test "never writes through a link" {
    const folder = try testing_dir.make("log-link");
    defer testing_dir.removeTree(folder.slice()) catch {};
    const target = try sys.Path.join(&.{ folder.slice(), "target" });
    try @import("../private_file.zig").replace(target.slice(), "untouched");
    var name: [32]u8 = undefined;
    const link = try sys.Path.join(&.{ folder.slice(), record.fileName(&name, 3) });
    _ = try sys.check(linux.symlinkat(target.z(), linux.AT.FDCWD, link.z()));
    const files = try Files.open(folder.slice());
    try std.testing.expect(std.meta.isError(files.append(3, "bad", true)));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("untouched", try @import("../private_file.zig").read(target.z(), &buf));
}
