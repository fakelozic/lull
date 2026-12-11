//! The terminal front end (`--no-window`): single keys and one status line. Also what the tests drive.
//! Main reads the keys itself in its `poll`, so unlike the Rust Lull there is no keys thread.

const std = @import("std");
const sys = @import("zui").os.sys;
const timecode = @import("timecode.zig");
const keys = @import("keys.zig");
const linux = std.os.linux;

/// Owns the terminal while Lull runs.
pub const Terminal = struct {
    interactive: bool,
    last_line: [96]u8 = undefined,
    last_len: usize = 0,
    original: ?linux.termios = null,
    keys: keys.Keys = .{},
    /// Stdin ended or failed: stop polling it. SIGHUP handles a closed terminal.
    input_open: bool = true,

    /// No terminal: the window is the front end. Every call does nothing.
    pub fn none() Terminal {
        return .{ .interactive = false, .input_open = false };
    }

    /// Switches stdin to single keys when it is a terminal.
    pub fn open() Terminal {
        var self: Terminal = .{ .interactive = sys.isTerminal(1) };
        var original: linux.termios = undefined;
        if (linux.errno(linux.tcgetattr(0, &original)) == .SUCCESS) {
            var raw = original;
            // ISIG stays on so Ctrl+C works. IXON goes off so Ctrl+Q reaches us.
            raw.lflag.ICANON = false;
            raw.lflag.ECHO = false;
            raw.iflag.IXON = false;
            // Ctrl+Z off: a stopped player would leave the stream open and run the buffer empty.
            raw.cc[@backingInt(linux.V.SUSP)] = 0;
            raw.cc[@backingInt(linux.V.MIN)] = 1;
            raw.cc[@backingInt(linux.V.TIME)] = 0;
            if (linux.errno(linux.tcsetattr(0, .NOW, &raw)) == .SUCCESS) self.original = original;
        }
        return self;
    }

    /// Puts the terminal back as it was.
    pub fn close(self: *Terminal) void {
        // Settings first: they matter more than the newline, which may not fit.
        if (self.original) |original| _ = linux.tcsetattr(0, .NOW, &original);
        _ = self.print("\n");
    }

    /// Reads what is waiting on stdin and hands each completed key to `on_key`.
    pub fn readKeys(self: *Terminal, context: anytype, comptime on_key: fn (@TypeOf(context), keys.Action) void) void {
        var buf: [32]u8 = undefined;
        const got = sys.read(0, &buf) catch |e| switch (e) {
            error.Interrupted, error.WouldBlock => return,
            else => {
                self.input_open = false;
                return;
            },
        };
        if (got == 0) {
            self.input_open = false;
            return;
        }
        for (buf[0..got]) |b| if (self.keys.push(b)) |action| on_key(context, action);
    }

    /// Shows the sound's name and the keys.
    pub fn intro(self: *Terminal, title: []const u8) void {
        var buf: [512]u8 = undefined;
        _ = self.print(std.fmt.bufPrint(&buf, "{s}\nSpace play/pause   Left/Right 30 s   Up/Down volume   q quit\n", .{title[0..@min(title.len, 400)]}) catch return);
    }

    /// Redraws the status line if it changed. `position` and `total` are in frames.
    pub fn status(self: *Terminal, label: []const u8, position: u64, total: u64, volume: u8) void {
        if (!self.interactive) return;
        var at: [24]u8 = undefined;
        var of: [24]u8 = undefined;
        var line: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "{s:<14}{s} / {s}   volume {d}%", .{
            label, timecode.format(&at, position / timecode.rate), timecode.format(&of, total / timecode.rate), volume,
        }) catch return;
        if (std.mem.eql(u8, text, self.last_line[0..self.last_len])) return;
        var out: [128]u8 = undefined;
        if (!self.print(std.fmt.bufPrint(&out, "\r\x1b[K{s}", .{text}) catch return)) return;
        @memcpy(self.last_line[0..text.len], text);
        self.last_len = text.len;
    }

    /// Forces a redraw, for after a log line printed over the status.
    pub fn invalidate(self: *Terminal) void {
        self.last_len = 0;
    }

    /// False if it was skipped.
    fn print(self: *Terminal, text: []const u8) bool {
        if (!self.interactive) return false;
        // A terminal that stops reading (frozen, or an ssh link that hangs) would block main and
        // with it every signal and the last save. So write only when there is room: a terminal
        // reports writable while under 256 bytes wait, and a status line is shorter than that.
        var fds = [_]linux.pollfd{.{ .fd = 1, .events = linux.POLL.OUT, .revents = 0 }};
        const ready = linux.poll(&fds, 1, 0);
        if (linux.errno(ready) != .SUCCESS or ready == 0 or fds[0].revents & linux.POLL.OUT == 0) {
            return false;
        }
        // A closed terminal is handled by SIGHUP, not here.
        sys.writeAll(1, text) catch {};
        return true;
    }
};
