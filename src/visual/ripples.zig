//! The Ripples ring, in the Glow look: blue with orange low in it, its light breaking into fine grain.
//! The shapes and their pace come from `paint()` and `tick()` in the HTML prototype, by way of the Rust
//! lull; the inks and the grain from `zui.draw.glow`.
//!
//! It is drawn on the CPU, so it avoids per-pixel maths: every shape is a circle, so each frame
//! builds two radial tables (the wobbly inner circle by distance from its edge, the waves by
//! distance from the centre) and one colour table by angle. A pixel is then two table reads, its grain
//! and a blend. The grain stands still, so nothing flickers.
//!
//! The waves' rate passed a flash check. Repeat it before speeding them up.

const std = @import("std");
const family = @import("zui").draw.glow;

/// How many frequency bands the ring follows.
pub const bands = 24;
/// Width and height of the square it draws, in logical pixels. At display scale 1 that is also its
/// size in pixels.
pub const side = 300;
/// The most pixels across it is drawn at: twice `side`. Above 2x it is drawn at this and resampled.
pub const most_size = 2 * side;

const tau = std.math.tau;
/// The blue and the orange, for a dark window and a light one.
const Ink = struct { blue: [3]f32, warm: [3]f32 };
const dark_ink: Ink = .{ .blue = .{ 78, 98, 255 }, .warm = .{ 255, 108, 48 } };
const light_ink: Ink = .{ .blue = .{ 48, 68, 224 }, .warm = .{ 244, 84, 30 } };
/// The orange sits at the bottom and wanders this far to either side, in this many seconds there and back.
const wander: f32 = 0.9;
const wander_time: f32 = 30;
/// How far round it reaches from its middle, in quiet, and what thunder adds.
const reach_quiet: f32 = 0.85;
const reach_thunder: f32 = 0.5;
const inner_radius: f32 = 62.0;
const wave_start: f32 = 66.0;
/// Pixels per second.
const wave_speed: f32 = 21.0;
/// Seconds.
const wave_life: f32 = 3.6;
/// At most one wave every half second, so this many can be alive.
const most_waves = 12;
/// Points around the inner circle where the wobble is worked out.
const points = 144;
/// Angles in the edge and colour tables. Powers of two, so a masked index needs no bounds check.
const angles = 512;
/// Table steps per logical pixel of radius, at 1x. At 2x the tables are twice as fine.
const base_steps = 4;
/// Table sizes at the finest the ring is drawn. Powers of two, so an index is masked, not divided.
const most_fine = most_size / side;
const most_radii = 1024 * most_fine;
const most_offsets = 2048 * most_fine;
const full: f32 = 32768.0;
/// Coverage in the per-pixel loop has 12 bits.
const one: u32 = 4096;
/// One past the furthest radius any pixel has, in 1x steps: the square's corner, 212 px.
const furthest = 854;
/// Half-width of the smoothing around the inner circle, in points.
const smooth = 9;
/// The error function is tabled in steps of 1/256 out to 4, where it is 1.
const erf_steps: f32 = 256.0;
const erf_size = 1024;
/// A part of the light is smooth and the rest is grain: a pixel lights up once there is more light than its
/// own grain, 0 to 127. Watchtower's shares, as parts of `one`.
const smooth_part: u32 = 1720;
const grain_gain: u32 = 5816;
const stretch: u32 = std.math.divCeil(u32, (one - smooth_part) * one, smooth_part) catch unreachable;

/// One moment of sound: each band against its usual level, 0 to 1.3, already smoothed.
pub const Levels = struct {
    /// Low to high.
    bands: [bands]f32 = @splat(0),
    /// Bass and thunder.
    bass: f32 = 0,
};

const Wave = struct { age: f32, force: f32 };

const Pixel = packed struct(u32) { radius: u16, angle: u9, grain: u7 };

/// Every pixel's radius (in table steps), angle and grain, for the size the ring is drawn at.
/// Rebuilt when that size changes; at 1x it takes about 2 ms.
var pixel_map: [most_size * most_size]Pixel = undefined;
var pixel_map_size: usize = 0;

