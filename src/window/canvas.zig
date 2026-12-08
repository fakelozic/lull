//! Software drawing for the window: rounded boxes, filled paths, text and the ring. Pixels are
//! 0xffRRGGBB, as Wayland's XRGB8888 wants. Coordinates are logical pixels; the canvas scales them.
//! Everything is clipped to `clip`, in device pixels, so a frame redraws only what changed.

const std = @import("std");
const font = @import("../font.zig");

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

    pub fn rgb(c: [3]u8) Colour {
        return hex(@as(u24, c[0]) << 16 | @as(u24, c[1]) << 8 | c[2]);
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

    pub fn pixel(c: Colour) u32 {
        return 0xff000000 | @as(u32, byte(c.r)) << 16 | @as(u32, byte(c.g)) << 8 | byte(c.b);
    }
};

fn byte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

/// A rectangle in device pixels, end exclusive.
pub const Rect = struct {
    x0: i32 = 0,
    y0: i32 = 0,
    x1: i32 = 0,
    y1: i32 = 0,

    pub fn isEmpty(r: Rect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }

    pub fn join(a: Rect, b: Rect) Rect {
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }

    pub fn meet(a: Rect, b: Rect) Rect {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }
};

/// The fonts the window uses, numbered for the glyph cache.
pub const Face = enum(u8) { display, body, mono, digits };

pub const Fonts = struct {
    faces: [4]font.Font,
    kerning: [4]?font.Kerning,

    pub fn get(self: *const Fonts, face: Face) *const font.Font {
        return &self.faces[@backingInt(face)];
    }
};

/// Rasterized glyphs, kept so text drawn every frame (over the ring) costs a copy, not a raster.
const Cache = struct {
    const slots = 1024;
    const arena_size = 2 * 1024 * 1024;
    const Entry = struct {
        key: u64 = 0,
        used: bool = false,
        at: u32 = 0,
        w: u16 = 0,
        h: u16 = 0,
        left: i16 = 0,
        top: i16 = 0,
    };
    entries: [slots]Entry = @splat(.{}),
    arena: [arena_size]u8 = undefined,
    arena_len: usize = 0,
    count: usize = 0,

    fn clear(self: *Cache) void {
        @memset(&self.entries, .{});
        self.arena_len = 0;
        self.count = 0;
    }
};

var cache: Cache = .{};
/// Scratch for one glyph or shape. Large enough for the timer's big digits at 3x. Only the part a
/// glyph covers is ever touched, so the rest costs no memory.
var mask_buf: [320 * 320]f32 = undefined;
var acc_buf: [322 * 320]f32 = undefined;

