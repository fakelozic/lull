//! The focus timer as the sound process keeps it: the three slots, the running timer and its
//! crash copy, the floating glass, and the chime. Main owns it and drives it from its one `poll`.
//!
//! Nothing of the timer costs anything while none runs: the glass is closed, its connection and
//! memory are gone, and no wake-up is asked for. Logs never say when a timer started or ended:
//! the line's time would tell.

const std = @import("std");
const sys = @import("../sys.zig");
const log = @import("../log.zig");
const link = @import("../link.zig");
const private_file = @import("../private_file.zig");
const plan = @import("plan.zig");
const timer_mod = @import("timer.zig");
const glass_mod = @import("glass.zig");
const cue_mod = @import("cue.zig");

const Timer = timer_mod.Timer;
const Glass = glass_mod.Glass;
const s = std.time.ns_per_s;
const ms = std.time.ns_per_ms;

/// How long to wait before trying the glass again after the display refused or dropped it.
pub const retry_after: u64 = 2 * s;
/// A desktop without layer-shell (GNOME) won't grow one: look again only now and then.
const retry_unsupported: u64 = 60 * s;
/// No honest saved file is larger.
const most_file = 256;

/// Where the timer keeps what it keeps.
pub const Files = struct {
    slots: sys.Path,
    /// The running timer, for coming back after a crash. Erased when it stops.
    copy: sys.Path,
    glass: glass_mod.Files,
    /// tomat's slots and glass place, read once if lull has none of its own.
    tomat_slots: ?sys.Path = null,
    tomat_position: ?sys.Path = null,
};

/// What the tray shows of the timer. It changes at a start, a pause, a phase and a stop, never
/// with the seconds, so the bus stays quiet while it counts.
pub const Tray = struct {
    state: enum { off, focus, rest } = .off,
    paused: bool = false,
    /// The phase's length.
    minutes: u16 = 0,

    pub fn eql(a: Tray, b: Tray) bool {
        return std.meta.eql(a, b);
    }
};

