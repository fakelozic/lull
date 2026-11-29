//! Starts the window process and carries messages to and from it. Nothing here waits for the
//! window: writes queue in a buffer that main empties as the socket takes it, so a stuck window can
//! never hold up the sound process.

const std = @import("std");
const sys = @import("sys.zig");
const log = @import("log.zig");
const link = @import("link.zig");
const spawn = @import("spawn.zig");
const linux = std.os.linux;

/// Bytes that may wait for a slow window: a full list and two seconds of levels.
const out_size = link.max_line + 64 * 1024;
/// Lines of the window's stderr logged per window. The rest is read and dropped.
const stderr_lines = 100;
/// A window that takes nothing for this long is stuck, and treated as gone.
const write_stall: u64 = 2 * std.time.ns_per_s;
/// How long a closed window may take to leave before it is killed.
const leave: u64 = std.time.ns_per_s;
/// Most requests taken in one read.
pub const most_requests = 64;

/// What one read of the window found.
pub const News = struct {
    requests: [most_requests]link.Request.Numbered = undefined,
    count: usize = 0,
    gone: bool = false,
};

/// A window on its way out.
pub const Leaving = struct {
    id: u64,
    pid: spawn.pid_t,
    until: u64,
    done: bool = false,

    /// True once it's gone.
    pub fn check(self: *Leaving) bool {
        if (self.done) return true;
        const exited = spawn.tryWait(self.pid) catch {
            self.done = true;
            return true;
        };
        if (exited != null) {
            self.done = true;
        } else if (sys.monoNs() >= self.until) {
            log.warnf("window.killed", "window={d} did not exit by itself", .{self.id});
            spawn.kill(self.pid);
            _ = spawn.wait(self.pid) catch {};
            self.done = true;
        }
        return self.done;
    }

    /// Waits for it, up to its deadline.
    pub fn finish(self: *Leaving) void {
        while (!self.check()) sys.sleepNs(10 * std.time.ns_per_ms);
    }
};

