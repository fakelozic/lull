//! The mixing engine: where we are in the sound, the loop, seek crossfades, fade and volume.
//! Pure: it pulls frames from two sources and fills a buffer. It knows nothing about speakers,
//! threads or clocks, so every rule here is tested with fake sources.
//!
//! One mechanism does both joins. A transition plays the current source and the incoming one
//! together with equal-power gains, then swaps them:
//!   loop: the last 5 s over the first 5 s, then carry on from 0:05.
//!   seek: 80 ms from the old place over the new place.
//!
//! A source is any type with `total() u64`, `seek(u64) why.Error!void` and `read([]f32) why.Error!void`
//! (interleaved stereo at 48 kHz). Zig checks that at compile time, as Rust's trait did.

const std = @import("std");
const level = @import("level.zig");
const why = @import("../why.zig");
const rate = @import("../timecode.zig").rate;

/// Loop crossfade length (5 s). Shorter sounds use a third of their length.
pub const loop_frames: u64 = 5 * rate;
/// Seek crossfade length (80 ms).
pub const seek_frames: u64 = 3_840;
/// Most frames mixed in one go. Scratch buffers are this size, so rendering never allocates.
const block = 4_096;

const Join = enum { loop, seek };

const Transition = struct {
    join: Join,
    done: u64,
    len: u64,
};

/// Hears nothing: for `render`.
const NoTap = struct {
    fn heard(_: NoTap, _: usize, _: []const f32) void {}
};

