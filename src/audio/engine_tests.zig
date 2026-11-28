//! What the engine promises, proved with fake sources that need no files or sound hardware.
//! The same cases, numbers and limits as the Rust Lull's engine_tests.rs.

const std = @import("std");
const testing = std.testing;
const engine_mod = @import("engine.zig");
const level = @import("level.zig");
const why = @import("../why.zig");
const rate = @import("../timecode.zig").rate;

const loop_frames = engine_mod.loop_frames;
const seek_frames = engine_mod.seek_frames;
const fade_frames: u64 = level.fade_frames;

/// A fake sound whose sample at frame n is `f(n)`.
const Fake = struct {
    at: u64 = 0,
    len: u64,
    f: *const fn (u64) f32,
    fail_at: ?u64 = null,

    pub fn total(self: *const Fake) u64 {
        return self.len;
    }
    pub fn seek(self: *Fake, frame: u64) why.Error!void {
        std.debug.assert(frame <= self.len); // seek past the end
        self.at = frame;
    }
    pub fn read(self: *Fake, out: []f32) why.Error!void {
        var i: usize = 0;
        while (i + 1 < out.len) : (i += 2) {
            if (self.fail_at == self.at) return why.fail(.track, "fake read error", .{});
            std.debug.assert(self.at < self.len); // read past the end
            const v = self.f(self.at);
            out[i] = v;
            out[i + 1] = v;
            self.at += 1;
        }
    }
};

const E = engine_mod.Engine(Fake);
const total: u64 = 20 * rate;
const loop_at: u64 = total - loop_frames;

fn ramp(n: u64) f32 {
    return @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(total)) * 0.6;
}

/// A smooth 100 Hz wave: no two neighbours differ by more than 0.0066.
fn wave(n: u64) f32 {
    return @sin(@mod(@as(f32, @floatFromInt(n)), 480.0) / 480.0 * std.math.tau) * 0.5;
}

fn make(f: *const fn (u64) f32, start: u64) !*E {
    const e = try testing.allocator.create(E);
    errdefer testing.allocator.destroy(e);
    try e.init(.{ .len = total, .f = f }, .{ .len = total, .f = f }, start, 100);
    return e;
}

/// Renders into a growing list, so tests can look at everything that was heard.
const Heard = struct {
    list: std.ArrayList(f32) = .empty,

    fn deinit(self: *Heard) void {
        self.list.deinit(testing.allocator);
    }

    fn render(self: *Heard, e: *E, frames: u64) ![]f32 {
        const start = self.list.items.len;
        try self.list.resize(testing.allocator, start + frames * 2);
        try e.render(self.list.items[start..]);
        return self.list.items[start..];
    }
};

fn render(e: *E, frames: u64) ![]f32 {
    const out = try testing.allocator.alloc(f32, frames * 2);
    errdefer testing.allocator.free(out);
    try e.render(out);
    return out;
}

fn skip(e: *E, frames: u64) !void {
    testing.allocator.free(try render(e, frames));
}

fn largestStep(samples: []const f32) f32 {
    var worst: f32 = 0;
    var i: usize = 2;
    while (i < samples.len) : (i += 2) worst = @max(worst, @abs(samples[i] - samples[i - 2]));
    return worst;
}

test "starts paused and silent without moving" {
    const e = try make(ramp, 1234);
    defer testing.allocator.destroy(e);
    const out = try render(e, 9000);
    defer testing.allocator.free(out);
    for (out) |s| try testing.expectEqual(@as(f32, 0), s);
    try testing.expectEqual(@as(u64, 1234), e.getPosition());
}

test "plays the exact samples at full volume" {
    const e = try make(ramp, 100_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, fade_frames);
    const out = try render(e, 10_000);
    defer testing.allocator.free(out);
    for (0..10_000) |n| try testing.expectEqual(ramp(114_400 + n), out[n * 2]);
}

test "pause fades then stops on an exact frame" {
    const e = try make(ramp, 100_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, 20_000);
    e.setPlaying(false);
    const out = try render(e, 30_000);
    defer testing.allocator.free(out);
    try testing.expectEqual(120_000 + fade_frames, e.getPosition());
    try testing.expect(e.isSilent());
    for (out[fade_frames * 2 ..]) |s| try testing.expectEqual(@as(f32, 0), s);
}

