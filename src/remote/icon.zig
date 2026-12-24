//! The tray icon: lull's app icon, a moon over a tide. Drawn once per state and never animated.
//! The shapes are those of packaging/lull.svg, without its stars. Paused, the tide is grey with two bars cut out
//! of it, so the states differ in shape as well as colour.

const std = @import("std");
const Raster = @import("zui").draw.Raster;

/// Every size a tray commonly shows, 1x to 4x, so the panel picks one exactly and never resamples
/// it into a blur. Each is drawn from the shapes at that size.
pub const sizes = [_]usize{ 16, 22, 24, 32, 44, 48, 64, 96 };

const Colour = [3]f32;

/// The drawing's units: the SVG's viewBox is 128 square.
const view = 128.0;
const middle = 64.0;
const radius = 55.0;

/// A gradient of three even stops along a line. `at` gives how far along a point is: 0 to 1.
const Ramp = struct {
    per_x: f32,
    per_y: f32,
    start: f32,
    stops: [3]Colour,

    fn init(from: [2]f32, to: [2]f32, stops: [3]u24) Ramp {
        const dx = to[0] - from[0];
        const dy = to[1] - from[1];
        const long = dx * dx + dy * dy;
        return .{
            .per_x = dx / long,
            .per_y = dy / long,
            .start = -(from[0] * dx + from[1] * dy) / long,
            .stops = .{ rgb(stops[0]), rgb(stops[1]), rgb(stops[2]) },
        };
    }

    fn at(r: Ramp, x: f32, y: f32) Colour {
        const t = 2 * std.math.clamp(r.start + x * r.per_x + y * r.per_y, 0, 1);
        return if (t < 1) mix(r.stops[0], r.stops[1], t) else mix(r.stops[1], r.stops[2], t - 1);
    }
};

/// A wave: from `start` along two curves, then down and round the bottom, out of sight.
const Wave = struct {
    start: [2]f32,
    curves: []const Curve,
    fill: Ramp,
    paused: Colour,

    const Curve = union(enum) { quad: [4]f32, cubic: [6]f32 };

    /// How much of each pixel in row `y` is under the wave.
    fn cover(w: *const Wave, row: []f32, y: usize, scale: f32) void {
        var acc: [sizes[sizes.len - 1] + 2]f32 = undefined;
        var r: Raster = .init(&acc, row.len, 1);
        r.y_up = false;
        r.scale = scale;
        r.origin_y = -@as(f32, @floatFromInt(y));
        r.moveTo(w.start[0], w.start[1]);
        var end = w.start[0];
        for (w.curves) |curve| switch (curve) {
            .quad => |c| {
                r.quadTo(c[0], c[1], c[2], c[3]);
                end = c[2];
            },
            .cubic => |c| {
                r.cubicTo(c[0], c[1], c[2], c[3], c[4], c[5]);
                end = c[4];
            },
        };
        r.lineTo(end, view);
        r.lineTo(w.start[0], view);
        r.close();
        @memset(row, 0);
        r.finish(row);
    }
};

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

const sky: Ramp = .init(.{ 58.5, 9 }, .{ 75, 119 }, .{ 0x151744, 0x40449b, 0x9b86ef });
const moon: Ramp = .init(.{ 42, 29 }, .{ 54, 69 }, .{ 0xffffec, 0xfff4d2, 0xffe7b8 });

/// Back to front. The straight sides are outside the disc, so only the crests show.
const waves = [_]Wave{
    .{
        .start = .{ 0, 74 },
        .curves = &.{ .{ .quad = .{ 21, 47, 52, 61 } }, .{ .cubic = .{ 81, 75, 96, 68, 122, 49 } } },
        .fill = near(.{ 0, 60.25 }, .{ 92.878, 123.863 }),
        .paused = .{ 112, 121, 106 },
    },
    .{
        .start = .{ -1, 79 },
        .curves = &.{ .{ .cubic = .{ 28, 100, 56, 84, 79, 64 } }, .{ .quad = .{ 103, 44, 132, 54 } } },
        .fill = .init(.{ 132, 50.667 }, .{ 80.333, 153.526 }, .{ 0xb7faff, 0x6ecbef, 0x5588ea }),
        .paused = .{ 150, 160, 142 },
    },
    .{
        .start = .{ 1, 64 },
        .curves = &.{.{ .cubic = .{ 43, 43, 68, 108, 121, 68 } }},
        .fill = sea(.{ 4.45, 59.707 }, .{ 40.929, 145.781 }),
        .paused = .{ 136, 146, 128 },
    },
    .{
        .start = .{ 0, 85 },
        .curves = &.{ .{ .cubic = .{ 29, 102, 48, 59, 87, 79 } }, .{ .quad = .{ 104, 88, 129, 74 } } },
        .fill = near(.{ 0, 82.338 }, .{ 77.567, 157.803 }),
        .paused = .{ 112, 121, 106 },
    },
    .{
        .start = .{ 9, 83 },
        .curves = &.{.{ .cubic = .{ 44, 116, 79, 57, 125, 96 } }},
        .fill = sea(.{ 6.4, 82.103 }, .{ 26.413, 148.109 }),
        .paused = .{ 140, 150, 132 },
    },
};

