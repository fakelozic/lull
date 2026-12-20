//! The window across restarts: starting it, raising it, putting it away, and surviving its crashes.

const std = @import("std");
const sys = @import("zui").os.sys;
const log = @import("zui").os.log;
const link = @import("link.zig");
const host = @import("host.zig");
const plan = @import("timer/plan.zig");
const Window = host.Window;

/// Restarts allowed inside `restart_window`.
const restarts = 3;
const restart_window: u64 = 60 * std.time.ns_per_s;
/// A window that hasn't said hello by now is stuck.
const startup_limit: u64 = 15 * std.time.ns_per_s;
/// Trays that take focus on mouse-down do it just before they report the click, so focus lost this
/// recently still means "the window was in front when the person clicked".
const focus_grace: u64 = 400 * std.time.ns_per_ms;

/// The person's limit is 50 MB for lull as a whole. The sound process takes up to 12 MB of it (it
/// peaks near 11), 3 MB is spare, and the windows share the rest: each costs `window_base` for its
/// code, fonts and tables, plus the grant for its pixels. A window never keeps more pixels than
/// its grant, and a grant only grows when the memory is free, so the total can't pass the limit,
/// even while a window that is being replaced and its successor are both alive.
const MB = 1024 * 1024;
const windows_budget: usize = (50 - 12 - 3) * MB;
const window_base: usize = 5 * MB;
/// 3x is the most a window draws at.
const most_grant = link.pixelBytes(3 * 120);
/// 1x: the least a window is started with.
const least_grant = link.pixelBytes(120);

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
    /// The timer's slots and state as the window last had them.
    sent_plan: ?plan.Saved = null,
    sent_timer: ?link.TimerView = null,
    /// The window is to show the Timer drawer, once there is room to say so.
    open_timer: bool = false,
    /// The running window is still to say hello, since this.
    starting: ?u64 = null,
    /// A restart is waiting for leaving windows to give back their memory or their places.
    pending: bool = false,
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
        // Every window that is alive must have a place among the leaving when it goes, so retiring
        // one never has to wait. With all places taken by windows that won't die, none starts.
        _ = self.reap();
        const alive = @as(usize, @intFromBool(self.window != null)) + @intFromBool(self.old != null);
        if (self.leaving_count + alive + 1 > self.leaving.len) return error.Busy;
        // What the others hold stays theirs until they are gone.
        const free = windows_budget -| self.spent(null);
        if (free < window_base + least_grant) return error.Busy;
        const grant = @min(most_grant, free - window_base);
        const id = self.next_id;
        self.next_id += 1;
        self.window = try Window.start(id, self.run[0..self.run_len], token, grant);
        self.sent = null;
        self.sent_plan = null;
        self.sent_timer = null;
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

    fn retire(self: *Windowed, window: *Window, by_itself: bool) void {
        const leaving = window.retire(by_itself) orelse return;
        // `spawn` kept a place for it.
        std.debug.assert(self.leaving_count < self.leaving.len);
        self.leaving[self.leaving_count] = leaving;
        self.leaving_count += 1;
    }

    /// Collects windows that have left, and gives what they held to the window that is up.
    /// True while some are still leaving.
    pub fn reap(self: *Windowed) bool {
        var kept: usize = 0;
        for (self.leaving[0..self.leaving_count]) |*l| {
            if (!l.check()) {
                self.leaving[kept] = l.*;
                kept += 1;
            }
        }
        self.leaving_count = kept;
        if (self.pending and self.window == null) {
            // Cleared first: `spawn` reaps too.
            self.pending = false;
            self.spawn(null) catch |err| {
                if (err == error.Busy) self.pending = true else log.errf("window.start_failed", "{s}", .{sys.describe(err)});
            };
        }
        self.regrant();
        return kept > 0 or self.pending;
    }

    /// Memory the windows hold, `except` left out.
    fn spent(self: *const Windowed, except: ?*const Window) usize {
        var total: usize = 0;
        if (self.window) |w| if (w != except) {
            total += window_base + w.grant;
        };
        if (self.old) |w| if (w != except) {
            total += window_base + w.grant;
        };
        for (self.leaving[0..self.leaving_count]) |l| total += window_base + l.grant;
        return total;
    }

    /// Raises the grant of the window that is up, as far as the others leave room for.
    fn regrant(self: *Windowed) void {
        const w = self.window orelse return;
        const free = windows_budget -| self.spent(w);
        const want = @min(most_grant, free -| window_base);
        if (want <= w.grant) return;
        var line: [32]u8 = undefined;
        var out: std.Io.Writer = .fixed(&line);
        link.writeGrant(&out, want) catch return;
        // Raised only once it is on its way: a full outbox tries again on the next reap.
        if (w.queue(out.buffered())) w.grant = want;
    }

    /// At exit: waits for every window to be gone, two seconds in all at most.
    pub fn finish(self: *Windowed) void {
        const deadline = sys.monoNs() + 2 * std.time.ns_per_s;
        for (self.leaving[0..self.leaving_count]) |*l| l.finish(deadline);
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
        if (self.old) |old| self.retire(old, false);
        self.old = null;
        self.sent = null;
        self.sent_plan = null;
        self.sent_timer = null;
    }

    /// Brings the window up, with focus if `token` allows it. Wayland can't raise an existing window
    /// for us, so one that is already open is replaced: the new one appears, then the old one goes.
    pub fn bringUp(self: *Windowed, token: ?[]const u8) !void {
        if (self.window != null and self.starting != null) return; // One is a few milliseconds from appearing.
        if (self.old) |older| self.retire(older, false);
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
        self.pending = false;
        if (self.window) |w| self.retire(w, false);
        if (self.old) |w| self.retire(w, false);
        self.window = null;
        self.old = null;
        self.starting = null;
        self.focused = false;
        self.unfocused_at = null;
    }

    /// Notes focus.
    pub fn setFocused(self: *Windowed, focused: bool) void {
        if (focused != self.focused) log.notef("window.focus", "focused={}", .{focused});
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

    /// Sends the timer's slots and state, each if it changed. While a timer runs the state changes
    /// once a second, and is sent only while the window is up.
    pub fn showTimer(self: *Windowed, saved: plan.Saved, view: link.TimerView) void {
        const w = self.window orelse return;
        if (self.sent_plan == null or !self.sent_plan.?.eql(saved)) {
            if (w.room() < 128) return;
            var out = w.draft();
            link.writeTimerPlan(&out, saved) catch return;
            w.commit(&out);
            self.sent_plan = saved;
        }
        if (self.sent_timer == null or !self.sent_timer.?.eql(view)) {
            if (w.room() < 128) return;
            var out = w.draft();
            link.writeTimerState(&out, view) catch return;
            w.commit(&out);
            self.sent_timer = view;
        }
        // After the plan and state, so the drawer opens on what is true.
        if (self.open_timer) {
            if (w.room() < 16) return;
            var out = w.draft();
            link.writeOpenTimer(&out) catch return;
            w.commit(&out);
            self.open_timer = false;
        }
    }

    /// The window is to open the Timer drawer: `--timer`, now or from a second launch.
    pub fn openTimer(self: *Windowed) void {
        self.open_timer = true;
    }

    /// The window went away without being closed: start another, within reason.
    pub fn crashed(self: *Windowed) After {
        self.focused = false;
        self.starting = null;
        if (self.old) |old| self.retire(old, false);
        self.old = null;
        if (self.window) |w| {
            // How it ended is logged as window.ended once it has been reaped.
            log.warnf("window.crashed", "window={d} pid={d}", .{ w.id, w.pid });
            self.retire(w, true);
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
            if (self.spawn(null)) |_| return .restarted else |err| {
                if (err == error.Busy) {
                    log.warn("window.waiting", "windows that are leaving still hold its memory");
                    self.pending = true;
                    return .restarted;
                }
                log.errf("window.start_failed", "{s}", .{sys.describe(err)});
            }
        }
        return if (self.opened) .gave_up else .never_opened;
    }
};

