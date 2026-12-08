//! The timer: one focus, then one break, then it is over. Pure: time is passed in. Taken from the
//! Zig tomat.
//!
//! It counts wall-clock time, so a break due at 12:30 ends at 12:30 even if the PC slept.
//! A clock set backwards counts as no time. Times are nanoseconds since 1970.

const std = @import("std");
const Slot = @import("plan.zig").Slot;

const ns_per_s = std.time.ns_per_s;
const ns_per_ms = std.time.ns_per_ms;

/// Which half of a round it is.
pub const Phase = enum { focus, rest };

/// What a tick saw.
pub const Tick = enum {
    /// Nothing changed.
    same,
    /// The focus ended and the break began.
    rest,
    /// The break ended, or the whole round passed: the timer is done.
    over,
};

pub const Timer = struct {
    slot: Slot,
    /// How far into the round it is, in ns. Less than one whole round until it is over.
    done: u64,
    /// When `done` was last brought up to date.
    seen: u64,
    paused: bool,

    /// Starts a slot's focus at `now`.
    pub fn start(slot: Slot, now: u64) Timer {
        return .{ .slot = slot, .done = 0, .seen = now, .paused = false };
    }

    fn focus(self: *const Timer) u64 {
        return @as(u64, self.slot.focus) * 60 * ns_per_s;
    }

    fn round(self: *const Timer) u64 {
        return self.focus() + @as(u64, self.slot.rest) * 60 * ns_per_s;
    }

    /// Counts the time up to `now`, and says what changed. Once over, every tick says so.
    pub fn tick(self: *Timer, now: u64) Tick {
        const before = self.phase();
        const passed = now -| self.seen;
        self.seen = now;
        if (!self.paused) self.done = @min(self.done +| passed, self.round());
        if (self.over()) return .over;
        return if (self.phase() != before) .rest else .same;
    }

    fn over(self: *const Timer) bool {
        return self.done >= self.round();
    }

    pub fn phase(self: *const Timer) Phase {
        return if (self.done < self.focus()) .focus else .rest;
    }

    /// Time left in this phase, in ns.
    pub fn left(self: *const Timer) u64 {
        const end = switch (self.phase()) {
            .focus => self.focus(),
            .rest => self.round(),
        };
        return end -| self.done;
    }

    /// The minutes of the break to come, or null in the break: after it, the timer stops.
    pub fn nextBreak(self: *const Timer) ?u16 {
        return if (self.phase() == .focus) self.slot.rest else null;
    }

    /// Pauses or resumes at `now`.
    pub fn setPaused(self: *Timer, paused: bool, now: u64) void {
        _ = self.tick(now);
        self.paused = paused;
    }

    /// How long until what it shows changes: the next second, or null while paused.
    pub fn nextChange(self: *const Timer) ?u64 {
        if (self.paused) return null;
        const part = self.left() % ns_per_s;
        return if (part == 0) ns_per_s else part;
    }

    /// One line that brings it back after a crash.
    pub fn save(self: *const Timer, buf: []u8) []const u8 {
        const state = if (self.paused) "paused" else "running";
        return std.fmt.bufPrint(buf, "{f} {d} {d} {s}", .{ self.slot, self.done / ns_per_ms, self.seen / ns_per_ms, state }) catch unreachable;
    }

    /// Brings a saved timer up to `now`. One whose round ended meanwhile is let go, quietly.
    pub fn restore(line: []const u8, now: u64) ?Timer {
        var words = std.mem.tokenizeAny(u8, line, " \t\n\r\x0c");
        const slot = Slot.parse(words.next() orelse return null) orelse return null;
        const done = millis(words.next() orelse return null) orelse return null;
        const seen = millis(words.next() orelse return null) orelse return null;
        const state = words.next() orelse return null;
        const paused = if (std.mem.eql(u8, state, "paused")) true else if (std.mem.eql(u8, state, "running")) false else return null;
        var timer: Timer = .{ .slot = slot, .done = done, .seen = seen, .paused = paused };
        if (timer.tick(now) == .over) return null;
        return timer;
    }
};

