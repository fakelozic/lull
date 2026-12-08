//! What is typed in the timer's six fields. Pure. Taken from the Zig tomat.

const std = @import("std");
const plan = @import("plan.zig");
const Slot = plan.Slot;
const Slots = plan.Slots;

/// One field's text: at most three digits.
pub const Text = struct {
    buf: [3]u8 = undefined,
    len: u8 = 0,

    pub fn slice(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }

    pub fn set(t: *Text, text: []const u8) void {
        t.* = .{};
        for (text) |c| {
            if (!std.ascii.isDigit(c) or t.len == 3) continue;
            t.buf[t.len] = c;
            t.len += 1;
        }
    }

    pub fn fromNumber(n: u16) Text {
        var t: Text = .{};
        var buf: [8]u8 = undefined;
        t.set(std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
        return t;
    }
};

/// Only digits, and no more than three.
pub fn digits(text: []const u8) Text {
    var t: Text = .{};
    t.set(text);
    return t;
}

/// A length that can start.
pub fn valid(text: []const u8) bool {
    const n = plan.number(text) orelse return false;
    return n >= 1 and n <= plan.most;
}

pub fn slot(focus: []const u8, rest: []const u8) ?Slot {
    return Slot.init(plan.number(focus) orelse return null, plan.number(rest) orelse return null);
}

/// Each valid row, and the saved one where a row is half typed.
pub fn merge(saved: Slots, typed: [3][2]Text) Slots {
    var slots = saved;
    for (&slots.slot, typed) |*kept, row| {
        if (slot(row[0].slice(), row[1].slice())) |s| kept.* = s;
    }
    return slots;
}

/// Where typing goes in a field: the caret, and the other end of the selection.
pub const Caret = struct {
    at: u8 = 0,
    anchor: u8 = 0,

    /// All of `text` selected, so typing replaces it.
    pub fn all(text: *const Text) Caret {
        return .{ .anchor = 0, .at = text.len };
    }

    /// The selection's start and end.
    pub fn range(c: Caret) [2]u8 {
        return .{ @min(c.at, c.anchor), @max(c.at, c.anchor) };
    }

    pub fn selected(c: Caret) bool {
        return c.at != c.anchor;
    }

    /// Takes out the selection. False if there was none.
    fn cut(c: *Caret, t: *Text) bool {
        if (!c.selected()) return false;
        const r = c.range();
        remove(t, r[0], r[1]);
        c.* = .{ .at = r[0], .anchor = r[0] };
        return true;
    }

    /// Types a digit. False if it didn't fit.
    pub fn digit(c: *Caret, t: *Text, d: u8) bool {
        std.debug.assert(std.ascii.isDigit(d));
        _ = c.cut(t);
        if (t.len == t.buf.len) return false;
        std.mem.copyBackwards(u8, t.buf[c.at + 1 .. t.len + 1], t.buf[c.at..t.len]);
        t.buf[c.at] = d;
        t.len += 1;
        c.at += 1;
        c.anchor = c.at;
        return true;
    }

    /// Backspace: the selection, or the digit before the caret. False if nothing went.
    pub fn back(c: *Caret, t: *Text) bool {
        if (c.cut(t)) return true;
        if (c.at == 0) return false;
        remove(t, c.at - 1, c.at);
        c.at -= 1;
        c.anchor = c.at;
        return true;
    }

    /// Delete: the selection, or the digit after the caret. False if nothing went.
    pub fn forward(c: *Caret, t: *Text) bool {
        if (c.cut(t)) return true;
        if (c.at >= t.len) return false;
        remove(t, c.at, c.at + 1);
        return true;
    }

    /// Moves the caret to `to`. With `extend` (Shift held) the selection grows instead.
    pub fn move(c: *Caret, t: *const Text, to: u8, extend: bool) void {
        c.at = @min(to, t.len);
        if (!extend) c.anchor = c.at;
    }

    /// One step left or right. Without Shift, a selection collapses to its edge first.
    pub fn step(c: *Caret, t: *const Text, right: bool, extend: bool) void {
        if (!extend and c.selected()) {
            const r = c.range();
            return c.move(t, if (right) r[1] else r[0], false);
        }
        c.move(t, if (right) c.at + 1 else c.at -| 1, extend);
    }
};

fn remove(t: *Text, from: u8, to: u8) void {
    std.mem.copyForwards(u8, t.buf[from .. t.len - (to - from)], t.buf[to..t.len]);
    t.len -= to - from;
}

test "only three digits get in" {
    try std.testing.expectEqualStrings("25", digits("2a5").slice());
    try std.testing.expectEqualStrings("123", digits("-12345").slice());
    try std.testing.expect(valid("1") and valid("007") and valid("999"));
    try std.testing.expect(!valid("") and !valid("0") and !valid("1000"));
}

test "a half typed row keeps what was saved" {
    const typed = [3][2]Text{ .{ digits("25"), digits("5") }, .{ digits(""), digits("9") }, .{ digits("90"), digits("0") } };
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("25/5 30/5 60/10", try std.fmt.bufPrint(&buf, "{f}", .{merge(.default, typed)}));
}

test "the caret types, selects and deletes as a text field does" {
    var t = digits("25");
    var c = Caret.all(&t);
    // Typing over a selection replaces it.
    try std.testing.expect(c.digit(&t, '4'));
    try std.testing.expectEqualStrings("4", t.slice());
    try std.testing.expect(c.digit(&t, '5') and c.digit(&t, '0'));
    // Three digits are all that fit.
    try std.testing.expect(!c.digit(&t, '1'));
    try std.testing.expectEqualStrings("450", t.slice());
    c.move(&t, 0, false);
    try std.testing.expect(!c.back(&t));
    try std.testing.expect(c.forward(&t));
    try std.testing.expectEqualStrings("50", t.slice());
    try std.testing.expect(c.digit(&t, '9'));
    try std.testing.expectEqualStrings("950", t.slice());
    // Shift+End selects to the end, and Backspace takes the selection.
    c.move(&t, t.len, true);
    try std.testing.expect(c.back(&t));
    try std.testing.expectEqualStrings("9", t.slice());
    // A step without Shift collapses a selection to its edge.
    c = Caret.all(&t);
    c.step(&t, false, false);
    try std.testing.expect(!c.selected() and c.at == 0);
    c.step(&t, false, false);
    try std.testing.expectEqual(@as(u8, 0), c.at);
    c.step(&t, true, true);
    try std.testing.expect(c.selected() and c.at == 1);
    try std.testing.expect(c.forward(&t) and t.len == 0 and !c.forward(&t) and !c.back(&t));
}
