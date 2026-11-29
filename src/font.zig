//! TrueType fonts: reading glyph outlines and turning them into coverage. Only what lull needs:
//! `glyf` outlines (quadratic, simple and composite), `cmap` formats 4 and 12, advances, and
//! pair kerning from GPOS. Taken from the Zig tomat, which wrote it first.
//!
//! The rasterizer is the signed-area accumulation one from font-rs, the same algorithm the Rust
//! tomat gets from `ab_glyph`, so the glass's digits come out the same.

const std = @import("std");

pub const Error = error{BadFont};

pub const Font = struct {
    data: []const u8,
    units_per_em: f32,
    long_loca: bool,
    glyph_count: u16,
    metric_count: u16,
    /// As `ab_glyph` reads them: OS/2 typo metrics when the font asks for them, else `hhea`.
    ascender: f32,
    descender: f32,
    loca: usize,
    glyf: usize,
    hmtx: usize,
    cmap: usize,
    cmap_format: u16,

    pub fn init(data: []const u8) Error!Font {
        const head = try table(data, "head");
        const maxp = try table(data, "maxp");
        const hhea = try table(data, "hhea");
        var font: Font = .{
            .data = data,
            .units_per_em = @floatFromInt(try u16At(data, head + 18)),
            .long_loca = try i16At(data, head + 50) != 0,
            .glyph_count = try u16At(data, maxp + 4),
            .metric_count = try u16At(data, hhea + 34),
            .ascender = @floatFromInt(try i16At(data, hhea + 4)),
            .descender = @floatFromInt(try i16At(data, hhea + 6)),
            .loca = try table(data, "loca"),
            .glyf = try table(data, "glyf"),
            .hmtx = try table(data, "hmtx"),
            .cmap = 0,
            .cmap_format = 0,
        };
        if (table(data, "OS/2")) |os2| {
            const selection = try u16At(data, os2 + 62);
            if (selection & (1 << 7) != 0) {
                font.ascender = @floatFromInt(try i16At(data, os2 + 68));
                font.descender = @floatFromInt(try i16At(data, os2 + 70));
            }
        } else |_| {}
        try font.findCmap(try table(data, "cmap"));
        return font;
    }

    fn findCmap(font: *Font, cmap: usize) Error!void {
        const count = try u16At(font.data, cmap + 2);
        var best: u16 = 0;
        for (0..count) |i| {
            const record = cmap + 4 + i * 8;
            const platform = try u16At(font.data, record);
            const encoding = try u16At(font.data, record + 2);
            const offset = cmap + try u32At(font.data, record + 4);
            const format = try u16At(font.data, offset);
            const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
            if (!unicode or (format != 4 and format != 12)) continue;
            if (format >= best) {
                best = format;
                font.cmap = offset;
                font.cmap_format = format;
            }
        }
        if (best == 0) return error.BadFont;
    }

    /// The glyph for a character, or 0 (the missing glyph).
    pub fn glyphIndex(font: *const Font, char: u21) u16 {
        return font.lookup(char) catch 0;
    }

    fn lookup(font: *const Font, char: u21) Error!u16 {
        const d = font.data;
        const at = font.cmap;
        if (font.cmap_format == 12) {
            const groups = try u32At(d, at + 12);
            for (0..groups) |i| {
                const g = at + 16 + i * 12;
                const first = try u32At(d, g);
                const last = try u32At(d, g + 4);
                if (char >= first and char <= last) return @truncate(try u32At(d, g + 8) + (char - first));
            }
            return 0;
        }
        if (char > 0xffff) return 0;
        const segments = (try u16At(d, at + 6)) / 2;
        const ends = at + 14;
        const starts = ends + segments * 2 + 2;
        const deltas = starts + segments * 2;
        const ranges = deltas + segments * 2;
        for (0..segments) |i| {
            const end = try u16At(d, ends + i * 2);
            if (char > end) continue;
            const start = try u16At(d, starts + i * 2);
            if (char < start) return 0;
            const delta = try u16At(d, deltas + i * 2);
            const range = try u16At(d, ranges + i * 2);
            if (range == 0) return @truncate(@as(u32, char) +% delta);
            const glyph_at = ranges + i * 2 + range + (char - start) * 2;
            const glyph = try u16At(d, glyph_at);
            return if (glyph == 0) 0 else @truncate(@as(u32, glyph) +% delta);
        }
        return 0;
    }

    /// How far the pen moves after a glyph, in font units.
    pub fn advance(font: *const Font, glyph: u16) f32 {
        const index = @min(glyph, font.metric_count -| 1);
        return @floatFromInt(u16At(font.data, font.hmtx + @as(usize, index) * 4) catch 0);
    }

    fn glyphRange(font: *const Font, glyph: u16) Error![]const u8 {
        if (glyph >= font.glyph_count) return error.BadFont;
        const start, const end = if (font.long_loca) .{
            try u32At(font.data, font.loca + @as(usize, glyph) * 4),
            try u32At(font.data, font.loca + @as(usize, glyph) * 4 + 4),
        } else .{
            @as(u32, try u16At(font.data, font.loca + @as(usize, glyph) * 2)) * 2,
            @as(u32, try u16At(font.data, font.loca + @as(usize, glyph) * 2 + 2)) * 2,
        };
        if (end < start or font.glyf + end > font.data.len) return error.BadFont;
        return font.data[font.glyf + start .. font.glyf + end];
    }

    /// Feeds a glyph's outline to `sink` (`moveTo`, `lineTo`, `quadTo`, `close`), in font units,
    /// moved by `dx, dy`, scaled by the 2x2 matrix `m` (for composite parts).
    pub fn outline(font: *const Font, glyph: u16, sink: anytype, transform: Transform, depth: u8) Error!void {
        if (depth > 8) return error.BadFont;
        const g = try font.glyphRange(glyph);
        if (g.len == 0) return; // a space
        const contours = try i16At(g, 0);
        if (contours >= 0) return simple(g, @intCast(contours), sink, transform);
        // A composite: other glyphs, each moved (and maybe scaled).
        var at: usize = 10;
        while (true) {
            const flags = try u16At(g, at);
            const part = try u16At(g, at + 2);
            at += 4;
            var dx: f32 = 0;
            var dy: f32 = 0;
            if (flags & 1 != 0) {
                dx = @floatFromInt(try i16At(g, at));
                dy = @floatFromInt(try i16At(g, at + 2));
                at += 4;
            } else {
                dx = @floatFromInt(@as(i8, @bitCast(try byteAt(g, at))));
                dy = @floatFromInt(@as(i8, @bitCast(try byteAt(g, at + 1))));
                at += 2;
            }
            // Matched points instead of offsets: rare, and not in the fonts tomat uses.
            if (flags & 2 == 0) {
                dx = 0;
                dy = 0;
            }
            var m: [4]f32 = .{ 1, 0, 0, 1 };
            if (flags & 8 != 0) {
                m[0] = try f2dot14(g, at);
                m[3] = m[0];
                at += 2;
            } else if (flags & 0x40 != 0) {
                m[0] = try f2dot14(g, at);
                m[3] = try f2dot14(g, at + 2);
                at += 4;
            } else if (flags & 0x80 != 0) {
                m = .{ try f2dot14(g, at), try f2dot14(g, at + 2), try f2dot14(g, at + 4), try f2dot14(g, at + 6) };
                at += 8;
            }
            const inner: Transform = .{ .m = m, .dx = dx, .dy = dy };
            try font.outline(part, sink, transform.after(inner), depth + 1);
            if (flags & 0x20 == 0) return;
        }
    }
};

