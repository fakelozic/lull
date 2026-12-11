//! Finds focus sounds. Only ever reads.

const std = @import("std");
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const media = @import("media.zig");
const linux = std.os.linux;

/// A list of paths, owned.
pub const List = struct {
    paths: std.ArrayList([]u8) = .empty,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *List) void {
        for (self.paths.items) |p| self.allocator.free(p);
        self.paths.deinit(self.allocator);
    }
};

/// The first `most` Opus files directly inside `folder`, by name.
/// It keeps only that many while it reads, so a folder of 150,000 files costs no more memory.
pub fn list(allocator: std.mem.Allocator, folder: []const u8, most: usize) why.Error!List {
    var out: List = .{ .allocator = allocator };
    errdefer out.deinit();
    const dir_path = sys.Path.from(folder) catch return why.fail(.track, "{s}: the name is too long", .{folder});
    const dir = sys.open(dir_path.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0) catch |e|
        return why.fail(.track, "{s}: {s}", .{ folder, describe(e) });
    defer sys.close(dir);
    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const n = sys.check(linux.getdents64(dir, &buf, buf.len)) catch |e| return why.fail(.track, "{s}: {s}", .{ folder, describe(e) });
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const entry: *align(1) linux.dirent64 = @ptrCast(&buf[at]);
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[at + @offsetOf(linux.dirent64, "name")])), 0);
            at += entry.reclen;
            if (!isOpus(name)) continue;
            const full = out.paths.items.len >= most;
            // Sorted, so the last kept is the largest name.
            if (full and (most == 0 or !lessName(name, baseName(out.paths.items[out.paths.items.len - 1])))) continue;
            const path = sys.Path.join(&.{ folder, name }) catch continue;
            // Follows links, like Rust's is_file.
            const meta = sys.stat(path.z(), true) catch continue;
            if (meta.kind != .file) continue;
            if (full) allocator.free(out.paths.pop().?);
            const copy = allocator.dupe(u8, path.slice()) catch return why.fail(.track, "out of memory", .{});
            var index: usize = out.paths.items.len;
            while (index > 0 and lessName(name, baseName(out.paths.items[index - 1]))) index -= 1;
            out.paths.insert(allocator, index, copy) catch {
                allocator.free(copy);
                return why.fail(.track, "out of memory", .{});
            };
        }
    }
    return out;
}

fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn lessName(a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn isOpus(name: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return false;
    // A name that is only an extension, like ".opus", has no stem: Rust's extension() says none.
    if (dot == 0) return false;
    return std.ascii.eqlIgnoreCase(name[dot + 1 ..], "opus");
}

fn describe(e: anyerror) []const u8 {
    return switch (e) {
        error.NotFound => "No such file or directory (os error 2)",
        error.Failed => @tagName(sys.last),
        else => @errorName(e),
    };
}

/// The name people see: the file name without its extension or control characters.
/// A file name must not be able to send escape codes to the terminal.
pub fn title(buf: []u8, path: []const u8) []const u8 {
    var stem = baseName(path);
    if (std.mem.findScalarLast(u8, stem, '.')) |dot| {
        if (dot > 0) stem = stem[0..dot];
    }
    var len: usize = 0;
    var i: usize = 0;
    while (i < stem.len) {
        const width = std.unicode.utf8ByteSequenceLength(stem[i]) catch 1;
        const piece_end = @min(i + width, stem.len);
        const piece = stem[i..piece_end];
        const valid = piece.len == width and std.unicode.utf8ValidateSlice(piece);
        // Invalid bytes become U+FFFD, as Rust's to_string_lossy does.
        const out_piece: []const u8 = if (!valid) "\u{FFFD}" else piece;
        const advance: usize = if (valid) width else 1;
        const cp: u21 = if (valid) (std.unicode.utf8Decode(piece) catch 0xFFFD) else 0xFFFD;
        i += advance;
        if (isControl(cp)) continue;
        if (len + out_piece.len > buf.len) break;
        @memcpy(buf[len..][0..out_piece.len], out_piece);
        len += out_piece.len;
    }
    return buf[0..len];
}

/// Unicode's Cc category, as Rust's char::is_control.
fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

/// Picks what to open: the file asked for, else the saved one if it still exists, else the first
/// found. Writes the chosen path into `out`.
pub fn choose(out: *sys.Path, asked: ?[]const u8, saved: ?[]const u8, music: []const u8) why.Error!void {
    if (asked) |path| {
        var buf: [4096]u8 = undefined;
        const real = media.realPath(path, &buf) catch |e| return why.fail(.track, "{s}: {s}", .{ path, describe(e) });
        out.* = sys.Path.from(real) catch unreachable;
        return;
    }
    if (saved) |path| {
        if (sys.Path.from(path)) |p| {
            if (sys.stat(p.z(), true)) |meta| {
                if (meta.kind == .file) {
                    out.* = p;
                    return;
                }
            } else |_| {}
        } else |_| {}
    }
    var found = try list(std.heap.c_allocator, music, 1);
    defer found.deinit();
    if (found.paths.items.len == 0) return why.fail(.track, "there are no .opus files in {s}", .{music});
    out.* = sys.Path.from(found.paths.items[0]) catch unreachable;
}

/// A name split the way the window and media widget show it: the sound, then what tells it apart.
pub const Headline = struct { title: []const u8, detail: []const u8 };

/// "Rain on Window with Thunder (8h)" gives "Rain on Window" and "with thunder". The detail is
/// written into `buf`, lowercased.
pub fn headline(name: []const u8, buf: []u8) Headline {
    var text = std.mem.trim(u8, name, " \t");
    // A note like "(8h)" at the end repeats what the length already says.
    if (text.len > 0 and text[text.len - 1] == ')') {
        if (std.mem.findLast(u8, text, " (")) |open| text = std.mem.trimEnd(u8, text[0..open], " \t");
    }
    const separators = [_][2][]const u8{ .{ " with ", "with " }, .{ " - ", "" }, .{ " \u{2013} ", "" }, .{ ", ", "" } };
    for (separators) |pair| {
        const at = std.mem.find(u8, text, pair[0]) orelse continue;
        if (at == 0) continue;
        const rest = text[at + pair[0].len ..];
        const len = @min(pair[1].len + rest.len, buf.len);
        @memcpy(buf[0..@min(pair[1].len, len)], pair[1][0..@min(pair[1].len, len)]);
        if (len > pair[1].len) {
            for (buf[pair[1].len..len], rest[0 .. len - pair[1].len]) |*out, c| out.* = std.ascii.toLower(c);
        }
        return .{ .title = text[0..at], .detail = buf[0..len] };
    }
    return .{ .title = text, .detail = "" };
}

const testing = std.testing;
const private_file = @import("zui").os.private_file;

test "names split into the sound and what tells it apart" {
    var buf: [64]u8 = undefined;
    const cases = [_][3][]const u8{
        .{ "Rain on Window with Thunder (8h)", "Rain on Window", "with thunder" },
        .{ "Ocean - Night", "Ocean", "night" },
        .{ "Brown noise", "Brown noise", "" },
        .{ "(8h)", "(8h)", "" },
    };
    for (cases) |case| {
        const got = headline(case[0], &buf);
        try testing.expectEqualStrings(case[1], got.title);
        try testing.expectEqualStrings(case[2], got.detail);
    }
}

test "listing keeps only the first few by name" {
    const folder = try private_file.testing_dir.make("track-list");
    defer private_file.testing_dir.removeTree(folder.slice()) catch {};
    for ([_][]const u8{ "d.opus", "a.OPUS", "c.opus", "b.opus", "notes.txt" }) |name| {
        const p = try sys.Path.join(&.{ folder.slice(), name });
        try private_file.replace(p.slice(), "");
    }
    var two = try list(testing.allocator, folder.slice(), 2);
    defer two.deinit();
    try testing.expectEqual(@as(usize, 2), two.paths.items.len);
    try testing.expectEqualStrings("a.OPUS", baseName(two.paths.items[0]));
    try testing.expectEqualStrings("b.opus", baseName(two.paths.items[1]));
    var all = try list(testing.allocator, folder.slice(), 9);
    defer all.deinit();
    try testing.expectEqual(@as(usize, 4), all.paths.items.len);
}

test "titles cannot inject terminal codes" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Rain[2J", title(&buf, "/m/Rain\x1b[2J.opus"));
    try testing.expectEqualStrings("Rain \u{FFFD}", title(&buf, "/m/Rain \xff.opus"));
}
