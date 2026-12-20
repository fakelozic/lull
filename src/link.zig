//! What the sound process and the window say to each other, one line per message, over a private
//! socket pair. Pure. There is no path in it: the window picks a sound by its place in the list it
//! was sent, so it can't make the sound process open anything else.

const std = @import("std");
const rate = @import("timecode.zig").rate;
const visual = @import("visual/ripples.zig");
const plan = @import("timer/plan.zig");
const Phase = @import("timer/timer.zig").Phase;

pub const Levels = visual.Levels;
pub const bands = visual.bands;

/// Longest line either side accepts.
pub const max_line = 64 * 1024;

/// What the sound is doing. The numbers are the wire format.
pub const Playback = enum(u8) {
    /// Nothing to play.
    empty,
    paused,
    playing,
    /// Wants to play, but there is no device or server. Retrying.
    waiting,
};

/// Why the second line shows a message instead of the sound's description. The numbers are the wire format.
pub const Problem = enum(u8) {
    none,
    /// No device is connected.
    no_device,
    /// The sound server doesn't answer.
    no_server,
    /// The sound can't be read.
    unreadable,
    /// The last sound is gone, so another was opened.
    missing,
    /// The music folder has no sounds.
    no_sounds,
};

/// A snapshot for the window.
pub const Status = struct {
    playback: Playback = .empty,
    problem: Problem = .none,
    /// Position in seconds.
    seconds: u64 = 0,
    /// Length in seconds.
    total: u64 = 0,
    /// 0-100.
    volume: u8 = 0,
    /// The last request number handled. The window ignores snapshots older than its last request,
    /// so a slider never jumps back under the pointer.
    handled: u64 = 0,

    pub fn eql(a: Status, b: Status) bool {
        return std.meta.eql(a, b);
    }
};

/// One row of the Sounds list.
pub const Sound = struct {
    /// The display name. No control characters.
    name: []const u8,
    /// Length in seconds. 0 means it can't be played.
    seconds: u64,
    /// The one that is open. By file, since two files can share a name.
    current: bool,
};

/// The rows of a Sounds line, read one at a time without copying.
pub const Rows = struct {
    rest: ?[]const u8,

    /// The next row, or null at the end. A malformed row ends the list.
    pub fn next(self: *Rows) ?Sound {
        const text = self.rest orelse return null;
        var parts = std.mem.splitScalar(u8, text, '\t');
        const seconds = std.fmt.parseInt(u64, parts.next() orelse return self.end(), 10) catch return self.end();
        const current = std.mem.eql(u8, parts.next() orelse return self.end(), "1");
        const name = parts.next() orelse return self.end();
        self.rest = if (parts.index) |at| text[at..] else null;
        return .{ .name = name, .seconds = seconds, .current = current };
    }

    fn end(self: *Rows) ?Sound {
        self.rest = null;
        return null;
    }
};

/// A running timer, as the window shows it.
pub const Timer = struct {
    phase: Phase,
    paused: bool,
    /// Seconds left in this phase, rounded up.
    seconds: u32,
    /// The phase's whole length in seconds, for the bar under the time.
    total: u32,
    /// The minutes of the break to come, or null in the break: after it, the timer stops.
    next: ?u16,
};

/// The timer, or none.
pub const TimerView = union(enum) {
    off,
    on: Timer,

    pub fn eql(a: TimerView, b: TimerView) bool {
        return std.meta.eql(a, b);
    }
};

/// The longest phase there is, in seconds: 999 minutes.
const most_phase: u32 = @as(u32, plan.most) * 60;

/// Longer than any sound lasts (136 years). Times past it are refused when read, so everything
/// that works with times, the window's sliders and seeks included, can count on them fitting.
pub const most_seconds: u64 = 1 << 32;

/// The window's size in logical pixels.
pub const window_width: u32 = 440;
pub const window_height: u32 = 470;

/// Bytes of pixels a window keeps when it draws at `scale` (in 120ths): two shared buffers for
/// the compositor. Each frame redraws in the buffer itself what that buffer missed (zui's buffer
/// age), so there is no third copy, as there was before zui. Both processes size memory with
/// this, so they agree on it.
pub fn pixelBytes(scale: u32) usize {
    const w: usize = (window_width * scale + 60) / 120;
    const h: usize = (window_height * scale + 60) / 120;
    return w * h * 4 * 2;
}

