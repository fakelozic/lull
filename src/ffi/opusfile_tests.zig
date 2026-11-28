//! The real decoder on real, truncated, damaged and missing files. Nothing is played.
//! The Rust Lull's tests/decoder.rs, case for case.

const std = @import("std");
const testing = std.testing;
const sys = @import("../sys.zig");
const media = @import("../media.zig");
const private_file = @import("../private_file.zig");
const Opus = @import("opusfile.zig").Opus;
const engine_mod = @import("../audio/engine.zig");
const rate = @import("../timecode.zig").rate;

const total: u64 = 20 * rate;
const fixture = @embedFile("noise.opus");

/// Writes `bytes` to a fresh file in a test folder.
fn scratch(folder: sys.Path, name: []const u8, bytes: []const u8) !sys.Path {
    const path = try sys.Path.join(&.{ folder.slice(), name });
    try private_file.replace(path.slice(), bytes);
    return path;
}

fn readAt(opus: *Opus, frame: u64, out: []f32) ![]f32 {
    try opus.seek(frame);
    try opus.read(out);
    return out;
}

test "knows the exact length" {
    const folder = try private_file.testing_dir.make("dec-length");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try scratch(folder, "noise.opus", fixture);
    var opus = try Opus.open(path.slice());
    defer opus.deinit();
    try testing.expectEqual(total, opus.total());
}

test "seek returns exactly what straight playback would" {
    const folder = try private_file.testing_dir.make("dec-seek");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try scratch(folder, "noise.opus", fixture);
    var opus = try Opus.open(path.slice());
    defer opus.deinit();
    const whole = try testing.allocator.alloc(f32, total * 2);
    defer testing.allocator.free(whole);
    _ = try readAt(&opus, 0, whole);
    var targets: std.ArrayList(u64) = .empty;
    defer targets.deinit(testing.allocator);
    try targets.appendSlice(testing.allocator, &.{ 0, 1, 647, 648, 959, 3839, 4800, 23_999, 24_000, 24_001, 48_000, 123_457, total - 900 });
    var random: u64 = 7;
    for (0..300) |_| {
        random = random *% 6_364_136_223_846_793_005 +% 1;
        const target = random % (total - 5000);
        // Far away, then a short hop forward, which is where op_pcm_seek alone goes wrong.
        try targets.appendSlice(testing.allocator, &.{ target, target + 1000, target + 3839 });
    }
    var got: [1800]f32 = undefined;
    for (targets.items) |target| {
        _ = try readAt(&opus, target, &got);
        const expected = whole[target * 2 ..][0..got.len];
        var worst: f32 = 0;
        for (got, expected) |a, b| worst = @max(worst, @abs(a - b));
        try testing.expect(worst < 1e-4);
    }
}

test "plays through two loop joins without clipping" {
    const folder = try private_file.testing_dir.make("dec-loop");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try scratch(folder, "noise.opus", fixture);
    const E = engine_mod.Engine(Opus);
    const e = try testing.allocator.create(E);
    defer testing.allocator.destroy(e);
    try e.init(try Opus.open(path.slice()), try Opus.open(path.slice()), 0, 100);
    defer {
        e.current.deinit();
        e.incoming.deinit();
    }
    e.setPlaying(true);
    var out: [1920 * 2]f32 = undefined;
    var left = total + 2 * (total - engine_mod.loop_frames);
    while (left > 0) {
        const count: usize = @intCast(@min(left, 1920));
        try e.render(out[0 .. count * 2]);
        for (out[0 .. count * 2]) |s| try testing.expect(std.math.isFinite(s) and @abs(s) <= 1.0);
        left -= count;
    }
}

test "a truncated file errors or plays only what is left" {
    const folder = try private_file.testing_dir.make("dec-cut");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const cases = [_]struct { name: []const u8, keep: usize }{
        .{ .name = "cut-half.opus", .keep = fixture.len / 2 },
        .{ .name = "cut-tiny.opus", .keep = 300 },
        .{ .name = "cut-empty.opus", .keep = 0 },
    };
    for (cases) |case| {
        const path = try scratch(folder, case.name, fixture[0..case.keep]);
        var opus = Opus.open(path.slice()) catch |e| {
            try testing.expectEqual(error.Track, e);
            continue;
        };
        defer opus.deinit();
        const frames = opus.total();
        try testing.expect(frames < total);
        const out = try testing.allocator.alloc(f32, frames * 2);
        defer testing.allocator.free(out);
        _ = try readAt(&opus, 0, out);
        var two: [2]f32 = undefined;
        // Reading past the end must fail.
        try testing.expect(std.meta.isError(opus.read(&two)));
    }
}

test "damage in the middle never crashes or hangs" {
    const folder = try private_file.testing_dir.make("dec-damage");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const bytes = try testing.allocator.dupe(u8, fixture);
    defer testing.allocator.free(bytes);
    const middle = bytes.len / 2;
    for (bytes[middle .. middle + 6000], 0..) |*byte, index| byte.* = @truncate(index * 31);
    const path = try scratch(folder, "damaged.opus", bytes);
    var opus = Opus.open(path.slice()) catch return;
    defer opus.deinit();
    var out: [3840]f32 = undefined;
    for (0..1000) |_| {
        opus.read(&out) catch return;
    }
    return error.NeverReachedTheEnd;
}

