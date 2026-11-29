//! The tray icon: lull's ring in the Spectrum colours. Drawn once per state and never animated.
//! Playing and paused differ in shape as well as colour: a dot in the ring, or two bars.

const std = @import("std");
const oklch = @import("../visual/colour.zig").oklch;

/// Every size a tray commonly shows, 1x to 4x, so the panel picks one exactly and never resamples
/// it into a blur. Each is drawn from the shapes at that size.
pub const sizes = [_]usize{ 16, 22, 24, 32, 44, 48, 64, 96 };
/// Mid grey-green: 3:1 or better against both light and dark panels.
const paused_colour = [3]f32{ 129, 139, 121 };

const total_bytes = blk: {
    var sum: usize = 0;
    for (sizes) |size| sum += size * size * 4;
    break :blk sum;
};

/// Both states at every size, as ARGB32 in network byte order, one after another.
pub const Pixmaps = struct {
    bytes: [total_bytes]u8,

    /// The pixels of size number `which`.
    pub fn of(self: *const Pixmaps, which: usize) []const u8 {
        var at: usize = 0;
        for (sizes[0..which]) |size| at += size * size * 4;
        return self.bytes[at..][0 .. sizes[which] * sizes[which] * 4];
    }
};

/// Draws every size of one state.
pub fn draw(out: *Pixmaps, playing: bool) void {
    var at: usize = 0;
    for (sizes) |size| {
        drawOne(out.bytes[at..][0 .. size * size * 4], size, playing);
        at += size * size * 4;
    }
}

fn cover(inside: f32) f32 {
    return std.math.clamp(inside + 0.5, 0, 1);
}

fn drawOne(data: []u8, size: usize, playing: bool) void {
    const middle = @as(f32, @floatFromInt(size)) / 2.0;
    const unit = @as(f32, @floatFromInt(size)) / 22.0;
    for (0..size) |y| for (0..size) |x| {
        const dx = @as(f32, @floatFromInt(x)) + 0.5 - middle;
        const dy = @as(f32, @floatFromInt(y)) + 0.5 - middle;
        const out = std.math.hypot(dx, dy);
        const ring = cover(1.3 * unit - @abs(out - 8.3 * unit));
        const centre = if (playing)
            cover(3.2 * unit - out)
        else
            cover(0.9 * unit - @abs(@abs(dx) - 2.1 * unit)) * cover(3.4 * unit - @abs(dy));
        const alpha = @max(ring, centre);
        const colour = if (playing) oklch(0.80, 0.13, @mod(std.math.atan2(dx, -dy), std.math.tau) + 2.5) else paused_colour;
        const px = data[(y * size + x) * 4 ..][0..4];
        px[0] = @intFromFloat(@round(alpha * 255));
        for (px[1..4], colour) |*channel, value| channel.* = @intFromFloat(@round(value));
    };
}

test "states differ in shape, not only colour" {
    const S = struct {
        var playing: Pixmaps = undefined;
        var paused: Pixmaps = undefined;
    };
    draw(&S.playing, true);
    draw(&S.paused, false);
    const a = S.playing.of(0);
    const b = S.paused.of(0);
    var differs = false;
    var i: usize = 0;
    while (i < a.len) : (i += 4) {
        if (a[i] != b[i]) differs = true;
    }
    try std.testing.expect(differs);
    for (0..sizes.len) |which| {
        const icon = S.playing.of(which);
        try std.testing.expectEqual(sizes[which] * sizes[which] * 4, icon.len);
        try std.testing.expectEqual(@as(u8, 0), icon[0]);
    }
}