/// From the sound process to the window.
pub const ToWindow = union(enum) {
    status: Status,
    /// The open sound's name.
    title: []const u8,
    /// The list behind the Sounds button. `list` says which list a `Request.open` row is from.
    sounds: struct { list: u64, rows: Rows },
    /// Levels, to show once `delay_ms` has passed and they are heard.
    levels: struct { delay_ms: u16, levels: Levels },
    /// More bytes the window may keep for pixels. A grant only ever grows.
    grant: usize,
    /// The timer's three slots and whether it leads the sound.
    timer_plan: plan.Saved,
    /// The timer: sent when it changes, which is once a second while it counts.
    timer_state: TimerView,
    /// Open the Timer drawer (`lull --timer`).
    open_timer,

    /// Reads a line without its newline. Null if malformed. Strings point into `line`.
    pub fn decode(line: []const u8) ?ToWindow {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const kind = parts.next() orelse return null;
        if (std.mem.eql(u8, kind, "S")) {
            var s: Status = .{};
            s.playback = std.enums.fromInt(Playback, number(u8, parts.next()) orelse return null) orelse return null;
            s.problem = std.enums.fromInt(Problem, number(u8, parts.next()) orelse return null) orelse return null;
            s.seconds = number(u64, parts.next()) orelse return null;
            s.total = number(u64, parts.next()) orelse return null;
            if (s.seconds > most_seconds or s.total > most_seconds) return null;
            s.volume = number(u8, parts.next()) orelse return null;
            if (s.volume > 100) return null;
            s.handled = number(u64, parts.next()) orelse return null;
            if (parts.next() != null) return null;
            return .{ .status = s };
        }
        if (std.mem.eql(u8, kind, "T")) {
            const title = parts.next() orelse return null;
            if (parts.next() != null) return null;
            return .{ .title = title };
        }
        if (std.mem.eql(u8, kind, "M")) {
            const list = number(u64, parts.next()) orelse return null;
            const rest: ?[]const u8 = if (parts.index) |at| line[at..] else null;
            return .{ .sounds = .{ .list = list, .rows = .{ .rest = rest } } };
        }
        if (std.mem.eql(u8, kind, "G")) {
            const bytes = number(usize, parts.next()) orelse return null;
            if (parts.next() != null) return null;
            return .{ .grant = bytes };
        }
        if (std.mem.eql(u8, kind, "P")) {
            const slots = plan.Slots.parse(parts.next() orelse return null) orelse return null;
            const link_sound = flag(parts.next()) orelse return null;
            if (parts.next() != null) return null;
            return .{ .timer_plan = .{ .slots = slots, .link_sound = link_sound } };
        }
        if (std.mem.eql(u8, kind, "C")) {
            const phase_word = parts.next() orelse return null;
            if (std.mem.eql(u8, phase_word, "off")) {
                if (parts.next() != null) return null;
                return .{ .timer_state = .off };
            }
            const phase: Phase = if (std.mem.eql(u8, phase_word, "focus")) .focus else if (std.mem.eql(u8, phase_word, "break")) .rest else return null;
            const paused = flag(parts.next()) orelse return null;
            const seconds = number(u32, parts.next()) orelse return null;
            const total = number(u32, parts.next()) orelse return null;
            if (total == 0 or total > most_phase or seconds > total) return null;
            const next_word = parts.next() orelse return null;
            const next: ?u16 = if (std.mem.eql(u8, next_word, "stop")) null else number(u16, next_word) orelse return null;
            if (next) |minutes| if (minutes == 0 or minutes > plan.most or phase != .focus) return null;
            if (next == null and phase == .focus) return null;
            if (parts.next() != null) return null;
            return .{ .timer_state = .{ .on = .{ .phase = phase, .paused = paused, .seconds = seconds, .total = total, .next = next } } };
        }
        if (std.mem.eql(u8, kind, "O")) {
            if (parts.next() != null) return null;
            return .open_timer;
        }
        if (std.mem.eql(u8, kind, "L")) {
            const delay_ms = number(u16, parts.next()) orelse return null;
            const hex = parts.next() orelse return null;
            if (parts.next() != null or hex.len != (bands + 1) * 3) return null;
            var values: [bands + 1]f32 = undefined;
            for (&values, 0..) |*value, i| {
                const step = std.fmt.parseInt(u16, hex[i * 3 ..][0..3], 16) catch return null;
                value.* = @as(f32, @floatFromInt(step)) / 4095.0 * 1.3;
            }
            var levels: Levels = .{ .bass = values[bands] };
            @memcpy(&levels.bands, values[0..bands]);
            return .{ .levels = .{ .delay_ms = delay_ms, .levels = levels } };
        }
        return null;
    }
};