pub const Keeper = struct {
    /// Null in tests: then nothing is read or written.
    files: ?Files = null,
    saved: plan.Saved = .{},
    timer: ?Timer = null,
    glass: ?*Glass = null,
    /// Not before then (monotonic), after the display refused the glass.
    glass_retry: ?u64 = null,
    /// What the glass last failed with, so a failure that repeats every 2 s is logged once.
    glass_failure: ?anyerror = null,
    /// Found the first time it rings.
    cue: ?cue_mod.Cue = null,

    /// Reads the saved slots and brings back a timer that was running when lull last stopped.
    pub fn load(files: Files, now: u64) Keeper {
        var k: Keeper = .{ .files = files };
        k.saved = readSlots(files) orelse .{};
        var buf: [most_file]u8 = undefined;
        if (private_file.read(files.copy.z(), &buf)) |bytes| {
            k.timer = Timer.restore(bytes, now);
        } else |_| {}
        // One whose round ended meanwhile is let go: its copy too.
        if (k.timer == null) k.saveCopy();
        seedPosition(files);
        return k;
    }

    // ---- the timer ----

    pub fn running(self: *const Keeper) bool {
        return self.timer != null;
    }

    pub fn phase(self: *const Keeper) ?timer_mod.Phase {
        return if (self.timer) |*t| t.phase() else null;
    }

    pub fn paused(self: *const Keeper) bool {
        return if (self.timer) |t| t.paused else false;
    }

    /// Starts `slot`'s focus at `now`. One that is running is replaced only if `replace`.
    /// False if nothing started.
    pub fn start(self: *Keeper, slot: plan.Slot, now: u64, replace: bool) bool {
        if (self.timer != null and !replace) return false;
        self.timer = .start(slot, now);
        self.saveCopy();
        return true;
    }

    /// Pauses or resumes. False if there is no timer, or it already was.
    pub fn setPaused(self: *Keeper, on: bool, now: u64) bool {
        const t = if (self.timer) |*one| one else return false;
        if (t.paused == on) return false;
        t.setPaused(on, now);
        self.saveCopy();
        return true;
    }

    /// Stops it, as if it had run out. False if none ran.
    pub fn stop(self: *Keeper) bool {
        if (self.timer == null) return false;
        self.timer = null;
        self.saveCopy();
        return true;
    }

    /// Counts the time up to `now`. At the break's end the timer is gone.
    pub fn tick(self: *Keeper, now: u64) timer_mod.Tick {
        const t = if (self.timer) |*one| one else return .same;
        const what = t.tick(now);
        switch (what) {
            .same => {},
            .rest => self.saveCopy(),
            .over => {
                self.timer = null;
                self.saveCopy();
            },
        }
        return what;
    }

    /// How long until what it shows changes: the next second. Null while paused or with none.
    pub fn nextChange(self: *const Keeper) ?u64 {
        const t = self.timer orelse return null;
        return t.nextChange();
    }

    /// Time left in this phase, in ns.
    pub fn left(self: *const Keeper) u64 {
        return if (self.timer) |*t| t.left() else 0;
    }

    /// What the window shows.
    pub fn view(self: *const Keeper) link.TimerView {
        const t = self.timer orelse return .off;
        const phase_now = t.phase();
        const length: u16 = if (phase_now == .focus) t.slot.focus else t.slot.rest;
        const total: u32 = @as(u32, length) * 60;
        const left_ns = t.left();
        const seconds: u32 = @intCast(@min(left_ns / s + @intFromBool(left_ns % s > 0), total));
        return .{ .on = .{ .phase = phase_now, .paused = t.paused, .seconds = seconds, .total = total, .next = t.nextBreak() } };
    }

    /// What the tray shows.
    pub fn tray(self: *const Keeper) Tray {
        const t = self.timer orelse return .{};
        const phase_now = t.phase();
        return .{
            .state = if (phase_now == .focus) .focus else .rest,
            .paused = t.paused,
            .minutes = if (phase_now == .focus) t.slot.focus else t.slot.rest,
        };
    }

    // ---- slots ----

    /// Keeps new slots. False if nothing changed.
    pub fn saveSlots(self: *Keeper, slots: plan.Slots) bool {
        if (slots.eql(self.saved.slots)) return false;
        self.saved.slots = slots;
        self.writeSlots();
        return true;
    }

    /// Keeps whether the timer leads the sound. False if nothing changed.
    pub fn setLink(self: *Keeper, on: bool) bool {
        if (on == self.saved.link_sound) return false;
        self.saved.link_sound = on;
        self.writeSlots();
        return true;
    }

    fn writeSlots(self: *const Keeper) void {
        const files = self.files orelse return;
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{f}\n", .{self.saved}) catch unreachable;
        private_file.replace(files.slots.slice(), text) catch |err| log.warn("slots.save_failed", sys.describe(err));
    }

    /// Only the running timer is kept, and only until it stops.
    fn saveCopy(self: *const Keeper) void {
        const files = self.files orelse return;
        if (self.timer) |t| {
            var buf: [96]u8 = undefined;
            var line: [100]u8 = undefined;
            const text = std.fmt.bufPrint(&line, "{s}\n", .{t.save(&buf)}) catch unreachable;
            private_file.replace(files.copy.slice(), text) catch |err| log.warn("timer.save_failed", sys.describe(err));
        } else sys.removeIfThere(files.copy.z()) catch |err| log.warn("timer.save_failed", sys.describe(err));
    }

    /// At exit: the copy is brought up to date, so the timer carries on when lull is back.
    pub fn finish(self: *Keeper) void {
        if (self.timer) |*t| {
            _ = t.tick(sys.wallNs());
            self.saveCopy();
        }
        self.closeGlass();
    }

    // ---- the chime ----

    /// Chimes, finding a player the first time.
    pub fn ring(self: *Keeper) void {
        if (self.cue == null) self.cue = .find();
        self.cue.?.ring();
    }

    /// Lets chimes that finished go. True while some still play.
    pub fn reapChimes(self: *Keeper) bool {
        const cue = if (self.cue) |*c| c else return false;
        cue.reap();
        return cue.count > 0;
    }

    // ---- the glass ----

    /// Opens, updates or closes the glass to match the timer. `movable` while lull's window is up.
    /// Any trouble closes it, and it is tried again later; the sound never notices.
    pub fn followGlass(self: *Keeper, movable: bool, now: u64) void {
        const t = self.timer orelse {
            self.closeGlass();
            self.glass_retry = null;
            self.glass_failure = null;
            return;
        };
        const files = self.files orelse return;
        const showing: glass_mod.Showing = .{ .phase = t.phase(), .paused = t.paused, .left = t.left() };
        if (self.glass == null) {
            if (self.glass_retry) |at| if (now < at) return;
            self.glass = Glass.open(files.glass, showing) catch |err| return self.glassFailed(err, null);
            self.glass_retry = null;
            if (self.glass_failure != null) log.note("glass.back", "");
            self.glass_failure = null;
        }
        const g = self.glass.?;
        g.show(showing);
        // Open lull to move it. Otherwise every click passes through.
        g.setMovable(movable);
        g.dispatchBuffered() catch |err| return self.glassFailed(err, g);
        g.update() catch |err| return self.glassFailed(err, g);
        _ = g.flush() catch |err| return self.glassFailed(err, g);
    }

    /// The display or the colour folder has news for the glass.
    pub fn glassReady(self: *Keeper, display: bool, theme: bool) void {
        const g = self.glass orelse return;
        if (theme) g.themeChanged();
        if (display) g.fillAndDispatch() catch |err| self.glassFailed(err, g);
    }

    fn glassFailed(self: *Keeper, err: anyerror, g: ?*Glass) void {
        const unsupported = err == error.NoLayerShell;
        const again = if (self.glass_failure) |before| before == err else false;
        if (!again) {
            if (unsupported) {
                log.note("glass.unavailable", "this desktop can't float a timer over windows (no wlr-layer-shell)");
            } else if (err == error.Protocol and g != null) {
                log.warnf("glass.failed", "the display refused it: {s}", .{g.?.conn.problemText()});
            } else log.warnf("glass.failed", "{s}", .{sys.describe(err)});
        }
        self.glass_failure = err;
        self.closeGlass();
        self.glass_retry = sys.monoNs() + if (unsupported) retry_unsupported else retry_after;
    }

    pub fn closeGlass(self: *Keeper) void {
        if (self.glass) |g| g.close();
        self.glass = null;
    }

    /// When main must wake for the timer with nothing else happening, in monotonic ns.
    pub fn nextWake(self: *const Keeper, now: u64) ?u64 {
        var at: ?u64 = null;
        // A hair late, so the new second is already showing.
        if (self.nextChange()) |next| at = now + next + ms;
        if (self.glass) |g| if (g.due(now)) |due| {
            at = @min(at orelse std.math.maxInt(u64), now + due);
        };
        if (self.timer != null and self.glass == null) if (self.glass_retry) |retry| {
            at = @min(at orelse std.math.maxInt(u64), retry);
        };
        return at;
    }
};