test "two windows at 3x never pass the budget, and the survivor gets it all back" {
    var wd: Windowed = .{};
    // A 3x window is being replaced: the old one holds its full grant, still leaving.
    wd.leaving[0] = .{ .id = 1, .pid = 0, .until = 0, .grant = most_grant };
    wd.leaving_count = 1;
    var new: Window = .{ .id = 2, .pid = 0, .socket = -1, .stderr = -1, .grant = least_grant };
    wd.window = &new;
    wd.regrant();
    // It may grow only into what the old one left (at 360 x 470 that is all of 3x).
    try std.testing.expect(wd.spent(null) <= windows_budget);
    try std.testing.expectEqual(@min(most_grant, windows_budget - 2 * window_base - most_grant), new.grant);
    try std.testing.expect(std.mem.startsWith(u8, new.out[0..new.out_len], "G\t"));
    // The old one is gone: the new one may now draw at 3x.
    wd.leaving_count = 0;
    wd.regrant();
    try std.testing.expectEqual(most_grant, new.grant);
    try std.testing.expect(wd.spent(null) <= windows_budget);
    // The arithmetic behind the 50 MB: one window at 3x leaves room for a 1x one beside it.
    try std.testing.expect(2 * window_base + most_grant + least_grant <= windows_budget);
    wd.window = null;
}
