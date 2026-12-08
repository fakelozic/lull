//! The rounded rectangle, for both the paint and the blur behind it.

const std = @import("std");

/// The glass's size, in logical pixels. The width leaves the same room beside `MM:SS` as above and
/// below it, and still fits `120:00`.
pub const width: i32 = 108;
pub const height: i32 = 42;
/// The corner radius, in logical pixels.
pub const radius: f32 = 9.0;

/// Signed distance from (`x`, `y`) to a rounded box at the origin: negative inside.
pub fn distance(x: f32, y: f32, w: f32, h: f32, r: f32) f32 {
    const across = @abs(x - w / 2) - (w / 2 - r);
    const down = @abs(y - h / 2) - (h / 2 - r);
    return std.math.hypot(@max(across, 0), @max(down, 0)) + @min(@max(across, down), 0) - r;
}

/// How much of a pixel is inside, from its centre's distance to the edge.
pub fn coverage(d: f32) f32 {
    return std.math.clamp(0.5 - d, 0, 1);
}

pub const Strip = struct { x: i32, y: i32, w: i32 };

/// The area to blur, as one strip per row. Wayland regions are only rectangles, so the corners are
/// stepped. The border covers the steps.
pub fn blurStrips() [height]Strip {
    var strips: [height]Strip = undefined;
    for (0..height) |row| {
        const y: i32 = @intCast(row);
        var left: i32 = 0;
        while (left < width / 2) : (left += 1) {
            const inside = distance(@as(f32, @floatFromInt(left)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, width, height, radius) <= 0;
            if (inside) break;
        }
        strips[row] = .{ .x = left, .y = y, .w = width - 2 * left };
    }
    return strips;
}

test "blur follows the corners" {
    const strips = blurStrips();
    try std.testing.expectEqual(@as(usize, 42), strips.len);
    try std.testing.expectEqual(Strip{ .x = 0, .y = 21, .w = width }, strips[21]);
    try std.testing.expect(strips[0].x >= 5);
    for (strips, 0..) |top, i| {
        const bottom = strips[strips.len - 1 - i];
        try std.testing.expectEqual(top.x, bottom.x);
        try std.testing.expectEqual(top.w, bottom.w);
    }
}