fn buildMap(size: usize, steps: f32) void {
    if (pixel_map_size == size) return;
    // Logical pixels per device pixel, so the tables stay in logical units at every size.
    const unit = @as(f32, side) / @as(f32, @floatFromInt(size));
    const middle: f32 = @as(f32, @floatFromInt(size)) / 2.0;
    for (pixel_map[0 .. size * size], 0..) |*pixel, index| {
        const x = (@as(f32, @floatFromInt(index % size)) + 0.5 - middle) * unit;
        const y = (@as(f32, @floatFromInt(index / size)) + 0.5 - middle) * unit;
        // Clockwise from the top.
        const turn = @mod(std.math.atan2(x, -y), tau) / tau;
        pixel.* = .{
            .radius = @intFromFloat(@round(@sqrt(x * x + y * y) * steps)),
            .angle = @intCast(@as(usize, @intFromFloat(@round(turn * angles))) % angles),
            .grain = grainAt(@intCast(index % size), @intCast(index / size)),
        };
    }
    pixel_map_size = size;
}

/// Always the same at a pixel, with no pattern to see.
fn grainAt(x: u32, y: u32) u7 {
    var v = x *% 0x9e3779b1 +% y *% 0x85ebca77;
    v ^= v >> 15;
    v *%= 0x2c1b3c6d;
    v ^= v >> 12;
    v *%= 0x297a2d39;
    return @truncate((v ^ v >> 15) >> 20);
}

