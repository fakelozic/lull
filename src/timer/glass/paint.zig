//! Paints the glass into pixels. Pure: the same face always gives the same pixels.

const std = @import("std");
const shape = @import("shape.zig");
const font_mod = @import("../../font.zig");
const palette_mod = @import("palette.zig");
const Look = @import("../theme.zig").Look;
const Phase = @import("../timer.zig").Phase;
const Colour = palette_mod.Colour;

const square: f32 = 9.0;
const square_top: f32 = 16.5;
const space: f32 = 11.0;
/// Puts the middle of the digits on the middle of the glass.
const baseline: f32 = 28.3;
/// Wayland's scales count in 120ths.
pub const scale_one: u32 = 120;
/// No real scale is outside a half to four. It bounds the bitmap's size.
pub const most_scale: u32 = 480;
/// The digits' em size, in logical pixels.
const digit_size: f32 = 20.0;
/// Every character is this much of an em wide, so the time never shifts as it counts.
const advance_per_em: f32 = 0.6;
/// `ab_glyph` sizes a font by ascent to descent; the Rust glass asks for 1.32 em of it.
const line_per_em: f32 = 1.32;

/// Everything that changes what the glass looks like. An equal face needs no redraw.
pub const Face = struct {
    phase: Phase,
    paused: bool,
    /// `MM:SS`, or more minutes.
    clock: [8]u8,
    clock_len: u8,
    look: Look,
    frosted: bool,
    scale: u32,

    pub fn init(phase: Phase, paused: bool, left_ns: u64, look: Look, frosted: bool, scale: u32) Face {
        var face: Face = .{ .phase = phase, .paused = paused, .clock = undefined, .clock_len = 0, .look = look, .frosted = frosted, .scale = scale };
        face.clock_len = @intCast(clock(&face.clock, left_ns).len);
        return face;
    }

    pub fn text(self: *const Face) []const u8 {
        return self.clock[0..self.clock_len];
    }

    pub fn size(self: *const Face) [2]usize {
        return sizeAt(self.scale);
    }

    pub fn eql(a: Face, b: Face) bool {
        return a.phase == b.phase and a.paused == b.paused and std.mem.eql(u8, a.text(), b.text()) and
            a.look == b.look and a.frosted == b.frosted and a.scale == b.scale;
    }
};

/// The bitmap's size, rounded the way the fractional-scale protocol says.
pub fn sizeAt(scale: u32) [2]usize {
    return .{
        (@as(usize, shape.width) * scale + scale_one / 2) / scale_one,
        (@as(usize, shape.height) * scale + scale_one / 2) / scale_one,
    };
}

/// `MM:SS`, rounded up, so a fresh timer reads 30:00 and not 29:59.
pub fn clock(buf: *[8]u8, left_ns: u64) []const u8 {
    const whole = left_ns / std.time.ns_per_s + @intFromBool(left_ns % std.time.ns_per_s > 0);
    const seconds = @min(whole, 999 * 60 + 59);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ seconds / 60, seconds % 60 }) catch unreachable;
}

/// Scratch space for one paint: coverage masks, filled fresh each time. Sized to the bitmap and
/// grown only when the scale grows, so a glass at 1x keeps 1x worth of it.
pub const Scratch = struct {
    text: []f32 = &.{},
    halo: []f32 = &.{},
    acc: []f32 = &.{},

    /// Room for a `size` bitmap.
    pub fn fit(self: *Scratch, gpa: std.mem.Allocator, size: [2]usize) error{OutOfMemory}!void {
        const pixels = size[0] * size[1];
        // The rasterizer's accumulator is a column wider on each side.
        const acc = (size[0] + 2) * size[1];
        if (self.text.len >= pixels and self.acc.len >= acc) return;
        self.deinit(gpa);
        errdefer self.deinit(gpa);
        self.text = try gpa.alloc(f32, pixels);
        self.halo = try gpa.alloc(f32, pixels);
        self.acc = try gpa.alloc(f32, acc);
    }

    pub fn deinit(self: *Scratch, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.halo);
        gpa.free(self.acc);
        self.* = .{};
    }

    /// Bytes held, for the memory budget.
    pub fn bytes(self: *const Scratch) usize {
        return (self.text.len + self.halo.len + self.acc.len) * @sizeOf(f32);
    }
};

pub fn digitsFont() font_mod.Font {
    return font_mod.Font.init(@embedFile("digits.ttf")) catch unreachable;
}