/// Writes one Status line, newline included.
pub fn writeStatus(out: *std.Io.Writer, s: Status) std.Io.Writer.Error!void {
    try out.print("S\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\n", .{ @backingInt(s.playback), @backingInt(s.problem), s.seconds, s.total, s.volume, s.handled });
}

/// Writes one Grant line, newline included.
pub fn writeGrant(out: *std.Io.Writer, bytes: usize) std.Io.Writer.Error!void {
    try out.print("G\t{d}\n", .{bytes});
}

/// Writes one timer Plan line, newline included.
pub fn writeTimerPlan(out: *std.Io.Writer, saved: plan.Saved) std.Io.Writer.Error!void {
    try out.print("P\t{f}\t{d}\n", .{ saved.slots, @intFromBool(saved.link_sound) });
}

/// Writes one timer state (Clock) line, newline included.
pub fn writeTimerState(out: *std.Io.Writer, view: TimerView) std.Io.Writer.Error!void {
    const t = switch (view) {
        .off => return out.writeAll("C\toff\n"),
        .on => |t| t,
    };
    const phase = if (t.phase == .focus) "focus" else "break";
    try out.print("C\t{s}\t{d}\t{d}\t{d}\t", .{ phase, @intFromBool(t.paused), t.seconds, t.total });
    if (t.next) |minutes| try out.print("{d}\n", .{minutes}) else try out.writeAll("stop\n");
}

/// Writes one Open-timer line, newline included.
pub fn writeOpenTimer(out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.writeAll("O\n");
}

/// Writes one Title line, newline included.
pub fn writeTitle(out: *std.Io.Writer, title: []const u8) std.Io.Writer.Error!void {
    try out.writeAll("T\t");
    try oneLine(out, title);
    try out.writeAll("\n");
}

/// Starts a Sounds line. Add rows with `writeRow`, then end it with a newline.
pub fn writeSoundsStart(out: *std.Io.Writer, list: u64) std.Io.Writer.Error!void {
    try out.print("M\t{d}", .{list});
}

/// Adds a row if it fits under `max_line`, so a huge folder can't make a line the window refuses.
/// False once the line is full.
pub fn writeRow(out: *std.Io.Writer, line_start: usize, sound: Sound) bool {
    var buf: [600]u8 = undefined;
    var row: std.Io.Writer = .fixed(&buf);
    row.print("\t{d}\t{d}\t", .{ sound.seconds, @intFromBool(sound.current) }) catch return false;
    oneLine(&row, sound.name) catch return false;
    const bytes = row.buffered();
    if (out.end - line_start + bytes.len >= max_line) return false;
    out.writeAll(bytes) catch return false;
    return true;
}

/// Writes one Levels line, newline included.
pub fn writeLevels(out: *std.Io.Writer, delay_ms: u16, levels: Levels) std.Io.Writer.Error!void {
    try out.print("L\t{d}\t", .{delay_ms});
    for (levels.bands ++ [1]f32{levels.bass}) |value| {
        const step: u16 = @intFromFloat(std.math.clamp(value, 0, 1.3) / 1.3 * 4095.0);
        try out.print("{x:0>3}", .{step});
    }
    try out.writeAll("\n");
}

