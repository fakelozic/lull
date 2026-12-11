//! Opens sounds and builds the Sounds list. Only ever reads.

const std = @import("std");
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const track = @import("track.zig");
const media = @import("media.zig");
const player = @import("audio/player.zig");
const Opus = @import("ffi/opusfile.zig").Opus;
const link = @import("link.zig");
const sync = @import("zui").os.sync;
const log = @import("zui").os.log;
const rate = @import("timecode.zig").rate;

/// The most rows the list offers.
const most = 200;
/// The scan is cut short after this, so a slow disk still gets a list, if a short one.
const list_time: u64 = 2 * std.time.ns_per_s;

/// A sound, opened and ready to play. `sound` goes to the audio thread, which then owns it.
pub const Opened = struct {
    sound: *player.Sound,
    /// The file.
    path: sys.Path,
    /// Length in frames.
    total: u64,

    /// Opens `path` paused at `start` (frames) with the 0-100 volume. With `within`, it must really be
    /// inside that folder. Both decoders share the one opened file, so they can't end up on two recordings.
    pub fn open(path: []const u8, start: u64, volume: u8, within: ?[]const u8) why.Error!Opened {
        const m = try media.Media.open(path, within);
        defer m.release();
        var current = try Opus.fromMedia(m);
        errdefer current.deinit();
        var incoming = try Opus.fromMedia(m);
        errdefer incoming.deinit();
        const sound = std.heap.c_allocator.create(player.Sound) catch return why.fail(.track, "out of memory", .{});
        errdefer std.heap.c_allocator.destroy(sound);
        try sound.engine.init(current, incoming, start, volume);
        sound.title_len = 0;
        var buf: [256]u8 = undefined;
        sound.setTitle(track.title(&buf, path));
        return .{
            .sound = sound,
            .path = sys.Path.from(path) catch unreachable,
            .total = sound.engine.total,
        };
    }
};

/// The Sounds message for the window and, in the same order, the files its rows stand for.
pub const Catalogue = struct {
    /// The whole line, newline included. Owned.
    line: []u8,
    files: track.List,

    pub fn deinit(self: *Catalogue) void {
        std.heap.c_allocator.free(self.line);
        self.files.deinit();
    }
};

/// Builds Sounds lists on a thread of their own, so a big folder or a hung disk never holds main up.
/// One scan runs at a time. Asks that come while it runs replace each other: only the newest is
/// scanned next, so a flood of asks costs at most one more scan.
pub const Scanner = struct {
    /// Readable when a list is ready to take.
    wake_fd: sys.fd_t,
    music: sys.Path,
    lock: sync.Mutex = .{},
    // Under `lock`:
    running: bool = false,
    next: ?Ask = null,
    ready: ?Done = null,
    /// Main has gone: the thread frees the scanner when it ends.
    abandoned: bool = false,

    pub const Ask = struct {
        number: u64,
        /// The window that asked. A list for one that has gone is thrown away.
        window: u64,
        current: sys.Path = .{},
        has_current: bool = false,
    };
    pub const Done = struct { number: u64, window: u64, made: Catalogue };

    pub fn create(music: []const u8) ?*Scanner {
        const self = std.heap.c_allocator.create(Scanner) catch return null;
        const fd = sys.eventFd() catch {
            std.heap.c_allocator.destroy(self);
            return null;
        };
        self.* = .{ .wake_fd = fd, .music = sys.Path.from(music) catch .{} };
        return self;
    }

    /// Never waits for the scan.
    pub fn ask(self: *Scanner, a: Ask) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.next = a;
        if (self.running) return;
        // A scan opens files through libopusfile, so it gets the stack the audio thread has.
        const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, run, .{self}) catch |e| {
            log.errf("sounds.scan_failed", "can't start a thread: {s}", .{@errorName(e)});
            self.next = null;
            return;
        };
        thread.detach();
        self.running = true;
    }

    /// The list that is ready, if one is. The caller owns it.
    pub fn take(self: *Scanner) ?Done {
        sys.drain(self.wake_fd);
        self.lock.lock();
        defer self.lock.unlock();
        const done = self.ready;
        self.ready = null;
        return done;
    }

    /// Main is done with it. A scan still running finishes and frees it.
    pub fn destroy(self: *Scanner) void {
        self.lock.lock();
        if (self.running) {
            self.abandoned = true;
            self.lock.unlock();
            return;
        }
        self.lock.unlock();
        self.free();
    }

    fn free(self: *Scanner) void {
        if (self.ready) |*done| done.made.deinit();
        sys.close(self.wake_fd);
        std.heap.c_allocator.destroy(self);
    }

    fn run(self: *Scanner) void {
        while (true) {
            self.lock.lock();
            const a = self.next orelse {
                self.running = false;
                const abandoned = self.abandoned;
                self.lock.unlock();
                if (abandoned) self.free();
                return;
            };
            self.next = null;
            self.lock.unlock();
            const made = catalogue(self.music.slice(), if (a.has_current) a.current.slice() else null, a.number) orelse continue;
            self.lock.lock();
            // One that main never took is out of date now.
            if (self.ready) |*old| old.made.deinit();
            self.ready = .{ .number = a.number, .window = a.window, .made = made };
            self.lock.unlock();
            sys.wake(self.wake_fd);
        }
    }
};