/// Maps a point in a part's units into its parent's: `m` first, then the offset.
pub const Transform = struct {
    m: [4]f32 = .{ 1, 0, 0, 1 },
    dx: f32 = 0,
    dy: f32 = 0,

    pub const identity: Transform = .{};

    fn apply(t: Transform, x: f32, y: f32) [2]f32 {
        return .{ t.m[0] * x + t.m[2] * y + t.dx, t.m[1] * x + t.m[3] * y + t.dy };
    }

    /// `outer` applied after `inner`.
    fn after(outer: Transform, inner: Transform) Transform {
        const o = outer.m;
        const i = inner.m;
        const d = outer.apply(inner.dx, inner.dy);
        return .{
            .m = .{ o[0] * i[0] + o[2] * i[1], o[1] * i[0] + o[3] * i[1], o[0] * i[2] + o[2] * i[3], o[1] * i[2] + o[3] * i[3] },
            .dx = d[0],
            .dy = d[1],
        };
    }
};

fn simple(g: []const u8, contours: usize, sink: anytype, t: Transform) Error!void {
    if (contours == 0) return;
    const points = (try u16At(g, 10 + (contours - 1) * 2)) + @as(usize, 1);
    const instructions = try u16At(g, 10 + contours * 2);
    var at: usize = 10 + contours * 2 + 2 + instructions;
    // Flags, then x deltas, then y deltas. Fixed buffers: no real glyph has 1024 points.
    if (points > 1024) return error.BadFont;
    var flags: [1024]u8 = undefined;
    var i: usize = 0;
    while (i < points) {
        const flag = try byteAt(g, at);
        at += 1;
        var repeat: usize = 1;
        if (flag & 8 != 0) {
            repeat += try byteAt(g, at);
            at += 1;
        }
        while (repeat > 0 and i < points) : (repeat -= 1) {
            flags[i] = flag;
            i += 1;
        }
    }
    var xs: [1024]f32 = undefined;
    var ys: [1024]f32 = undefined;
    inline for (.{ .{ &xs, 2, 16 }, .{ &ys, 4, 32 } }) |axis| {
        var value: i32 = 0;
        for (0..points) |p| {
            const flag = flags[p];
            if (flag & axis[1] != 0) {
                const delta: i32 = try byteAt(g, at);
                at += 1;
                value += if (flag & axis[2] != 0) delta else -delta;
            } else if (flag & axis[2] == 0) {
                value += try i16At(g, at);
                at += 2;
            }
            axis[0][p] = @floatFromInt(value);
        }
    }
    var start: usize = 0;
    for (0..contours) |c| {
        const end = (try u16At(g, 10 + c * 2)) + @as(usize, 1);
        if (end <= start or end > points) return error.BadFont;
        try contour(flags[start..end], xs[start..end], ys[start..end], sink, t);
        start = end;
    }
}

