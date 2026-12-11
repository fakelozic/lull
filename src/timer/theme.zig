//! Whether the desktop is dark or light, live. The glass follows it. Taken from the Zig tomat.

const std = @import("std");
const sys = @import("zui").os.sys;
const linux = std.os.linux;

pub const Look = enum {
    /// For a dark desktop.
    smoked,
    /// For a light desktop.
    light,
};

/// No real colour file comes near this. It bounds what a bad one can cost.
const limit = 1024 * 1024;

/// The look for the desktop's current colours. KDE's own default is light.
pub fn current(config: []const u8) Look {
    for ([_][]const u8{ "kdeglobals", "kdedefaults/kdeglobals" }) |name| {
        const path = sys.Path.join(&.{ config, name }) catch continue;
        if (lookIn(path.z())) |look| return look;
    }
    return .light;
}

/// The look a colour file gives, read into memory sized to the file and given back at once, so
/// nothing stays behind for the hours a timer runs. A pipe or a device could block forever, so
/// only a regular file is read.
fn lookIn(path: [*:0]const u8) ?Look {
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true }, 0) catch return null;
    defer sys.close(fd);
    const s = sys.fstat(fd) catch return null;
    if (s.kind != .file) return null;
    const size: usize = @intCast(@min(s.size, limit));
    if (size == 0) return null;
    const buf = std.heap.page_allocator.alloc(u8, size) catch return null;
    defer std.heap.page_allocator.free(buf);
    var len: usize = 0;
    while (len < buf.len) {
        const got = sys.read(fd, buf[len..]) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return null,
        };
        if (got == 0) break;
        len += got;
    }
    return lookOf(buf[0..len]);
}

/// The look for the window background in a `kdeglobals` text.
pub fn lookOf(text: []const u8) ?Look {
    var in_window = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r\x0b\x0c");
        if (line.len > 0 and line[0] == '[') {
            in_window = std.mem.eql(u8, line, "[Colors:Window]");
        } else if (in_window and std.mem.startsWith(u8, line, "BackgroundNormal=")) {
            const c = rgb(line["BackgroundNormal=".len..]) orelse return null;
            const r: f32 = @floatFromInt(c[0]);
            const g: f32 = @floatFromInt(c[1]);
            const b: f32 = @floatFromInt(c[2]);
            const brightness = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            return if (brightness > 127.5) .light else .smoked;
        }
    }
    return null;
}

fn rgb(value: []const u8) ?[3]u8 {
    if (value.len > 0 and value[0] == '#') {
        var hex = value[1..];
        // KDE also writes #AARRGGBB.
        if (hex.len == 8) hex = hex[2..];
        if (hex.len != 6) return null;
        const n = std.fmt.parseInt(u32, hex, 16) catch return null;
        return .{ @truncate(n >> 16), @truncate(n >> 8), @truncate(n) };
    }
    var parts = std.mem.splitScalar(u8, value, ',');
    var out: [3]u8 = undefined;
    for (&out) |*part| {
        const text = std.mem.trim(u8, parts.next() orelse return null, " \t\r\n");
        part.* = std.fmt.parseInt(u8, text, 10) catch return null;
    }
    return out;
}

