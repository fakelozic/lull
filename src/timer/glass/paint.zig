//! Paints the glass on zui's canvas. Pure: the same face always gives the same pixels.
//!
//! Before zui it had its own rasteriser, font reader and float masks (220 KB at 2x); now the
//! body and border are zui boxes, the digits go through zui's glyph cache, and nothing but the
//! buffer holds pixels.

const std = @import("std");
const zui = @import("zui");
const draw = zui.draw;
const ztext = zui.text;
const shape = @import("shape.zig");
const bold_sans = @import("../../window/fonts.zig").bold_sans;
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
/// The digits' em size, in logical pixels. Inter's digits at 20 are as tall as the JetBrains Mono
/// digits the glass had (both 0.73 em).
const digit_size: f32 = 20.0;
/// How far the outline reaches past the smoked digits, in logical pixels.
const outline_reach: f32 = 1.0;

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

/// The digits' font and the glyphs drawn from it. Made with the glass and gone with it.
pub const Painter = struct {
    fonts: ztext.Fonts,
    cache: ztext.GlyphCache,
    renderer: ztext.Renderer,
    /// The system's file, mapped while the glass is up; null for the built-in stand-in.
    mapped: ?ztext.system.Mapped,

    /// In place: the renderer points at the fonts and cache inside it. The system's bold sans
    /// (Inter Bold, as the window's timer), else its regular one, else the built-in Barlow.
    pub fn init(p: *Painter, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        p.fonts = .{};
        const found = ztext.system.first(&bold_sans) orelse ztext.system.first(&ztext.system.sans);
        p.mapped = if (found) |f| f.mapped else null;
        errdefer if (p.mapped) |m| m.unmap();
        // `first` only gives files that parse, and Barlow's test loads it.
        const id = p.fonts.add(if (found) |f| f.mapped.data else @embedFile("barlow.ttf")) catch unreachable;
        std.debug.assert(id == 0);
        // Small glyphs only: a few kB of coverage, and a small table.
        p.cache = try .init(gpa, .{ .slots = 64, .bytes = 64 << 10, .max_side = 256 });
        p.renderer = .{ .fonts = &p.fonts, .cache = &p.cache };
    }

    pub fn deinit(p: *Painter) void {
        p.cache.deinit();
        if (p.mapped) |m| m.unmap();
    }
};

/// The digits' style: every digit one width, so the time never shifts as it counts.
const digit_style: ztext.Style = .{ .face = 0, .size = digit_size, .tabular = true };

/// Premultiplied ARGB, as Wayland wants it, over all of `canvas`, which is the face's size at its
/// scale.
pub fn paint(face: *const Face, painter: *Painter, canvas: *draw.Canvas) void {
    const w, const h = face.size();
    std.debug.assert(canvas.width == w and canvas.height == h and canvas.format == .argb8888);
    const scale = @as(f32, @floatFromInt(face.scale)) / @as(f32, @floatFromInt(scale_one));
    const colours = palette_mod.palette(face.look, face.phase, face.paused, face.frosted);
    canvas.clip = .whole(w, h);
    canvas.clear(canvas.clip, .transparent);

    // The body, then its border over it, as the Rust glass lays them.
    const whole: draw.Rect = .{ .x = 0, .y = 0, .w = @floatFromInt(shape.width), .h = @floatFromInt(shape.height) };
    canvas.box(whole, .{ .radius = shape.radius, .exponent = draw.circle_exponent, .fill = colour(colours.body) });
    canvas.box(whole, .{ .radius = shape.radius, .exponent = draw.circle_exponent, .border = .{ .width = colours.border_width, .color = colour(colours.border) } });

    // Places in device pixels, as the Rust glass rounds them, then back to logical for zui.
    const text = face.text();
    const group = square + space + ztext.measure(&painter.fonts, digit_style, text);
    const square_left = @round((@as(f32, shape.width) - group) / 2 * scale);
    const text_x = @round(square_left + (square + space) * scale);
    const text_y = @round(baseline * scale);
    const square_top_px = @round(square_top * scale);
    const square_side = @round(square * scale);
    canvas.box(.{ .x = square_left / scale, .y = square_top_px / scale, .w = square_side / scale, .h = square_side / scale }, .{
        .radius = 1.5,
        .exponent = draw.circle_exponent,
        .fill = colour(colours.accent),
    });

    if (colours.outline) |outline| {
        // The digits drawn around themselves first: a thin line that keeps them readable on white.
        for (0..8) |i| {
            const angle = @as(f32, @floatFromInt(i)) * std.math.pi / 4;
            digits(painter, canvas, text, text_x / scale + @cos(angle) * outline_reach, text_y / scale + @sin(angle) * outline_reach, colour(outline));
        }
    }
    digits(painter, canvas, text, text_x / scale, text_y / scale, colour(colours.text));
}

/// The time as one run, its digits tabular.
fn digits(painter: *Painter, canvas: *draw.Canvas, text: []const u8, x: f32, baseline_y: f32, color: draw.Color) void {
    const run: draw.list.Text = .{
        .bounds = .{ .x = 0, .y = 0, .w = @floatFromInt(shape.width), .h = @floatFromInt(shape.height) },
        .x = x,
        .baseline = baseline_y,
        .face = 0,
        .size = digit_style.size,
        .tabular = true,
        .color = color,
    };
    painter.renderer.drawRun(canvas, &run, text);
}

fn colour(c: Colour) draw.Color {
    const byte = struct {
        fn of(v: f32) u8 {
            return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
        }
    }.of;
    return .rgba(byte(c.rgb[0]), byte(c.rgb[1]), byte(c.rgb[2]), c.alpha);
}

const testing = std.testing;

var test_out: [(shape.width * 3 + 1) * (shape.height * 3 + 1)]u32 = undefined;

fn faceAt(look: Look, left_s: u64, scale: u32) Face {
    return .init(.focus, false, left_s * std.time.ns_per_s, look, true, scale);
}

fn painted(face: *const Face) []const u8 {
    const w, const h = face.size();
    var painter: Painter = undefined;
    painter.init(testing.allocator) catch unreachable;
    defer painter.deinit();
    var canvas: draw.Canvas = .init(test_out[0 .. w * h], w, h, .argb8888, .{ .per120 = face.scale });
    paint(face, &painter, &canvas);
    // Little-endian ARGB: B, G, R, A in memory.
    return std.mem.sliceAsBytes(test_out[0 .. w * h]);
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