/// One closed contour, with TrueType's implied on-curve points between two off-curve ones.
fn contour(flags: []const u8, xs: []const f32, ys: []const f32, sink: anytype, t: Transform) Error!void {
    const n = flags.len;
    const on = struct {
        fn on(f: u8) bool {
            return f & 1 != 0;
        }
    }.on;
    // Start at an on-curve point, or between the first two off-curve ones.
    var first: [2]f32 = undefined;
    var begin: usize = 0;
    if (on(flags[0])) {
        first = .{ xs[0], ys[0] };
        begin = 1;
    } else if (on(flags[n - 1])) {
        first = .{ xs[n - 1], ys[n - 1] };
        begin = 0;
    } else {
        first = .{ (xs[0] + xs[n - 1]) / 2, (ys[0] + ys[n - 1]) / 2 };
        begin = 0;
    }
    const start = t.apply(first[0], first[1]);
    sink.moveTo(start[0], start[1]);
    var control: ?[2]f32 = null;
    var k: usize = 0;
    const total = if (on(flags[0])) n - 1 else if (on(flags[n - 1])) n - 1 else n;
    while (k < total) : (k += 1) {
        const idx = (begin + k) % n;
        const here = [2]f32{ xs[idx], ys[idx] };
        if (on(flags[idx])) {
            const p = t.apply(here[0], here[1]);
            if (control) |c| {
                const q = t.apply(c[0], c[1]);
                sink.quadTo(q[0], q[1], p[0], p[1]);
            } else sink.lineTo(p[0], p[1]);
            control = null;
        } else {
            if (control) |c| {
                const mid = [2]f32{ (c[0] + here[0]) / 2, (c[1] + here[1]) / 2 };
                const q = t.apply(c[0], c[1]);
                const m = t.apply(mid[0], mid[1]);
                sink.quadTo(q[0], q[1], m[0], m[1]);
            }
            control = here;
        }
    }
    if (control) |c| {
        const q = t.apply(c[0], c[1]);
        sink.quadTo(q[0], q[1], start[0], start[1]);
    } else sink.lineTo(start[0], start[1]);
    sink.close();
}