/// Notices when KDE's colour file changes, without polling.
/// KDE replaces the file by renaming over it, so the folder is watched, not the file.
pub const Watch = struct {
    fd: ?sys.fd_t,

    /// Watches the config folder. Without inotify, the theme just stays as it was at start.
    pub fn init(config: []const u8) Watch {
        const fd: sys.fd_t = @intCast(sys.check(linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC)) catch return .{ .fd = null });
        const events = linux.IN.MOVED_TO | linux.IN.CLOSE_WRITE | linux.IN.DELETE;
        var watching = false;
        const folders = [_][]const []const u8{ &.{config}, &.{ config, "kdedefaults" } };
        for (folders) |parts| {
            const path = sys.Path.join(parts) catch continue;
            if (sys.check(linux.inotify_add_watch(fd, path.z(), events))) |_| watching = true else |_| {}
        }
        if (!watching) {
            sys.close(fd);
            return .{ .fd = null };
        }
        return .{ .fd = fd };
    }

    pub fn deinit(self: *Watch) void {
        if (self.fd) |fd| sys.close(fd);
        self.fd = null;
    }

    /// Takes every waiting event. True if any of them was about the colour file.
    pub fn changed(self: *const Watch) bool {
        const fd = self.fd orelse return false;
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        var seen = false;
        while (true) {
            const n = sys.read(fd, &buf) catch |err| switch (err) {
                error.Interrupted => continue,
                else => return seen,
            };
            if (n == 0) return seen;
            var at: usize = 0;
            while (at + @sizeOf(linux.inotify_event) <= n) {
                const event: *align(1) const linux.inotify_event = @ptrCast(&buf[at]);
                const name_start = at + @sizeOf(linux.inotify_event);
                const name = std.mem.sliceTo(buf[name_start..@min(name_start + event.len, n)], 0);
                if (event.mask & linux.IN.Q_OVERFLOW != 0 or std.mem.eql(u8, name, "kdeglobals")) seen = true;
                at = name_start + event.len;
            }
        }
    }
};

const testing = std.testing;

fn file(buf: []u8, value: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "[Colors:Window]\nBackgroundNormal={s}\n", .{value}) catch unreachable;
}

test "reads Breeze dark and light" {
    var buf: [128]u8 = undefined;
    try testing.expectEqual(@as(?Look, .smoked), lookOf(file(&buf, "32,35,38")));
    try testing.expectEqual(@as(?Look, .light), lookOf(file(&buf, "239,240,241")));
    try testing.expectEqual(@as(?Look, .light), lookOf(file(&buf, "239,240,241,255")));
    try testing.expectEqual(@as(?Look, .light), lookOf(file(&buf, "#eff0f1")));
    try testing.expectEqual(@as(?Look, .smoked), lookOf(file(&buf, "#ff17191a")));
}

test "only the window group counts" {
    const text = "[Colors:View]\nBackgroundNormal=255,255,255\n" ++
        "[Colors:Window][Inactive]\nBackgroundNormal=250,250,250\n" ++
        "[Colors:Window]\nBackgroundNormal=20,20,20\n";
    try testing.expectEqual(@as(?Look, .smoked), lookOf(text));
}

test "garbage is no answer" {
    var buf: [128]u8 = undefined;
    for ([_][]const u8{ "", "red", "300,1,1", "#12", "#zzzzzz", "1,2" }) |value| {
        try testing.expectEqual(@as(?Look, null), lookOf(file(&buf, value)));
    }
}

test "sees a rename over the file and ignores others" {
    const pf = @import("zui").os.private_file;
    const folder = try pf.testing_dir.make("watch");
    defer pf.testing_dir.removeTree(folder.slice()) catch {};
    var watch: Watch = .init(folder.slice());
    defer watch.deinit();
    try pf.replace((try sys.Path.join(&.{ folder.slice(), "otherrc" })).slice(), "x");
    // `replace` itself renames a .tmp over the target, which is how KDE writes too.
    const other = watch.changed();
    try pf.replace((try sys.Path.join(&.{ folder.slice(), "kdeglobals" })).slice(), "x");
    const ours = watch.changed();
    try testing.expect(!other);
    try testing.expect(ours);
}

test "reads the colour file from the config folder, falling back to KDE's defaults, then light" {
    const pf = @import("zui").os.private_file;
    const folder = try pf.testing_dir.make("theme");
    defer pf.testing_dir.removeTree(folder.slice()) catch {};
    try testing.expectEqual(Look.light, current(folder.slice()));
    const defaults = try sys.Path.join(&.{ folder.slice(), "kdedefaults" });
    try sys.makePath(defaults.slice(), 0o700);
    try pf.replace((try sys.Path.join(&.{ defaults.slice(), "kdeglobals" })).slice(), "[Colors:Window]\nBackgroundNormal=20,20,20\n");
    try testing.expectEqual(Look.smoked, current(folder.slice()));
    try pf.replace((try sys.Path.join(&.{ folder.slice(), "kdeglobals" })).slice(), "[Colors:Window]\nBackgroundNormal=239,240,241\n");
    try testing.expectEqual(Look.light, current(folder.slice()));
}
