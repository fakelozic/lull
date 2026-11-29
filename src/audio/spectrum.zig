//! What the ring listens to: 24 log bands, 30 times a second, each measured against its usual level.
//! A port of the analysis in the prototype (its build script used numpy), held by parity tests.
//! Pure, and it never allocates.
//!
//! The one change from the prototype: "usual" there was the median of the whole 20 s clip. Live,
//! it is the median of the last 20 s, sampled twice a second.

const std = @import("std");
const rate = @import("../timecode.zig").rate;
const ripples = @import("../visual/ripples.zig");

const bands = ripples.bands;
const Levels = ripples.Levels;
const tau = std.math.tau;

/// Samples in one transform (43 ms).
const window = 2048;
/// The input is real, so a complex transform of half the size does the same job for half the CPU.
const half_size = window / 2;
/// Frames between two results (30 a second).
pub const hop: usize = rate / 30;
/// "Usual" looks back 40 samples, 15 results apart: 20 s.
const history_len = 40;
const history_every = 15;
const bass_bands = 7;
const stage_count = std.math.log2_int(usize, half_size);

/// Turns a stream of stereo frames into `Levels`.
pub const Spectrum = struct {
    recent: [window]f32 = @splat(0),
    at: usize = 0,
    since: usize = 0,
    hann: [window]f32,
    windowed: [window]f32 = @splat(0),
    twiddles: [half_size][2]f32,
    /// The transform's own factors, stage after stage, so each stage reads a plain run of memory.
    stage_cos: [half_size - 1]f32,
    stage_sin: [half_size - 1]f32,
    edges: [bands + 1]usize,
    real: [half_size]f32 = @splat(0),
    imaginary: [half_size]f32 = @splat(0),
    history: [bands][history_len]f32 = @splat(@splat(0)),
    kept: usize = 0,
    results: usize = 0,
    usual: [bands]f32 = @splat(0),
    smooth: Levels = .{},

    /// Starts with no idea of what is usual.
    pub fn init(self: *Spectrum) void {
        self.* = .{ .hann = undefined, .twiddles = undefined, .stage_cos = undefined, .stage_sin = undefined, .edges = undefined };
        const last: f64 = window - 1;
        for (&self.hann, 0..) |*h, n| h.* = @floatCast(0.5 - 0.5 * @cos(tau * @as(f64, @floatFromInt(n)) / last));
        for (&self.twiddles, 0..) |*t, n| {
            const angle = -tau * @as(f64, @floatFromInt(n)) / window;
            t.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
        }
        var i: usize = 0;
        for (0..stage_count) |stage| {
            const half = @as(usize, 1) << @intCast(stage);
            for (0..half) |k| {
                const angle = -std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(half));
                self.stage_cos[i] = @floatCast(@cos(angle));
                self.stage_sin[i] = @floatCast(@sin(angle));
                i += 1;
            }
        }
        for (&self.edges, 0..) |*e, n| {
            e.* = if (n == bands) 700 else @intFromFloat(2.0 * std.math.pow(f64, 350, @as(f64, @floatFromInt(n)) / bands));
        }
    }

    /// Takes interleaved stereo. Calls `ready.levels(frame, levels)` for each result, where `frame`
    /// is how far into this buffer the result ends, so the caller can time it to when it is heard.
    pub fn push(self: *Spectrum, stereo: []const f32, ready: anytype) void {
        var index: usize = 0;
        while (index * 2 + 1 < stereo.len) : (index += 1) {
            self.recent[self.at] = (stereo[index * 2] + stereo[index * 2 + 1]) / 2.0;
            self.at = (self.at + 1) % window;
            self.since += 1;
            if (self.since == hop) {
                self.since = 0;
                const decibels = self.toDecibels();
                self.learn(&decibels);
                ready.levels(index + 1, self.react(&decibels));
            }
        }
    }

    fn toDecibels(self: *Spectrum) [bands]f32 {
        // The ring buffer's oldest sample is at `at`. Copy it out in order, windowed.
        const oldest = window - self.at;
        for (self.windowed[0..oldest], self.recent[self.at..], self.hann[0..oldest]) |*out, sample, h| out.* = sample * h;
        for (self.windowed[oldest..], self.recent[0..self.at], self.hann[oldest..]) |*out, sample, h| out.* = sample * h;
        // Even samples go in the real part, odd ones in the imaginary part.
        for (&self.real, &self.imaginary, 0..) |*re, *im, i| {
            re.* = self.windowed[i * 2];
            im.* = self.windowed[i * 2 + 1];
        }
        self.transform();
        var out: [bands]f32 = undefined;
        for (&out, 0..) |*value, band| {
            const from = self.edges[band];
            const to = @max(self.edges[band + 1], from + 1);
            var sum: f32 = 0;
            for (from..to) |bin| sum += self.magnitude(bin);
            value.* = 20.0 * std.math.log10(sum / @as(f32, @floatFromInt(to - from)) + 1e-6);
        }
        return out;
    }

    /// Bin `bin` (1 to half_size - 1) of the full transform, untangled from the half-size one.
    fn magnitude(self: *const Spectrum, bin: usize) f32 {
        const a = self.real[bin];
        const b = self.imaginary[bin];
        const c = self.real[half_size - bin];
        const d = -self.imaginary[half_size - bin];
        const even_real = (a + c) / 2.0;
        const even_imaginary = (b + d) / 2.0;
        const odd_real = (b - d) / 2.0;
        const odd_imaginary = (c - a) / 2.0;
        const cos = self.twiddles[bin][0];
        const sin = self.twiddles[bin][1];
        const re = even_real + odd_real * cos - odd_imaginary * sin;
        const im = even_imaginary + odd_real * sin + odd_imaginary * cos;
        return @sqrt(re * re + im * im);
    }

    /// In-place radix-2 FFT.
    fn transform(self: *Spectrum) void {
        const shift: u6 = @intCast(@as(usize, @bitSizeOf(usize)) - @as(usize, stage_count));
        for (0..half_size) |index| {
            const other = @bitReverse(index) >> shift;
            if (other > index) {
                std.mem.swap(f32, &self.real[index], &self.real[other]);
                std.mem.swap(f32, &self.imaginary[index], &self.imaginary[other]);
            }
        }
        // The first stage's only factor is 1, and it is half of all the blocks.
        for ([_]*[half_size]f32{ &self.real, &self.imaginary }) |pairs| {
            var i: usize = 0;
            while (i < half_size) : (i += 2) {
                const a = pairs[i];
                const b = pairs[i + 1];
                pairs[i] = a + b;
                pairs[i + 1] = a - b;
            }
        }
        // The second's are 1 and -i.
        var q: usize = 0;
        while (q < half_size) : (q += 4) {
            const r = self.real[q..][0..4];
            const m = self.imaginary[q..][0..4];
            const a = r[0];
            const b = r[1];
            const c = r[2];
            const d = r[3];
            const e = m[0];
            const f = m[1];
            const g = m[2];
            const h = m[3];
            r.* = .{ a + c, b + h, a - c, b - h };
            m.* = .{ e + g, f - d, e - g, f + d };
        }
        var half: usize = 4;
        while (half < half_size) : (half *= 2) {
            const cos = self.stage_cos[half - 1 ..][0..half];
            const sin = self.stage_sin[half - 1 ..][0..half];
            var block: usize = 0;
            while (block < half_size) : (block += half * 2) {
                const top_real = self.real[block..][0..half];
                const bottom_real = self.real[block + half ..][0..half];
                const top_imaginary = self.imaginary[block..][0..half];
                const bottom_imaginary = self.imaginary[block + half ..][0..half];
                for (top_real, bottom_real, top_imaginary, bottom_imaginary, cos, sin) |*tr, *br, *ti, *bi, co, si| {
                    const re = br.* * co - bi.* * si;
                    const im = br.* * si + bi.* * co;
                    br.* = tr.* - re;
                    bi.* = ti.* - im;
                    tr.* += re;
                    ti.* += im;
                }
            }
        }
    }

    fn learn(self: *Spectrum, decibels: *const [bands]f32) void {
        // The first second is remembered at every result, so "usual" is sensible almost at once.
        const due = self.results < history_every or self.results % history_every == 0;
        self.results += 1;
        if (!due) return;
        const slot = self.kept % history_len;
        self.kept += 1;
        const count = @min(self.kept, history_len);
        for (decibels, 0..) |value, band| {
            self.history[band][slot] = value;
            var sorted = self.history[band];
            std.sort.pdq(f32, sorted[0..count], {}, std.sort.asc(f32));
            self.usual[band] = (sorted[(count - 1) / 2] + sorted[count / 2]) / 2.0;
        }
    }

    fn react(self: *Spectrum, decibels: *const [bands]f32) Levels {
        var targets: [bands]f32 = undefined;
        for (&targets, decibels, self.usual) |*t, db, usual| t.* = std.math.clamp((db - usual + 3.0) / 15.0, 0, 1.3);
        for (&self.smooth.bands, targets) |*value, target| {
            value.* += (target - value.*) * @as(f32, if (target > value.*) 0.30 else 0.07);
        }
        var low: f32 = 0;
        for (targets[0..bass_bands]) |t| low += t;
        low /= bass_bands;
        const bass = &self.smooth.bass;
        bass.* += (low - bass.*) * @as(f32, if (low > bass.*) 0.16 else 0.04);
        return self.smooth;
    }
};