/// Builds list number `number`. Files that can't play, or really live outside `music`, are listed as
/// "can't play". `current` is the open sound's path.
pub fn catalogue(music: []const u8, current: ?[]const u8, number: u64) ?Catalogue {
    const allocator = std.heap.c_allocator;
    var files = track.list(allocator, music, most) catch track.List{ .allocator = allocator };
    const line = allocator.alloc(u8, link.max_line) catch {
        files.deinit();
        return null;
    };
    var out: std.Io.Writer = .fixed(line);
    link.writeSoundsStart(&out, number) catch unreachable;
    const deadline = sys.monoNs() + list_time;
    var rows: usize = 0;
    for (files.paths.items) |path| {
        if (sys.monoNs() >= deadline) break;
        const seconds: u64 = blk: {
            const m = media.Media.open(path, music) catch break :blk 0;
            defer m.release();
            var opus = Opus.fromMedia(m) catch break :blk 0;
            defer opus.deinit();
            break :blk @max(opus.total() / rate, 1);
        };
        var buf: [256]u8 = undefined;
        const is_current = if (current) |c| std.mem.eql(u8, c, path) else false;
        if (!link.writeRow(&out, 0, .{ .name = track.title(&buf, path), .seconds = seconds, .current = is_current })) break;
        rows += 1;
    }
    // Rows that didn't make it have no file either.
    while (files.paths.items.len > rows) allocator.free(files.paths.pop().?);
    out.writeAll("\n") catch unreachable;
    const kept = allocator.realloc(line, out.end) catch line[0..out.end];
    return .{ .line = kept, .files = files };
}

test "a flood of list asks ends with the newest list, built off the asking thread" {
    const scanner = Scanner.create("/nonexistent/Music") orelse return error.OutOfMemory;
    defer scanner.destroy();
    for (1..51) |n| scanner.ask(.{ .number = n, .window = 7 });
    const deadline = sys.monoNs() + 10 * std.time.ns_per_s;
    var newest: u64 = 0;
    var lists: usize = 0;
    while (newest != 50) {
        try std.testing.expect(sys.monoNs() < deadline);
        var fds = [_]std.os.linux.pollfd{.{ .fd = scanner.wake_fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
        sys.poll(&fds, 100 * std.time.ns_per_ms) catch {};
        if (scanner.take()) |done| {
            var made = done.made;
            defer made.deinit();
            try std.testing.expect(done.number > newest);
            try std.testing.expectEqual(@as(u64, 7), done.window);
            newest = done.number;
            lists += 1;
        }
    }
    // Asks that came while a scan ran were folded into one.
    try std.testing.expect(lists < 50);
}