fn table(data: []const u8, tag: *const [4]u8) Error!usize {
    const count = try u16At(data, 4);
    for (0..count) |i| {
        const record = 12 + i * 16;
        if (record + 16 > data.len) return error.BadFont;
        if (std.mem.eql(u8, data[record..][0..4], tag)) {
            const offset = try u32At(data, record + 8);
            if (offset >= data.len) return error.BadFont;
            return offset;
        }
    }
    return error.BadFont;
}

fn byteAt(d: []const u8, at: usize) Error!u8 {
    if (at >= d.len) return error.BadFont;
    return d[at];
}

fn u16At(d: []const u8, at: usize) Error!u16 {
    if (at + 2 > d.len) return error.BadFont;
    return std.mem.readInt(u16, d[at..][0..2], .big);
}

fn i16At(d: []const u8, at: usize) Error!i16 {
    return @bitCast(try u16At(d, at));
}

fn u32At(d: []const u8, at: usize) Error!u32 {
    if (at + 4 > d.len) return error.BadFont;
    return std.mem.readInt(u32, d[at..][0..4], .big);
}

fn f2dot14(d: []const u8, at: usize) Error!f32 {
    return @as(f32, @floatFromInt(try i16At(d, at))) / 16384.0;
}

/// Coverage accumulation over a caller's buffer. `acc` must hold `(width + 2) * height` floats.
pub const Raster = struct {
    acc: []f32,
    width: usize,
    height: usize,
    /// Font units to pixels: `x * scale + origin_x`, `origin_y - y * scale` (fonts point up).
    scale: f32 = 1,
    origin_x: f32 = 0,
    origin_y: f32 = 0,
    pen: [2]f32 = .{ 0, 0 },
    start: [2]f32 = .{ 0, 0 },

    pub fn init(acc: []f32, width: usize, height: usize) Raster {
        std.debug.assert(acc.len >= (width + 2) * height);
        @memset(acc[0 .. (width + 2) * height], 0);
        return .{ .acc = acc, .width = width, .height = height };
    }

    fn map(r: *const Raster, x: f32, y: f32) [2]f32 {
        return .{ r.origin_x + x * r.scale, r.origin_y - y * r.scale };
    }

    pub fn moveTo(r: *Raster, x: f32, y: f32) void {
        r.pen = r.map(x, y);
        r.start = r.pen;
    }

    pub fn lineTo(r: *Raster, x: f32, y: f32) void {
        const to = r.map(x, y);
        r.line(r.pen, to);
        r.pen = to;
    }

    pub fn quadTo(r: *Raster, cx: f32, cy: f32, x: f32, y: f32) void {
        const c = r.map(cx, cy);
        const to = r.map(x, y);
        r.quad(r.pen, c, to);
        r.pen = to;
    }

    pub fn close(r: *Raster) void {
        if (r.pen[0] != r.start[0] or r.pen[1] != r.start[1]) r.line(r.pen, r.start);
        r.pen = r.start;
    }

    /// In pixels, already mapped.
    pub fn quad(r: *Raster, p0: [2]f32, p1: [2]f32, p2: [2]f32) void {
        const devx = p0[0] - 2 * p1[0] + p2[0];
        const devy = p0[1] - 2 * p1[1] + p2[1];
        const devsq = devx * devx + devy * devy;
        if (devsq < 0.333) return r.line(p0, p2);
        const tolerance = 3.0;
        const n: usize = 1 + @as(usize, @intFromFloat(@floor(@sqrt(@sqrt(tolerance * devsq)))));
        const step = 1 / @as(f32, @floatFromInt(n));
        var p = p0;
        var t: f32 = 0;
        for (0..n - 1) |_| {
            t += step;
            const a = lerp(t, p0, p1);
            const b = lerp(t, p1, p2);
            const next = lerp(t, a, b);
            r.line(p, next);
            p = next;
        }
        r.line(p, p2);
    }

    fn lerp(t: f32, a: [2]f32, b: [2]f32) [2]f32 {
        return .{ a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1]) };
    }

    fn add(r: *Raster, row: usize, x: i64, value: f32) void {
        if (x < 0 or x >= @as(i64, @intCast(r.width + 2))) return;
        r.acc[row * (r.width + 2) + @as(usize, @intCast(x))] += value;
    }

    /// In pixels, already mapped.
    pub fn line(r: *Raster, a: [2]f32, b: [2]f32) void {
        if (@abs(a[1] - b[1]) <= std.math.floatEps(f32)) return;
        const dir: f32, const p0, const p1 = if (a[1] < b[1]) .{ 1, a, b } else .{ -1, b, a };
        const dxdy = (p1[0] - p0[0]) / (p1[1] - p0[1]);
        var x = p0[0];
        if (p0[1] < 0) x -= p0[1] * dxdy;
        const y0: usize = if (p0[1] < 0) 0 else @intFromFloat(p0[1]);
        const y_end: usize = @min(r.height, @as(usize, @intFromFloat(@max(0, @ceil(p1[1])))));
        var y = y0;
        while (y < y_end) : (y += 1) {
            const yf: f32 = @floatFromInt(y);
            const dy = @min(yf + 1, p1[1]) - @max(yf, p0[1]);
            const xnext = x + dxdy * dy;
            const d = dy * dir;
            const x0, const x1 = if (x < xnext) .{ x, xnext } else .{ xnext, x };
            const x0floor = @floor(x0);
            const x0i: i64 = @intFromFloat(x0floor);
            const x1ceil = @ceil(x1);
            const x1i: i64 = @intFromFloat(x1ceil);
            if (x1i <= x0i + 1) {
                const xmf = 0.5 * (x + xnext) - x0floor;
                r.add(y, x0i, d - d * xmf);
                r.add(y, x0i + 1, d * xmf);
            } else {
                const s = 1 / (x1 - x0);
                const x0f = x0 - x0floor;
                const a0 = 0.5 * s * (1 - x0f) * (1 - x0f);
                const x1f = x1 - x1ceil + 1;
                const am = 0.5 * s * x1f * x1f;
                r.add(y, x0i, d * a0);
                if (x1i == x0i + 2) {
                    r.add(y, x0i + 1, d * (1 - a0 - am));
                } else {
                    const a1 = s * (1.5 - x0f);
                    r.add(y, x0i + 1, d * (a1 - a0));
                    var xi = x0i + 2;
                    while (xi < x1i - 1) : (xi += 1) r.add(y, xi, d * s);
                    const a2 = a1 + @as(f32, @floatFromInt(x1i - x0i - 3)) * s;
                    r.add(y, x1i - 1, d * (1 - a2 - am));
                }
                r.add(y, x1i, d * am);
            }
            x = xnext;
        }
    }

    /// The coverage of each pixel, 0 to 1, raised into `mask` (width * height) where higher.
    pub fn finish(r: *const Raster, mask: []f32) void {
        for (0..r.height) |y| {
            var sum: f32 = 0;
            const row = r.acc[y * (r.width + 2) ..][0 .. r.width + 2];
            for (0..r.width) |x| {
                sum += row[x];
                const covered = @min(@abs(sum), 1);
                const out = &mask[y * r.width + x];
                out.* = @max(out.*, covered);
            }
        }
    }
};