test "seek lands on the exact frame" {
    const e = try make(ramp, 0);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, 20_000);
    try e.seekBy(200_000);
    try testing.expectEqual(@as(u64, 220_000), e.getPosition());
    try skip(e, seek_frames);
    const out = try render(e, 2);
    defer testing.allocator.free(out);
    try testing.expectEqual(ramp(220_000 + seek_frames), out[0]);
}

test "repeated seeks add up" {
    const e = try make(ramp, 0);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, 20_000);
    for (0..3) |_| try e.seekBy(50_000);
    try testing.expectEqual(@as(u64, 170_000), e.getPosition());
    try skip(e, 100);
    try e.seekBy(50_000);
    try testing.expectEqual(@as(u64, 220_100), e.getPosition());
}

test "seek while paused moves at once" {
    const e = try make(ramp, 50_000);
    defer testing.allocator.destroy(e);
    try e.seekBy(1000);
    try testing.expectEqual(@as(u64, 51_000), e.getPosition());
    e.setPlaying(true);
    try skip(e, fade_frames);
    const out = try render(e, 1);
    defer testing.allocator.free(out);
    try testing.expectEqual(ramp(51_000 + fade_frames), out[0]);
}

test "seek stops at both ends" {
    const e = try make(ramp, 1000);
    defer testing.allocator.destroy(e);
    try e.seekBy(std.math.minInt(i64));
    try testing.expectEqual(@as(u64, 0), e.getPosition());
    try e.seekBy(std.math.maxInt(i64));
    try testing.expectEqual(loop_at - seek_frames, e.getPosition());
}

test "loop continues from five seconds in" {
    const e = try make(ramp, loop_at - 20_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, 20_000);
    try skip(e, loop_frames);
    try testing.expectEqual(loop_frames, e.getPosition());
    const out = try render(e, 1);
    defer testing.allocator.free(out);
    try testing.expectEqual(ramp(loop_frames), out[0]);
}

test "loop repeats for many rounds" {
    const e = try make(ramp, 0);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, loop_at + loop_frames);
    for (0..5) |_| {
        try testing.expectEqual(loop_frames, e.getPosition());
        try skip(e, loop_at);
    }
}