/// Premultiplied ARGB, as Wayland wants it, into `out` (width * height * 4 bytes). `scratch` must
/// have been fitted to the face's size.
pub fn paint(face: *const Face, scratch: *const Scratch, out: []u8) void {
    const w, const h = face.size();
    std.debug.assert(scratch.text.len >= w * h and scratch.acc.len >= (w + 2) * h and out.len >= w * h * 4);
    const scale = @as(f32, @floatFromInt(face.scale)) / @as(f32, @floatFromInt(scale_one));
    const colours = palette_mod.palette(face.look, face.phase, face.paused, face.frosted);
    const wide: f32 = @floatFromInt(w);
    const high: f32 = @floatFromInt(h);

    const digits = digitsFont();
    const text = face.text();
    const group = square + space + @as(f32, @floatFromInt(text.len)) * digit_size * advance_per_em;
    const square_left = @round((@as(f32, shape.width) - group) / 2 * scale);
    const text_x = @round(square_left + (square + space) * scale);
    const text_y = @round(baseline * scale);

    const mask = scratch.text[0 .. w * h];
    @memset(mask, 0);
    const em = digit_size * scale;
    // ab_glyph's scale: the requested height over the font's ascent to descent.
    const px_per_unit = em * line_per_em / (digits.ascender - digits.descender);
    _ = font_mod.drawText(&digits, mask, scratch.acc, w, h, text, text_x, text_y, px_per_unit, em * advance_per_em) catch {};
    const halo: ?[]const f32 = if (colours.outline != null) spread(mask, scratch.halo, w, h, scale) else null;

    const square_top_px = @round(square_top * scale);
    const square_side = @round(square * scale);
    for (0..h) |y| {
        for (0..w) |x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const edge = shape.distance(px, py, wide, high, shape.radius * scale);
            const inside = shape.coverage(edge);
            var pixel: [4]f32 = .{ 0, 0, 0, 0 };
            over(&pixel, colours.body, inside);
            const border = inside - shape.coverage(edge + colours.border_width * scale);
            over(&pixel, colours.border, border);
            const sq = shape.distance(px - square_left, py - square_top_px, square_side, square_side, 1.5 * scale);
            over(&pixel, colours.accent, shape.coverage(sq));
            const at = y * w + x;
            if (halo) |grown| over(&pixel, colours.outline.?, grown[at]);
            over(&pixel, colours.text, mask[at]);
            std.mem.writeInt(u32, out[at * 4 ..][0..4], argb(pixel), .little);
        }
    }
}

/// Lays a colour over a premultiplied pixel.
fn over(pixel: *[4]f32, colour: Colour, covered: f32) void {
    const alpha = colour.alpha * covered;
    for (0..3) |i| pixel[i] = colour.rgb[i] * alpha + pixel[i] * (1 - alpha);
    pixel[3] = alpha + pixel[3] * (1 - alpha);
}

fn argb(pixel: [4]f32) u32 {
    var out: u32 = 0;
    // Alpha first, then red, green, blue: one byte each, most significant first.
    for ([_]usize{ 3, 0, 1, 2 }) |i| {
        const byte: u32 = @intFromFloat(@round(std.math.clamp(pixel[i], 0, 1) * 255));
        out = out << 8 | byte;
    }
    return out;
}

/// The text grown by about a pixel: its outline.
fn spread(mask: []const f32, grown_buf: []f32, w: usize, h: usize, r: f32) []const f32 {
    const grown = grown_buf[0 .. w * h];
    @memset(grown, 0);
    const reach: i32 = @intFromFloat(@ceil(r));
    var near: [9 * 9]struct { dx: i32, dy: i32, weight: f32 } = undefined;
    var count: usize = 0;
    var down = -reach;
    while (down <= reach) : (down += 1) {
        var across = -reach;
        while (across <= reach) : (across += 1) {
            const weight = std.math.clamp(r + 1 - std.math.hypot(@as(f32, @floatFromInt(across)), @as(f32, @floatFromInt(down))), 0, 1);
            if (weight > 0 and count < near.len) {
                near[count] = .{ .dx = across, .dy = down, .weight = weight };
                count += 1;
            }
        }
    }
    for (0..h) |y| {
        for (0..w) |x| {
            const covered = mask[y * w + x];
            if (covered == 0) continue;
            for (near[0..count]) |n| {
                const nx = @as(i64, @intCast(x)) + n.dx;
                const ny = @as(i64, @intCast(y)) + n.dy;
                if (nx < 0 or ny < 0 or nx >= w or ny >= h) continue;
                const pixel = &grown[@as(usize, @intCast(ny)) * w + @as(usize, @intCast(nx))];
                pixel.* = @max(pixel.*, covered * n.weight);
            }
        }
    }
    return grown;
}

const testing = std.testing;

var test_scratch: Scratch = .{};
var test_out: [(shape.width * 3 + 1) * (shape.height * 3 + 1) * 4]u8 = undefined;

fn faceAt(look: Look, left_s: u64, scale: u32) Face {
    return .init(.focus, false, left_s * std.time.ns_per_s, look, true, scale);
}

fn painted(face: *const Face) []const u8 {
    const w, const h = face.size();
    test_scratch.fit(std.heap.page_allocator, face.size()) catch unreachable;
    paint(face, &test_scratch, &test_out);
    return test_out[0 .. w * h * 4];
}