/// Draws `text` with `font` into a coverage `mask`, its baseline's left end at `x, y` (pixels).
/// `px_per_unit` scales font units to pixels. `advance_px`, when set, spaces every character
/// that far apart (monospaced), else each moves by its own advance. Returns the pen's end.
pub fn drawText(font: *const Font, mask: []f32, acc: []f32, width: usize, height: usize, text: []const u8, x: f32, y: f32, px_per_unit: f32, advance_px: ?f32) Error!f32 {
    var pen = x;
    var view = std.unicode.Utf8View.init(text) catch return error.BadFont;
    var it = view.iterator();
    while (it.nextCodepoint()) |char| {
        const glyph = font.glyphIndex(char);
        var r: Raster = .init(acc, width, height);
        r.scale = px_per_unit;
        r.origin_x = pen;
        r.origin_y = y;
        try font.outline(glyph, &r, .identity, 0);
        r.finish(mask);
        pen += advance_px orelse font.advance(glyph) * px_per_unit;
    }
    return pen;
}

/// Draws one glyph into a coverage `mask`, its origin at `x, y` (pixels).
pub fn drawGlyph(font: *const Font, mask: []f32, acc: []f32, width: usize, height: usize, glyph: u16, x: f32, y: f32, px_per_unit: f32) Error!void {
    var r: Raster = .init(acc, width, height);
    r.scale = px_per_unit;
    r.origin_x = x;
    r.origin_y = y;
    try font.outline(glyph, &r, .identity, 0);
    r.finish(mask);
}