/// Milliseconds as written by `save`, as nanoseconds. Too large to hold is no answer.
fn millis(text: []const u8) ?u64 {
    const digits = if (text.len > 0 and text[0] == '+') text[1..] else text;
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    const ms = std.fmt.parseInt(u64, digits, 10) catch return null;
    return std.math.mul(u64, ms, ns_per_ms) catch null;
}

const testing = std.testing;

/// An arbitrary moment far from 1970, as in the Rust tests: 500,000 hours after it.
const start_ns: u64 = 500_000 * 3600 * ns_per_s;

fn at(seconds: u64) u64 {
    return start_ns + seconds * ns_per_s;
}

fn fresh() Timer {
    return .start(Slot.init(25, 5).?, at(0));
}

test "one focus, one break, then over" {
    var t = fresh();
    try testing.expectEqual(Phase.focus, t.phase());
    try testing.expectEqual(1500 * ns_per_s, t.left());
    try testing.expectEqual(@as(?u16, 5), t.nextBreak());
    try testing.expectEqual(Tick.same, t.tick(at(1499)));
    try testing.expectEqual(Tick.rest, t.tick(at(1500)));
    try testing.expectEqual(Phase.rest, t.phase());
    try testing.expectEqual(300 * ns_per_s, t.left());
    try testing.expectEqual(@as(?u16, null), t.nextBreak());
    try testing.expectEqual(Tick.same, t.tick(at(1799)));
    try testing.expectEqual(Tick.over, t.tick(at(1800)));
    try testing.expectEqual(@as(u64, 0), t.left());
    try testing.expectEqual(Tick.over, t.tick(at(9_000)));
}

test "a pause stops it" {
    var t = fresh();
    t.setPaused(true, at(100));
    try testing.expectEqual(Tick.same, t.tick(at(9_000)));
    try testing.expectEqual(1400 * ns_per_s, t.left());
    try testing.expectEqual(@as(?u64, null), t.nextChange());
    t.setPaused(false, at(9_000));
    _ = t.tick(at(9_100));
    try testing.expectEqual(1300 * ns_per_s, t.left());
}

test "sleep counts and lands in the right phase" {
    var t = fresh();
    try testing.expectEqual(Tick.rest, t.tick(at(1600)));
    try testing.expectEqual(Phase.rest, t.phase());
    try testing.expectEqual(200 * ns_per_s, t.left());
    var u = fresh();
    try testing.expectEqual(Tick.over, u.tick(at(1800 * 40)));
}

test "a pause at the very end still ends it" {
    var t = fresh();
    t.setPaused(true, at(1800));
    try testing.expectEqual(Tick.over, t.tick(at(1801)));
}

test "a clock set backwards counts as no time" {
    var t = fresh();
    _ = t.tick(at(600));
    _ = t.tick(at(60));
    try testing.expectEqual(900 * ns_per_s, t.left());
    _ = t.tick(at(120));
    try testing.expectEqual(840 * ns_per_s, t.left());
}

test "a crash does not lose it" {
    var buf: [96]u8 = undefined;
    var t = fresh();
    _ = t.tick(at(100));
    try testing.expectEqual(1340 * ns_per_s, Timer.restore(t.save(&buf), at(160)).?.left());
    t.setPaused(true, at(100));
    try testing.expectEqual(1400 * ns_per_s, Timer.restore(t.save(&buf), at(999_999)).?.left());
}

test "stale or broken saves are let go" {
    var buf: [96]u8 = undefined;
    var t = fresh();
    try testing.expect(Timer.restore(t.save(&buf), at(1800)) == null);
    try testing.expect(Timer.restore(t.save(&buf), at(1799)) != null);
    for ([_][]const u8{ "", "25/5", "25/5 x 0 running", "25/5 1800000 0 paused", "0/5 1 1 paused", "25/5 1 1 maybe" }) |line| {
        try testing.expect(Timer.restore(line, at(0)) == null);
    }
}

test "it wakes on the second" {
    var t = fresh();
    _ = t.tick(at(3) + 250 * ns_per_ms);
    try testing.expectEqual(@as(?u64, 750 * ns_per_ms), t.nextChange());
}