/// The ring's animation state and drawing tables.
pub const Ripples = struct {
    levels: Levels = .{},
    waves: [most_waves]Wave = undefined,
    wave_count: usize = 0,
    next_wave: f32 = 0,
    time: f32 = 0,
    amount: f32 = 0,
    still: bool,
    /// On a light window.
    light: bool = false,
    weights: [2 * smooth + 1]f32,
    erf_table: [erf_size]f32,
    /// Pixels across, as drawn: `side` times the display scale, at most `most_size`.
    size: usize = side,
    /// Logical pixels per device pixel: 1 at 1x, 0.5 at 2x.
    unit: f32 = 1,
    /// Table steps per logical pixel, and the table sizes that follow from it.
    steps: f32 = base_steps,
    radii: usize = 1024,
    offsets: usize = 2048,
    /// Table index of "exactly on the inner circle's edge".
    edge_at: i32 = 1024,
    /// Per row, the span inside the circle the glow can reach. The corners are always ground.
    spans: [most_size][2]u16,
    inner: [most_offsets]u16 = @splat(0),
    outer: [most_radii]u16 = @splat(0),
    edge: [angles]i32 = @splat(0),
    colours: [angles]u32 = @splat(0),

    /// `still` is reduced motion: a plain circle that never changes.
    pub fn init(self: *Ripples, still: bool) void {
        self.* = .{ .still = still, .weights = undefined, .erf_table = undefined, .spans = undefined };
        self.resize(side);
        var total: f32 = 0;
        for (&self.weights, 0..) |*weight, at| {
            const d = @as(f32, @floatFromInt(at)) - smooth;
            weight.* = @exp(-(d * d) / 18.0);
            total += weight.*;
        }
        for (&self.weights) |*weight| weight.* /= total;
        for (&self.erf_table, 0..) |*value, at| value.* = erf(@as(f32, @floatFromInt(at)) / erf_steps);
    }

    /// Draws at `size` pixels across from now on: the ring's box at the display scale. Bigger than
    /// `most_size` is clamped, and the caller resamples.
    pub fn resize(self: *Ripples, wanted: usize) void {
        const size = std.math.clamp(wanted, 32, most_size);
        // Finer tables from 1.5x up, so a table step stays under half a pixel.
        const fine: usize = if (size * 2 >= side * 3) 2 else 1;
        self.size = size;
        self.unit = @as(f32, side) / @as(f32, @floatFromInt(size));
        self.steps = @floatFromInt(base_steps * fine);
        self.radii = 1024 * fine;
        self.offsets = 2048 * fine;
        self.edge_at = @intCast(1024 * fine);
        const middle: f32 = @as(f32, @floatFromInt(size)) / 2.0;
        for (self.spans[0..size], 0..) |*span, row| {
            const y = @as(f32, @floatFromInt(row)) + 0.5 - middle;
            const half = @sqrt(middle * middle - y * y);
            span.* = .{ @intCast(@min(@as(usize, @intFromFloat(@floor(middle - half))), size)), @intCast(@min(@as(usize, @intFromFloat(@ceil(middle + half))), size)) };
        }
        buildMap(size, self.steps);
    }

    /// Takes the sound that is being heard now.
    pub fn listen(self: *Ripples, levels: Levels) void {
        self.levels = levels;
    }

    /// Moves on by `seconds`. Returns false when nothing changed, so there is nothing to draw.
    pub fn advance(self: *Ripples, seconds: f32, playing: bool) bool {
        if (self.still) return false;
        const goal: f32 = if (playing) 1 else 0;
        if (!playing and self.amount == 0) return false;
        self.amount += (goal - self.amount) * @min(seconds * 3.0, 1.0);
        if (!playing and self.amount < 0.004) {
            // Settled: a still circle.
            self.amount = 0;
            self.wave_count = 0;
        }
        if (playing) {
            self.time += seconds;
            var kept: usize = 0;
            for (self.waves[0..self.wave_count]) |wave| {
                const aged: Wave = .{ .age = wave.age + seconds, .force = wave.force };
                if (aged.age < wave_life) {
                    self.waves[kept] = aged;
                    kept += 1;
                }
            }
            self.wave_count = kept;
            self.next_wave -= seconds;
            if (self.next_wave <= 0) {
                const bass = self.levels.bass;
                if (self.wave_count == most_waves) {
                    std.mem.copyForwards(Wave, self.waves[0 .. most_waves - 1], self.waves[1..most_waves]);
                    self.wave_count -= 1;
                }
                self.waves[self.wave_count] = .{ .age = 0, .force = @min(bass * 1.3, 1.0) };
                self.wave_count += 1;
                self.next_wave = 1.1 - 0.6 * @min(bass, 1.0);
            }
        }
        return true;
    }

    /// Draws into `out`, `size` x `size` pixels as 0xffRRGGBB, `stride` pixels apart row to row.
    pub fn paint(self: *Ripples, out: []u32, stride: usize) void {
        const bass = self.levels.bass * self.amount;
        const blur = 10.0 + 8.0 * @min(bass, 1.0);
        const base = inner_radius + 12.0 * bass;
        self.setEdge(base);
        self.setColours(@min(bass, 1.0));
        self.setInner(base, blur);
        self.setOuter(blur);
        self.blend(out, stride);
    }

    fn setEdge(self: *Ripples, base: f32) void {
        const b = &self.levels.bands;
        var raw: [points]f32 = undefined;
        for (&raw, 0..) |*value, index| {
            // Low bands at the top, high at the bottom, mirrored left and right.
            const at = (1.0 - @cos(@as(f32, @floatFromInt(index)) / points * tau)) / 2.0 * (bands - 1);
            const low: usize = @min(@as(usize, @intFromFloat(at)), bands - 1);
            const high = @min(low + 1, bands - 1);
            value.* = (b[low] + (b[high] - b[low]) * (at - @as(f32, @floatFromInt(low)))) * self.amount;
        }
        var wrapped: [points + 2 * smooth]f32 = undefined;
        for (&wrapped, 0..) |*value, at| value.* = raw[(at + points - smooth) % points];
        var radii_at: [points]f32 = undefined;
        for (&radii_at, 0..) |*radius, index| {
            var smoothed: f32 = 0;
            for (wrapped[index..][0 .. 2 * smooth + 1], self.weights) |value, weight| smoothed += value * weight;
            const sway = 1.5 * self.amount * @sin(3.0 * @as(f32, @floatFromInt(index)) / points * tau + self.time * 0.5);
            radius.* = base + 25.0 * 0.3 * smoothed + sway;
        }
        for (&self.edge, 0..) |*edge, index| {
            const at = @as(f32, @floatFromInt(index)) * points / angles;
            const low: usize = @intFromFloat(at);
            const radius = radii_at[low] + (radii_at[(low + 1) % points] - radii_at[low]) * (at - @as(f32, @floatFromInt(low)));
            edge.* = @as(i32, @intFromFloat(@round(radius * self.steps))) - self.edge_at;
        }
    }

    fn setColours(self: *Ripples, bass: f32) void {
        const ink: *const Ink = if (self.light) &light_ink else &dark_ink;
        const middle = std.math.pi + wander * @sin(self.time * tau / wander_time);
        const wide = reach_quiet + reach_thunder * bass;
        for (&self.colours, 0..) |*colour, index| {
            // Round the shorter way.
            const away = std.math.pi - @abs(@abs(@as(f32, @floatFromInt(index)) * tau / angles - middle) - std.math.pi);
            const mix = @exp(-(away / wide) * (away / wide));
            var rgb: [3]u8 = undefined;
            for (&rgb, ink.blue, ink.warm) |*channel, blue, warm| channel.* = @intFromFloat(@round(blue + (warm - blue) * mix));
            colour.* = @as(u32, rgb[0]) << 16 | @as(u32, rgb[1]) << 8 | rgb[2];
        }
    }

    fn setInner(self: *Ripples, base: f32, blur: f32) void {
        const circle: Circle = .{ .radius = base, .width = 3.5, .strength = 1.0, .blur = blur };
        const inner = self.inner[0..self.offsets];
        @memset(inner, @intFromFloat(full));
        const reach: i32 = @as(i32, @intFromFloat(circle.reach() * self.steps)) + 1;
        const from: usize = @intCast(@max(self.edge_at - reach, 0));
        const to: usize = @min(@as(usize, @intCast(self.edge_at + reach)), self.offsets);
        for (inner[from..to], from..) |*keep, index| {
            const from_edge = @as(f32, @floatFromInt(@as(i32, @intCast(index)) - self.edge_at)) / self.steps;
            keep.* = @intFromFloat(circle.uncovered(from_edge, self.unit, &self.erf_table) * full);
        }
    }

    fn setOuter(self: *Ripples, blur: f32) void {
        // Waves fade with `amount`, so pausing settles to a plain circle.
        var all: [most_radii]f32 = @splat(1.0);
        const keep = all[0..self.radii];
        const steps = self.steps;
        const furthest_step = @min(furthest * self.radii / 1024, self.radii);
        for (self.waves[0..self.wave_count]) |wave| {
            const radius = wave_start + wave.age * wave_speed;
            const circle: Circle = .{
                .radius = radius,
                .width = 1.0 + 2.5 * wave.force,
                .strength = @max(1.0 - wave.age / wave_life, 0) * (0.2 + 0.7 * wave.force) * self.amount,
                .blur = blur,
            };
            const reach = circle.reach();
            const from: usize = @intFromFloat(@max((radius - reach) * steps, 0));
            const to: usize = @min(@as(usize, @intFromFloat((radius + reach) * steps)) + 1, furthest_step);
            if (from >= to) continue;
            for (keep[from..to], from..) |*k, index| {
                k.* *= circle.uncovered(@as(f32, @floatFromInt(index)) / steps - radius, self.unit, &self.erf_table);
            }
        }
        for (self.outer[0..self.radii], keep) |*out, k| out.* = @intFromFloat(k * full);
    }

    fn blend(self: *const Ripples, out: []u32, stride: usize) void {
        const n = 8;
        const U = @Vector(n, u32);
        const ground = family.colors(!self.light).bg.premultiplied().pixel();
        const size = self.size;
        const offset_mask: u32 = @intCast(self.offsets - 1);
        const radius_mask: u32 = @intCast(self.radii - 1);
        for (0..size) |y| {
            const row = out[y * stride ..][0..size];
            const from: usize = self.spans[y][0];
            const to: usize = self.spans[y][1];
            @memset(row[0..from], ground);
            @memset(row[to..], ground);
            const pixels = pixel_map[y * size ..][0..size];
            var x = from;
            while (x < to) : (x += n) {
                // The tables are read one pixel at a time; the sums are done for eight.
                const left = @min(n, to - x);
                var keeps: [n]u32 = @splat(@as(u32, full) << 15);
                var grains: [n]u32 = @splat(0);
                var inks: [n]u32 = @splat(0);
                for (pixels[x..][0..left], keeps[0..left], grains[0..left], inks[0..left]) |pixel, *keep, *grain, *colour| {
                    // The edge table is offset so that this lands inside `inner` for every radius and wobble.
                    const inner_index = @as(u32, @bitCast(@as(i32, pixel.radius) - self.edge[pixel.angle])) & offset_mask;
                    keep.* = @as(u32, self.inner[inner_index]) * self.outer[pixel.radius & radius_mask];
                    grain.* = pixel.grain;
                    colour.* = self.colours[pixel.angle];
                }
                // 15 + 15 bits down to 12.
                const light = @as(U, @splat(one)) - ((@as(U, keeps) + @as(U, @splat(1 << 17))) >> @splat(18));
                if (@reduce(.Or, light) == 0) {
                    @memset(row[x..][0..left], ground);
                    continue;
                }
                // The light past each pixel's grain, at most `smooth_part`, stretched over the rest of `one`.
                const past = @min((light * @as(U, @splat(grain_gain)) >> @splat(12)) -| @as(U, grains) * @as(U, @splat(one / 128)), @as(U, @splat(smooth_part)));
                const lit = (light * @as(U, @splat(smooth_part)) >> @splat(12)) + (past * @as(U, @splat(stretch)) >> @splat(12));
                var mixed: U = @splat(0xff);
                inline for (.{ 16, 8, 0 }) |shift| {
                    const under: U = @splat(ground >> shift & 0xff);
                    const over = @as(U, inks) >> @splat(shift) & @as(U, @splat(0xff));
                    mixed = mixed << @splat(8) | (under * (@as(U, @splat(one)) - lit) + over * lit + @as(U, @splat(one / 2))) >> @splat(12);
                }
                const done: [n]u32 = mixed;
                @memcpy(row[x..][0..left], done[0..left]);
            }
        }
    }
};