/// Pair kerning from the GPOS table's `kern` feature (pair adjustment, formats 1 and 2): the
/// x advance to add between two glyphs, in font units. Fonts without it simply don't kern.
pub const Kerning = struct {
    data: []const u8,
    subtables: [32]usize = undefined,
    count: usize = 0,

    pub fn init(data: []const u8) ?Kerning {
        return initGpos(data) catch null;
    }

    fn initGpos(data: []const u8) Error!?Kerning {
        const gpos = table(data, "GPOS") catch return null;
        var k: Kerning = .{ .data = data };
        const features = gpos + try u16At(data, gpos + 6);
        const lookups = gpos + try u16At(data, gpos + 8);
        const lookup_count = try u16At(data, lookups);
        var seen: [64]u16 = undefined;
        var seen_len: usize = 0;
        for (0..try u16At(data, features)) |f| {
            const record = features + 2 + f * 6;
            if (!std.mem.eql(u8, data[record..@min(record + 4, data.len)], "kern")) continue;
            const feature = features + try u16At(data, record + 4);
            for (0..try u16At(data, feature + 2)) |i| {
                const index = try u16At(data, feature + 4 + i * 2);
                if (index >= lookup_count or std.mem.findScalar(u16, seen[0..seen_len], index) != null or seen_len == seen.len) continue;
                seen[seen_len] = index;
                seen_len += 1;
                const lookup = lookups + try u16At(data, lookups + 2 + @as(usize, index) * 2);
                const kind = try u16At(data, lookup);
                for (0..try u16At(data, lookup + 4)) |s| {
                    var sub = lookup + try u16At(data, lookup + 6 + s * 2);
                    var sub_kind = kind;
                    if (kind == 9) {
                        sub_kind = try u16At(data, sub + 2);
                        sub = sub + try u32At(data, sub + 4);
                    }
                    if (sub_kind != 2 or k.count == k.subtables.len) continue;
                    k.subtables[k.count] = sub;
                    k.count += 1;
                }
            }
        }
        return if (k.count == 0) null else k;
    }

    /// The adjustment between `left` and `right`, in font units.
    pub fn pair(k: *const Kerning, left: u16, right: u16) i16 {
        for (k.subtables[0..k.count]) |sub| {
            if (k.inSubtable(sub, left, right) catch null) |value| return value;
        }
        return 0;
    }

    fn inSubtable(k: *const Kerning, sub: usize, left: u16, right: u16) Error!?i16 {
        const d = k.data;
        const format = try u16At(d, sub);
        const covered = try coverage(d, sub + try u16At(d, sub + 2), left) orelse return null;
        const first = try u16At(d, sub + 4);
        const second = try u16At(d, sub + 6);
        const first_size = @popCount(first) * @as(usize, 2);
        const record_size = first_size + @popCount(second) * @as(usize, 2);
        // XAdvance is bit 2: its place in the record is after any placements that come first.
        if (first & 4 == 0) return 0;
        const advance_at = @popCount(first & 3) * @as(usize, 2);
        if (format == 1) {
            if (covered >= try u16At(d, sub + 8)) return null;
            const set = sub + try u16At(d, sub + 10 + covered * 2);
            for (0..try u16At(d, set)) |i| {
                const record = set + 2 + i * (2 + record_size);
                if (try u16At(d, record) == right) return try i16At(d, record + 2 + advance_at);
            }
            return null;
        }
        if (format == 2) {
            const class1 = try classOf(d, sub + try u16At(d, sub + 8), left);
            const class2 = try classOf(d, sub + try u16At(d, sub + 10), right);
            const count1 = try u16At(d, sub + 12);
            const count2 = try u16At(d, sub + 14);
            if (class1 >= count1 or class2 >= count2) return null;
            const record = sub + 16 + (@as(usize, class1) * count2 + class2) * record_size;
            return try i16At(d, record + advance_at);
        }
        return null;
    }

    fn coverage(d: []const u8, at: usize, glyph: u16) Error!?usize {
        const format = try u16At(d, at);
        if (format == 1) {
            const count = try u16At(d, at + 2);
            var lo: usize = 0;
            var hi: usize = count;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const g = try u16At(d, at + 4 + mid * 2);
                if (g == glyph) return mid;
                if (g < glyph) lo = mid + 1 else hi = mid;
            }
            return null;
        }
        if (format == 2) {
            for (0..try u16At(d, at + 2)) |i| {
                const range = at + 4 + i * 6;
                const start = try u16At(d, range);
                const end = try u16At(d, range + 2);
                if (glyph >= start and glyph <= end) return @as(usize, try u16At(d, range + 4)) + (glyph - start);
            }
        }
        return null;
    }

    fn classOf(d: []const u8, at: usize, glyph: u16) Error!u16 {
        const format = try u16At(d, at);
        if (format == 1) {
            const start = try u16At(d, at + 2);
            const count = try u16At(d, at + 4);
            if (glyph < start or glyph - start >= count) return 0;
            return try u16At(d, at + 6 + @as(usize, glyph - start) * 2);
        }
        if (format == 2) {
            for (0..try u16At(d, at + 2)) |i| {
                const range = at + 4 + i * 6;
                if (glyph >= try u16At(d, range) and glyph <= try u16At(d, range + 2)) return try u16At(d, range + 4);
            }
        }
        return 0;
    }
};

