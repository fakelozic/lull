//! The one logger: JSON lines in `~/.local/state/lull/logs`, 7 days kept. The same files and
//! format as the Rust Lull (docs/operations.md lists the events).
//!
//! Important events also go to stderr as `lull: <event> <detail>`, for the terminal and the journal.
//! It never fails and never stops the app: stderr or the disk can vanish and we must still save.
//! The audio thread never calls it; it reports events to main, which logs them.

const std = @import("std");
const sys = @import("sys.zig");
const sync = @import("sync.zig");
const record = @import("log/record.zig");
const Files = @import("log/files.zig").Files;
const Limit = @import("log/limit.zig").Limit;

pub const Process = enum { sound, window };

const Log = struct {
    writer: record.Writer,
    files: ?Files,
    /// The window's stderr is captured by the sound process, so it only echoes if the file fails.
    echo: bool,
    home: sys.Path,
    run: [16]u8,
};

var log: ?Log = null;
/// Lines come from more than one thread.
var mutex: sync.Mutex = .{};
var limit: Limit = .{};
var pruned_on: i64 = -1;
var said_full = false;
var said_broken = false;
/// A panic while writing a line would log, and must not wait for itself.
threadlocal var writing = false;

/// Starts logging to files in `folder`. Call once, first thing. If the folder can't be used,
/// logging carries on to stderr alone.
pub fn start(process: Process, run: []const u8, folder: []const u8, home: []const u8) void {
    if (log != null) return;
    const files = Files.open(folder);
    log = .{
        .writer = .{ .process = @tagName(process), .run = "", .pid = std.os.linux.getpid(), .home = "" },
        .files = files catch null,
        .echo = process == .sound or std.meta.isError(files),
        .home = sys.Path.from(home) catch .{},
        .run = undefined,
    };
    const l = &log.?;
    const kept = run[0..@min(run.len, l.run.len)];
    @memcpy(l.run[0..kept.len], kept);
    l.writer.run = l.run[0..kept.len];
    l.writer.home = l.home.slice();
    if (l.echo) echo.start();
    if (files) |_| {} else |problem| warn("log.unavailable", sys.describe(problem));
}

/// A new run id: the start time in ms, in hex.
pub fn newRun(buf: *[16]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{x}", .{sys.wallNs() / std.time.ns_per_ms}) catch unreachable;
}

/// A milestone, in the file and on stderr.
pub fn event(name: []const u8, detail: []const u8) void {
    write(.info, name, detail, true);
}

/// Detail for later (a press, a device name). File only, so the terminal stays readable.
pub fn note(name: []const u8, detail: []const u8) void {
    write(.info, name, detail, false);
}

/// Odd, but handled.
pub fn warn(name: []const u8, detail: []const u8) void {
    write(.warn, name, detail, true);
}

/// Something broke.
pub fn err(name: []const u8, detail: []const u8) void {
    write(.@"error", name, detail, true);
}

pub fn eventf(name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    event(name, std.fmt.bufPrint(&buf, fmt, args) catch fmt);
}

pub fn notef(name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    note(name, std.fmt.bufPrint(&buf, fmt, args) catch fmt);
}

pub fn warnf(name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    warn(name, std.fmt.bufPrint(&buf, fmt, args) catch fmt);
}

pub fn errf(name: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    err(name, std.fmt.bufPrint(&buf, fmt, args) catch fmt);
}

fn write(level: record.Level, name: []const u8, detail: []const u8, show: bool) void {
    if (writing) return;
    writing = true;
    defer writing = false;
    mutex.lock();
    const l = if (log) |*l| l else null;
    // The file first: stderr is the one that can be stuck.
    if (l) |it| if (it.files) |*files| save(it, files, level, name, detail);
    const echoes = l == null or l.?.echo;
    mutex.unlock();
    if (show and echoes) sayf("{s} {s}", .{ name, detail });
}