const testing = std.testing;

fn fresh() *Spectrum {
    const S = struct {
        var spectrum: Spectrum = undefined;
    };
    S.spectrum.init();
    return &S.spectrum;
}

test "band edges match the prototype" {
    const want = [_]usize{ 2, 2, 3, 4, 5, 6, 8, 11, 14, 17, 22, 29, 37, 47, 60, 77, 99, 126, 161, 206, 263, 336, 429, 548, 700 };
    try testing.expectEqualSlices(usize, &want, &fresh().edges);
}

test "band levels match numpy" {
    const s = fresh();
    for (0..window) |i| {
        const n: i64 = @intCast(i);
        const hash = @as(f64, @floatFromInt(@mod(n * n * 7919 + n * 31, 1009))) / 1009.0;
        s.recent[i] = @floatCast((hash - 0.5) * 0.3 + @sin(@as(f64, @floatFromInt(n)) * 0.05) * 0.1);
    }
    const want = [_]f32{ 7.7220, 7.7220, 9.2189, 14.7119, 9.7262, -1.0460, 1.9880, 10.0185, 26.5849, 19.9090, 5.1993, 6.4024, 6.9833, 7.7465, 1.0526, 7.4022, 8.1692, 1.6172, 6.1983, 5.6223, 6.8496, 5.9118, 6.8966, 6.2035 };
    for (s.toDecibels(), want) |got, w| try testing.expect(@abs(got - w) < 0.01);
}