pub const Canvas = struct {
    pixels: []u32,
    width: usize,
    height: usize,
    scale: f32,
    clip: Rect,

    fn px(c: *const Canvas, v: f32) f32 {
        return v * c.scale;
    }

    /// The device rectangle covering a logical box, padded by `pad` device pixels.
    pub fn cover(c: *const Canvas, x: f32, y: f32, w: f32, h: f32, pad: i32) Rect {
        return .{
            .x0 = @as(i32, @intFromFloat(@floor(x * c.scale))) - pad,
            .y0 = @as(i32, @intFromFloat(@floor(y * c.scale))) - pad,
            .x1 = @as(i32, @intFromFloat(@ceil((x + w) * c.scale))) + pad,
            .y1 = @as(i32, @intFromFloat(@ceil((y + h) * c.scale))) + pad,
        };
    }

    fn bounds(c: *const Canvas, r: Rect) Rect {
        return r.meet(c.clip).meet(.{ .x1 = @intCast(c.width), .y1 = @intCast(c.height) });
    }

    pub fn fill(c: *Canvas, colour: Colour) void {
        const r = c.bounds(c.clip);
        if (r.isEmpty()) return;
        const value = colour.pixel();
        for (@intCast(r.y0)..@intCast(r.y1)) |y| @memset(c.pixels[y * c.width ..][@intCast(r.x0)..@intCast(r.x1)], value);
    }

    fn blend(c: *Canvas, x: usize, y: usize, colour: Colour, alpha: f32) void {
        if (alpha <= 0.002) return;
        const at = y * c.width + x;
        if (alpha >= 0.998) {
            c.pixels[at] = colour.pixel();
            return;
        }
        const old = c.pixels[at];
        const keep = 1 - alpha;
        const r = colour.r * alpha + @as(f32, @floatFromInt((old >> 16) & 0xff)) / 255.0 * keep;
        const g = colour.g * alpha + @as(f32, @floatFromInt((old >> 8) & 0xff)) / 255.0 * keep;
        const b = colour.b * alpha + @as(f32, @floatFromInt(old & 0xff)) / 255.0 * keep;
        c.pixels[at] = 0xff000000 | @as(u32, byte(r)) << 16 | @as(u32, byte(g)) << 8 | byte(b);
    }

    fn blendByte(c: *Canvas, x: usize, y: usize, colour: u32, alpha: u32) void {
        if (alpha == 0) return;
        const at = y * c.width + x;
        if (alpha == 255) {
            c.pixels[at] = colour;
            return;
        }
        const old = c.pixels[at];
        const keep = 255 - alpha;
        var out: u32 = 0xff000000;
        inline for (.{ 16, 8, 0 }) |shift| {
            const mixed = (((colour >> shift) & 0xff) * alpha + ((old >> shift) & 0xff) * keep + 127) / 255;
            out |= mixed << shift;
        }
        c.pixels[at] = out;
    }

    /// A rounded box, as Slint draws one: `border` wide inside its edge if set, else filled.
    pub fn box(c: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, colour: Colour, border: f32) void {
        const r = c.bounds(c.cover(x, y, w, h, 1));
        if (r.isEmpty()) return;
        const s = c.scale;
        const half_w = w * s / 2;
        const half_h = h * s / 2;
        const cx = x * s + half_w;
        const cy = y * s + half_h;
        const rad = @min(radius * s, @min(half_w, half_h));
        for (@intCast(r.y0)..@intCast(r.y1)) |py| for (@intCast(r.x0)..@intCast(r.x1)) |pxx| {
            const fx = @abs(@as(f32, @floatFromInt(pxx)) + 0.5 - cx) - (half_w - rad);
            const fy = @abs(@as(f32, @floatFromInt(py)) + 0.5 - cy) - (half_h - rad);
            const outside = @sqrt(@max(fx, 0) * @max(fx, 0) + @max(fy, 0) * @max(fy, 0)) + @min(@max(fx, fy), 0) - rad;
            var covered = std.math.clamp(0.5 - outside, 0, 1);
            if (border > 0) covered -= std.math.clamp(0.5 - (outside + border * s), 0, 1);
            c.blend(pxx, py, colour, covered);
        };
    }

    /// A filled path of straight lines in a `vw` x `vh` view box, drawn into the logical box at `x, y`.
    pub fn path(c: *Canvas, x: f32, y: f32, w: f32, h: f32, vw: f32, vh: f32, shapes: []const []const [2]f32, colour: Colour) void {
        const r = c.bounds(c.cover(x, y, w, h, 1));
        if (r.isEmpty()) return;
        const rw: usize = @intCast(r.x1 - r.x0);
        const rh: usize = @intCast(r.y1 - r.y0);
        if ((rw + 2) * rh > acc_buf.len) return;
        const mask = mask_buf[0 .. rw * rh];
        @memset(mask, 0);
        var raster: font.Raster = .init(&acc_buf, rw, rh);
        const sx = w * c.scale / vw;
        const sy = h * c.scale / vh;
        const ox = x * c.scale - @as(f32, @floatFromInt(r.x0));
        const oy = y * c.scale - @as(f32, @floatFromInt(r.y0));
        for (shapes) |points| {
            for (points, 0..) |a, i| {
                const b = points[(i + 1) % points.len];
                raster.line(.{ ox + a[0] * sx, oy + a[1] * sy }, .{ ox + b[0] * sx, oy + b[1] * sy });
            }
        }
        raster.finish(mask);
        c.blendMask(r, mask, colour);
    }

    /// A polyline `width` logical pixels wide, with round joins, in a view box like `path`.
    pub fn stroke(c: *Canvas, x: f32, y: f32, w: f32, h: f32, vw: f32, vh: f32, points: []const [2]f32, width: f32, colour: Colour) void {
        const r = c.bounds(c.cover(x, y, w, h, @intFromFloat(@ceil(width * c.scale) + 1)));
        if (r.isEmpty()) return;
        const rw: usize = @intCast(r.x1 - r.x0);
        const rh: usize = @intCast(r.y1 - r.y0);
        const mask = mask_buf[0 .. rw * rh];
        const sx = w * c.scale / vw;
        const sy = h * c.scale / vh;
        const ox = x * c.scale - @as(f32, @floatFromInt(r.x0));
        const oy = y * c.scale - @as(f32, @floatFromInt(r.y0));
        const half = width * c.scale / 2;
        // Distance to the nearest segment, so the joins come out round and nothing overlaps twice.
        for (0..rh) |row| for (0..rw) |col| {
            const p = [2]f32{ @as(f32, @floatFromInt(col)) + 0.5, @as(f32, @floatFromInt(row)) + 0.5 };
            var nearest: f32 = std.math.inf(f32);
            for (points[0 .. points.len - 1], points[1..]) |a_in, b_in| {
                const a = [2]f32{ ox + a_in[0] * sx, oy + a_in[1] * sy };
                const b = [2]f32{ ox + b_in[0] * sx, oy + b_in[1] * sy };
                const d = .{ b[0] - a[0], b[1] - a[1] };
                const len2 = d[0] * d[0] + d[1] * d[1];
                const t = if (len2 > 0) std.math.clamp(((p[0] - a[0]) * d[0] + (p[1] - a[1]) * d[1]) / len2, 0, 1) else 0;
                const qx = a[0] + d[0] * t - p[0];
                const qy = a[1] + d[1] * t - p[1];
                nearest = @min(nearest, @sqrt(qx * qx + qy * qy));
            }
            mask[row * rw + col] = std.math.clamp(half + 0.5 - nearest, 0, 1);
        };
        c.blendMask(r, mask, colour);
    }

    fn blendMask(c: *Canvas, r: Rect, mask: []const f32, colour: Colour) void {
        const rw: usize = @intCast(r.x1 - r.x0);
        for (0..@intCast(r.y1 - r.y0)) |row| for (0..rw) |col| {
            c.blend(@as(usize, @intCast(r.x0)) + col, @as(usize, @intCast(r.y0)) + row, colour, mask[row * rw + col]);
        };
    }

    /// Copies a square image of `side` pixels into the logical box at `x, y`, `size` wide, scaling
    /// smoothly when the display scale isn't 1.
    pub fn image(c: *Canvas, x: f32, y: f32, size: f32, src: []const u32, side: usize) void {
        const dest = c.cover(x, y, size, size, 0);
        const r = c.bounds(dest);
        if (r.isEmpty()) return;
        const dw: f32 = @floatFromInt(dest.x1 - dest.x0);
        if (@as(usize, @intCast(dest.x1 - dest.x0)) == side and @as(usize, @intCast(dest.y1 - dest.y0)) == side) {
            for (@intCast(r.y0)..@intCast(r.y1)) |py| {
                const sy = py - @as(usize, @intCast(dest.y0));
                const sx0: usize = @intCast(r.x0 - dest.x0);
                const sx1: usize = @intCast(r.x1 - dest.x0);
                @memcpy(c.pixels[py * c.width ..][@intCast(r.x0)..@intCast(r.x1)], src[sy * side ..][sx0..sx1]);
            }
            return;
        }
        const ratio = @as(f32, @floatFromInt(side)) / dw;
        for (@intCast(r.y0)..@intCast(r.y1)) |py| {
            const fy = std.math.clamp((@as(f32, @floatFromInt(py - @as(usize, @intCast(dest.y0)))) + 0.5) * ratio - 0.5, 0, @as(f32, @floatFromInt(side - 1)));
            const y0: usize = @intFromFloat(fy);
            const y1 = @min(y0 + 1, side - 1);
            const wy = fy - @as(f32, @floatFromInt(y0));
            for (@intCast(r.x0)..@intCast(r.x1)) |pxx| {
                const fx = std.math.clamp((@as(f32, @floatFromInt(pxx - @as(usize, @intCast(dest.x0)))) + 0.5) * ratio - 0.5, 0, @as(f32, @floatFromInt(side - 1)));
                const x0: usize = @intFromFloat(fx);
                const x1 = @min(x0 + 1, side - 1);
                const wx = fx - @as(f32, @floatFromInt(x0));
                var out: u32 = 0xff000000;
                inline for (.{ 16, 8, 0 }) |shift| {
                    const ch = struct {
                        fn ch(p: u32) f32 {
                            return @floatFromInt((p >> shift) & 0xff);
                        }
                    }.ch;
                    const top = ch(src[y0 * side + x0]) * (1 - wx) + ch(src[y0 * side + x1]) * wx;
                    const bottom = ch(src[y1 * side + x0]) * (1 - wx) + ch(src[y1 * side + x1]) * wx;
                    out |= @as(u32, @intFromFloat(@round(top * (1 - wy) + bottom * wy))) << shift;
                }
                c.pixels[py * c.width + pxx] = out;
            }
        }
    }

    /// How wide `text` is, in logical pixels.
    pub fn measure(fonts: *const Fonts, face: Face, size: f32, spacing: f32, words: []const u8) f32 {
        const f = fonts.get(face);
        const per_unit = size / f.units_per_em;
        var width: f32 = 0;
        var previous: ?u16 = null;
        var view = std.unicode.Utf8View.init(words) catch return 0;
        var it = view.iterator();
        while (it.nextCodepoint()) |char| {
            const id = f.glyphIndex(char);
            if (previous) |before| if (fonts.kerning[@backingInt(face)]) |k| {
                width += @as(f32, @floatFromInt(k.pair(before, id))) * per_unit;
            };
            width += f.advance(id) * per_unit + spacing;
            previous = id;
        }
        return width;
    }

    /// The font's line box height, as Slint sizes a Text element.
    pub fn lineHeight(fonts: *const Fonts, face: Face, size: f32) f32 {
        const f = fonts.get(face);
        return (f.ascender - f.descender) * size / f.units_per_em;
    }

    /// Text whose line box starts at `x, top`. With `max_width`, text that doesn't fit ends in "…".
    /// Returns its width.
    pub fn text(c: *Canvas, fonts: *const Fonts, face: Face, size: f32, x: f32, top: f32, colour: Colour, words: []const u8, max_width: ?f32, spacing: f32) f32 {
        var shown = words;
        var ellipsis = false;
        if (max_width) |most| {
            if (measure(fonts, face, size, spacing, words) > most) {
                const dots = measure(fonts, face, size, spacing, "\u{2026}");
                var end = words.len;
                while (end > 0) {
                    end -= 1;
                    while (end > 0 and (words[end] & 0xc0) == 0x80) end -= 1;
                    if (measure(fonts, face, size, spacing, words[0..end]) + dots <= most) break;
                }
                shown = words[0..end];
                ellipsis = true;
            }
        }
        var width = c.run(fonts, face, size, x, top, colour, shown, spacing, null);
        if (ellipsis) width += c.run(fonts, face, size, x + width, top, colour, "\u{2026}", spacing, null);
        return width;
    }

    fn run(c: *Canvas, fonts: *const Fonts, face: Face, size: f32, x: f32, top: f32, colour: Colour, words: []const u8, spacing: f32, _: ?void) f32 {
        const f = fonts.get(face);
        const per_unit = size / f.units_per_em;
        const baseline = @round((top + f.ascender * per_unit) * c.scale);
        var pen = x * c.scale;
        var previous: ?u16 = null;
        var view = std.unicode.Utf8View.init(words) catch return 0;
        var it = view.iterator();
        const packed_colour = colour.pixel();
        while (it.nextCodepoint()) |char| {
            const id = f.glyphIndex(char);
            if (previous) |before| if (fonts.kerning[@backingInt(face)]) |k| {
                pen += @as(f32, @floatFromInt(k.pair(before, id))) * per_unit * c.scale;
            };
            c.glyph(f, face, size * c.scale, id, pen, baseline, packed_colour);
            pen += (f.advance(id) * per_unit + spacing) * c.scale;
            previous = id;
        }
        return pen / c.scale - x;
    }

    fn glyph(c: *Canvas, f: *const font.Font, face: Face, px_size: f32, id: u16, pen: f32, baseline: f32, colour: u32) void {
        const whole = @floor(pen);
        const quarter: u64 = @intFromFloat(@floor((pen - whole) * 4));
        const size_key: u64 = @intFromFloat(@round(px_size * 16));
        const key = (@as(u64, @backingInt(face)) << 56) | (size_key << 32) | (@as(u64, id) << 8) | quarter | (1 << 63);
        const entry = lookup(f, key, px_size, id, @as(f32, @floatFromInt(quarter)) / 4) orelse return;
        const left = @as(i32, @intFromFloat(whole)) + entry.left;
        const top = @as(i32, @intFromFloat(baseline)) + entry.top;
        const r = c.bounds(.{ .x0 = left, .y0 = top, .x1 = left + entry.w, .y1 = top + entry.h });
        if (r.isEmpty()) return;
        for (@intCast(r.y0)..@intCast(r.y1)) |py| {
            const row = cache.arena[entry.at + (py - @as(usize, @intCast(top))) * entry.w ..];
            for (@intCast(r.x0)..@intCast(r.x1)) |pxx| c.blendByte(pxx, py, colour, row[pxx - @as(usize, @intCast(left))]);
        }
    }
};