/// One running window process.
pub const Window = struct {
    /// Which process this is, so late news from an old one can be ignored.
    id: u64,
    pid: spawn.pid_t,
    socket: sys.fd_t,
    /// The read end of its stderr, or -1 once that closed.
    stderr: sys.fd_t,
    stderr_seen: usize = 0,
    stderr_line: [512]u8 = undefined,
    stderr_len: usize = 0,
    unread: [4096 + 256]u8 = undefined,
    unread_len: usize = 0,
    out: [out_size]u8 = undefined,
    out_len: usize = 0,
    /// When the oldest waiting byte started waiting with no progress.
    waiting_since: ?u64 = null,
    broken: bool = false,

    /// Starts window number `id`. `run` is the launch's id, `token` lets it take focus.
    pub fn start(id: u64, run: []const u8, token: ?[]const u8) !*Window {
        const pair = try sys.socketPair();
        defer sys.close(pair[1]);
        errdefer sys.close(pair[0]);
        var pipe: [2]sys.fd_t = undefined;
        _ = try sys.check(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }));
        defer sys.close(pipe[1]);
        errdefer sys.close(pipe[0]);
        // The child's end must block: a full pipe makes it wait, not fail.
        _ = try sys.check(linux.fcntl(pipe[1], linux.F.SETFL, 0));

        var run_z: [17]u8 = undefined;
        const run_arg = std.fmt.bufPrintSentinel(&run_z, "{s}", .{run[0..@min(run.len, 16)]}, 0) catch unreachable;
        var asked_buf: [24]u8 = undefined;
        const asked = std.fmt.bufPrintSentinel(&asked_buf, "{d}", .{sys.wallNs() / std.time.ns_per_ms}, 0) catch unreachable;
        var program: sys.Path = .{};
        const path = thisProgram(&program);
        const pid = try spawn.spawn(path, &.{ "lull", "--window", run_arg, asked }, .{
            .stdin = pair[1],
            .stderr = pipe[1],
            // A token works once, so never pass on the one lull itself was started with.
            .remove = &.{ "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID" },
            .set = if (token) |t| .{ .name = "XDG_ACTIVATION_TOKEN", .value = t } else null,
            // Ctrl+C in a terminal goes to lull, which fades out and then closes the window.
            .own_group = true,
        });
        try sys.setNonblocking(pair[0], true);
        const window = std.heap.c_allocator.create(Window) catch {
            spawn.kill(pid);
            _ = spawn.wait(pid) catch {};
            return error.OutOfMemory;
        };
        window.* = .{ .id = id, .pid = pid, .socket = pair[0], .stderr = pipe[0] };
        log.notef("window.starting", "window={d} pid={d}", .{ id, pid });
        return window;
    }

    /// Room left in the outbox.
    pub fn room(self: *const Window) usize {
        return self.out.len - self.out_len;
    }

    /// Queues bytes, all or nothing. False if the window is too far behind to take them.
    pub fn queue(self: *Window, bytes: []const u8) bool {
        if (self.broken or bytes.len > self.room()) return false;
        @memcpy(self.out[self.out_len..][0..bytes.len], bytes);
        self.out_len += bytes.len;
        if (self.waiting_since == null) self.waiting_since = sys.monoNs();
        return true;
    }

    /// A writer into the free part of the outbox, for building a message in place. `commit` keeps it.
    pub fn draft(self: *Window) std.Io.Writer {
        return .fixed(self.out[self.out_len..]);
    }

    pub fn commit(self: *Window, w: *const std.Io.Writer) void {
        if (self.broken) return;
        self.out_len += w.end;
        if (w.end > 0 and self.waiting_since == null) self.waiting_since = sys.monoNs();
    }

    pub fn wantsWrite(self: *const Window) bool {
        return self.out_len > 0 and !self.broken;
    }

    /// Writes what the socket takes now.
    pub fn flush(self: *Window) void {
        while (self.out_len > 0 and !self.broken) {
            const sent = sys.check(linux.sendto(self.socket, &self.out, self.out_len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0)) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => break,
                else => {
                    self.breakOff();
                    return;
                },
            };
            std.mem.copyForwards(u8, self.out[0 .. self.out_len - sent], self.out[sent..self.out_len]);
            self.out_len -= sent;
            self.waiting_since = if (self.out_len > 0) sys.monoNs() else null;
        }
        if (self.waiting_since) |since| if (sys.monoNs() - since > write_stall) {
            log.warnf("window.stuck", "window={d} took nothing for 2 s", .{self.id});
            self.breakOff();
        };
    }

    /// A broken or stuck window. The read that follows reports it gone.
    fn breakOff(self: *Window) void {
        self.broken = true;
        self.out_len = 0;
        self.waiting_since = null;
        _ = linux.shutdown(self.socket, linux.SHUT.RDWR);
    }

    /// Reads the requests that have arrived.
    pub fn read(self: *Window, news: *News) void {
        news.count = 0;
        news.gone = false;
        while (news.count + 8 < most_requests) {
            const got = sys.read(self.socket, self.unread[self.unread_len..]) catch |err| switch (err) {
                error.WouldBlock => break,
                error.Interrupted => continue,
                else => {
                    news.gone = true;
                    break;
                },
            };
            if (got == 0) {
                news.gone = true;
                break;
            }
            self.unread_len += got;
            var at: usize = 0;
            while (std.mem.findScalar(u8, self.unread[at..self.unread_len], '\n')) |offset| {
                const line = self.unread[at .. at + offset];
                at += offset + 1;
                if (link.Request.decode(line)) |numbered| {
                    if (news.count < most_requests) {
                        news.requests[news.count] = numbered;
                        news.count += 1;
                    }
                }
            }
            std.mem.copyForwards(u8, self.unread[0 .. self.unread_len - at], self.unread[at..self.unread_len]);
            self.unread_len -= at;
            if (self.unread_len == self.unread.len) {
                // No request is this long: it can't be followed any more.
                news.gone = true;
                break;
            }
        }
        if (self.broken) news.gone = true;
    }

    /// Logs what the window wrote to stderr: toolkit errors and panics only ever appear there.
    pub fn readStderr(self: *Window) void {
        if (self.stderr < 0) return;
        var buf: [4096]u8 = undefined;
        while (true) {
            const got = sys.read(self.stderr, &buf) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return,
                else => 0,
            };
            if (got == 0) {
                self.endLine();
                sys.close(self.stderr);
                self.stderr = -1;
                return;
            }
            for (buf[0..got]) |byte| {
                if (byte == '\n') {
                    self.endLine();
                } else if (self.stderr_len < self.stderr_line.len and byte >= 0x20 and byte != 0x7f) {
                    self.stderr_line[self.stderr_len] = byte;
                    self.stderr_len += 1;
                }
            }
        }
    }

    fn endLine(self: *Window) void {
        // Keep draining past the limit, or the window would block on a full pipe.
        if (self.stderr_len > 0 and self.stderr_seen < stderr_lines) {
            self.stderr_seen += 1;
            log.warn("window.stderr", self.stderr_line[0..self.stderr_len]);
        }
        self.stderr_len = 0;
    }

    /// How a window that went away ended, waiting briefly for it to finish.
    pub fn ending(self: *Window, buf: []u8) []const u8 {
        const deadline = sys.monoNs() + 500 * std.time.ns_per_ms;
        while (true) {
            const exited = spawn.tryWait(self.pid) catch return "lost";
            if (exited) |status| {
                self.pid = 0;
                return std.fmt.bufPrint(buf, "{f}", .{status}) catch "?";
            }
            if (sys.monoNs() >= deadline) return "closed its connection but is still running";
            sys.sleepNs(20 * std.time.ns_per_ms);
        }
    }

    /// Closes it and frees it. Closing the socket is what tells it to exit; it normally goes in
    /// 30 ms, and the returned handle kills it if it hasn't gone in a second.
    pub fn retire(self: *Window) ?Leaving {
        _ = linux.shutdown(self.socket, linux.SHUT.RDWR);
        sys.close(self.socket);
        self.readStderr();
        if (self.stderr >= 0) sys.close(self.stderr);
        const leaving: ?Leaving = if (self.pid > 0) .{ .id = self.id, .pid = self.pid, .until = sys.monoNs() + leave } else null;
        std.heap.c_allocator.destroy(self);
        return leaving;
    }
};

