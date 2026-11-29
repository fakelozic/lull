//! The Ripples ring: Ripples, Spectrum, 15 s, Normal.
//! The numbers come from `paint()` and `tick()` in the HTML prototype, by way of the Rust lull.
//!
//! It is drawn on the CPU, so it avoids per-pixel maths: every shape is a circle, so each frame
//! builds two radial tables (the wobbly inner circle by distance from its edge, the waves by
//! distance from the centre) and one colour table by angle. A pixel is then two table reads and a blend.
//!
//! The waves' rate and the colour cycle passed a flash check. Repeat it before speeding either up.

const std = @import("std");
const oklch = @import("colour.zig").oklch;

/// How many frequency bands the ring follows.
pub const bands = 24;
/// Width and height of the square it draws, in logical pixels. At display scale 1 that is also its
/// size in pixels, and it matches the prototype pixel for pixel.
pub const side = 300;
/// The most pixels across it is drawn at: twice `side`. Above 2x it is drawn at this and resampled.
pub const most_size = 2 * side;

const tau = std.math.tau;
const ground = [3]f32{ 9, 13, 10 };
/// Seconds for one full turn of the hue.
const cycle: f32 = 15.0;
const first_hue: f32 = 2.5;
const lightness: f32 = 0.78;
/// What thunder adds to the lightness, at most.
const lift: f32 = 0.07;
const chroma: f32 = 0.115;
const accent_lightness: f32 = 0.80;
const accent_chroma: f32 = 0.11;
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
/// The per-pixel loop blends red, green and blue in one u64, 21 bits each, with 12-bit coverage.
/// A channel's sum is at most 255 x 4096 + 4096, which fits in 21 bits, so they never mix.
const lane = 21;
const one: u32 = 4096;
/// One past the furthest radius any pixel has, in 1x steps: the square's corner, 212 px.
const furthest = 854;
/// Half-width of the smoothing around the inner circle, in points.
const smooth = 9;
/// The error function is tabled in steps of 1/256 out to 4, where it is 1.
const erf_steps: f32 = 256.0;
const erf_size = 1024;
/// Breaks up banding in the dark glow without any noise in motion.
const dither = [4][4]u32{ .{ 0, 8, 2, 10 }, .{ 12, 4, 14, 6 }, .{ 3, 11, 1, 9 }, .{ 15, 7, 13, 5 } };

/// One moment of sound: each band against its usual level, 0 to 1.3, already smoothed.
pub const Levels = struct {
    /// Low to high.
    bands: [bands]f32 = @splat(0),
    /// Bass and thunder.
    bass: f32 = 0,
};

const Wave = struct { age: f32, force: f32 };

const Pixel = struct { radius: u16, angle: u16 };

/// Every pixel's radius (in table steps) and angle, for the size the ring is drawn at.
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
        };
    }
    pixel_map_size = size;
}

