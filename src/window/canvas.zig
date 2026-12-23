//! The window's drawing words, on zui's canvas and text: rounded boxes, filled paths, strokes, the
//! ring's image and text. Coordinates are logical pixels; zui scales them and snaps edges and
//! baselines to device pixels. Everything is clipped to `clip`, in device pixels, so a frame
//! redraws only what changed.
//!
//! lull drew all of this itself before zui (its own rasteriser, glyph cache and blending). What is
//! left here is lull's vocabulary: Slint's colour maths and its call shapes (`x, y, w, h`).

const std = @import("std");
const zui = @import("zui");
const draw = zui.draw;
const ztext = zui.text;

pub const Colour = struct {
    r: f32,
    g: f32,
    b: f32,

    pub fn hex(h: u24) Colour {
        return .{
            .r = @as(f32, @floatFromInt(h >> 16)) / 255.0,
            .g = @as(f32, @floatFromInt((h >> 8) & 0xff)) / 255.0,
            .b = @as(f32, @floatFromInt(h & 0xff)) / 255.0,
        };
    }

    /// zui's colour, without its alpha.
    pub fn of(c: draw.Color) Colour {
        return .{ .r = c.r, .g = c.g, .b = c.b };
    }

    /// Slint's `brighter`: HSV value times 1 + factor, kept in range.
    pub fn brighter(c: Colour, factor: f32) Colour {
        const most = @max(c.r, @max(c.g, c.b));
        if (most <= 0) return c;
        const k = @min(1 + factor, 1 / most);
        return .{ .r = c.r * k, .g = c.g * k, .b = c.b * k };
    }

    /// Slint's `darker`: HSV value divided by 1 + factor.
    pub fn darker(c: Colour, factor: f32) Colour {
        const k = 1 / (1 + factor);
        return .{ .r = c.r * k, .g = c.g * k, .b = c.b * k };
    }

    pub fn eql(a: Colour, b: Colour) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }

    /// `part` of the way from `a` to `b`.
    pub fn mix(a: Colour, b: Colour, part: f32) Colour {
        return .{ .r = a.r + (b.r - a.r) * part, .g = a.g + (b.g - a.g) * part, .b = a.b + (b.b - a.b) * part };
    }

    /// As an XRGB8888 pixel.
    pub fn pixel(c: Colour) u32 {
        return 0xff000000 | @as(u32, byte(c.r)) << 16 | @as(u32, byte(c.g)) << 8 | byte(c.b);
    }

    /// As zui's colour, opaque.
    pub fn color(c: Colour) draw.Color {
        return .rgba(byte(c.r), byte(c.g), byte(c.b), 1);
    }
};

fn byte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

/// A rectangle in device pixels, end exclusive.
pub const Rect = draw.DeviceRect;

/// The box where a square picture shows, square in device pixels too. Snapping each edge by itself
/// makes some boxes a pixel taller than wide (307 by 308), and a picture that doesn't fit its box
/// exactly is resampled every time it is drawn.
pub fn squareOf(scale: draw.Scale, x: f32, y: f32, size: f32) draw.Rect {
    const r: draw.Rect = .{ .x = x, .y = y, .w = size, .h = size };
    const box = r.snap(scale);
    const side = scale.fromDevice(@intCast(box.width()));
    return .{ .x = scale.fromDevice(box.x0), .y = scale.fromDevice(box.y0), .w = side, .h = side };
}

/// The fonts the window uses, by their place in `Fonts` (see fonts.zig): Barlow Condensed for the
/// title, Inter for words, Inter again for numbers that change (`figures`), Inter Bold for the
/// timer's clock, Inter SemiBold for a word that stands out (`strong`).
pub const Face = enum(u8) { display, body, figures, clock, strong };

/// The window's faces, in `Face` order.
pub const Fonts = ztext.Fonts;

fn style(face: Face, size: f32, spacing: f32) ztext.Style {
    // Numbers that change keep every digit one width, so they don't shift as they count.
    return .{ .face = @backingInt(face), .size = size, .spacing = spacing, .tabular = face == .figures or face == .clock };
}

/// The most corners one `path` call takes, over all its shapes.
/// The speaker at full volume is the most: its body (30) and three waves (34 each), 132.
const most_points = 160;

