//! Loudness rules: the volume curve, click-free ramps and the overload guard. Pure maths, no I/O.

const std = @import("std");

/// Play, pause and quit fade length in frames (300 ms).
pub const fade_frames: u32 = 14_400;
/// A volume change glides over 100 ms so it never crackles.
const glide_frames: u32 = 4_800;
/// Samples below this pass through bit for bit.
const knee: f32 = 0.95;

/// Turns a 0-100 slider value into a gain.
///
/// Squared, not cubed: rain averages around -23 dBFS, so cubed would make the default 20%
/// -42 dB and near silent at a moderate system volume. Squared gives -28 dB (docs/decisions.md#volume).
pub fn gainFor(percent: u8) f32 {
    const x = @as(f32, @floatFromInt(@min(percent, 100))) / 100.0;
    return x * x;
}

/// Squeezes the rare sample above 0.95 smoothly under full scale. Quieter samples are untouched.
pub fn guard(sample: f32) f32 {
    const size = @abs(sample);
    if (size <= knee) return sample;
    const room = 1.0 - knee;
    return std.math.sign(sample) * (knee + room * std.math.tanh((size - knee) / room));
}

/// The play and pause fade. It can reverse half way without a jump.
pub const Fade = struct {
    level: u32 = 0,
    /// Where the fade is heading: true for audible.
    up: bool = false,

    /// True when fully faded out and staying there.
    pub fn isSilent(self: *const Fade) bool {
        return self.level == 0 and !self.up;
    }

    /// True when nothing is audible at this instant, whatever the direction.
    pub fn isAtZero(self: *const Fade) bool {
        return self.level == 0;
    }

    /// Frames left until silence, or null if not fading out.
    pub fn framesToSilence(self: *const Fade) ?u32 {
        return if (self.up) null else self.level;
    }

    /// True when fully faded in and staying there.
    pub fn isFull(self: *const Fade) bool {
        return self.up and self.level == fade_frames;
    }

    /// Cuts to zero at once. Only for when nothing is being heard (lost output, read error).
    pub fn cut(self: *Fade) void {
        self.level = 0;
    }

    /// Advances one frame and returns its gain (an S-curve, so both ends are smooth).
    pub fn step(self: *Fade) f32 {
        self.level = if (self.up) @min(self.level + 1, fade_frames) else self.level -| 1;
        // Exact, so audio at full level is not altered at all.
        if (self.level == fade_frames) return 1.0;
        const t = @as(f32, @floatFromInt(self.level)) / @as(f32, @floatFromInt(fade_frames));
        return t * t * (3.0 - 2.0 * t);
    }
};

/// A gain that glides to each new target.
pub const Glide = struct {
    from: f32,
    to: f32,
    done: u32,

    /// Starts settled at `gain`.
    pub fn init(gain: f32) Glide {
        return .{ .from = gain, .to = gain, .done = glide_frames };
    }

    /// The gain at this instant.
    pub fn now(self: *const Glide) f32 {
        if (self.done >= glide_frames) return self.to;
        return self.from + (self.to - self.from) * (@as(f32, @floatFromInt(self.done)) / @as(f32, @floatFromInt(glide_frames)));
    }

    /// Heads for `gain` from wherever it is now.
    pub fn set(self: *Glide, gain: f32) void {
        self.from = self.now();
        self.to = gain;
        self.done = 0;
    }

    /// Jumps to the target. Only while silent.
    pub fn settle(self: *Glide) void {
        self.done = glide_frames;
    }

    /// The gain, if it has stopped moving.
    pub fn settled(self: *const Glide) ?f32 {
        return if (self.done >= glide_frames) self.to else null;
    }

    /// Advances one frame and returns its gain.
    pub fn step(self: *Glide) f32 {
        self.done = @min(self.done + 1, glide_frames);
        return self.now();
    }
};

const testing = std.testing;

test "volume is perceptual and capped at 100" {
    try testing.expectEqual(@as(f32, 0), gainFor(0));
    try testing.expectEqual(@as(f32, 1), gainFor(100));
    try testing.expectEqual(@as(f32, 1), gainFor(255));
    try testing.expect(@abs(20.0 * std.math.log10(gainFor(20)) + 27.96) < 0.01);
}

test "guard leaves normal audio untouched and never clips" {
    var step: i32 = -950;
    while (step <= 950) : (step += 1) {
        const x = @as(f32, @floatFromInt(step)) / 1000.0;
        try testing.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(guard(x))));
    }
    var last: f32 = knee;
    step = 951;
    while (step < 4000) : (step += 1) {
        const y = guard(@as(f32, @floatFromInt(step)) / 1000.0);
        try testing.expect(y >= last and y <= 1.0);
        last = y;
    }
    try testing.expect(guard(-9.0) >= -1.0);
}

test "fade takes 300 ms and can reverse without a jump" {
    var fade: Fade = .{ .up = true };
    var last: f32 = 0;
    var frame: u32 = 0;
    while (frame < fade_frames * 2) : (frame += 1) {
        fade.up = !(frame >= 5000 and frame < 9000);
        const now = fade.step();
        try testing.expect(@abs(now - last) < 0.00012);
        last = now;
    }
    try testing.expectEqual(@as(f32, 1), last);
    fade.up = false;
    for (0..fade_frames) |_| _ = fade.step();
    try testing.expect(fade.isSilent());
}

test "volume changes glide even when interrupted" {
    var glide: Glide = .init(0);
    var last: f32 = 0;
    for (0..20_000) |frame| {
        if (frame % 1000 == 0) glide.set(if (frame % 2000 == 0) 1.0 else 0.1);
        const now = glide.step();
        try testing.expect(@abs(now - last) < 0.00022);
        last = now;
    }
}
