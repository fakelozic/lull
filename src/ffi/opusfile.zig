//! The system's official Opus file decoder (libopusfile), wrapped so the rest of Lull can't misuse it.

const std = @import("std");
const why = @import("../why.zig");
const media = @import("../media.zig");
const Library = @import("zui").os.Library;

const File = *anyopaque;
const Ptr = ?*anyopaque;

/// `OpusFileCallbacks`. No close: the cursor belongs to `Opus`.
const Callbacks = extern struct {
    read: *const fn (Ptr, [*]u8, c_int) callconv(.c) c_int,
    seek: *const fn (Ptr, i64, c_int) callconv(.c) c_int,
    tell: *const fn (Ptr) callconv(.c) i64,
    close: ?*const fn (Ptr) callconv(.c) c_int,
};

const Api = struct {
    op_open_callbacks: *const fn (Ptr, *const Callbacks, ?[*]const u8, usize, *c_int) callconv(.c) ?File,
    op_free: *const fn (File) callconv(.c) void,
    op_seekable: *const fn (File) callconv(.c) c_int,
    op_link_count: *const fn (File) callconv(.c) c_int,
    op_channel_count: *const fn (File, c_int) callconv(.c) c_int,
    op_pcm_total: *const fn (File, c_int) callconv(.c) i64,
    op_pcm_seek: *const fn (File, i64) callconv(.c) c_int,
    op_read_float_stereo: *const fn (File, [*]f32, c_int) callconv(.c) c_int,
};

const lib = Library(Api, "libopusfile.so.0");

/// The library's functions. A failure becomes lull's own `.library` failure, with the loader's words.
fn loaded() why.Error!*const Api {
    return lib.get() catch {
        var buf: [256]u8 = undefined;
        return why.fail(.library, "{s}", .{lib.failure(&buf)});
    };
}

/// Loads the library now, so a missing one stops startup instead of the first play.
pub fn check() why.Error!void {
    _ = try loaded();
}

fn readBytes(stream: Ptr, out: [*]u8, count: c_int) callconv(.c) c_int {
    if (count <= 0) return 0;
    const cursor: *media.Cursor = @ptrCast(@alignCast(stream.?));
    const got = cursor.read(out[0..@intCast(count)]) orelse return -1;
    return @intCast(got);
}

fn seekBytes(stream: Ptr, offset: i64, whence: c_int) callconv(.c) c_int {
    const cursor: *media.Cursor = @ptrCast(@alignCast(stream.?));
    return if (cursor.seek(offset, whence)) 0 else -1;
}

fn tellBytes(stream: Ptr) callconv(.c) i64 {
    const cursor: *media.Cursor = @ptrCast(@alignCast(stream.?));
    return cursor.tell();
}

const callbacks: Callbacks = .{ .read = readBytes, .seek = seekBytes, .tell = tellBytes, .close = null };

/// Opening may read this much. It parses every link's headers, so this caps their memory.
const open_allowance: u64 = 1024 * 1024;
/// One decode or seek may read this much. A normal seek needs under 1.5 MB.
const call_allowance: u64 = 3 * 1024 * 1024;
/// A chained file is joined recordings. This is plenty of them.
const most_links = 64;
const most_channels = 8;
/// 24 days. Beyond it positions are nonsense, and the maths on them should never overflow.
const most_frames: i64 = 100_000_000_000;
/// A damaged spot. The decoder resumes after it, so skip it, up to a limit.
const op_hole = -3;
const max_holes = 64;
/// Decoded and thrown away before every seek target (500 ms).
///
/// op_pcm_seek alone is not exact: about half of short forward seeks returned the wrong audio while
/// reporting the right position, and the rest were off by 3-5%. With this it is exact in every
/// trial and costs 1-2 ms (docs/decisions.md#seeking). Don't remove it.
const seek_preroll: u64 = 24_000;