/// The ring's animation state and drawing tables.
pub const Ripples = struct {
    levels: Levels = .{},
    waves: [most_waves]Wave = undefined,
    wave_count: usize = 0,
    next_wave: f32 = 0,
    time: f32 = 0,
    hue: f32 = first_hue,
    amount: f32 = 0,
    still: bool,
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
    colours: [angles]u64 = @splat(0),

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
            self.hue = @rem(self.hue + seconds * tau / cycle, tau);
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

    /// The accent for the play button and sliders: the ring's hue at a steady lightness.
    pub fn accent(self: *const Ripples) [3]u8 {
        const rgb = oklch(accent_lightness, accent_chroma, self.hue);
        return .{ @intFromFloat(@round(rgb[0])), @intFromFloat(@round(rgb[1])), @intFromFloat(@round(rgb[2])) };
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
        // Thirteen stops blended in sRGB, as the canvas conic gradient does.
        var stops: [13][3]f32 = undefined;
        for (&stops, 0..) |*stop, n| {
            const spread = 0.6 * @sin(@as(f32, @floatFromInt(n)) / 12.0 * tau + self.time * 0.25);
            stop.* = oklch(lightness + lift * bass, chroma, self.hue + spread);
        }
        for (&self.colours, 0..) |*colour, index| {
            const at = @as(f32, @floatFromInt(index)) * 12.0 / angles;
            const low: usize = @intFromFloat(at);
            const next = @min(low + 1, 12);
            var rgb: [3]u8 = undefined;
            for (&rgb, 0..) |*channel, c| {
                channel.* = @intFromFloat(stops[low][c] + (stops[next][c] - stops[low][c]) * (at - @as(f32, @floatFromInt(low))));
            }
            colour.* = packed3(rgb);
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
        const ground_px: u32 = 0xff000000 | @as(u32, @intFromFloat(ground[0])) << 16 | @as(u32, @intFromFloat(ground[1])) << 8 | @as(u32, @intFromFloat(ground[2]));
        const ground_packed = packed3(.{ @intFromFloat(ground[0]), @intFromFloat(ground[1]), @intFromFloat(ground[2]) });
        const size = self.size;
        const offset_mask = self.offsets - 1;
        const radius_mask = self.radii - 1;
        for (0..size) |y| {
            const row = out[y * stride ..][0..size];
            const from: usize = self.spans[y][0];
            const to: usize = self.spans[y][1];
            @memset(row[0..from], ground_px);
            @memset(row[to..], ground_px);
            var noise: [4]u64 = undefined;
            for (&noise, dither[y % 4]) |*n, step| n.* = @as(u64, step * one / 16) * packed3(.{ 1, 1, 1 });
            const pixels = pixel_map[y * size ..][0..size];
            for (row[from..to], pixels[from..to], from..) |*px, pixel, x| {
                const radius: usize = pixel.radius;
                const angle: usize = pixel.angle % angles;
                // The edge table is offset so that this lands inside `inner` for every radius and wobble.
                const inner_index = @as(u32, @bitCast(@as(i32, @intCast(radius)) - self.edge[angle])) & offset_mask;
                var keep: u32 = @as(u32, self.inner[inner_index]) * @as(u32, self.outer[radius & radius_mask]);
                keep = (keep + (1 << 17)) >> 18; // 15 + 15 bits down to 12.
                const mixed = ground_packed * keep + self.colours[angle] * (one - keep) + noise[x % 4];
                const r: u32 = @as(u8, @truncate(mixed >> 12));
                const g: u32 = @as(u8, @truncate(mixed >> (lane + 12)));
                const b: u32 = @as(u8, @truncate(mixed >> (2 * lane + 12)));
                px.* = 0xff000000 | r << 16 | g << 8 | b;
            }
        }
    }
};

fn packed3(rgb: [3]u8) u64 {
    return @as(u64, rgb[0]) | @as(u64, rgb[1]) << lane | @as(u64, rgb[2]) << (2 * lane);
}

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

test "colours take 15 seconds to go round" {
    const ring = newRing(false);
    for (0..375) |_| _ = ring.advance(0.04, true);
    const turned = @mod(ring.hue - first_hue, tau);
    try testing.expect(@min(turned, tau - turned) < 0.01);
}

test "the glow fades to the window colour at the edges" {
    const ring = newRing(false);
    ring.listen(loud());
    for (0..200) |_| {
        _ = ring.advance(0.04, true);
        const px = frame(ring);
        for ([_]usize{ 0, side - 1, side * (side - 1), side * side - 1 }) |corner| {
            for (0..3) |channel| {
                const value: u32 = (px[corner] >> @intCast(16 - channel * 8)) & 0xff;
                const want: u32 = @intFromFloat(ground[channel]);
                try testing.expect(@max(value, want) - @min(value, want) <= 1);
            }
        }
    }
}

test "error function matches known values" {
    for ([_][2]f32{ .{ 0, 0 }, .{ 0.5, 0.5205 }, .{ 1, 0.8427 }, .{ -1, -0.8427 }, .{ 3, 1 } }) |pair| {
        try testing.expect(@abs(erf(pair[0]) - pair[1]) < 0.0008);
    }
}

test "looks like the prototype" {
    // The HTML prototype's `paint()` run in Chromium on this exact state, flattened onto the ground.
    const prototype = @embedFile("prototype-ring.rgb");
    const ring = newRing(false);
    var levels: Levels = .{ .bass = 0.42 };
    for (&levels.bands, 0..) |*b, n| b.* = 0.45 + 0.30 * @sin(@as(f32, @floatFromInt(n)) * 0.45 + 1.0);
    ring.listen(levels);
    ring.amount = 1.0;
    ring.hue = 3.4;
    ring.time = 7.3;
    const waves = [_]Wave{ .{ .age = 0.3, .force = 0.5 }, .{ .age = 1.1, .force = 0.9 }, .{ .age = 2.0, .force = 0.4 }, .{ .age = 2.9, .force = 0.7 } };
    @memcpy(ring.waves[0..4], &waves);
    ring.wave_count = 4;
    const ours = frame(ring);
    var total: u64 = 0;
    for (ours, 0..) |px, i| {
        for (0..3) |c| {
            const a: i32 = @intCast((px >> @intCast(16 - c * 8)) & 0xff);
            const b: i32 = prototype[i * 3 + c];
            total += @abs(a - b);
        }
    }
    const mean = @as(f32, @floatFromInt(total)) / (side * side * 3);
    try testing.expect(mean < 4.0);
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
    ring.hue = 3.4;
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
    // Averaged back down to 1x, it should match the 1x drawing closely.
    var total: u64 = 0;
    for (0..side) |y| for (0..side) |x| for (0..3) |c| {
        const shift: u5 = @intCast(16 - c * 8);
        var sum: u32 = 0;
        for ([_]usize{ 0, 1 }) |dy| for ([_]usize{ 0, 1 }) |dx| {
            sum += (S.big[(2 * y + dy) * most_size + 2 * x + dx] >> shift) & 0xff;
        };
        const a: i32 = @intCast((sum + 2) / 4);
        const b: i32 = @intCast((one_x[y * side + x] >> shift) & 0xff);
        total += @abs(a - b);
    };
    const mean = @as(f32, @floatFromInt(total)) / (side * side * 3);
    try testing.expect(mean < 1.5);
}
