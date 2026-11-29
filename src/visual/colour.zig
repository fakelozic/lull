//! OKLCH to sRGB, the same formula as the prototype. Equal lightness looks equally bright in every hue.

const std = @import("std");

/// Converts OKLCH (hue in radians) to sRGB with channels 0-255, clamped to the gamut.
pub fn oklch(lightness: f32, chroma: f32, hue: f32) [3]f32 {
    const a = chroma * @cos(hue);
    const b = chroma * @sin(hue);
    const l = cube(lightness + 0.39633778 * a + 0.21580376 * b);
    const m = cube(lightness - 0.105561346 * a - 0.06385417 * b);
    const s = cube(lightness - 0.08948418 * a - 1.291486 * b);
    const linear = [3]f32{
        4.0767417 * l - 3.3077116 * m + 0.23096993 * s,
        -1.268438 * l + 2.6097574 * m - 0.3413194 * s,
        -0.004196086 * l - 0.7034186 * m + 1.7076147 * s,
    };
    var out: [3]f32 = undefined;
    for (linear, &out) |raw, *channel| {
        const x = std.math.clamp(raw, 0, 1);
        channel.* = 255.0 * if (x <= 0.0031308) 12.92 * x else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
    }
    return out;
}

fn cube(x: f32) f32 {
    return x * x * x;
}

test "grey has no tint and the ends are black and white" {
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, oklch(0, 0, 1));
    for (oklch(1, 0, 2)) |channel| try std.testing.expect(@abs(channel - 255) < 0.1);
    const grey = oklch(0.5, 0, 4);
    try std.testing.expect(@abs(grey[0] - grey[1]) < 0.1 and @abs(grey[1] - grey[2]) < 0.1);
}