/// One circle's line and its blurred glow.
const Circle = struct {
    radius: f32,
    width: f32,
    strength: f32,
    blur: f32,

    /// Beyond this many pixels from the line it adds nothing.
    fn reach(self: Circle) f32 {
        return self.width * 3.2 / 2.0 + 3.5 * self.blur;
    }

    /// How much ground still shows `offset` pixels from the line: the blurred glow, then the line.
    /// `unit` is one device pixel in logical pixels: the line's edge is smoothed over that, so it
    /// stays sharp at every scale.
    fn uncovered(self: Circle, offset: f32, unit: f32, table: *const [erf_size]f32) f32 {
        const half = self.width * 3.2 / 2.0;
        var glow: f32 = 0;
        if (@abs(offset) < self.reach()) {
            const scale = std.math.sqrt1_2 / self.blur * erf_steps;
            const straight = 0.5 * (look(table, (offset + half) * scale) - look(table, (offset - half) * scale));
            // Blurring a circle piles more light on its inside than its outside.
            const bend = @min(@sqrt(self.radius / @max(self.radius + offset, self.blur)), 1.6);
            glow = @min(straight * bend, 1.0) * self.strength * 0.75;
        }
        const line = std.math.clamp((self.width / 2.0 + unit / 2.0 - @abs(offset)) / unit, 0, @min(self.width / unit, 1.0)) * self.strength;
        return (1.0 - glow) * (1.0 - line);
    }

    fn look(table: *const [erf_size]f32, x: f32) f32 {
        const at: usize = @intFromFloat(@abs(x) + 0.5);
        const value: f32 = if (at < erf_size) table[at] else 1.0;
        return std.math.copysign(value, x);
    }
};

