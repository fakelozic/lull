//! Starts the window process and carries messages to and from it. Nothing here waits for the
//! window: writes queue in a buffer that main empties as the socket takes it, so a stuck window can
//! never hold up the sound process.

const std = @import("std");
const sys = @import("zui").os.sys;
const log = @import("zui").os.log;
const link = @import("link.zig");
const spawn = @import("zui").os.spawn;
const config = @import("config.zig");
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
/// Socket or pipe reads per wake, at most.
const reads_per_wake = 16;

/// What one read of the window found.
pub const News = struct {
    requests: [most_requests]link.Request.Numbered = undefined,
    count: usize = 0,
    /// It closed its end, or broke. Only said once every request it sent before that is in.
    gone: bool = false,
    /// Requests are still waiting in the buffer: read again without waiting for the socket.
    more: bool = false,
};

/// A window on its way out. It is tracked until it has been reaped, however long that takes,
/// so none is left behind as a zombie, and how it ended is logged here, without waiting for it.
pub const Leaving = struct {
    id: u64,
    pid: spawn.pid_t,
    until: u64,
    /// It went away by itself rather than being closed, so how it ended is a warning.
    crashed: bool = false,
    /// Its pixels' share of the memory budget, still held until it is gone.
    grant: usize = 0,
    done: bool = false,
    killed: bool = false,
    said_stuck: bool = false,

    /// True once it's gone. Never waits.
    pub fn check(self: *Leaving) bool {
        if (self.done) return true;
        const exited = spawn.tryWait(self.pid) catch {
            // Not ours to wait for any more: nothing is left to collect.
            self.done = true;
            return true;
        };
        if (exited) |status| {
            self.done = true;
            var buf: [64]u8 = undefined;
            const how = std.fmt.bufPrint(&buf, "{f}", .{status}) catch "?";
            if (self.crashed) {
                log.warnf("window.ended", "window={d} pid={d} ending={s}", .{ self.id, self.pid, how });
            } else {
                log.notef("window.ended", "window={d} pid={d} ending={s}", .{ self.id, self.pid, how });
            }
        } else if (!self.killed and sys.monoNs() >= self.until) {
            log.warnf("window.killed", "window={d} did not exit by itself", .{self.id});
            spawn.kill(self.pid);
            self.killed = true;
            self.until = sys.monoNs() + leave;
        } else if (self.killed and !self.said_stuck and sys.monoNs() >= self.until) {
            // Stuck in the kernel. It is still ours, and it is looked at again on every reap.
            log.warnf("window.unkillable", "window={d} pid={d} is still there after a kill", .{ self.id, self.pid });
            self.said_stuck = true;
        }
        return self.done;
    }

    /// At exit only: waits for it, until `deadline` at most. What is still there then is left to init.
    pub fn finish(self: *Leaving, deadline: u64) void {
        while (!self.check() and sys.monoNs() < deadline) sys.sleepNs(10 * std.time.ns_per_ms);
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
    /// Its end of the socket closed. Lines still buffered are taken first.
    ended: bool = false,
    /// Bytes it may keep for pixels (link.pixelBytes). Only ever raised.
    grant: usize = 0,

    /// Starts window number `id`. `run` is the launch's id, `token` lets it take focus.
    pub fn start(id: u64, run: []const u8, token: ?[]const u8, grant: usize) !*Window {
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
        // Our end only: the child's end stays blocking.
        try sys.setNonblocking(pair[0], true);
        // Memory first: once the process exists, nothing may fail before it is tracked.
        const window = try std.heap.c_allocator.create(Window);
        errdefer std.heap.c_allocator.destroy(window);
        var program: sys.Path = .{};
        const path = thisProgram(&program);
        const set: []const spawn.Var = if (token) |t| &.{.{ .name = "XDG_ACTIVATION_TOKEN", .value = t }} else &.{};
        const pid = try spawn.spawn(path, &.{ "lull", "--window", run_arg, asked }, .{
            .environ = config.env,
            .stdin = pair[1],
            .stderr = pipe[1],
            // A token works once, so never pass on the one lull itself was started with.
            .remove = &.{ "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID" },
            .set = set,
            // Ctrl+C in a terminal goes to lull, which fades out and then closes the window.
            .own_group = true,
        });
        window.* = .{ .id = id, .pid = pid, .socket = pair[0], .stderr = pipe[0], .grant = grant };
        // First, so it is known before anything is drawn.
        var out = window.draft();
        link.writeGrant(&out, grant) catch unreachable;
        window.commit(&out);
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
            // It won't read its socket closing either, so end it now, and `ending` won't wait on it.
            if (self.pid > 0) spawn.kill(self.pid);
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

    /// Takes up to `most_requests` requests. Whatever is left stays buffered, in order, for the
    /// next read, which `more` asks for: a request is never dropped, so a Quit at the end of a
    /// burst still counts.
    pub fn read(self: *Window, news: *News) void {
        news.count = 0;
        news.gone = false;
        news.more = false;
        // Counted in reads, not requests, so a window sending nonsense can't hold main here.
        var reads: usize = 0;
        while (true) {
            if (self.takeLines(news)) {
                news.more = true;
                return;
            }
            if (self.ended or reads == reads_per_wake) break;
            reads += 1;
            const got = sys.read(self.socket, self.unread[self.unread_len..]) catch |err| switch (err) {
                error.WouldBlock => break,
                error.Interrupted => continue,
                else => {
                    self.ended = true;
                    continue;
                },
            };
            if (got == 0) {
                self.ended = true;
                continue;
            }
            self.unread_len += got;
            if (self.unread_len == self.unread.len and std.mem.findScalar(u8, self.unread[0..self.unread_len], '\n') == null) {
                // No request is this long: it can't be followed any more.
                self.ended = true;
            }
        }
        // Every whole line is in by now, so its end can be told.
        news.gone = self.ended or self.broken;
    }

    /// Decodes whole lines into `news` until it is full. True if it filled up with lines still waiting.
    fn takeLines(self: *Window, news: *News) bool {
        var at: usize = 0;
        defer {
            std.mem.copyForwards(u8, self.unread[0 .. self.unread_len - at], self.unread[at..self.unread_len]);
            self.unread_len -= at;
        }
        while (std.mem.findScalar(u8, self.unread[at..self.unread_len], '\n')) |offset| {
            if (news.count == most_requests) return true;
            const line = self.unread[at .. at + offset];
            at += offset + 1;
            if (link.Request.decode(line)) |numbered| {
                news.requests[news.count] = numbered;
                news.count += 1;
            }
        }
        return false;
    }

    /// Logs what the window wrote to stderr: toolkit errors and panics only ever appear there.
    pub fn readStderr(self: *Window) void {
        if (self.stderr < 0) return;
        var buf: [4096]u8 = undefined;
        // Bounded too: the rest waits for the next wake, and the pipe never fills while main runs.
        var reads: usize = 0;
        while (reads < reads_per_wake) : (reads += 1) {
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

    /// Closes it and frees it. Closing the socket is what tells it to exit; it normally goes in
    /// 30 ms, and the returned handle kills it if it hasn't gone in a second.
    pub fn retire(self: *Window, crashed: bool) ?Leaving {
        _ = linux.shutdown(self.socket, linux.SHUT.RDWR);
        sys.close(self.socket);
        self.readStderr();
        if (self.stderr >= 0) sys.close(self.stderr);
        const leaving: ?Leaving = if (self.pid > 0) .{ .id = self.id, .pid = self.pid, .until = sys.monoNs() + leave, .crashed = crashed, .grant = self.grant } else null;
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
    // Through an open descriptor, not a stat of the link: under Valgrind only the open is of lull
    // itself, and a stat would be of Valgrind, which would then be started as the window.
    const self_fd = sys.open("/proc/self/exe", .{ .ACCMODE = .RDONLY }, 0) catch return "/proc/self/exe";
    defer sys.close(self_fd);
    _ = sys.check(linux.statx(self_fd, "", linux.AT.EMPTY_PATH, mask, &ours)) catch return "/proc/self/exe";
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

test "a burst bigger than one read loses nothing, and the end comes after it" {
    const pair = try sys.socketPair();
    defer sys.close(pair[1]);
    try sys.setNonblocking(pair[0], true);
    const w = try std.heap.c_allocator.create(Window);
    defer std.heap.c_allocator.destroy(w);
    w.* = .{ .id = 1, .pid = 0, .socket = pair[0], .stderr = -1 };
    defer sys.close(pair[0]);
    var buf: [64]u8 = undefined;
    for (1..201) |n| try sys.writeAll(pair[1], (link.Request{ .volume = @intCast(n % 100) }).encode(&buf, n));
    try sys.writeAll(pair[1], (link.Request{ .quit = {} }).encode(&buf, 201));
    _ = linux.shutdown(pair[1], linux.SHUT.WR);

    var news: News = .{};
    var next: u64 = 1;
    var reads: usize = 0;
    while (true) : (reads += 1) {
        try std.testing.expect(reads < 100);
        w.read(&news);
        for (news.requests[0..news.count]) |r| {
            try std.testing.expectEqual(next, r.number);
            next += 1;
        }
        if (news.gone) break;
        try std.testing.expect(news.more or news.count == 0);
    }
    // All 201 arrived in order, the Quit last, before the window was reported gone.
    try std.testing.expectEqual(@as(u64, 202), next);
    try std.testing.expect(news.requests[news.count - 1].request == .quit);
}