test "rise and fall match the prototype" {
    const s = fresh();
    const want = [_][2]f32{ .{ 0.240, 0.128 }, .{ 0.408, 0.235520 }, .{ 0.5256, 0.325837 }, .{ 0.607920, 0.401703 }, .{ 0.665544, 0.465430 }, .{ 0.632956, 0.454813 }, .{ 0.602649, 0.444621 }, .{ 0.574464, 0.434836 }, .{ 0.548251, 0.425442 } };
    for (want, 0..) |pair, index| {
        const db: [bands]f32 = @splat(if (index < 5) 9.0 else 0.0);
        const got = s.react(&db);
        try testing.expect(@abs(got.bands[0] - pair[0]) < 1e-4 and @abs(got.bass - pair[1]) < 1e-4);
    }
}

const Collect = struct {
    thunder: bool = false,
    quiet: f32 = 0,
    loud: f32 = 0,
    ends: [64]usize = undefined,
    count: usize = 0,
    fn levels(self: *Collect, frame: usize, l: Levels) void {
        if (self.thunder) self.loud = @max(self.loud, l.bass) else self.quiet = l.bass;
        if (self.count < self.ends.len) self.ends[self.count] = frame;
        self.count += 1;
    }
};

test "steady rain rests low and thunder swells it" {
    const s = fresh();
    var random: u32 = 1;
    var got: Collect = .{};
    for (0..rate * 24) |frame| {
        random = random *% 1_664_525 +% 1_013_904_223;
        var sample = @as(f32, @floatFromInt(random >> 8)) / 16_777_216.0 * 0.2 - 0.1;
        got.thunder = frame >= rate * 22;
        if (got.thunder) sample += @sin(@as(f32, @floatFromInt(frame)) * tau * 60.0 / rate) * 0.4;
        s.push(&.{ sample, sample }, &got);
    }
    try testing.expect(got.quiet < 0.45 and got.loud > got.quiet + 0.15);
}

test "results come 30 times a second" {
    const s = fresh();
    const silence: [rate * 2]f32 = @splat(0);
    var got: Collect = .{};
    s.push(&silence, &got);
    try testing.expectEqual(@as(usize, 30), got.count);
    try testing.expectEqual(hop, got.ends[0]);
}