/// A glyph's coverage, rasterized on first use.
fn lookup(f: *const font.Font, key: u64, px_size: f32, id: u16, offset: f32) ?Cache.Entry {
    var slot: usize = @intCast((key *% 0x9E3779B97F4A7C15) >> 54);
    for (0..Cache.slots) |_| {
        const e = &cache.entries[slot];
        if (!e.used) break;
        if (e.key == key) return e.*;
        slot = (slot + 1) % Cache.slots;
    }
    // Not there: rasterize into a box sized from the font's height, then keep only the inked part.
    const per_unit = px_size / f.units_per_em;
    const above: usize = @intFromFloat(@ceil(f.ascender * per_unit * 1.3) + 2);
    const below: usize = @intFromFloat(@ceil(-f.descender * per_unit * 1.3) + 2);
    const box_w: usize = @intFromFloat(@ceil(f.advance(id) * per_unit * 1.6 + px_size * 0.5) + 4);
    const box_h = above + below;
    if (box_w * box_h > mask_buf.len or (box_w + 2) * box_h > acc_buf.len) return null;
    const mask = mask_buf[0 .. box_w * box_h];
    @memset(mask, 0);
    const lead: f32 = @floatFromInt(box_w / 4);
    font.drawGlyph(f, mask, &acc_buf, box_w, box_h, id, lead + offset, @floatFromInt(above), per_unit) catch return null;
    var x0 = box_w;
    var x1: usize = 0;
    var y0 = box_h;
    var y1: usize = 0;
    for (0..box_h) |y| for (0..box_w) |x| if (mask[y * box_w + x] > 0.002) {
        x0 = @min(x0, x);
        x1 = @max(x1, x + 1);
        y0 = @min(y0, y);
        y1 = @max(y1, y + 1);
    };
    if (x1 <= x0) {
        x0 = 0;
        x1 = 0;
        y0 = 0;
        y1 = 0;
    }
    const w = x1 - x0;
    const h = y1 - y0;
    if (cache.count >= Cache.slots * 3 / 4 or cache.arena_len + w * h > Cache.arena_size) {
        cache.clear();
        slot = @intCast((key *% 0x9E3779B97F4A7C15) >> 54);
    }
    while (cache.entries[slot].used) slot = (slot + 1) % Cache.slots;
    const entry: Cache.Entry = .{
        .key = key,
        .used = true,
        .at = @intCast(cache.arena_len),
        .w = @intCast(w),
        .h = @intCast(h),
        .left = @as(i16, @intCast(x0)) - @as(i16, @intFromFloat(lead)),
        .top = @as(i16, @intCast(y0)) - @as(i16, @intCast(above)),
    };
    for (0..h) |y| for (0..w) |x| {
        cache.arena[cache.arena_len + y * w + x] = @intFromFloat(@round(std.math.clamp(mask[(y0 + y) * box_w + x0 + x], 0, 1) * 255));
    };
    cache.arena_len += w * h;
    cache.count += 1;
    cache.entries[slot] = entry;
    return entry;
}

test "a box fills its middle and leaves its corner" {
    var pixels: [20 * 20]u32 = @splat(0);
    var c: Canvas = .{ .pixels = &pixels, .width = 20, .height = 20, .scale = 1, .clip = .{ .x1 = 20, .y1 = 20 } };
    c.fill(Colour.hex(0x000000));
    c.box(2, 2, 16, 16, 6, Colour.hex(0xffffff), 0);
    try std.testing.expectEqual(@as(u32, 0xffffffff), pixels[10 * 20 + 10]);
    try std.testing.expectEqual(@as(u32, 0xff000000), pixels[2 * 20 + 2]);
}

test "the clip keeps drawing inside it" {
    var pixels: [20 * 20]u32 = @splat(0);
    var c: Canvas = .{ .pixels = &pixels, .width = 20, .height = 20, .scale = 1, .clip = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 20 } };
    c.box(0, 0, 20, 20, 0, Colour.hex(0xffffff), 0);
    try std.testing.expectEqual(@as(u32, 0xffffffff), pixels[5 * 20 + 5]);
    try std.testing.expectEqual(@as(u32, 0), pixels[5 * 20 + 15]);
}