fn near(from: [2]f32, to: [2]f32) Ramp {
    return .init(from, to, .{ 0xad9eff, 0x7379f8, 0x303cab });
}

fn sea(from: [2]f32, to: [2]f32) Ramp {
    return .init(from, to, .{ 0x89fff3, 0x3cbcd4, 0x3966df });
}

/// Mid grey-green: 3:1 or better against both light and dark panels. The waves stay close to it.
const paused_sky: Colour = .{ 129, 139, 121 };

fn rgb(hex: u24) Colour {
    return .{ @floatFromInt(hex >> 16), @floatFromInt(hex >> 8 & 0xff), @floatFromInt(hex & 0xff) };
}

fn mix(a: Colour, b: Colour, t: f32) Colour {
    var out: Colour = undefined;
    for (&out, a, b) |*channel, from, to| channel.* = from + (to - from) * t;
    return out;
}

fn cover(inside: f32) f32 {
    return std.math.clamp(inside + 0.5, 0, 1);
}

fn drawOne(data: []u8, size: usize, playing: bool) void {
    const scale = @as(f32, @floatFromInt(size)) / view;
    var rows: [waves.len][sizes[sizes.len - 1]]f32 = undefined;
    for (0..size) |row| {
        for (&waves, &rows) |*wave, *covered| wave.cover(covered[0..size], row, scale);
        for (0..size) |column| {
            // The pixel's centre, in the drawing's units.
            const x = (@as(f32, @floatFromInt(column)) + 0.5) / scale;
            const y = (@as(f32, @floatFromInt(row)) + 0.5) / scale;
            const out = std.math.hypot(x - middle, y - middle);

            var colour = if (playing) sky.at(x, y) else paused_sky;
            if (playing) colour = mix(colour, moon.at(x, y), cover((20 - std.math.hypot(x - 50, y - 49)) * scale));
            for (&waves, &rows) |*wave, *covered| {
                colour = mix(colour, if (playing) wave.fill.at(x, y) else wave.paused, covered[column]);
            }
            if (playing) colour = mix(colour, rgb(0xddffff), 0.22 * cover((0.7 - @abs(out - 54.3)) * scale));

            // The disc over its soft shadow.
            const disc = cover((radius - out) * scale);
            const shadow = 0.23 * cover((radius - std.math.hypot(x - middle, y - 67)) * scale) * (1 - disc);
            var alpha = disc + shadow;
            if (alpha > 0) colour = mix(rgb(0x0b102d), colour, disc / alpha);
            if (!playing) alpha *= 1 - bars(x, y, scale);

            const px = data[(row * size + column) * 4 ..][0..4];
            px[0] = @intFromFloat(@round(alpha * 255));
            for (px[1..4], colour) |*channel, value| channel.* = @intFromFloat(@round(value));
        }
    }
}

/// The two bars that mean paused.
fn bars(x: f32, y: f32, scale: f32) f32 {
    return cover((6.5 - @abs(@abs(x - middle) - 13)) * scale) * cover((22 - @abs(y - middle)) * scale);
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

test "playing shows the moon over the sea, paused is grey with see-through bars" {
    const S = struct {
        var playing: Pixmaps = undefined;
        var paused: Pixmaps = undefined;
    };
    draw(&S.playing, true);
    draw(&S.paused, false);
    for (sizes, 0..) |size, which| {
        const Pixel = struct {
            fn at(pixels: []const u8, n: usize, x: usize, y: usize) [4]u8 {
                return pixels[(y * n / 128 * n + x * n / 128) * 4 ..][0..4].*;
            }
        };
        const on = S.playing.of(which);
        const off = S.paused.of(which);
        const moonlit = Pixel.at(on, size, 48, 46);
        try std.testing.expect(moonlit[0] == 255 and moonlit[1] > 240 and moonlit[1] > moonlit[3]);
        const water = Pixel.at(on, size, 40, 104);
        try std.testing.expect(water[0] == 255 and water[3] > water[1] + 80);
        try std.testing.expectEqual([4]u8{ 255, 129, 139, 121 }, Pixel.at(off, size, 64, 24));
        try std.testing.expect(Pixel.at(off, size, 50, 64)[0] < 100);
        try std.testing.expect(Pixel.at(off, size, 78, 64)[0] < 100);
    }
}
