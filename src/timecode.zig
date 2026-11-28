//! Pure conversions between frames, seconds and the clock text people read.

const std = @import("std");

/// Frames per second. Opus always decodes at 48 kHz and the DAC runs at 48 kHz, so nothing resamples.
pub const rate: u64 = 48_000;

/// Formats whole seconds as `M:SS`, or `H:MM:SS` from one hour.
pub fn format(buf: *[24]u8, seconds: u64) []const u8 {
    const hours = seconds / 3600;
    const minutes = seconds % 3600 / 60;
    const secs = seconds % 60;
    return if (hours > 0)
        std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, secs }) catch unreachable
    else
        std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ minutes, secs }) catch unreachable;
}

/// A clock for frames, for log lines: `clock(frames)` prints like `format`.
pub fn clock(frames: u64) Clock {
    return .{ .seconds = frames / rate };
}

pub const Clock = struct {
    seconds: u64,
    pub fn format(self: Clock, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [24]u8 = undefined;
        try w.writeAll(formatSeconds(&buf, self.seconds));
    }
};

const formatSeconds = format;

/// Parses `SS`, `M:SS` or `H:MM:SS` into seconds. Null for anything else.
pub fn parse(text: []const u8) ?u64 {
    var parts = std.mem.splitScalar(u8, text, ':');
    var total: u64 = 0;
    var index: usize = 0;
    while (parts.next()) |part| : (index += 1) {
        if (index >= 3 or part.len == 0) return null;
        for (part) |c| if (c < '0' or c > '9') return null;
        const value = std.fmt.parseInt(u64, part, 10) catch return null;
        if (index > 0 and value >= 60) return null;
        total = std.math.mul(u64, total, 60) catch return null;
        total = std.math.add(u64, total, value) catch return null;
    }
    // Must still fit once converted to frames.
    _ = std.math.mul(u64, total, rate) catch return null;
    return total;
}

test "times read like a clock" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0:00", format(&buf, 0));
    try std.testing.expectEqualStrings("47:26", format(&buf, 2846));
    try std.testing.expectEqualStrings("8:00:13", format(&buf, 28_813));
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("47:26", try std.fmt.bufPrint(&out, "{f}", .{clock(2846 * rate + 5)}));
}

test "times parse back" {
    try std.testing.expectEqual(@as(?u64, 2712), parse("2712"));
    try std.testing.expectEqual(@as(?u64, 2846), parse("47:26"));
    try std.testing.expectEqual(@as(?u64, 28_813), parse("8:00:13"));
}

test "nonsense times are refused" {
    for ([_][]const u8{ "", ":", "1:60", "-3", "+3", "1:2:3:4", "a", "99999999999999999999", "999999999999999" }) |bad| {
        try std.testing.expectEqual(@as(?u64, null), parse(bad));
    }
}