/// What the person asked for in the window.
pub const Request = union(enum) {
    /// The window is up.
    hello,
    /// Start or stop, stated outright so a repeated message is harmless.
    set_playing: bool,
    /// Go to this second.
    seek: u64,
    /// 0-100.
    volume: u8,
    /// Send the sounds list.
    list,
    /// Open a row of the list that was on screen when it was pressed.
    open: struct { list: u64, row: usize },
    /// Start or stop sending levels.
    watch: bool,
    /// The person closed the window. lull carries on in the tray.
    closed,
    /// Ctrl+Q: fade out and quit.
    quit,
    /// The window gained or lost focus, so a tray click knows whether to hide it or raise it.
    focused: bool,
    /// Keep these slots: a field was edited.
    timer_save: plan.Slots,
    /// Start this slot's focus.
    timer_start: plan.Slot,
    timer_pause,
    timer_resume,
    timer_stop,
    /// Whether the timer leads the sound.
    timer_link: bool,

    /// One line, newline included, carrying the request's number.
    pub fn encode(self: Request, buf: *[64]u8, request_number: u64) []const u8 {
        return switch (self) {
            .hello => std.fmt.bufPrint(buf, "{d} hello\n", .{request_number}),
            .set_playing => |on| std.fmt.bufPrint(buf, "{d} play {d}\n", .{ request_number, @intFromBool(on) }),
            .seek => |seconds| std.fmt.bufPrint(buf, "{d} seek {d}\n", .{ request_number, seconds }),
            .volume => |percent| std.fmt.bufPrint(buf, "{d} volume {d}\n", .{ request_number, percent }),
            .list => std.fmt.bufPrint(buf, "{d} list\n", .{request_number}),
            .open => |o| std.fmt.bufPrint(buf, "{d} open {d}:{d}\n", .{ request_number, o.list, o.row }),
            .watch => |on| std.fmt.bufPrint(buf, "{d} watch {d}\n", .{ request_number, @intFromBool(on) }),
            .closed => std.fmt.bufPrint(buf, "{d} closed\n", .{request_number}),
            .quit => std.fmt.bufPrint(buf, "{d} quit\n", .{request_number}),
            .focused => |on| std.fmt.bufPrint(buf, "{d} focused {d}\n", .{ request_number, @intFromBool(on) }),
            .timer_save => |s| std.fmt.bufPrint(buf, "{d} timer_save {f},{f},{f}\n", .{ request_number, s.slot[0], s.slot[1], s.slot[2] }),
            .timer_start => |s| std.fmt.bufPrint(buf, "{d} timer_start {f}\n", .{ request_number, s }),
            .timer_pause => std.fmt.bufPrint(buf, "{d} timer_pause\n", .{request_number}),
            .timer_resume => std.fmt.bufPrint(buf, "{d} timer_resume\n", .{request_number}),
            .timer_stop => std.fmt.bufPrint(buf, "{d} timer_stop\n", .{request_number}),
            .timer_link => |on| std.fmt.bufPrint(buf, "{d} timer_link {d}\n", .{ request_number, @intFromBool(on) }),
        } catch unreachable;
    }

    pub const Numbered = struct { number: u64, request: Request };

    /// Reads a line without its newline. Null if malformed or out of range.
    pub fn decode(line: []const u8) ?Numbered {
        var parts = std.mem.splitScalar(u8, line, ' ');
        const n = number(u64, parts.next()) orelse return null;
        const name = parts.next() orelse return null;
        const value = parts.next();
        if (parts.next() != null) return null;
        const eq = std.mem.eql;
        const request: Request = if (eq(u8, name, "hello") and value == null)
            .hello
        else if (eq(u8, name, "list") and value == null)
            .list
        else if (eq(u8, name, "closed") and value == null)
            .closed
        else if (eq(u8, name, "quit") and value == null)
            .quit
        else if (eq(u8, name, "timer_pause") and value == null)
            .timer_pause
        else if (eq(u8, name, "timer_resume") and value == null)
            .timer_resume
        else if (eq(u8, name, "timer_stop") and value == null)
            .timer_stop
        else if (eq(u8, name, "timer_link"))
            .{ .timer_link = flag(value) orelse return null }
        else if (eq(u8, name, "timer_start"))
            .{ .timer_start = slotOf(value orelse return null) orelse return null }
        else if (eq(u8, name, "timer_save")) blk: {
            var slots: plan.Slots = undefined;
            var words = std.mem.splitScalar(u8, value orelse return null, ',');
            for (&slots.slot) |*one| one.* = slotOf(words.next() orelse return null) orelse return null;
            if (words.next() != null) return null;
            break :blk .{ .timer_save = slots };
        } else if (eq(u8, name, "focused"))
            .{ .focused = flag(value) orelse return null }
        else if (eq(u8, name, "play"))
            .{ .set_playing = flag(value) orelse return null }
        else if (eq(u8, name, "watch"))
            .{ .watch = flag(value) orelse return null }
        else if (eq(u8, name, "seek")) blk: {
            const seconds = number(u64, value) orelse return null;
            _ = std.math.mul(u64, seconds, rate) catch return null;
            break :blk .{ .seek = seconds };
        } else if (eq(u8, name, "volume")) blk: {
            const percent = number(u8, value) orelse return null;
            if (percent > 100) return null;
            break :blk .{ .volume = percent };
        } else if (eq(u8, name, "open")) blk: {
            const text = value orelse return null;
            const colon = std.mem.findScalar(u8, text, ':') orelse return null;
            break :blk .{ .open = .{
                .list = number(u64, text[0..colon]) orelse return null,
                .row = number(usize, text[colon + 1 ..]) orelse return null,
            } };
        } else return null;
        return .{ .number = n, .request = request };
    }
};

