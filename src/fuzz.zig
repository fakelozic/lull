//! Helpers for the fuzz tests: random and mutated inputs for everything lull reads from outside
//! (the bus, the window's socket, the sound process's lines). `zig build test` runs a few hundred
//! rounds of each; `zig build test -Dfuzz-rounds=1000000` runs them in earnest.

const std = @import("std");

/// Rounds per fuzz test.
pub const rounds: usize = @import("build_options").fuzz_rounds;

pub const Rng = struct {
    prng: std.Random.DefaultPrng,

    pub fn init(seed: u64) Rng {
        return .{ .prng = .init(seed) };
    }

    pub fn random(self: *Rng) std.Random {
        return self.prng.random();
    }

    pub fn below(self: *Rng, n: usize) usize {
        return if (n == 0) 0 else self.random().uintLessThan(usize, n);
    }

    pub fn boolean(self: *Rng) bool {
        return self.random().boolean();
    }

    pub fn chance(self: *Rng, percent: usize) bool {
        return self.below(100) < percent;
    }

    pub fn pick(self: *Rng, comptime T: type, items: []const T) T {
        return items[self.below(items.len)];
    }

    /// A number that is often on an edge: 0, 1, -1, the type's limits, or a power of two.
    pub fn edgy(self: *Rng, comptime T: type) T {
        const info = @typeInfo(T).int;
        return switch (self.below(8)) {
            0 => 0,
            1 => 1,
            2 => if (info.signedness == .signed) -1 else std.math.maxInt(T),
            3 => std.math.maxInt(T),
            4 => std.math.minInt(T),
            5 => @as(T, 1) << @intCast(self.below(info.bits - 1)),
            else => self.random().int(T),
        };
    }

    /// Bytes from `words`, random bytes, or a word with damage done to it.
    pub fn text(self: *Rng, buf: []u8, words: []const []const u8) []u8 {
        const n = switch (self.below(10)) {
            0, 1 => blk: {
                const len = self.below(@min(buf.len, if (self.chance(5)) buf.len else 80) + 1);
                self.random().bytes(buf[0..len]);
                break :blk len;
            },
            else => blk: {
                const word = self.pick([]const u8, words);
                const len = @min(word.len, buf.len);
                @memcpy(buf[0..len], word[0..len]);
                break :blk len;
            },
        };
        return self.damage(buf, n);
    }

    /// Flips, cuts, repeats or inserts a few bytes of `buf[0..len]`, within `buf`.
    pub fn damage(self: *Rng, buf: []u8, len_in: usize) []u8 {
        var len = len_in;
        if (!self.chance(40)) return buf[0..len];
        for (0..1 + self.below(4)) |_| {
            switch (self.below(5)) {
                0 => if (len > 0) {
                    buf[self.below(len)] ^= @as(u8, 1) << @intCast(self.below(8));
                },
                1 => len = self.below(len + 1),
                2 => if (len > 0 and len < buf.len) {
                    const at = self.below(len);
                    const extra = @min(buf.len - len, self.below(len - at) + 1);
                    std.mem.copyBackwards(u8, buf[at + extra .. len + extra], buf[at..len]);
                    len += extra;
                },
                3 => if (len < buf.len) {
                    const at = self.below(len + 1);
                    std.mem.copyBackwards(u8, buf[at + 1 .. len + 1], buf[at..len]);
                    buf[at] = self.pick(u8, &.{ 0, '\t', '\n', 0xff, '/', '.', '%', '9', 0x80 });
                    len += 1;
                },
                else => if (len > 0) {
                    buf[self.below(len)] = self.random().int(u8);
                },
            }
        }
        return buf[0..len];
    }
};
