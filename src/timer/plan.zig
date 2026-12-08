//! The three timer slots, and whether the timer leads the sound. Pure. Taken from the Zig tomat,
//! whose saved file this still reads.

const std = @import("std");

/// The longest a focus or a break can be, in minutes. It is what three digits hold.
pub const most: u16 = 999;

/// One slot: a focus and its break, in whole minutes.
pub const Slot = struct {
    focus: u16,
    rest: u16,

    /// A slot, if both lengths are from 1 to `most` minutes.
    pub fn init(focus: u16, rest: u16) ?Slot {
        if (focus < 1 or focus > most or rest < 1 or rest > most) return null;
        return .{ .focus = focus, .rest = rest };
    }

    /// Reads `25/5`.
    pub fn parse(text: []const u8) ?Slot {
        const slash = std.mem.findScalar(u8, text, '/') orelse return null;
        return init(number(text[0..slash]) orelse return null, number(text[slash + 1 ..]) orelse return null);
    }

    pub fn format(self: Slot, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}/{d}", .{ self.focus, self.rest });
    }

    pub fn eql(a: Slot, b: Slot) bool {
        return a.focus == b.focus and a.rest == b.rest;
    }
};

/// A whole number as Rust's `u16::from_str` reads it: an optional `+`, then digits.
pub fn number(text: []const u8) ?u16 {
    const digits = if (text.len > 0 and text[0] == '+') text[1..] else text;
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u16, digits, 10) catch null;
}

/// All three.
pub const Slots = struct {
    slot: [3]Slot,

    pub const default: Slots = .{ .slot = .{ .{ .focus = 15, .rest = 5 }, .{ .focus = 30, .rest = 5 }, .{ .focus = 60, .rest = 10 } } };

    /// Reads `15/5 30/5 60/10`.
    pub fn parse(text: []const u8) ?Slots {
        var words = std.mem.tokenizeAny(u8, text, " \t\n\r\x0c");
        var slots: Slots = undefined;
        for (&slots.slot) |*one| one.* = Slot.parse(words.next() orelse return null) orelse return null;
        if (words.next() != null) return null;
        return slots;
    }

    pub fn format(self: Slots, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{f} {f} {f}", .{ self.slot[0], self.slot[1], self.slot[2] });
    }

    pub fn eql(a: Slots, b: Slots) bool {
        for (a.slot, b.slot) |x, y| if (!x.eql(y)) return false;
        return true;
    }
};

/// What the `slots` file keeps: the slots, then `link=0` or `link=1`. tomat's file has no link
/// word, and reads as linked, which is the default.
pub const Saved = struct {
    slots: Slots = .default,
    /// A focus plays the sound and a break pauses it.
    link_sound: bool = true,

    /// Reads `15/5 30/5 60/10` or `15/5 30/5 60/10 link=0`.
    pub fn parse(text: []const u8) ?Saved {
        var words = std.mem.tokenizeAny(u8, text, " \t\n\r\x0c");
        var saved: Saved = .{ .slots = undefined };
        for (&saved.slots.slot) |*one| one.* = Slot.parse(words.next() orelse return null) orelse return null;
        if (words.next()) |word| {
            if (std.mem.eql(u8, word, "link=1")) {
                saved.link_sound = true;
            } else if (std.mem.eql(u8, word, "link=0")) {
                saved.link_sound = false;
            } else return null;
        }
        if (words.next() != null) return null;
        return saved;
    }

    pub fn format(self: Saved, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{f} link={d}", .{ self.slots, @intFromBool(self.link_sound) });
    }

    pub fn eql(a: Saved, b: Saved) bool {
        return a.slots.eql(b.slots) and a.link_sound == b.link_sound;
    }
};

const testing = std.testing;

test "slots survive saving" {
    const slots: Slots = .{ .slot = .{ Slot.init(1, 999).?, Slot.init(50, 10).?, Slot.init(999, 1).? } };
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{slots});
    try testing.expect(Slots.parse(text).?.eql(slots));
    try testing.expectEqualStrings("15/5 30/5 60/10", try std.fmt.bufPrint(&buf, "{f}", .{Slots.default}));
}

test "impossible slots are refused" {
    for ([_][]const u8{ "", "0/5 30/5 60/10", "15/5 30/5", "1000/5 30/5 60/10", "15/5 30/5 60/10 1/1", "a/b c/d e/f" }) |text| {
        try testing.expect(Slots.parse(text) == null);
    }
}

test "the saved file keeps the link, and tomat's file reads as linked" {
    var buf: [64]u8 = undefined;
    const off: Saved = .{ .slots = .{ .slot = .{ Slot.init(25, 5).?, Slot.init(50, 10).?, Slot.init(90, 15).? } }, .link_sound = false };
    const text = try std.fmt.bufPrint(&buf, "{f}", .{off});
    try testing.expectEqualStrings("25/5 50/10 90/15 link=0", text);
    try testing.expect(Saved.parse(text).?.eql(off));
    const tomat = Saved.parse("15/5 30/5 60/10\n").?;
    try testing.expect(tomat.link_sound and tomat.slots.eql(.default));
    for ([_][]const u8{ "15/5 30/5 60/10 link=2", "15/5 30/5 60/10 link=1 x", "15/5 30/5 link=1", "link=1" }) |bad| {
        try testing.expect(Saved.parse(bad) == null);
    }
}