/// The Gauss error function, within 0.0005 (Abramowitz and Stegun 7.1.27).
fn erf(x: f32) f32 {
    const t = @abs(x);
    const d = 1.0 + t * (0.278393 + t * (0.230389 + t * (0.000972 + t * 0.078108)));
    const y = 1.0 - 1.0 / (d * d * d * d);
    return std.math.copysign(y, x);
}

// ---- What the ring promises ----

const testing = std.testing;

fn loud() Levels {
    return .{ .bands = @splat(1.2), .bass = 1.2 };
}

var test_frame: [side * side]u32 = undefined;

fn frame(ring: *Ripples) []const u32 {
    ring.paint(&test_frame, side);
    return &test_frame;
}

fn newRing(still: bool) *Ripples {
    const S = struct {
        var ring: Ripples = undefined;
    };
    S.ring.init(still);
    return &S.ring;
}

test "paused settles to a still circle and stops drawing" {
    const ring = newRing(false);
    ring.listen(loud());
    for (0..100) |_| _ = ring.advance(0.04, true);
    var drawn: usize = 0;
    while (ring.advance(0.04, false)) {
        drawn += 1;
        try testing.expect(drawn < 100);
    }
    try testing.expectEqual(@as(usize, 0), ring.wave_count);
    var first: [side * side]u32 = undefined;
    @memcpy(&first, frame(ring));
    ring.listen(.{});
    try testing.expectEqualSlices(u32, &first, frame(ring));
}

test "reduced motion never animates" {
    const ring = newRing(true);
    ring.listen(loud());
    var first: [side * side]u32 = undefined;
    @memcpy(&first, frame(ring));
    try testing.expect(!ring.advance(1.0, true));
    try testing.expectEqualSlices(u32, &first, frame(ring));
}

test "waves never come more than twice a second" {
    const ring = newRing(false);
    ring.listen(loud());
    var born: usize = 0;
    for (0..500) |_| {
        _ = ring.advance(0.02, true);
        if (ring.wave_count > 0 and ring.waves[ring.wave_count - 1].age == 0) born += 1;
        try testing.expect(ring.wave_count <= 8);
    }
    try testing.expect(born <= 21);
}

