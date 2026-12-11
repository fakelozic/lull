//! One opened sound file, as the decoder may see it. `ffi/opusfile.zig` reads through it.
//!
//! Three jobs, all from the review of the Rust Lull's step 2:
//! - Open once. Every check and both decoders use that one open file, so swapping the path
//!   afterwards changes nothing, and a pipe or device can't hang us.
//! - Hide embedded art. libopusfile copies every tag into RAM, for each decoder: a 30 MB cover
//!   took Lull to 140 MB. Audio needs none of it (the gain is in the first header), so a big tag
//!   block is presented to the decoder as an empty one.
//! - Bound the rest. Each decoder call may read only so much (`Cursor`), which caps what any
//!   hostile file can make the decoder allocate.

const std = @import("std");
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const linux = std.os.linux;

/// Tag blocks up to this size are left alone.
const plain_tags: u64 = 64 * 1024;
/// Tag pages looked at before giving up. Covers 400 MB of art.
const most_tag_pages = 7_000;
/// Surround is fine. 255 channels would cost 25 MB of decoder state.
const most_channels = 8;
/// An Ogg page header with a full segment table.
const page_header = 27 + 255;

const allocator = std.heap.c_allocator;

/// An opened sound, shared by the decoders that read it. Freed when the last one lets go.
pub const Media = struct {
    fd: sys.fd_t,
    /// Replaces the file's first `skip` bytes. Empty when nothing is hidden.
    prefix: []u8,
    skip: u64,
    len: u64,
    refs: std.atomic.Value(u32),

    /// Opens `path` for reading. With `within`, the file that was really opened must be inside
    /// that folder, however the path got there.
    pub fn open(path: []const u8, within: ?[]const u8) why.Error!*Media {
        const z = sys.Path.from(path) catch return why.fail(.track, "{s}: the name is too long", .{path});
        const fd = sys.open(z.z(), .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true }, 0) catch |e|
            return why.fail(.track, "{s}: {s}", .{ path, plain(e) });
        errdefer sys.close(fd);
        const meta = sys.fstat(fd) catch |e| return why.fail(.track, "{s}: {s}", .{ path, plain(e) });
        if (meta.kind != .file) return why.fail(.track, "{s} is not a file", .{path});
        if (within) |root| {
            var root_buf: [4096]u8 = undefined;
            var real_buf: [4096]u8 = undefined;
            const real_root = realPath(root, &root_buf) catch |e| return why.fail(.track, "{s}: {s}", .{ path, plain(e) });
            const real = sys.pathOf(fd, &real_buf) catch |e| return why.fail(.track, "{s}: {s}", .{ path, plain(e) });
            if (!isInside(real, real_root)) return why.fail(.track, "{s} points outside the music folder", .{path});
        }
        const hidden = withoutBigTags(fd, meta.size) catch |e| switch (e) {
            error.TooManyChannels => return why.fail(.track, "{s}: it has more than {d} channels. lull plays up to {d}", .{ path, most_channels, most_channels }),
            error.TooMuchData => return why.fail(.track, "{s}: its embedded data is too large", .{path}),
            error.OutOfMemory => return why.fail(.track, "{s}: out of memory", .{path}),
            else => return why.fail(.track, "{s}: {s}", .{ path, plain(e) }),
        };
        errdefer allocator.free(hidden.prefix);
        const media = allocator.create(Media) catch return why.fail(.track, "{s}: out of memory", .{path});
        media.* = .{
            .fd = fd,
            .prefix = hidden.prefix,
            .skip = hidden.skip,
            .len = hidden.prefix.len + (meta.size -| hidden.skip),
            .refs = .init(1),
        };
        return media;
    }

    pub fn retain(self: *Media) *Media {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Media) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        sys.close(self.fd);
        allocator.free(self.prefix);
        allocator.destroy(self);
    }

    fn readAt(self: *const Media, out: []u8, at: u64) sys.Error!usize {
        const fixed: u64 = self.prefix.len;
        if (at < fixed) {
            const part = self.prefix[@intCast(at)..];
            const count = @min(part.len, out.len);
            @memcpy(out[0..count], part[0..count]);
            return count;
        }
        return sys.check(linux.pread(self.fd, out.ptr, out.len, @intCast(at - fixed + self.skip)));
    }
};