test "loop join has no click" {
    const e = try make(wave, loop_at - 20_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    const out = try render(e, 20_000 + loop_frames + 20_000);
    defer testing.allocator.free(out);
    try testing.expect(largestStep(out) < 0.012);
}

/// Fractional bits of a hash: noise, unrelated between the two ends.
fn noise(n: u64) f32 {
    const h = ((n *% 0x9E37_79B9_7F4A_7C15) ^ (n >> 3)) *% 0xBF58_476D_1CE4_E5B9;
    return @as(f32, @floatFromInt(h >> 40)) / 16_777_216.0 * 0.4 - 0.2;
}

test "loop join keeps the loudness of unrelated sound" {
    const e = try make(noise, loop_at - 24_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, 24_000);
    const out = try render(e, loop_frames);
    defer testing.allocator.free(out);
    const expected: f32 = 0.2 / @sqrt(3.0);
    const second = rate * 2;
    var at: usize = 0;
    while (at + second <= out.len) : (at += second) {
        var sum: f32 = 0;
        for (out[at..][0..second]) |s| sum += s * s;
        const rms = @sqrt(sum / @as(f32, @floatFromInt(second)));
        try testing.expect(@abs(20.0 * std.math.log10(rms / expected)) < 0.5);
    }
}

test "seek, play, pause and volume never click" {
    const e = try make(wave, 1000);
    defer testing.allocator.destroy(e);
    var heard: Heard = .{};
    defer heard.deinit();
    e.setPlaying(true);
    _ = try heard.render(e, 20_000);
    try e.seekBy(48_100);
    _ = try heard.render(e, 700);
    try e.seekBy(-9_777);
    _ = try heard.render(e, 12_000);
    e.setVolume(10);
    _ = try heard.render(e, 12_000);
    e.setPlaying(false);
    _ = try heard.render(e, 6000);
    e.setPlaying(true);
    _ = try heard.render(e, 12_000);
    e.setPlaying(false);
    _ = try heard.render(e, 16_000);
    try testing.expect(largestStep(heard.list.items) < 0.016);
}

test "seek during a loop join is quick and clean" {
    const e = try make(wave, loop_at - 20_000);
    defer testing.allocator.destroy(e);
    var heard: Heard = .{};
    defer heard.deinit();
    e.setPlaying(true);
    _ = try heard.render(e, 120_000);
    // Backwards, so the target is clear of the loop join.
    try e.seekBy(-300_000);
    const target = e.getPosition();
    _ = try heard.render(e, seek_frames * 2);
    // The join had under 80 ms left once hurried, then the seek took 80 ms.
    try testing.expect(e.getPosition() >= target + seek_frames and e.getPosition() <= target + seek_frames * 2);
    try testing.expect(largestStep(heard.list.items) < 0.016);
}

fn full(_: u64) f32 {
    return 1.0;
}

test "gain never clips even when both ends are at full scale" {
    const e = try make(full, loop_at - 15_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    const out = try render(e, loop_frames + 30_000);
    defer testing.allocator.free(out);
    for (out) |s| try testing.expect(@abs(s) <= 1.0);
}

test "recovering steps back over unheard audio and fades in" {
    const e = try make(ramp, 100_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, 50_000);
    try e.recover(14_400);
    try testing.expectEqual(@as(u64, 135_600), e.getPosition());
    try testing.expect(e.isPlaying());
    const out = try render(e, 10);
    defer testing.allocator.free(out);
    try testing.expect(out[0] < 0.000_01);
}

test "recovering never rewinds past a jump" {
    const e = try make(ramp, 100_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, 3000);
    try e.recover(14_400);
    try testing.expectEqual(@as(u64, 100_000), e.getPosition());
}

test "a read error stops silently and play retries" {
    const e = try make(ramp, 1000);
    defer testing.allocator.destroy(e);
    e.current.fail_at = 5000;
    e.setPlaying(true);
    var out: [20_000]f32 = @splat(0.5);
    try testing.expectError(error.Track, e.render(&out));
    e.halt();
    try testing.expect(e.isSilent());
    e.current.fail_at = null;
    e.setPlaying(true);
    try skip(e, 100);
    try testing.expectEqual(e.current.at, e.getPosition());
}

fn tenth(_: u64) f32 {
    return 0.1;
}

test "short sounds loop and tiny ones are refused" {
    const e = try testing.allocator.create(E);
    defer testing.allocator.destroy(e);
    try testing.expectError(error.Track, e.init(.{ .len = rate - 1, .f = tenth }, .{ .len = rate - 1, .f = tenth }, 0, 100));
    try e.init(.{ .len = rate, .f = tenth }, .{ .len = rate, .f = tenth }, 0, 100);
    e.setPlaying(true);
    try e.seekBy(std.math.maxInt(i64));
    try skip(e, rate * 10);
}

test "recovering inside a loop join keeps its phase" {
    const e = try make(ramp, loop_at - 20_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, 20_000 + 24_000);
    try e.recover(14_400);
    try testing.expectEqual(loop_at + 9_600, e.getPosition());
    const join = e.transition.?;
    try testing.expectEqual(@as(u64, 9_600), join.done);
    try testing.expectEqual(loop_at + 9_600, e.current.at);
    try testing.expectEqual(@as(u64, 9_600), e.incoming.at);
    try skip(e, loop_frames - 9_600);
    try testing.expectEqual(loop_frames, e.getPosition());
}

test "recovering across the start of a join does not skip back" {
    const e = try make(ramp, loop_at - 20_000);
    defer testing.allocator.destroy(e);
    e.setPlaying(true);
    try skip(e, 20_000 + 5_000);
    try e.recover(6_000);
    try testing.expectEqual(loop_at - 1_000, e.getPosition());
    try skip(e, 1_000 + loop_frames);
    try testing.expectEqual(loop_frames, e.getPosition());
}