/// lull's slots, or tomat's on lull's first run, or none.
fn readSlots(files: Files) ?plan.Saved {
    var buf: [most_file]u8 = undefined;
    if (private_file.read(files.slots.z(), &buf)) |bytes| {
        if (std.unicode.utf8ValidateSlice(bytes)) if (plan.Saved.parse(bytes)) |saved| return saved;
        log.warn("slots.reset", "the saved slots can't be read");
        return null;
    } else |err| switch (err) {
        error.NotFound => {},
        else => {
            log.warn("slots.reset", sys.describe(err));
            return null;
        },
    }
    const tomat = files.tomat_slots orelse return null;
    const bytes = private_file.read(tomat.z(), &buf) catch return null;
    const saved = plan.Saved.parse(bytes) orelse return null;
    // Kept as lull's own from now on, so tomat's file is read only this once.
    var out: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&out, "{f}\n", .{saved}) catch unreachable;
    private_file.replace(files.slots.slice(), text) catch |err| log.warn("slots.save_failed", sys.describe(err));
    log.note("slots.from_tomat", "");
    return saved;
}

/// Copies tomat's glass place if lull has none yet.
fn seedPosition(files: Files) void {
    const tomat = files.tomat_position orelse return;
    if (sys.stat(files.glass.position.z(), false)) |_| return else |_| {}
    var buf: [256]u8 = undefined;
    const bytes = private_file.read(tomat.z(), &buf) catch return;
    if (@import("glass/place.zig").Spot.parse(bytes) == null) return;
    private_file.replace(files.glass.position.slice(), bytes) catch return;
}