fn flag(value: ?[]const u8) ?bool {
    const text = value orelse return null;
    if (std.mem.eql(u8, text, "0")) return false;
    if (std.mem.eql(u8, text, "1")) return true;
    return null;
}

/// `25/5`, digits only, both from 1 to 999 minutes.
fn slotOf(text: []const u8) ?plan.Slot {
    const slash = std.mem.findScalar(u8, text, '/') orelse return null;
    return plan.Slot.init(number(u16, text[0..slash]) orelse return null, number(u16, text[slash + 1 ..]) orelse return null);
}

/// Digits only: no sign, no spaces, no underscores.
fn number(comptime T: type, text: ?[]const u8) ?T {
    const digits = text orelse return null;
    if (digits.len == 0) return null;
    for (digits) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(T, digits, 10) catch null;
}

/// Writes `text` with control characters left out and bytes that are not UTF-8 as U+FFFD, so a
/// name can never break a line or the font.
pub fn oneLine(out: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const width = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            try out.writeAll("\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + width > text.len or !std.unicode.utf8ValidateSlice(text[i..][0..width])) {
            try out.writeAll("\u{FFFD}");
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(text[i..][0..width]) catch 0xFFFD;
        if (!(cp < 0x20 or (cp >= 0x7f and cp < 0xa0))) try out.writeAll(text[i..][0..width]);
        i += width;
    }
}

const testing = std.testing;

fn roundTrip(message: ToWindow) !ToWindow {
    const S = struct {
        var buf: [4096]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&S.buf);
    switch (message) {
        .status => |s| try writeStatus(&w, s),
        .title => |t| try writeTitle(&w, t),
        .levels => |l| try writeLevels(&w, l.delay_ms, l.levels),
        .grant => |bytes| try writeGrant(&w, bytes),
        .timer_plan => |saved| try writeTimerPlan(&w, saved),
        .timer_state => |view| try writeTimerState(&w, view),
        .open_timer => try writeOpenTimer(&w),
        .sounds => unreachable,
    }
    const line = w.buffered();
    try testing.expect(line[line.len - 1] == '\n');
    return ToWindow.decode(line[0 .. line.len - 1]) orelse error.Lost;
}