fn save(l: *Log, files: *const Files, level: record.Level, name: []const u8, detail: []const u8) void {
    const millis = sys.wallNs() / std.time.ns_per_ms;
    const day: i64 = @intCast(millis / 86_400_000);
    var buf: [record.line_limit]u8 = undefined;
    if (pruned_on != day) {
        pruned_on = day;
        said_full = false;
        if (files.prune(day)) |_| {} else |problem| sayf("log.prune_failed {s}", .{sys.describe(problem)});
    }
    var dropped: u32 = 0;
    if (!std.mem.eql(u8, name, "process.panic") and !std.mem.startsWith(u8, name, "shutdown.")) {
        dropped = limit.check(name, millis) orelse return;
    }
    if (dropped > 0) {
        var what: [96]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        const text = std.fmt.bufPrint(&what, "event={s} lines={d}", .{ name[0..@min(name.len, 40)], dropped }) catch "";
        l.writer.line(&out, millis, .warn, "log.suppressed", text) catch {};
        if (files.append(day, out.buffered(), false)) |_| {} else |problem| sayf("log.write_failed {s}", .{sys.describe(problem)});
    }
    const vital = level != .info or std.mem.startsWith(u8, name, "shutdown.") or std.mem.eql(u8, name, "app.start");
    var out: std.Io.Writer = .fixed(&buf);
    l.writer.line(&out, millis, level, name, detail) catch return;
    if (files.append(day, out.buffered(), vital)) |fitted| {
        // Only the sound process says it: the window's stderr is logged, which would fill the reserve.
        if (!fitted and l.echo and !said_full) {
            said_full = true;
            sayf("log.full today's log is full", .{});
        }
    } else |problem| if (!said_broken) {
        said_broken = true;
        sayf("log.write_failed {s}", .{sys.describe(problem)});
    }
}

/// For the panic handler: logs the message. The default handler then prints and aborts.
pub fn panicked(msg: []const u8, address: ?usize) void {
    var buf: [600]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "at=0x{x} message={s}", .{ address orelse 0, msg[0..@min(msg.len, 500)] }) catch msg;
    write(.@"error", "process.panic", text, true);
    flush();
}

/// Gives stderr a moment to catch up. Call last thing before exiting.
pub fn flush() void {
    echo.flush();
}

fn sayf(comptime fmt: []const u8, args: anytype) void {
    var line: [echo.width]u8 = undefined;
    echo.say(std.fmt.bufPrint(&line, fmt, args) catch line[0..]);
}

/// stderr gets its own thread: a terminal paused with Ctrl+S, or a pipe nobody reads, blocks
/// whoever writes to it, and that must never be main.
const echo = struct {
    const width = 400;
    const Line = struct { len: u16, text: [width]u8 };
    /// Lines that may wait for stderr. More are dropped: the file has them.
    var lines: sync.Queue(Line, 64) = .{};
    var wake_fd: sys.fd_t = -1;
    var running = false;
    /// Lines taken off the queue and not yet written.
    var busy = std.atomic.Value(u32).init(0);

    fn start() void {
        wake_fd = sys.eventFd() catch return;
        lines.wake_fd = wake_fd;
        // Zig 0.17 keeps each thread's 256 KB crash-handler stack in its thread-local storage, which
        // glibc carves out of the thread's stack: anything smaller fails to start.
        const thread = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, loop, .{}) catch return;
        thread.detach();
        running = true;
    }

    fn say(text: []const u8) void {
        var line: Line = .{ .len = @intCast(@min(text.len, width)), .text = undefined };
        @memcpy(line.text[0..line.len], text[0..line.len]);
        if (!running) return print(&line);
        // A full queue means stderr is stuck. The file has the line.
        _ = lines.push(line);
    }

    fn loop() void {
        while (true) {
            var fds = [_]std.os.linux.pollfd{.{ .fd = wake_fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
            // Woken by each line, so no timeout is needed: a day at a time.
            sys.poll(&fds, 86_400 * std.time.ns_per_s) catch {};
            sys.drain(wake_fd);
            while (true) {
                _ = busy.fetchAdd(1, .acquire);
                defer _ = busy.fetchSub(1, .release);
                const line = lines.pop() orelse break;
                print(&line);
            }
        }
    }

    fn print(line: *const Line) void {
        var out: [width + 16]u8 = undefined;
        const clear = if (sys.isTerminal(2)) "\r\x1b[K" else "";
        const text = std.fmt.bufPrint(&out, "{s}lull: {s}\n", .{ clear, line.text[0..line.len] }) catch return;
        // Nowhere left to report a failure to write the log itself.
        sys.writeAll(2, text) catch {};
    }

    fn flush() void {
        if (!running) return;
        // A stuck stderr only costs this wait.
        const until = sys.monoNs() + 300 * std.time.ns_per_ms;
        while (sys.monoNs() < until) {
            if (lines.count() == 0 and busy.load(.acquire) == 0) return;
            sys.sleepNs(5 * std.time.ns_per_ms);
        }
    }
};