/// One decoder on an opened sound: 48 kHz float stereo. Moves freely between threads, one at a time.
pub const Opus = struct {
    api: *const Api,
    file: File,
    /// The library keeps this pointer until op_free, so it lives on the heap and moves with us.
    cursor: *media.Cursor,
    frames: u64,

    /// Opens a regular, seekable Opus file. Reads only; never writes.
    pub fn open(path: []const u8) why.Error!Opus {
        const m = try media.Media.open(path, null);
        defer m.release();
        return fromMedia(m);
    }

    /// Another decoder on the same opened sound, with its own place in it.
    pub fn fromMedia(m: *media.Media) why.Error!Opus {
        const api = try loaded();
        const cursor = std.heap.c_allocator.create(media.Cursor) catch return why.fail(.track, "out of memory", .{});
        cursor.* = .{ .media = m.retain() };
        cursor.allow(open_allowance);
        var code: c_int = 0;
        const file = api.op_open_callbacks(cursor, &callbacks, null, 0, &code) orelse {
            cursor.media.release();
            std.heap.c_allocator.destroy(cursor);
            return why.fail(.track, "opening failed: {f}", .{reason(code)});
        };
        var opus: Opus = .{ .api = api, .file = file, .cursor = cursor, .frames = 0 };
        errdefer opus.deinit();
        const total_frames = api.op_pcm_total(file, -1);
        if (api.op_seekable(file) == 0 or total_frames < 1 or total_frames > most_frames) {
            return why.fail(.track, "it has no usable length, so it can't seek or loop", .{});
        }
        const links = api.op_link_count(file);
        if (links > most_links) {
            return why.fail(.track, "it is {d} recordings joined together. lull takes up to {d}", .{ links, most_links });
        }
        var link: c_int = 0;
        while (link < links) : (link += 1) {
            if (api.op_channel_count(file, link) > most_channels) {
                return why.fail(.track, "it has more than {d} channels", .{most_channels});
            }
        }
        opus.frames = @intCast(total_frames);
        return opus;
    }

    pub fn deinit(self: *Opus) void {
        // The library lets go of the cursor in op_free.
        self.api.op_free(self.file);
        self.cursor.media.release();
        std.heap.c_allocator.destroy(self.cursor);
    }

    pub fn total(self: *const Opus) u64 {
        return self.frames;
    }

    pub fn seek(self: *Opus, frame_in: u64) why.Error!void {
        const frame = @min(frame_in, self.frames);
        const from = frame -| seek_preroll;
        self.cursor.allow(call_allowance);
        const code = self.api.op_pcm_seek(self.file, @intCast(from));
        if (code < 0) return why.fail(.track, "seeking failed: {f}", .{reason(code)});
        var discard: [4096]f32 = undefined;
        var left = frame - from;
        while (left > 0) {
            const count: usize = @intCast(@min(left, discard.len / 2));
            try self.read(discard[0 .. count * 2]);
            left -= count;
        }
    }

    /// Fills all of `out`, or fails.
    pub fn read(self: *Opus, out: []f32) why.Error!void {
        var done: usize = 0;
        var holes: u32 = 0;
        self.cursor.allow(call_allowance);
        while (done + 1 < out.len) {
            const rest = out[done..];
            const room: c_int = @intCast(@min(rest.len, std.math.maxInt(c_int)));
            const got = self.api.op_read_float_stereo(self.file, rest.ptr, room);
            if (got > 0) {
                done += @as(usize, @intCast(got)) * 2;
            } else if (got == op_hole and holes < max_holes) {
                holes += 1;
            } else if (got == 0) {
                return why.fail(.track, "the file ended earlier than it should", .{});
            } else {
                return why.fail(.track, "reading failed: {f}", .{reason(got)});
            }
        }
    }
};

const Reason = struct {
    code: c_int,
    pub fn format(self: Reason, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const plain = switch (self.code) {
            -128 => "the file could not be read",
            -132, -133, -135 => "it is not an Opus file",
            -134 => "it uses an unsupported Opus version",
            -136, -137, -139 => "the file is damaged",
            -138 => "the file can't seek",
            else => "the decoder failed",
        };
        try w.print("{s} (opusfile {d})", .{ plain, self.code });
    }
};

fn reason(code: c_int) Reason {
    return .{ .code = code };
}

test {
    _ = @import("opusfile_tests.zig");
}