test "the clock rounds up" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("30:00", clock(&buf, 30 * 60 * std.time.ns_per_s));
    try testing.expectEqualStrings("30:00", clock(&buf, 1_799_001 * std.time.ns_per_ms));
    try testing.expectEqualStrings("00:00", clock(&buf, 0));
    try testing.expectEqualStrings("120:00", clock(&buf, 7200 * std.time.ns_per_s));
    try testing.expectEqualStrings("999:59", clock(&buf, std.math.maxInt(u64)));
}

test "every pixel is premultiplied and the corners are clear" {
    for ([_]Look{ .smoked, .light }) |look| {
        for ([_]u32{ 120, 150, 180, 240, 360 }) |scale| {
            defer test_scratch.deinit(std.heap.page_allocator);
            const face = faceAt(look, 1421, scale);
            const w, const h = face.size();
            const bytes = painted(&face);
            try testing.expectEqual(w * h * 4, bytes.len);
            var i: usize = 0;
            while (i < bytes.len) : (i += 4) {
                // Little-endian ARGB: B, G, R, A in memory.
                try testing.expect(bytes[i] <= bytes[i + 3] and bytes[i + 1] <= bytes[i + 3] and bytes[i + 2] <= bytes[i + 3]);
            }
            try testing.expectEqual(@as(u8, 0), bytes[3]);
            try testing.expectEqual(@as(u8, 0), bytes[bytes.len - 1]);
        }
    }
}

test "the body stays see-through and the time is solid" {
    const face = faceAt(.smoked, 1421, 120);
    const bytes = painted(&face);
    const w = face.size()[0];
    const alpha = struct {
        fn at(b: []const u8, width: usize, x: usize, y: usize) u8 {
            return b[(y * width + x) * 4 + 3];
        }
    }.at;
    const body = alpha(bytes, w, 10, 20);
    try testing.expect(body >= 126 and body <= 129);
    var solid = false;
    for (34..94) |x| for (12..27) |y| {
        if (alpha(bytes, w, x, y) == 255) solid = true;
    };
    try testing.expect(solid);
}

fn inkBox(bytes: []const u8, w: usize, h: usize, x0: usize, x1: usize, y0: usize, y1: usize) [4]usize {
    var left: usize = w;
    var right: usize = 0;
    var top: usize = h;
    var bottom: usize = 0;
    for (y0..y1) |y| for (x0..x1) |x| {
        if (bytes[(y * w + x) * 4 + 3] > 200) {
            left = @min(left, x);
            right = @max(right, x + 1);
            top = @min(top, y);
            bottom = @max(bottom, y + 1);
        }
    };
    return .{ left, right, top, bottom };
}

test "the square and the time sit in the middle" {
    for ([_]u32{ 120, 150, 180, 240 }) |scale| {
        const face = faceAt(.light, 1421, scale);
        const w, const h = face.size();
        const bytes = painted(&face);
        const box = inkBox(bytes, w, h, w / 12, w - w / 12, h / 8, h - h / 8);
        const slack: usize = (scale + 119) / 120 * 2;
        try testing.expect(@max(box[0] + box[1], w) - @min(box[0] + box[1], w) <= slack * 2);
        try testing.expect(@max(box[2] + box[3], h) - @min(box[2] + box[3], h) <= slack);
    }
}

test "the sides are as roomy as the top and long times still fit" {
    const ink = struct {
        fn ink(left_s: u64) [3]usize {
            const face = faceAt(.smoked, left_s, 120);
            const w, const h = face.size();
            const bytes = painted(&face);
            const box = inkBox(bytes, w, h, 0, w, 3, h - 3);
            return .{ box[0], w - box[1], box[2] };
        }
    }.ink;
    const a = ink(1421);
    try testing.expect(@max(a[0], a[2]) - @min(a[0], a[2]) <= 3 and @max(a[1], a[2]) - @min(a[1], a[2]) <= 3);
    for ([_]u64{ 7200, 999 * 60 + 59 }) |long| {
        const b = ink(long);
        try testing.expect(b[0] >= 5 and b[1] >= 5);
    }
}

test "the same second needs no redraw" {
    try testing.expect(faceAt(.light, 1421, 120).eql(faceAt(.light, 1421, 120)));
    try testing.expect(!faceAt(.light, 1421, 120).eql(faceAt(.light, 1420, 120)));
}

test "the scratch fits the scale it paints at, and only grows" {
    var scratch: Scratch = .{};
    defer scratch.deinit(testing.allocator);
    try scratch.fit(testing.allocator, sizeAt(240));
    const at_two = scratch.bytes();
    // 2x: 216 x 84 pixels, three masks of floats, about 220 KB, not tomat's fixed 1.4 MB.
    try testing.expect(at_two < 230 * 1024);
    try scratch.fit(testing.allocator, sizeAt(120));
    try testing.expectEqual(at_two, scratch.bytes());
    try scratch.fit(testing.allocator, sizeAt(360));
    try testing.expect(scratch.bytes() > at_two);
}