/// One decoder's own place in a `Media`, with an allowance.
pub const Cursor = struct {
    media: *Media,
    at: u64 = 0,
    allowance: u64 = 0,

    /// Allows `bytes` of reading from now, replacing what was left.
    pub fn allow(self: *Cursor, bytes: u64) void {
        self.allowance = bytes;
    }

    /// Reads, or returns null on an I/O error or when the allowance is used up.
    pub fn read(self: *Cursor, out: []u8) ?usize {
        if (self.allowance == 0) return null;
        const room: usize = @intCast(@min(out.len, self.allowance));
        while (true) {
            const count = self.media.readAt(out[0..room], self.at) catch |e| switch (e) {
                error.Interrupted => continue,
                else => return null,
            };
            self.at += count;
            self.allowance -= count;
            return count;
        }
    }

    /// Moves like fseek. False if that would land before the start.
    pub fn seek(self: *Cursor, offset: i64, whence: c_int) bool {
        const from: u64 = switch (whence) {
            0 => 0, // SEEK_SET
            1 => self.at, // SEEK_CUR
            2 => self.media.len, // SEEK_END
            else => return false,
        };
        const at: i128 = @as(i128, from) + offset;
        if (at < 0 or at > std.math.maxInt(i64)) return false;
        self.at = @intCast(at);
        return true;
    }

    pub fn tell(self: *const Cursor) i64 {
        return @intCast(self.at);
    }
};

/// Words for an error people may read.
fn plain(e: anyerror) []const u8 {
    return switch (e) {
        error.NotFound => "No such file or directory",
        error.Failed => switch (sys.last) {
            .ACCES, .PERM => "Permission denied",
            .ISDIR => "Is a directory",
            .LOOP => "Too many levels of symbolic links",
            .NAMETOOLONG => "File name too long",
            .NOTDIR => "Not a directory",
            else => @tagName(sys.last),
        },
        error.NameTooLong => "File name too long",
        else => @errorName(e),
    };
}

/// The real path of `path`, resolving links, like Rust's `canonicalize`.
pub fn realPath(path: []const u8, buf: *[4096]u8) (sys.Error || error{NameTooLong})![]u8 {
    const z = try sys.Path.from(path);
    const fd = try sys.open(z.z(), .{ .ACCMODE = .RDONLY, .PATH = true }, 0);
    defer sys.close(fd);
    return sys.pathOf(fd, buf);
}

/// True if `path` is `root` or inside it, comparing whole names: /a/bc is not inside /a/b.
pub fn isInside(path: []const u8, root: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, root, "/");
    if (trimmed.len == 0) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, trimmed)) return false;
    return path.len == trimmed.len or path[trimmed.len] == '/';
}

const Page = struct {
    flags: u8,
    serial: [4]u8,
    body: u64,
    size: u64,
    /// A packet ends on this page.
    ends_packet: bool,
    /// And it is the last thing on the page.
    ends_on_packet: bool,
};

fn readExact(fd: sys.fd_t, out: []u8, at: u64) !void {
    var done: usize = 0;
    while (done < out.len) {
        const got = sys.check(linux.pread(fd, out[done..].ptr, out.len - done, @intCast(at + done))) catch |e| switch (e) {
            error.Interrupted => continue,
            else => return e,
        };
        if (got == 0) return error.EndOfFile;
        done += got;
    }
}

fn pageAt(fd: sys.fd_t, at: u64, len: u64) !?Page {
    var header: [page_header]u8 = undefined;
    if (at +| 27 > len) return null;
    try readExact(fd, header[0..27], at);
    const segments: usize = header[26];
    if (!std.mem.eql(u8, header[0..5], "OggS\x00") or at + 27 + segments > len) return null;
    try readExact(fd, header[27 .. 27 + segments], at + 27);
    const lacing = header[27 .. 27 + segments];
    var body: u64 = 0;
    var ends = false;
    for (lacing) |size| {
        body += size;
        if (size < 255) ends = true;
    }
    return .{
        .flags = header[5],
        .serial = header[14..18].*,
        .body = body,
        .size = 27 + segments + body,
        .ends_packet = ends,
        .ends_on_packet = segments > 0 and lacing[segments - 1] < 255,
    };
}