test "every message survives the trip" {
    try testing.expectEqual(@as(usize, 1320 * 1410 * 4 * 2), (try roundTrip(.{ .grant = pixelBytes(360) })).grant);
    const title = try roundTrip(.{ .title = "Rain on Window \u{2602} (8h)" });
    try testing.expectEqualStrings("Rain on Window \u{2602} (8h)", title.title);
    for (std.enums.values(Playback)) |playback| for (std.enums.values(Problem)) |problem| {
        const s: Status = .{ .playback = playback, .problem = problem, .seconds = 5, .total = 9, .volume = 45, .handled = 7 };
        try testing.expect((try roundTrip(.{ .status = s })).status.eql(s));
    };
    var levels: Levels = .{ .bass = 0.7 };
    for (&levels.bands, 0..) |*b, i| b.* = @as(f32, @floatFromInt(i)) / 20.0;
    const got = (try roundTrip(.{ .levels = .{ .delay_ms = 300, .levels = levels } })).levels;
    try testing.expectEqual(@as(u16, 300), got.delay_ms);
    for (got.levels.bands, levels.bands) |a, b| try testing.expect(@abs(a - b) < 0.001);
}

test "the sounds list survives the trip, and an empty one too" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeSoundsStart(&w, 2);
    try testing.expect(writeRow(&w, 0, .{ .name = "Rain", .seconds = 28_813, .current = true }));
    try testing.expect(writeRow(&w, 0, .{ .name = "", .seconds = 0, .current = false }));
    const line = w.buffered();
    const decoded = ToWindow.decode(line).?.sounds;
    try testing.expectEqual(@as(u64, 2), decoded.list);
    var rows = decoded.rows;
    const first = rows.next().?;
    try testing.expectEqualStrings("Rain", first.name);
    try testing.expect(first.current and first.seconds == 28_813);
    const second = rows.next().?;
    try testing.expect(second.name.len == 0 and second.seconds == 0 and !second.current);
    try testing.expect(rows.next() == null);
    var empty = ToWindow.decode("M\t1").?.sounds.rows;
    try testing.expect(empty.next() == null);
}

test "a huge folder still makes a line the window accepts" {
    const S = struct {
        var buf: [max_line * 2]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&S.buf);
    try writeSoundsStart(&w, 1);
    const name: []const u8 = &(@as([250]u8, @splat('x')));
    var rows: usize = 0;
    while (writeRow(&w, 0, .{ .name = name, .seconds = 9, .current = false })) rows += 1;
    try testing.expect(rows > 100 and w.buffered().len < max_line);
}

test "every request survives the trip" {
    const all = [_]Request{
        .hello,                                .{ .set_playing = true },                                                                                                      .{ .set_playing = false },
        .{ .seek = 2846 },                     .{ .volume = 45 },                                                                                                             .list,
        .{ .open = .{ .list = 4, .row = 3 } }, .{ .watch = true },                                                                                                            .closed,
        .quit,                                 .{ .focused = true },                                                                                                          .{ .timer_start = .{ .focus = 25, .rest = 5 } },
        .timer_pause,                          .timer_resume,                                                                                                                 .timer_stop,
        .{ .timer_link = false },              .{ .timer_save = .{ .slot = .{ .{ .focus = 999, .rest = 999 }, .{ .focus = 1, .rest = 1 }, .{ .focus = 60, .rest = 10 } } } }, .{ .timer_link = true },
    };
    for (all) |request| {
        var buf: [64]u8 = undefined;
        const line = request.encode(&buf, 12);
        const got = Request.decode(line[0 .. line.len - 1]).?;
        try testing.expectEqual(@as(u64, 12), got.number);
        try testing.expect(std.meta.eql(request, got.request));
    }
}

test "bad requests are refused" {
    for ([_][]const u8{
        "",                       "x hello",                          "1 volume 101",                 "1 seek -1",        "1 seek 999999999999999",
        "1 open /etc/passwd",     "1 open 3",                         "1 play 2",                     "1 hello 2",        "1 volume +5",
        "1 timer_start 0/5",      "1 timer_start 1000/5",             "1 timer_start +5/5",           "1 timer_start 25", "1 timer_start 25/5/5",
        "1 timer_save 15/5,30/5", "1 timer_save 15/5,30/5,60/10,1/1", "1 timer_save 15/5 30/5 60/10", "1 timer_link 2",   "1 timer_pause 1",
        "1 timer_stop x",         "1 timer_save 15/5,30/5,0/10",
    }) |bad| {
        try testing.expect(Request.decode(bad) == null);
    }
}

