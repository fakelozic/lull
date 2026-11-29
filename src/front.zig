//! The window across restarts: starting it, raising it, putting it away, and surviving its crashes.

const std = @import("std");
const sys = @import("sys.zig");
const log = @import("log.zig");
const link = @import("link.zig");
const host = @import("host.zig");
const Window = host.Window;

/// Restarts allowed inside `restart_window`.
const restarts = 3;
const restart_window: u64 = 60 * std.time.ns_per_s;
/// A window that hasn't said hello by now is stuck.
const startup_limit: u64 = 15 * std.time.ns_per_s;
/// Trays that take focus on mouse-down do it just before they report the click, so focus lost this
/// recently still means "the window was in front when the person clicked".
const focus_grace: u64 = 400 * std.time.ns_per_ms;

/// What became of a window that went away.
pub const After = enum {
    /// Another is starting.
    restarted,
    /// Too many crashes. The sound plays on.
    gave_up,
    /// It never managed to open, so there is no way to control lull.
    never_opened,
};

pub const Windowed = struct {
    run: [16]u8 = undefined,
    run_len: usize = 0,
    window: ?*Window = null,
    /// The one being replaced, kept on screen until the new one is up, so raising never blinks.
    old: ?*Window = null,
    leaving: [8]host.Leaving = undefined,
    leaving_count: usize = 0,
    crashes: [restarts + 1]u64 = undefined,
    crash_count: usize = 0,
    focused: bool = false,
    unfocused_at: ?u64 = null,
    next_id: u64 = 1,
    opened: bool = false,
    sent: ?link.Status = null,
    /// The running window is still to say hello, since this.
    starting: ?u64 = null,
    /// The latest title and list, kept until a full outbox has room. Losing one would lose it for good.
    title: [600]u8 = undefined,
    title_len: usize = 0,
    list: ?[]u8 = null,

    /// Starts the first window.
    pub fn start(self: *Windowed, run: []const u8, token: ?[]const u8) !void {
        self.* = .{};
        self.run_len = @min(run.len, 16);
        @memcpy(self.run[0..self.run_len], run[0..self.run_len]);
        try self.spawn(token);
    }

    fn spawn(self: *Windowed, token: ?[]const u8) !void {
        const id = self.next_id;
        self.next_id += 1;
        self.window = try Window.start(id, self.run[0..self.run_len], token);
        self.sent = null;
        self.title_len = 0;
        self.dropList();
        self.starting = sys.monoNs();
        self.focused = false;
        self.unfocused_at = null;
    }

    fn dropList(self: *Windowed) void {
        if (self.list) |l| std.heap.c_allocator.free(l);
        self.list = null;
    }

    fn retire(self: *Windowed, window: *Window) void {
        const leaving = window.retire() orelse return;
        _ = self.reap();
        if (self.leaving_count == self.leaving.len) {
            // Too many at once: wait for the oldest rather than lose track of it.
            self.leaving[0].finish();
            _ = self.reap();
        }
        self.leaving[self.leaving_count] = leaving;
        self.leaving_count += 1;
    }

    /// Collects windows that have left. True while some are still leaving.
    pub fn reap(self: *Windowed) bool {
        var kept: usize = 0;
        for (self.leaving[0..self.leaving_count]) |*l| {
            if (!l.check()) {
                self.leaving[kept] = l.*;
                kept += 1;
            }
        }
        self.leaving_count = kept;
        return kept > 0;
    }

    /// Waits for every window to be gone, at most a second each.
    pub fn finish(self: *Windowed) void {
        for (self.leaving[0..self.leaving_count]) |*l| l.finish();
        self.leaving_count = 0;
        self.dropList();
    }

    /// True if `id` is the window that is running now.
    pub fn isCurrent(self: *const Windowed, id: u64) bool {
        return if (self.window) |w| w.id == id else false;
    }

    pub fn pid(self: *const Windowed) ?i32 {
        return if (self.window) |w| w.pid else null;
    }

    /// The window said hello: it is up and needs the full picture.
    pub fn saidHello(self: *Windowed) void {
        self.opened = true;
        self.starting = null;
        if (self.old) |old| self.retire(old);
        self.old = null;
        self.sent = null;
    }

    /// Brings the window up, with focus if `token` allows it. Wayland can't raise an existing window
    /// for us, so one that is already open is replaced: the new one appears, then the old one goes.
    pub fn bringUp(self: *Windowed, token: ?[]const u8) !void {
        if (self.window != null and self.starting != null) return; // One is a few milliseconds from appearing.
        if (self.old) |older| self.retire(older);
        self.old = null;
        const current = self.window;
        self.crash_count = 0;
        self.spawn(token) catch |err| {
            self.window = current;
            return err;
        };
        self.old = current;
    }

    /// Takes the window away. All its memory comes back.
    pub fn putAway(self: *Windowed) void {
        if (self.window) |w| self.retire(w);
        if (self.old) |w| self.retire(w);
        self.window = null;
        self.old = null;
        self.starting = null;
        self.focused = false;
        self.unfocused_at = null;
    }

    /// Notes focus.
    pub fn setFocused(self: *Windowed, focused: bool) void {
        if (self.focused and !focused) self.unfocused_at = sys.monoNs();
        self.focused = focused;
    }

    /// True if a window is up or on its way.
    pub fn isUp(self: *const Windowed) bool {
        return self.window != null;
    }

    /// True if the window is up and has focus.
    pub fn isFocused(self: *const Windowed) bool {
        const just_lost = if (self.unfocused_at) |at| sys.monoNs() - at < focus_grace else false;
        return self.window != null and (self.focused or just_lost);
    }

    /// True if the running window has been starting for far too long.
    pub fn isStuckStarting(self: *const Windowed) bool {
        const since = self.starting orelse return false;
        return self.window != null and sys.monoNs() - since > startup_limit;
    }

    /// Queues the title, and keeps it until it has gone.
    pub fn sendTitle(self: *Windowed, title: []const u8) void {
        var w: std.Io.Writer = .fixed(&self.title);
        link.writeTitle(&w, title[0..@min(title.len, 512)]) catch return;
        self.title_len = w.end;
        self.flush();
    }

    /// Queues a whole list message, and keeps it until it has gone. Takes `bytes`.
    pub fn sendList(self: *Windowed, bytes: []u8) void {
        self.dropList();
        self.list = bytes;
        self.flush();
    }

    fn flush(self: *Windowed) void {
        const w = self.window orelse return;
        if (self.title_len > 0 and w.queue(self.title[0..self.title_len])) self.title_len = 0;
        if (self.list) |l| if (w.queue(l)) self.dropList();
    }

    /// Sends levels. A late frame is worthless, so it is dropped quietly.
    pub fn sendLevels(self: *Windowed, delay_ms: u16, levels: link.Levels) void {
        const w = self.window orelse return;
        if (w.room() < 256) return;
        var out = w.draft();
        link.writeLevels(&out, delay_ms, levels) catch return;
        w.commit(&out);
    }

    /// Sends a snapshot, if it changed.
    pub fn show(self: *Windowed, status: link.Status) void {
        self.flush();
        if (self.sent) |s| if (s.eql(status)) return;
        const w = self.window orelse return;
        if (w.room() < 128) return;
        var out = w.draft();
        link.writeStatus(&out, status) catch return;
        w.commit(&out);
        self.sent = status;
    }

    /// The window went away without being closed: start another, within reason.
    pub fn crashed(self: *Windowed) After {
        self.focused = false;
        self.starting = null;
        if (self.old) |old| self.retire(old);
        self.old = null;
        if (self.window) |w| {
            var buf: [64]u8 = undefined;
            const how = w.ending(&buf);
            log.warnf("window.crashed", "window={d} pid={d} ending={s}", .{ w.id, w.pid, how });
            self.retire(w);
            self.window = null;
        }
        const now = sys.monoNs();
        var kept: usize = 0;
        for (self.crashes[0..self.crash_count]) |at| if (now - at < restart_window) {
            self.crashes[kept] = at;
            kept += 1;
        };
        self.crash_count = kept;
        if (self.crash_count < self.crashes.len) {
            self.crashes[self.crash_count] = now;
            self.crash_count += 1;
        }
        if (self.crash_count <= restarts) {
            if (self.spawn(null)) |_| return .restarted else |err| log.errf("window.start_failed", "{s}", .{sys.describe(err)});
        }
        return if (self.opened) .gave_up else .never_opened;
    }
};