const Hidden = struct { prefix: []u8, skip: u64 };

/// A replacement for the start, and how much of the file it replaces.
/// Anything unexpected is left alone: the decoder judges it, inside the read allowance.
fn withoutBigTags(fd: sys.fd_t, len: u64) !Hidden {
    const untouched: Hidden = .{ .prefix = &.{}, .skip = 0 };
    const head = (try pageAt(fd, 0, len)) orelse return untouched;
    if (head.flags & 2 == 0 or head.body < 19 or head.size > len) return untouched;
    var start: std.ArrayList(u8) = .empty;
    errdefer start.deinit(allocator);
    try start.resize(allocator, @intCast(head.size));
    try readExact(fd, start.items, 0);
    const body = start.items[@intCast(head.size - head.body)..];
    if (!std.mem.eql(u8, body[0..8], "OpusHead")) {
        start.deinit(allocator);
        return untouched;
    }
    if (body[9] > most_channels) return error.TooManyChannels;
    var at = head.size;
    for (0..most_tag_pages) |_| {
        const page = (try pageAt(fd, at, len)) orelse {
            start.deinit(allocator);
            return untouched;
        };
        if (!std.mem.eql(u8, &page.serial, &head.serial) or page.flags & 2 != 0 or at + page.size > len) {
            start.deinit(allocator);
            return untouched;
        }
        at += page.size;
        if (page.ends_packet) {
            if (!page.ends_on_packet or at - head.size <= plain_tags) {
                start.deinit(allocator);
                return untouched;
            }
            const sequence = std.mem.readInt(u32, start.items[18..22], .little) +% 1;
            const tags = emptyTags(head.serial, sequence);
            try start.appendSlice(allocator, &tags);
            return .{ .prefix = try start.toOwnedSlice(allocator), .skip = at };
        }
    }
    return error.TooMuchData;
}

const tags_packet_len = 8 + 4 + 4 + 4;

/// A page holding a valid OpusTags packet with no tags.
fn emptyTags(serial: [4]u8, sequence: u32) [27 + 1 + tags_packet_len]u8 {
    var page: [27 + 1 + tags_packet_len]u8 = undefined;
    @memcpy(page[0..6], "OggS\x00\x00");
    @memset(page[6..14], 0); // granule position
    @memcpy(page[14..18], &serial);
    std.mem.writeInt(u32, page[18..22], sequence, .little);
    @memset(page[22..26], 0); // checksum, below
    page[26] = 1;
    page[27] = tags_packet_len;
    const packet = page[28..];
    @memcpy(packet[0..8], "OpusTags");
    std.mem.writeInt(u32, packet[8..12], 4, .little);
    @memcpy(packet[12..16], "lull");
    std.mem.writeInt(u32, packet[16..20], 0, .little);
    std.mem.writeInt(u32, page[22..26], oggCrc(&page), .little);
    return page;
}

fn oggCrc(bytes: []const u8) u32 {
    var crc: u32 = 0;
    for (bytes) |byte| {
        crc ^= @as(u32, byte) << 24;
        for (0..8) |_| crc = if (crc & 0x8000_0000 != 0) (crc << 1) ^ 0x04C1_1DB7 else crc << 1;
    }
    return crc;
}

test "page checksums match a real encoder" {
    const file = @embedFile("noise.opus");
    var page: [4096]u8 = undefined;
    const size = 27 + @as(usize, file[26]) + @as(usize, file[27]);
    @memcpy(page[0..size], file[0..size]);
    const stored = page[22..26].*;
    @memset(page[22..26], 0);
    var got: [4]u8 = undefined;
    std.mem.writeInt(u32, &got, oggCrc(page[0..size]), .little);
    try std.testing.expectEqual(stored, got);
}

test "inside means whole folder names" {
    try std.testing.expect(isInside("/m/a.opus", "/m"));
    try std.testing.expect(isInside("/m/a.opus", "/m/"));
    try std.testing.expect(isInside("/m", "/m"));
    try std.testing.expect(!isInside("/music/a.opus", "/m"));
    try std.testing.expect(!isInside("/other/a.opus", "/m"));
}