test "the timer survives the trip, and impossible timers are refused" {
    const saved: plan.Saved = .{ .slots = .{ .slot = .{ .{ .focus = 25, .rest = 5 }, .{ .focus = 50, .rest = 10 }, .{ .focus = 999, .rest = 1 } } }, .link_sound = false };
    try testing.expect((try roundTrip(.{ .timer_plan = saved })).timer_plan.eql(saved));
    try testing.expect((try roundTrip(.{ .timer_plan = .{} })).timer_plan.link_sound);
    const views = [_]TimerView{
        .off,
        .{ .on = .{ .phase = .focus, .paused = false, .seconds = 1500, .total = 1500, .next = 5 } },
        .{ .on = .{ .phase = .focus, .paused = true, .seconds = 0, .total = 59_940, .next = 999 } },
        .{ .on = .{ .phase = .rest, .paused = false, .seconds = 61, .total = 300, .next = null } },
    };
    for (views) |view| try testing.expect((try roundTrip(.{ .timer_state = view })).timer_state.eql(view));
    try testing.expect(try roundTrip(.open_timer) == .open_timer);
    for ([_][]const u8{
        "C",                        "C\ton",                    "C\tfocus\t0\t10\t5\t5", "C\tfocus\t0\t10\t0\t5", "C\tfocus\t0\t1\t59941\t5",
        "C\tbreak\t0\t1\t60\t5",    "C\tfocus\t0\t1\t60\tstop", "C\tfocus\t2\t1\t60\t5", "C\tfocus\t0\t1\t60\t0", "C\toff\t1",
        "C\tfocus\t0\t1\t60\t5\tx", "P\t15/5 30/5\t1",          "P\t15/5 30/5 60/10\t2", "P\t15/5 30/5 60/10",    "O\t1",
    }) |bad| try testing.expect(ToWindow.decode(bad) == null);
}

test "names cannot forge a second message" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeTitle(&w, "a\nS\t2\t0");
    const line = w.buffered();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    try testing.expectEqualStrings("aS20", ToWindow.decode(line[0 .. line.len - 1]).?.title);
}

test "bytes that are not UTF-8 become U+FFFD" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try oneLine(&w, "\xff rain \xe2\x82");
    try testing.expect(std.unicode.utf8ValidateSlice(w.buffered()));
}

test "fuzz: no line from the window can crash the sound process" {
    const fuzz = @import("zui").os.fuzz;
    var rng = fuzz.Rng.init(0x7265712e);
    var buf: [4352]u8 = undefined;
    const samples = [_][]const u8{
        "1 hello",                           "2 play 1",                                   "3 play 0",                      "4 seek 2846",
        "5 volume 45",                       "6 list",                                     "7 open 4 3",                    "8 watch 1",
        "9 closed",                          "10 quit",                                    "11 focused 1",                  "18446744073709551615 seek 18446744073709551615",
        "1 open 18446744073709551615 99999", "12 timer_start 25/5",                        "13 timer_save 15/5,30/5,60/10", "14 timer_pause",
        "15 timer_resume",                   "16 timer_stop",                              "17 timer_link 0",               "18 timer_start 999/999",
        "C\tfocus\t0\t1500\t1500\t5",        "C\tbreak\t1\t61\t300\tstop",                 "C\toff",                        "P\t15/5 30/5 60/10\t1",
        "O",                                 "C\tfocus\t0\t4294967295\t4294967295\t65535",
    };
    for (0..fuzz.rounds * 50) |_| {
        const line = rng.text(&buf, &samples);
        if (Request.decode(line)) |n| {
            var out: [64]u8 = undefined;
            _ = n.request.encode(&out, n.number);
        }
        _ = ToWindow.decode(line);
    }
}

test "times no sound can last are refused, so nothing downstream overflows" {
    try testing.expect(ToWindow.decode("S\t1\t0\t18446744073709551615\t9\t45\t1") == null);
    try testing.expect(ToWindow.decode("S\t1\t0\t5\t9223372036854775808\t45\t1") == null);
    try testing.expect(ToWindow.decode("S\t1\t0\t5\t4294967296\t45\t1") != null);
}