test "the orange stays low, and only wanders" {
    const ring = newRing(false);
    ring.listen(loud());
    for (0..1500) |_| {
        _ = ring.advance(0.04, true);
        ring.setColours(1);
        var warmest: usize = 0;
        for (ring.colours, 0..) |colour, at| if (colour >> 16 > ring.colours[warmest] >> 16) {
            warmest = at;
        };
        try testing.expect(warmest > angles / 4 and warmest < angles * 3 / 4);
        // Blue at the top, always.
        try testing.expect(ring.colours[0] & 0xff > 200 and ring.colours[0] >> 16 < 160);
    }
}

test "the glow is gone at the corners, dark and light" {
    const ring = newRing(false);
    ring.listen(loud());
    for ([_]bool{ false, true }) |light| {
        ring.light = light;
        const ground = family.colors(!light).bg.premultiplied().pixel();
        for (0..200) |_| {
            _ = ring.advance(0.04, true);
            const px = frame(ring);
            for ([_]usize{ 0, side - 1, side * (side - 1), side * side - 1 }) |corner| try testing.expectEqual(ground, px[corner]);
        }
    }
}

test "the grain is as often high as low, and full light has none" {
    _ = newRing(false);
    var count: [8]usize = @splat(0);
    for (pixel_map[0 .. side * side]) |pixel| count[pixel.grain / 16] += 1;
    for (count) |n| try testing.expect(n > side * side / 8 * 9 / 10 and n < side * side / 8 * 11 / 10);
    const past = @min((one * grain_gain >> 12) - 127 * (one / 128), smooth_part);
    try testing.expectEqual(one, (one * smooth_part >> 12) + (past * stretch >> 12));
}

test "error function matches known values" {
    for ([_][2]f32{ .{ 0, 0 }, .{ 0.5, 0.5205 }, .{ 1, 0.8427 }, .{ -1, -0.8427 }, .{ 3, 1 } }) |pair| {
        try testing.expect(@abs(erf(pair[0]) - pair[1]) < 0.0008);
    }
}

test "every pixel lands inside the edge table" {
    const ring = newRing(false);
    ring.amount = 1.0;
    for ([_]usize{ side, 376, 450, most_size }) |size| for ([_]f32{ 0, 1.3 }) |bass| {
        ring.resize(size);
        ring.levels = .{ .bands = @splat(bass), .bass = bass };
        for (0..40) |step| {
            ring.time = @as(f32, @floatFromInt(step)) * 0.4;
            ring.setEdge(inner_radius + 12.0 * bass);
            for (pixel_map[0 .. ring.size * ring.size]) |pixel| {
                const offset = @as(i32, pixel.radius) - ring.edge[pixel.angle];
                try testing.expect(offset >= 0 and offset < ring.offsets);
            }
        }
    };
}

test "at 2x it is the same ring, drawn finer" {
    const ring = newRing(false);
    var levels: Levels = .{ .bass = 0.42 };
    for (&levels.bands, 0..) |*b, n| b.* = 0.45 + 0.30 * @sin(@as(f32, @floatFromInt(n)) * 0.45 + 1.0);
    ring.listen(levels);
    ring.amount = 1.0;
    ring.time = 7.3;
    const small = frame(ring);
    var one_x: [side * side]u32 = undefined;
    @memcpy(&one_x, small);
    const S = struct {
        var big: [most_size * most_size]u32 = undefined;
    };
    ring.resize(most_size);
    ring.paint(&S.big, most_size);
    defer ring.resize(side);
    // The grain is finer there, so squares of 10 by 10 logical pixels are compared, not pixels.
    const cell = 10;
    for (0..side / cell) |cy| for (0..side / cell) |cx| for (0..3) |c| {
        const shift: u5 = @intCast(16 - c * 8);
        var a: u32 = 0;
        for (0..cell) |y| for (0..cell) |x| {
            a += (one_x[(cy * cell + y) * side + cx * cell + x] >> shift) & 0xff;
        };
        var b: u32 = 0;
        for (0..2 * cell) |y| for (0..2 * cell) |x| {
            b += (S.big[(2 * cy * cell + y) * most_size + 2 * cx * cell + x] >> shift) & 0xff;
        };
        const off = @as(f32, @floatFromInt(a)) / (cell * cell) - @as(f32, @floatFromInt(b)) / (4 * cell * cell);
        try testing.expect(@abs(off) < 12);
    };
}