/// Mixes two views of one sound into the stream that is heard.
pub fn Engine(comptime S: type) type {
    return struct {
        const Self = @This();

        current: S,
        incoming: S,
        total: u64,
        loop_len: u64,
        position: u64 = 0,
        incoming_position: u64 = 0,
        /// Continuous frames since the last jump: how far a reconnect may safely rewind.
        since_jump: u64 = 0,
        transition: ?Transition = null,
        pending_seek: ?u64 = null,
        needs_seek: bool = false,
        fade: level.Fade = .{},
        volume: level.Glide,
        current_buf: [block * 2]f32 = undefined,
        incoming_buf: [block * 2]f32 = undefined,

        /// Starts paused at `start` (frames, clamped). `percent` is the 0-100 volume.
        /// Fails for sounds shorter than a second. Sets itself up in place: it is 64 KB.
        pub fn init(self: *Self, current: S, incoming: S, start: u64, percent: u8) why.Error!void {
            const total = current.total();
            if (total < rate) return why.fail(.track, "it is shorter than one second", .{});
            self.* = .{
                .current = current,
                .incoming = incoming,
                .total = total,
                .loop_len = @min(loop_frames, total / 3),
                .volume = .init(level.gainFor(percent)),
            };
            try self.jump(start);
        }

        /// Where the listener is, in frames. A seek target shows immediately.
        pub fn getPosition(self: *const Self) u64 {
            if (self.pending_seek) |target| return target;
            if (self.transition) |t| {
                if (t.join == .seek or t.done * 2 >= t.len) return self.incoming_position;
            }
            return self.position;
        }

        /// True while playing, including while the fade in is running.
        pub fn isPlaying(self: *const Self) bool {
            return self.fade.up;
        }

        /// True once paused and fully faded out.
        pub fn isSilent(self: *const Self) bool {
            return self.fade.isSilent();
        }

        /// Fades in or out. Reversing mid-fade is fine.
        pub fn setPlaying(self: *Self, playing: bool) void {
            self.fade.up = playing;
        }

        /// Glides to a new 0-100 volume.
        pub fn setVolume(self: *Self, percent: u8) void {
            self.volume.set(level.gainFor(percent));
            if (self.fade.isAtZero()) self.volume.settle();
        }

        /// Moves by `delta` frames from where the listener is. Repeated presses add up.
        pub fn seekBy(self: *Self, delta: i64) why.Error!void {
            const moved: u64 = if (delta >= 0) self.getPosition() +| @as(u64, @intCast(delta)) else self.getPosition() -| @abs(delta);
            const target = @min(moved, self.lastStart());
            if (self.fade.isAtZero()) return self.jump(target);
            self.pending_seek = target;
            // Don't make a seek wait out a 5 s loop join: finish it in the time a seek takes.
            if (self.transition) |*t| {
                if (t.len - t.done > seek_frames) {
                    t.done = t.done * seek_frames / t.len;
                    t.len = seek_frames;
                }
            }
        }

        /// Moves to exactly `frame`, clamped, the same way `seekBy` does.
        pub fn seekTo(self: *Self, frame: u64) why.Error!void {
            const to: i64 = @intCast(@min(frame, self.total));
            return self.seekBy(to - @as(i64, @intCast(self.getPosition())));
        }

        /// After the output vanished: steps back over the `unheard` frames and fades in again.
        /// Inside a loop join it steps both sides back and keeps the join's phase.
        pub fn recover(self: *Self, unheard: u64) why.Error!void {
            self.fade.cut();
            self.volume.settle();
            if (self.pending_seek) |target| return self.jump(target);
            var back: u64 = undefined;
            if (self.transition) |t| {
                // What was cut off is the seek's crossfade, and the seek still stands.
                if (t.join == .seek) return self.jump(self.incoming_position);
                if (unheard <= t.done) return self.rewindJoin(t, unheard);
            }
            back = @min(unheard, self.since_jump, self.position);
            // Not `jump`: its clamp is for manual seeks, and would skip back from just before the join.
            return self.place(@min(self.position - back, self.total - self.loop_len));
        }

        fn rewindJoin(self: *Self, t: Transition, back: u64) why.Error!void {
            self.position -= back;
            self.incoming_position -= back;
            self.since_jump = 0;
            self.transition = .{ .join = t.join, .done = t.done - back, .len = t.len };
            try self.current.seek(self.position);
            try self.incoming.seek(self.incoming_position);
        }

        /// Stops at once after a read error. The next play seeks back to where it was.
        pub fn halt(self: *Self) void {
            self.position = self.getPosition();
            self.fade.up = false;
            self.fade.cut();
            self.transition = null;
            self.pending_seek = null;
            self.needs_seek = true;
        }

        /// Fills `out` with interleaved stereo. Once silent it writes zeros and stops advancing.
        /// On error `out` is zeroed from that point, so it is always safe to send.
        pub fn render(self: *Self, out: []f32) why.Error!void {
            return self.renderWithTap(out, NoTap{});
        }

        /// Like `render`, and also hands `tap.heard(offset, samples)` the sound before fade and
        /// volume, for the ring. `offset` is the block's first frame inside `out`.
        pub fn renderWithTap(self: *Self, out: []f32, tap: anytype) why.Error!void {
            @memset(out, 0);
            const frames = out.len / 2;
            var done: usize = 0;
            while (done < frames) {
                if (self.fade.isSilent()) {
                    if (self.pending_seek) |target| try self.jump(target);
                    break;
                }
                if (self.needs_seek) try self.jump(self.position);
                if (self.transition == null) try self.beginJoin();
                const count = self.blockLen(frames - done);
                try self.mix(out[done * 2 .. (done + count) * 2]);
                tap.heard(done, self.current_buf[0 .. count * 2]);
                done += count;
            }
        }

        /// The latest start that leaves room for a seek join before the loop join begins.
        fn lastStart(self: *const Self) u64 {
            return self.total - self.loop_len - seek_frames;
        }

        fn jump(self: *Self, frame: u64) why.Error!void {
            return self.place(@min(frame, self.lastStart()));
        }

        fn place(self: *Self, target: u64) why.Error!void {
            try self.current.seek(target);
            self.position = target;
            self.since_jump = 0;
            self.transition = null;
            self.pending_seek = null;
            self.needs_seek = false;
        }

        fn beginJoin(self: *Self) why.Error!void {
            const loop_start = self.total - self.loop_len;
            var join: Join = undefined;
            var from: u64 = undefined;
            var done: u64 = undefined;
            var len: u64 = undefined;
            if (self.pending_seek) |target| {
                join = .seek;
                from = target;
                done = 0;
                len = seek_frames;
            } else if (self.position >= loop_start) {
                const into = @min(self.position - loop_start, self.loop_len - 1);
                join = .loop;
                from = into;
                done = into;
                len = self.loop_len;
            } else return;
            try self.incoming.seek(from);
            self.incoming_position = from;
            self.pending_seek = null;
            self.transition = .{ .join = join, .done = done, .len = len };
        }

        /// Frames until the next boundary: a join starting or ending, or silence.
        fn blockLen(self: *const Self, wanted: usize) usize {
            var count: u64 = @min(wanted, block);
            count = @min(count, if (self.transition) |t| t.len - t.done else self.total - self.loop_len - self.position);
            if (self.fade.framesToSilence()) |left| count = @min(count, left);
            return @intCast(count);
        }

        fn mix(self: *Self, out: []f32) why.Error!void {
            const samples = out.len;
            const frames: u64 = samples / 2;
            try self.current.read(self.current_buf[0..samples]);
            if (self.transition) |t| {
                try self.incoming.read(self.incoming_buf[0..samples]);
                const old = self.current_buf[0..samples];
                const new = self.incoming_buf[0..samples];
                var i: usize = 0;
                while (i < samples) : (i += 2) {
                    const angle = @as(f32, @floatFromInt(t.done + i / 2)) / @as(f32, @floatFromInt(t.len)) * (std.math.pi / 2.0);
                    const rise = @sin(angle);
                    const fall = @cos(angle);
                    old[i] = old[i] * fall + new[i] * rise;
                    old[i + 1] = old[i + 1] * fall + new[i + 1] * rise;
                }
            }
            const input = self.current_buf[0..samples];
            const steady = self.volume.settled();
            if (steady != null and self.fade.isFull()) {
                // Almost all of the time neither gain is moving, so skip the per-frame ramps.
                const gain = steady.?;
                for (out, input) |*o, sample| o.* = level.guard(sample * gain);
            } else {
                var i: usize = 0;
                while (i < samples) : (i += 2) {
                    const gain = self.fade.step() * self.volume.step();
                    out[i] = level.guard(input[i] * gain);
                    out[i + 1] = level.guard(input[i + 1] * gain);
                }
            }
            self.advance(frames);
        }

        fn advance(self: *Self, frames: u64) void {
            self.position += frames;
            self.since_jump += frames;
            const t = if (self.transition) |*t| t else return;
            t.done += frames;
            self.incoming_position += frames;
            if (t.done == t.len) {
                self.since_jump = t.len;
                std.mem.swap(S, &self.current, &self.incoming);
                self.position = self.incoming_position;
                self.transition = null;
            }
        }
    };
}

test {
    _ = @import("engine_tests.zig");
}
