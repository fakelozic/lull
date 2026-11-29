//! Opens sounds and builds the Sounds list. Only ever reads.

const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const track = @import("track.zig");
const media = @import("media.zig");
const player = @import("audio/player.zig");
const Opus = @import("ffi/opusfile.zig").Opus;
const link = @import("link.zig");
const rate = @import("timecode.zig").rate;

/// The most rows the list offers.
const most = 200;
/// A cold or broken disk must not hold main up for longer. The list is cut short instead.
const list_time: u64 = 2 * std.time.ns_per_s;

/// A sound, opened and ready to play. `sound` goes to the audio thread, which then owns it.
pub const Opened = struct {
    sound: *player.Sound,
    /// The file.
    path: sys.Path,
    /// Length in frames.
    total: u64,

    /// Opens `path` paused at `start` (frames) with the 0-100 volume. With `within`, it must really be
    /// inside that folder. Both decoders share the one opened file, so they can't end up on two recordings.
    pub fn open(path: []const u8, start: u64, volume: u8, within: ?[]const u8) why.Error!Opened {
        const m = try media.Media.open(path, within);
        defer m.release();
        var current = try Opus.fromMedia(m);
        errdefer current.deinit();
        var incoming = try Opus.fromMedia(m);
        errdefer incoming.deinit();
        const sound = std.heap.c_allocator.create(player.Sound) catch return why.fail(.track, "out of memory", .{});
        errdefer std.heap.c_allocator.destroy(sound);
        try sound.engine.init(current, incoming, start, volume);
        sound.title_len = 0;
        var buf: [256]u8 = undefined;
        sound.setTitle(track.title(&buf, path));
        return .{
            .sound = sound,
            .path = sys.Path.from(path) catch unreachable,
            .total = sound.engine.total,
        };
    }
};

/// The Sounds message for the window and, in the same order, the files its rows stand for.
pub const Catalogue = struct {
    /// The whole line, newline included. Owned.
    line: []u8,
    files: track.List,
};

/// Builds list number `number`. Files that can't play, or really live outside `music`, are listed as
/// "can't play". `current` is the open sound's path.
pub fn catalogue(music: []const u8, current: ?[]const u8, number: u64) ?Catalogue {
    const allocator = std.heap.c_allocator;
    var files = track.list(allocator, music, most) catch track.List{ .allocator = allocator };
    const line = allocator.alloc(u8, link.max_line) catch {
        files.deinit();
        return null;
    };
    var out: std.Io.Writer = .fixed(line);
    link.writeSoundsStart(&out, number) catch unreachable;
    const deadline = sys.monoNs() + list_time;
    var rows: usize = 0;
    for (files.paths.items) |path| {
        if (sys.monoNs() >= deadline) break;
        const seconds: u64 = blk: {
            const m = media.Media.open(path, music) catch break :blk 0;
            defer m.release();
            var opus = Opus.fromMedia(m) catch break :blk 0;
            defer opus.deinit();
            break :blk @max(opus.total() / rate, 1);
        };
        var buf: [256]u8 = undefined;
        const is_current = if (current) |c| std.mem.eql(u8, c, path) else false;
        if (!link.writeRow(&out, 0, .{ .name = track.title(&buf, path), .seconds = seconds, .current = is_current })) break;
        rows += 1;
    }
    // Rows that didn't make it have no file either.
    while (files.paths.items.len > rows) allocator.free(files.paths.pop().?);
    out.writeAll("\n") catch unreachable;
    const kept = allocator.realloc(line, out.end) catch line[0..out.end];
    return .{ .line = kept, .files = files };
}