const testing = std.testing;
const start_ns: u64 = 500_000 * 3600 * s;

fn moment(seconds: u64) u64 {
    return start_ns + seconds * s;
}

test "a timer counts one focus and one break, and the window and tray see it" {
    var k: Keeper = .{};
    try testing.expect(k.view() == .off and k.tray().state == .off and k.nextChange() == null);
    try testing.expect(k.start(.{ .focus = 25, .rest = 5 }, moment(0), false));
    // A second start doesn't replace it, unless asked to.
    try testing.expect(!k.start(.{ .focus = 50, .rest = 10 }, moment(1), false));
    const v = k.view().on;
    try testing.expect(v.phase == .focus and v.seconds == 1500 and v.total == 1500 and v.next.? == 5);
    try testing.expect(k.tray().eql(.{ .state = .focus, .minutes = 25 }));
    try testing.expectEqual(timer_mod.Tick.same, k.tick(moment(100)));
    try testing.expectEqual(@as(u32, 1400), k.view().on.seconds);
    // The tray doesn't change with the seconds.
    try testing.expect(k.tray().eql(.{ .state = .focus, .minutes = 25 }));
    try testing.expect(k.setPaused(true, moment(100)) and !k.setPaused(true, moment(101)));
    try testing.expect(k.nextChange() == null and k.tray().paused);
    try testing.expect(k.setPaused(false, moment(200)));
    try testing.expectEqual(timer_mod.Tick.rest, k.tick(moment(1600)));
    const rest = k.view().on;
    try testing.expect(rest.phase == .rest and rest.next == null and rest.total == 300 and rest.seconds == 300);
    try testing.expectEqual(timer_mod.Tick.over, k.tick(moment(1900)));
    try testing.expect(k.view() == .off and !k.running());
    try testing.expect(!k.stop());
}

test "slots and the link are kept, and the files hold them" {
    const folder = try private_file.testing_dir.make("keeper");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const tomat_slots = try sys.Path.join(&.{ folder.slice(), "tomat-slots" });
    try private_file.replace(tomat_slots.slice(), "25/5 50/10 90/15\n");
    const tomat_position = try sys.Path.join(&.{ folder.slice(), "tomat-place" });
    try private_file.replace(tomat_position.slice(), "0.5 0 DP-1\n");
    const files: Files = .{
        .slots = try sys.Path.join(&.{ folder.slice(), "slots" }),
        .copy = try sys.Path.join(&.{ folder.slice(), "lull-timer" }),
        .glass = .{ .config = folder, .position = try sys.Path.join(&.{ folder.slice(), "glass-position" }) },
        .tomat_slots = tomat_slots,
        .tomat_position = tomat_position,
    };
    // First run: tomat's slots and place are taken, linked.
    var k = Keeper.load(files, moment(0));
    try testing.expectEqual(@as(u16, 25), k.saved.slots.slot[0].focus);
    try testing.expect(k.saved.link_sound);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("0.5 0 DP-1\n", try private_file.read(files.glass.position.z(), &buf));
    try testing.expect(k.setLink(false) and !k.setLink(false));
    try testing.expect(k.saveSlots(.default) and !k.saveSlots(.default));
    try testing.expectEqualStrings("15/5 30/5 60/10 link=0\n", try private_file.read(files.slots.z(), &buf));
    // A running timer leaves a copy, and comes back from it.
    try testing.expect(k.start(.{ .focus = 25, .rest = 5 }, moment(0), false));
    _ = try private_file.read(files.copy.z(), &buf);
    const back = Keeper.load(files, moment(60));
    try testing.expectEqual(@as(u32, 1440), back.view().on.seconds);
    try testing.expect(!back.saved.link_sound);
    // Stopped, the copy is gone, and a later start finds nothing to restore.
    try testing.expect(k.stop());
    try testing.expectError(error.NotFound, private_file.read(files.copy.z(), &buf));
    try testing.expect(Keeper.load(files, moment(61)).view() == .off);
}