/// This program's file, so the window is named lull in process lists. After a rebuild that path is
/// a newer lull that may speak another protocol; our own image, /proc/self/exe, always fits.
fn thisProgram(out: *sys.Path) [*:0]const u8 {
    var buf: [4096]u8 = undefined;
    const len = sys.check(linux.readlink("/proc/self/exe", &buf, buf.len)) catch return "/proc/self/exe";
    out.* = sys.Path.from(buf[0..len]) catch return "/proc/self/exe";
    var ours: linux.Statx = undefined;
    var theirs: linux.Statx = undefined;
    const mask: linux.STATX = .{ .INO = true };
    _ = sys.check(linux.statx(linux.AT.FDCWD, "/proc/self/exe", 0, mask, &ours)) catch return "/proc/self/exe";
    _ = sys.check(linux.statx(linux.AT.FDCWD, out.z(), 0, mask, &theirs)) catch return "/proc/self/exe";
    const same = ours.ino == theirs.ino and ours.dev_major == theirs.dev_major and ours.dev_minor == theirs.dev_minor;
    return if (same) out.z() else "/proc/self/exe";
}

test "the outbox is all or nothing" {
    var w: Window = .{ .id = 1, .pid = 0, .socket = -1, .stderr = -1 };
    try std.testing.expect(w.queue("hello\n"));
    try std.testing.expect(!w.queue(&@as([out_size]u8, @splat('x'))));
    try std.testing.expectEqual(@as(usize, 6), w.out_len);
}