/// How wide `text` is, in pixels, from the glyphs' advances.
pub fn textWidth(font: *const Font, text: []const u8, px_per_unit: f32) f32 {
    var width: f32 = 0;
    var view = std.unicode.Utf8View.init(text) catch return 0;
    var it = view.iterator();
    while (it.nextCodepoint()) |char| width += font.advance(font.glyphIndex(char)) * px_per_unit;
    return width;
}

test "the bundled fonts read, draw and kern" {
    const barlow = try Font.init(@embedFile("barlow.ttf"));
    const a = barlow.glyphIndex('A');
    const v = barlow.glyphIndex('V');
    try std.testing.expect(a != 0 and v != 0);
    const kerning = Kerning.init(barlow.data) orelse return error.NoKerning;
    // "AV" is the classic kerned pair: it moves closer.
    try std.testing.expect(kerning.pair(a, v) < 0);
    var mask: [40 * 40]f32 = @splat(0);
    var acc: [42 * 40]f32 = undefined;
    try drawGlyph(&barlow, &mask, &acc, 40, 40, a, 2, 30, 24.0 / barlow.units_per_em);
    var ink: f32 = 0;
    for (mask) |m| ink += m;
    try std.testing.expect(ink > 30 and ink < 400);
}

test "a filled square covers exactly its area" {
    var mask: [10 * 10]f32 = @splat(0);
    var acc: [12 * 10]f32 = undefined;
    var r: Raster = .init(&acc, 10, 10);
    r.line(.{ 2.5, 2 }, .{ 2.5, 6 });
    r.line(.{ 2.5, 6 }, .{ 6.5, 6 });
    r.line(.{ 6.5, 6 }, .{ 6.5, 2 });
    r.line(.{ 6.5, 2 }, .{ 2.5, 2 });
    r.finish(&mask);
    var total: f32 = 0;
    for (mask) |m| total += m;
    try std.testing.expectApproxEqAbs(@as(f32, 16), total, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mask[3 * 10 + 2], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), mask[3 * 10 + 3], 0.001);
}
