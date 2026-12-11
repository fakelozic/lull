//! Facts for the log: what is running, on what, how much memory, and whether the last run died.

const std = @import("std");
const sys = @import("zui").os.sys;
const log = @import("zui").os.log;
const private_file = @import("zui").os.private_file;
const version = @import("build_options").version;

/// Version, build and system, for the first line of each run.
pub fn describe(buf: []u8) []const u8 {
    var built: u64 = 0;
    var exe: [4096]u8 = undefined;
    if (sys.check(std.os.linux.readlink("/proc/self/exe", &exe, exe.len))) |len| {
        if (sys.Path.from(exe[0..len])) |p| {
            var s: std.os.linux.Statx = undefined;
            if (std.os.linux.statx(std.os.linux.AT.FDCWD, p.z(), 0, .{ .MTIME = true }, &s) == 0) built = @intCast(@max(s.mtime.sec, 0));
        } else |_| {}
    } else |_| {}
    var os_buf: [4096]u8 = undefined;
    const os_text = private_file.read("/etc/os-release", &os_buf) catch "";
    var os: []const u8 = "?";
    var lines = std.mem.splitScalar(u8, os_text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "PRETTY_NAME=")) os = std.mem.trim(u8, line["PRETTY_NAME=".len..], "\"");
    }
    var kernel_buf: [128]u8 = undefined;
    const kernel = std.mem.trim(u8, private_file.read("/proc/sys/kernel/osrelease", &kernel_buf) catch "", " \n");
    return std.fmt.bufPrint(buf, "version={s} built={d} os={s} kernel={s}", .{ version, built, os, kernel }) catch buf[0..0];
}

/// A process's fair share of memory (PSS) in MB, or 0 if it can't be read.
pub fn memoryMb(pid: i32) u64 {
    var path: [64]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/smaps_rollup", .{pid}, 0) catch return 0;
    var buf: [4096]u8 = undefined;
    const text = readProc(p, &buf) orelse return 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Pss:")) continue;
        var words = std.mem.tokenizeAny(u8, line["Pss:".len..], " \t");
        const kb = std.fmt.parseInt(u64, words.next() orelse return 0, 10) catch return 0;
        return kb / 1024;
    }
    return 0;
}

/// /proc files report a size of 0, so they are read until the end rather than checked first.
fn readProc(path: [:0]const u8, buf: []u8) ?[]u8 {
    const fd = sys.open(path.ptr, .{ .ACCMODE = .RDONLY }, 0) catch return null;
    defer sys.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const got = sys.read(fd, buf[len..]) catch return null;
        if (got == 0) break;
        len += got;
    }
    return buf[0..len];
}

/// A file that exists only while Lull runs. Found at start, it means the last run was cut off
/// (crash, kill -9, out of memory, power cut): deaths that can't write their own log line.
pub const Running = struct {
    path: sys.Path,

    /// Marks this run as started and writes what the last one left, if it died, into `died`.
    /// Call only while holding the single-instance lock.
    pub fn begin(folder: []const u8, run: []const u8, died: *[160]u8) struct { running: Running, died: ?[]const u8 } {
        const path = sys.Path.join(&.{ folder, "running" }) catch return .{ .running = .{ .path = .{} }, .died = null };
        var left: ?[]const u8 = null;
        var buf: [512]u8 = undefined;
        if (private_file.read(path.z(), &buf)) |bytes| {
            var len: usize = 0;
            for (bytes) |c| {
                if (len == 120) break;
                if ((c > ' ' and c < 0x7f) or c == ' ') {
                    died[len] = c;
                    len += 1;
                }
            }
            left = died[0..len];
        } else |e| switch (e) {
            error.NotFound => {},
            else => left = std.fmt.bufPrint(died, "(its marker is unreadable: {s})", .{sys.describe(e)}) catch null,
        }
        var mark: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&mark, "run={s} pid={d}", .{ run, std.os.linux.getpid() }) catch "";
        private_file.replace(path.slice(), text) catch |e| log.warn("log.marker_failed", sys.describe(e));
        return .{ .running = .{ .path = path }, .died = left };
    }

    /// Marks this run as ended in a known way.
    pub fn end(self: *const Running) void {
        if (self.path.len == 0) return;
        sys.unlink(self.path.z()) catch |e| log.warn("log.marker_failed", sys.describe(e));
    }
};
