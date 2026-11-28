//! Opens sounds. Only ever reads. (The Sounds list for the window comes in step 2.)

const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const track = @import("track.zig");
const media = @import("media.zig");
const player = @import("audio/player.zig");
const Opus = @import("ffi/opusfile.zig").Opus;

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