pub const Canvas = struct {
    inner: draw.Canvas,
    renderer: *ztext.Renderer,
    /// Drawing never touches pixels outside this. In device pixels.
    clip: Rect,

    /// A canvas over `pixels` (`width * height`, XRGB) at `scale`, clipped to the whole buffer.
    pub fn init(pixels: []u32, width: usize, height: usize, scale: draw.Scale, renderer: *ztext.Renderer) Canvas {
        return .{ .inner = .init(pixels, width, height, .xrgb8888, scale), .renderer = renderer, .clip = .whole(width, height) };
    }

    /// Over a canvas zui made (a frame's buffer), clipped to the whole of it.
    pub fn over(inner: draw.Canvas, renderer: *ztext.Renderer) Canvas {
        return .{ .inner = inner, .renderer = renderer, .clip = .whole(inner.width, inner.height) };
    }

    fn target(c: *Canvas) *draw.Canvas {
        c.inner.clip = c.clip;
        return &c.inner;
    }

    /// The device rectangle covering a logical box, padded by `pad` device pixels.
    pub fn cover(c: *const Canvas, x: f32, y: f32, w: f32, h: f32, pad: i32) Rect {
        const r: draw.Rect = .{ .x = x, .y = y, .w = w, .h = h };
        return r.cover(c.inner.scale, pad);
    }

    /// Fills the clip with `colour`.
    pub fn fill(c: *Canvas, colour: Colour) void {
        const t = c.target();
        t.clear(c.clip, colour.color());
    }

    /// A rounded box with circular corners, as Slint draws one: `border` wide inside its edge if
    /// set (and not filled), else filled.
    pub fn box(c: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, colour: Colour, border: f32) void {
        const k = colour.color();
        c.target().box(.{ .x = x, .y = y, .w = w, .h = h }, .{
            .radius = radius,
            .exponent = draw.circle_exponent,
            .fill = if (border > 0) .transparent else k,
            .border = .{ .width = border, .color = k },
        });
    }

    /// Filled shapes of straight lines in a `vw` x `vh` view box, drawn into the logical box at
    /// `x, y`. Shapes that overlap cut holes, as the non-zero rule does for opposite windings.
    pub fn path(c: *Canvas, x: f32, y: f32, w: f32, h: f32, vw: f32, vh: f32, shapes: []const []const [2]f32, colour: Colour) void {
        var points: [most_points][2]f32 = undefined;
        var ends: [most_points]u32 = undefined;
        var n: usize = 0;
        for (shapes, 0..) |shape, i| {
            if (n + shape.len > points.len) return;
            @memcpy(points[n..][0..shape.len], shape);
            n += shape.len;
            ends[i] = @intCast(n);
        }
        c.target().path(.{ .x = x, .y = y, .w = w, .h = h }, .{ vw, vh }, points[0..n], ends[0..shapes.len], colour.color());
    }

    /// A polyline `width` logical pixels wide, with round joins, in a view box like `path`.
    pub fn stroke(c: *Canvas, x: f32, y: f32, w: f32, h: f32, vw: f32, vh: f32, points: []const [2]f32, width: f32, colour: Colour) void {
        const ends = [_]u32{@intCast(points.len)};
        c.target().stroke(.{ .x = x, .y = y, .w = w, .h = h }, .{ vw, vh }, points, &ends, false, width, colour.color());
    }

    /// Copies a square image of `side` pixels into the logical box at `x, y`, `size` wide, scaling
    /// smoothly when `side` isn't the box's own size (`squareOf`).
    pub fn image(c: *Canvas, x: f32, y: f32, size: f32, src: []const u32, side: usize) void {
        c.target().image(squareOf(c.inner.scale, x, y, size), 0, draw.circle_exponent, .{
            .pixels = src,
            .width = @intCast(side),
            .height = @intCast(side),
        }, 1);
    }

    /// How wide `words` are, in logical pixels.
    pub fn measure(fonts: *const Fonts, face: Face, size: f32, spacing: f32, words: []const u8) f32 {
        return ztext.measure(fonts, style(face, size, spacing), words);
    }

    /// From the top of the line box to the baseline.
    pub fn ascent(fonts: *const Fonts, face: Face, size: f32) f32 {
        return fonts.get(@backingInt(face)).ascent(size);
    }

    /// The font's line box height, as Slint sizes a Text element.
    pub fn lineHeight(fonts: *const Fonts, face: Face, size: f32) f32 {
        return fonts.get(@backingInt(face)).lineHeight(size);
    }

    /// Text whose line box starts at `x, top`. With `max_width`, text that doesn't fit ends in "…".
    /// Returns its width.
    pub fn text(c: *Canvas, fonts: *const Fonts, face: Face, size: f32, x: f32, top: f32, colour: Colour, words: []const u8, max_width: ?f32, spacing: f32) f32 {
        std.debug.assert(fonts == c.renderer.fonts);
        return c.renderer.drawText(c.target(), style(face, size, spacing), x, top, colour.color(), words, max_width);
    }
};

/// A glyph cache and renderer for tests, over `fonts`.
pub const TestPainter = struct {
    cache: ztext.GlyphCache,
    renderer: ztext.Renderer,

    pub fn init(p: *TestPainter, fonts: *const Fonts) !void {
        p.cache = try .init(std.testing.allocator, .{});
        p.renderer = .{ .fonts = fonts, .cache = &p.cache };
    }

    pub fn deinit(p: *TestPainter) void {
        p.cache.deinit();
    }
};

test "a box fills its middle and leaves its corner" {
    var fonts: Fonts = .{};
    var painter: TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    var pixels: [20 * 20]u32 = @splat(0);
    var c: Canvas = .init(&pixels, 20, 20, .one, &painter.renderer);
    c.fill(Colour.hex(0x000000));
    c.box(2, 2, 16, 16, 6, Colour.hex(0xffffff), 0);
    try std.testing.expectEqual(@as(u32, 0xffffffff), pixels[10 * 20 + 10]);
    try std.testing.expectEqual(@as(u32, 0xff000000), pixels[2 * 20 + 2]);
}

test "the clip keeps drawing inside it" {
    var fonts: Fonts = .{};
    var painter: TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    var pixels: [20 * 20]u32 = @splat(0);
    var c: Canvas = .init(&pixels, 20, 20, .one, &painter.renderer);
    c.clip = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 20 };
    c.box(0, 0, 20, 20, 0, Colour.hex(0xffffff), 0);
    try std.testing.expectEqual(@as(u32, 0xffffffff), pixels[5 * 20 + 5]);
    try std.testing.expectEqual(@as(u32, 0), pixels[5 * 20 + 15]);
}

test "a border-only box leaves its middle alone" {
    var fonts: Fonts = .{};
    var painter: TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    var pixels: [20 * 20]u32 = @splat(0xff000000);
    var c: Canvas = .init(&pixels, 20, 20, .one, &painter.renderer);
    c.box(2, 2, 16, 16, 4, Colour.hex(0xffffff), 2);
    try std.testing.expectEqual(@as(u32, 0xff000000), pixels[10 * 20 + 10]);
    try std.testing.expectEqual(@as(u32, 0xffffffff), pixels[10 * 20 + 2]);
}