fn pageLen(file: []const u8, at: usize) usize {
    const segments: usize = file[at + 26];
    var sum: usize = 27 + segments;
    for (file[at + 27 .. at + 27 + segments]) |n| sum += n;
    return sum;
}

/// The fixture with a comment header of `megabytes`, as embedded cover art makes it.
fn withArt(folder: sys.Path, megabytes: usize) !sys.Path {
    const a = testing.allocator;
    const head = pageLen(fixture, 0);
    const audio = head + pageLen(fixture, head);
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(a);
    try packet.appendSlice(a, "OpusTags");
    try packet.appendSlice(a, &std.mem.toBytes(@as(u32, 4)));
    try packet.appendSlice(a, "lull");
    try packet.appendSlice(a, &std.mem.toBytes(@as(u32, 1)));
    const art_len = megabytes * 1024 * 1024;
    try packet.appendSlice(a, &std.mem.toBytes(@as(u32, @intCast(art_len))));
    try packet.appendNTimes(a, 'A', art_len);
    var lacing: std.ArrayList(u8) = .empty;
    defer lacing.deinit(a);
    try lacing.appendNTimes(a, 255, packet.items.len / 255);
    try lacing.append(a, @intCast(packet.items.len % 255));

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, fixture[0..head]);
    var at: usize = 0;
    var sequence: u32 = 1;
    var index: usize = 0;
    while (index * 255 < lacing.items.len) : (index += 1) {
        const part = lacing.items[index * 255 .. @min(lacing.items.len, index * 255 + 255)];
        try out.appendSlice(a, "OggS\x00");
        try out.append(a, @intFromBool(index > 0));
        try out.appendNTimes(a, 0, 8);
        try out.appendSlice(a, fixture[14..18]);
        try out.appendSlice(a, &std.mem.toBytes(sequence));
        try out.appendNTimes(a, 0, 4); // Never read: Lull hides these pages from the decoder.
        try out.append(a, @intCast(part.len));
        try out.appendSlice(a, part);
        var size: usize = 0;
        for (part) |n| size += n;
        try out.appendSlice(a, packet.items[at .. at + size]);
        at += size;
        sequence += 1;
    }
    try out.appendSlice(a, fixture[audio..]);
    var name: [32]u8 = undefined;
    return scratch(folder, try std.fmt.bufPrint(&name, "art-{d}.opus", .{megabytes}), out.items);
}

test "cover art of any size plays exactly like the plain file" {
    const folder = try private_file.testing_dir.make("dec-art");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const plain_path = try scratch(folder, "noise.opus", fixture);
    var plain = try Opus.open(plain_path.slice());
    defer plain.deinit();
    var a: [40_000]f32 = undefined;
    var b: [40_000]f32 = undefined;
    for ([_]usize{ 1, 30 }) |megabytes| {
        const art_path = try withArt(folder, megabytes);
        var art = try Opus.open(art_path.slice());
        defer art.deinit();
        try testing.expectEqual(plain.total(), art.total());
        for ([_]u64{ 0, 1, 123_457, 700_001, total - 24_000 }) |frame| {
            try testing.expectEqualSlices(f32, try readAt(&plain, frame, &b), try readAt(&art, frame, &a));
        }
    }
}

test "a swapped path cannot change an open sound" {
    const folder = try private_file.testing_dir.make("dec-swap");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const path = try scratch(folder, "swap.opus", fixture);
    const m = try media.Media.open(path.slice(), null);
    defer m.release();
    try sys.unlink(path.z());
    try private_file.replace(path.slice(), "something else");
    var opus = try Opus.fromMedia(m);
    defer opus.deinit();
    try testing.expectEqual(total, opus.total());
}

test "links out of the music folder are refused" {
    const folder = try private_file.testing_dir.make("dec-escape");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const real = try scratch(folder, "real.opus", fixture);
    const music = try sys.Path.join(&.{ folder.slice(), "only-here" });
    try sys.makePath(music.slice(), 0o700);
    const escape = try sys.Path.join(&.{ music.slice(), "escape.opus" });
    _ = try sys.check(std.os.linux.symlinkat(real.z(), std.os.linux.AT.FDCWD, escape.z()));
    try testing.expectError(error.Track, media.Media.open(escape.slice(), music.slice()));
    // The same file reached from inside is fine.
    const inside = try scratch(music, "inside.opus", fixture);
    const m = try media.Media.open(inside.slice(), music.slice());
    m.release();
}

test "other files and missing files are refused" {
    const folder = try private_file.testing_dir.make("dec-other");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    const sevens: [9000]u8 = @splat(7);
    const not_opus = try scratch(folder, "not-opus.opus", &sevens);
    for ([_][]const u8{ not_opus.slice(), "/nonexistent.opus", "/tmp", "/dev/zero" }) |path| {
        try testing.expectError(error.Track, Opus.open(path));
    }
}
