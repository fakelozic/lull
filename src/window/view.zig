//! The words the window shows. Pure. Each detail line fits 312 px at 16 px.

const std = @import("std");
const link = @import("../link.zig");
const track = @import("../track.zig");

/// What the two text lines say.
pub const Lines = struct {
    /// The big line.
    heading: []const u8,
    /// The line under it.
    detail: []const u8,
    /// True when the detail is a problem, which is shown brighter.
    alert: bool,
};

/// Chooses the words for a status and the open sound's name. `buf` holds the lowercased detail.
pub fn lines(status: link.Status, name: []const u8, buf: []u8) Lines {
    const split = track.headline(name, buf);
    const heading: []const u8 = if (status.playback == .empty) switch (status.problem) {
        .none => "",
        .unreadable => "Can't open it",
        else => "No sounds yet",
    } else split.title;
    const problem: ?[]const u8 = switch (status.problem) {
        .none => null,
        .no_device => "No sound device. Waiting for one",
        .no_server => "Can't reach the speakers. Retrying",
        .unreadable => "Can't play this file. Pick another",
        .missing => "Last sound is gone. Opened this one",
        .no_sounds => "Add .opus files to ~/Music/lull",
    };
    return .{ .heading = heading, .detail = problem orelse split.detail, .alert = problem != null };
}

/// A sound's length in the list: "8 h", "1 h 25 min", "40 min", "20 s".
pub fn length(buf: *[32]u8, seconds: u64) []const u8 {
    const hours = seconds / 3600;
    const minutes = seconds % 3600 / 60;
    if (seconds == 0) return "can't play";
    return (if (hours == 0 and minutes == 0)
        std.fmt.bufPrint(buf, "{d} s", .{seconds})
    else if (hours == 0)
        std.fmt.bufPrint(buf, "{d} min", .{minutes})
    else if (minutes == 0)
        std.fmt.bufPrint(buf, "{d} h", .{hours})
    else
        std.fmt.bufPrint(buf, "{d} h {d} min", .{ hours, minutes })) catch unreachable;
}

const testing = std.testing;

test "shows the sound or the problem on the same line" {
    var buf: [64]u8 = undefined;
    var status: link.Status = .{ .playback = .paused };
    const name = "Rain on Window with Thunder (8h)";
    try testing.expectEqualStrings("with thunder", lines(status, name, &buf).detail);
    status.problem = .no_device;
    const shown = lines(status, name, &buf);
    try testing.expectEqualStrings("Rain on Window", shown.heading);
    try testing.expect(shown.alert and std.mem.startsWith(u8, shown.detail, "No sound device"));
}

test "lengths read naturally" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("8 h", length(&buf, 28_813));
    try testing.expectEqualStrings("1 h 25 min", length(&buf, 5_100));
    try testing.expectEqualStrings("20 s", length(&buf, 20));
    try testing.expectEqualStrings("can't play", length(&buf, 0));
}
