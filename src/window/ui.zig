//! The window's controls: layout, drawing, pointer and keys. No display and no socket, so tests can
//! drive it. A press shows at once; snapshots older than the last press are ignored until it is answered.
//!
//! The layout and colours are the Rust lull's Slint files (ui/theme.slint, app.slint, controls.slint,
//! sounds.slint), value for value.

const std = @import("std");
const link = @import("../link.zig");
const view = @import("view.zig");
const timecode = @import("../timecode.zig");
const track = @import("../track.zig");
const canvas_mod = @import("canvas.zig");

const Canvas = canvas_mod.Canvas;
const Colour = canvas_mod.Colour;
const Fonts = canvas_mod.Fonts;
const Rect = canvas_mod.Rect;

// ---- theme.slint ----
const ground = Colour.hex(0x090d0a);
const ink = Colour.hex(0xf2f6ec);
const quiet = Colour.hex(0xb8c2ac);
const track_colour = Colour.hex(0x262a26);
const raised = Colour.hex(0x141a15);
const row_colour = Colour.hex(0x202820);
const row_hover = Colour.hex(0x29332a);
const edge = Colour.hex(0x2e3826);
const on_tone = Colour.hex(0x080b07);
const white = Colour.hex(0xffffff);

const title_size: f32 = 30;
const mark_size: f32 = 18;
const body_size: f32 = 16;
const label_size: f32 = 14;
const time_size: f32 = 13;
const s1: f32 = 4;
const s2: f32 = 8;
const s3: f32 = 12;
const s6: f32 = 24;
const hit: f32 = 44;
const row_height: f32 = 48;
const play_size: f32 = 64;
const thumb: f32 = 14;
const line_width: f32 = 4;
const radius: f32 = 12;
const radius_small: f32 = 8;
const focus_width: f32 = 2;

pub const width: f32 = 360;
pub const height: f32 = 540;
const mark_top: f32 = 22;
pub const ring_left: f32 = 30;
pub const ring_top: f32 = 18;
pub const ring_size: f32 = 300;
const title_top: f32 = 310;
const detail_top: f32 = 352;
const sounds_top: f32 = 305;
const sounds_width: f32 = 92;
const seek_top: f32 = 371;
const time_top: f32 = 408;
const play_top: f32 = 448;
const volume_left: f32 = 112;
const volume_label_top: f32 = 456;
const volume_top: f32 = 472;
const sheet_bottom: f32 = 300;
const sheet_rows: usize = 4;
const pitch: f32 = row_height + s1;

/// What the Rust window starts with, before the ring sets it.
pub const first_tone = Colour.hex(0x98bc66);
/// The most rows kept, as the sound process sends at most 200.
const most_rows = 200;

pub const Key = enum { space, enter, escape, tab, backtab, left, right, up, down, quit, other };

/// Where the pointer is, topmost first.
pub const Hit = union(enum) {
    none,
    play,
    seek,
    volume,
    sounds,
    row: usize,
    /// Inside the list but between rows: swallowed.
    sheet,
    /// Outside the open list: a press closes it.
    backdrop,

    fn eql(a: Hit, b: Hit) bool {
        return std.meta.eql(a, b);
    }
};

pub const Cursor = enum { default, pointer };

const Focus = enum { none, sounds, seek, play, volume };

const Row = struct {
    title: [256]u8 = undefined,
    title_len: u8 = 0,
    detail: [256]u8 = undefined,
    detail_len: u8 = 0,
    length: [32]u8 = undefined,
    length_len: u8 = 0,
    current: bool = false,
    playable: bool = false,
};

const Drag = struct {
    active: bool = false,
    cancelled: bool = false,
    preview: u64 = 0,
};

const Slider = struct {
    x: f32,
    y: f32,
    w: f32,
    step: u64,

    fn span(s: Slider) f32 {
        return @max(1, s.w - thumb);
    }

    fn at(s: Slider, pointer_x: f32, maximum: u64) u64 {
        const part = std.math.clamp((pointer_x - s.x - thumb / 2) / s.span(), 0, 1);
        return @intFromFloat(@round(part * @as(f32, @floatFromInt(maximum))));
    }

    fn contains(s: Slider, x: f32, y: f32) bool {
        return x >= s.x and x < s.x + s.w and y >= s.y and y < s.y + hit;
    }
};

const seek_slider: Slider = .{ .x = s6 - thumb / 2, .y = seek_top, .w = width - 2 * (s6 - thumb / 2), .step = 30 };
const volume_slider: Slider = .{ .x = volume_left - thumb / 2, .y = volume_top, .w = width - s6 + thumb / 2 - (volume_left - thumb / 2), .step = 5 };
const sounds_x: f32 = width - sounds_width - s3;
const sheet_x: f32 = s3;
const sheet_w: f32 = width - 2 * s3;

pub const Ui = struct {
    status: link.Status = .{},
    name: [256]u8 = undefined,
    name_len: usize = 0,
    rows: [most_rows]Row = undefined,
    row_count: usize = 0,
    list: u64 = 0,
    /// The number of the last request sent.
    sent: u64 = 0,

    sheet_open: bool = false,
    cursor: usize = 0,
    /// Focus rings show only for people using the keyboard.
    keyboard: bool = false,
    focus: Focus = .none,
    hover: Hit = .none,
    pressed: Hit = .none,
    /// The list shown when a row was pressed. A row of a list that has since been replaced is not
    /// the row under the pointer any more, so its release is no click.
    pressed_list: u64 = 0,
    seek: Drag = .{},
    volume: Drag = .{},
    /// How far the list is scrolled, in pixels.
    scroll: f32 = 0,
    tone: Colour = first_tone,
    ctrl: bool = false,

    /// Requests waiting to be sent, with their numbers.
    outbox: [32]struct { number: u64, request: link.Request } = undefined,
    outbox_len: usize = 0,
    /// Something other than the ring changed, so the whole window is drawn again.
    dirty: bool = true,

    // ---- what the sound process says ----

    /// Takes a message from the sound process. Levels go to the painter, not here.
    pub fn receive(self: *Ui, message: link.ToWindow) void {
        switch (message) {
            .status => |s| {
                // An old snapshot: it was sent before the last press was handled.
                if (s.handled < self.sent) return;
                if (s.eql(self.status)) return;
                self.status = s;
            },
            .title => |t| {
                self.name_len = @min(t.len, self.name.len);
                @memcpy(self.name[0..self.name_len], t[0..self.name_len]);
            },
            .sounds => |s| {
                self.list = s.list;
                var rows = s.rows;
                var count: usize = 0;
                while (rows.next()) |sound| {
                    if (count == most_rows) break;
                    self.rows[count] = makeRow(sound);
                    count += 1;
                }
                self.row_count = count;
                self.cursor = @min(self.cursor, self.row_count -| 1);
                self.scroll = std.math.clamp(self.scroll, 0, self.maxScroll());
            },
            .levels, .grant => return,
        }
        self.dirty = true;
    }

    fn makeRow(sound: link.Sound) Row {
        var row: Row = .{ .current = sound.current, .playable = sound.seconds > 0 };
        // Two lines, like the player: the part that tells similar sounds apart stays visible.
        var buf: [256]u8 = undefined;
        const split = track.headline(sound.name, &buf);
        row.title_len = @intCast(@min(split.title.len, 255));
        @memcpy(row.title[0..row.title_len], split.title[0..row.title_len]);
        row.detail_len = @intCast(@min(split.detail.len, 255));
        @memcpy(row.detail[0..row.detail_len], split.detail[0..row.detail_len]);
        var length_buf: [32]u8 = undefined;
        const length = view.length(&length_buf, sound.seconds);
        row.length_len = @intCast(length.len);
        @memcpy(row.length[0..length.len], length);
        return row;
    }

    pub fn hasSound(self: *const Ui) bool {
        return self.status.playback != .empty;
    }

    /// Shown as playing: the button shows pause.
    pub fn playing(self: *const Ui) bool {
        return self.status.playback == .playing or self.status.playback == .waiting;
    }

    /// The ring moves only when sound is heard; while waiting nothing is.
    pub fn ringMoves(self: *const Ui) bool {
        return self.status.playback == .playing;
    }

    // ---- requests ----

    /// Queues a request with the next number.
    pub fn request(self: *Ui, r: link.Request) void {
        self.sent += 1;
        if (self.outbox_len == self.outbox.len) {
            std.mem.copyForwards(@TypeOf(self.outbox[0]), self.outbox[0 .. self.outbox.len - 1], self.outbox[1..]);
            self.outbox_len -= 1;
        }
        self.outbox[self.outbox_len] = .{ .number = self.sent, .request = r };
        self.outbox_len += 1;
    }

    fn setPlaying(self: *Ui, on: bool) void {
        self.status.playback = if (on) .playing else .paused;
        self.dirty = true;
        self.request(.{ .set_playing = on });
    }

    fn seekTo(self: *Ui, to: u64) void {
        self.status.seconds = to;
        self.dirty = true;
        self.request(.{ .seek = to });
    }

    fn setVolume(self: *Ui, to: u64) void {
        const percent: u8 = @intCast(@min(to, 100));
        if (self.status.volume == percent) return;
        self.status.volume = percent;
        self.dirty = true;
        self.request(.{ .volume = percent });
    }

    fn toggle(self: *Ui) void {
        if (self.hasSound()) self.setPlaying(!self.playing());
    }

    fn nudge(self: *Ui, by: i64) void {
        if (!self.hasSound()) return;
        const to = std.math.clamp(@as(i64, @intCast(self.status.seconds)) + by, 0, @as(i64, @intCast(self.status.total)));
        self.seekTo(@intCast(to));
    }

    fn louder(self: *Ui, by: i64) void {
        self.setVolume(@intCast(std.math.clamp(@as(i64, self.status.volume) + by, 0, 100)));
    }

    fn showSheet(self: *Ui, show: bool) void {
        self.sheet_open = show;
        self.dirty = true;
        if (show) {
            self.cursor = 0;
            self.scroll = 0;
            self.request(.list);
        }
        self.focus = .none;
    }

    fn choose(self: *Ui, index: usize) void {
        if (index >= self.row_count or !self.rows[index].playable) return;
        if (!self.rows[index].current) self.request(.{ .open = .{ .list = self.list, .row = index } });
        self.showSheet(false);
    }

    fn rowsShown(self: *const Ui) usize {
        return @max(1, @min(sheet_rows, self.row_count));
    }

    fn sheetHeight(self: *const Ui) f32 {
        return @as(f32, @floatFromInt(self.rowsShown())) * pitch + hit;
    }

    fn maxScroll(self: *const Ui) f32 {
        return @max(0, @as(f32, @floatFromInt(self.row_count)) * pitch - @as(f32, @floatFromInt(self.rowsShown())) * pitch);
    }

    fn reveal(self: *Ui) void {
        const below = @as(f32, @floatFromInt(@as(i64, @intCast(self.cursor)) - @as(i64, @intCast(self.rowsShown())) + 1)) * pitch;
        self.scroll = @max(0, below);
    }

    /// The seek slider's value as shown: the drag while dragging.
    fn seekShown(self: *const Ui) u64 {
        return if (self.seek.active) self.seek.preview else self.status.seconds;
    }

    fn volumeShown(self: *const Ui) u64 {
        return if (self.volume.active) self.volume.preview else self.status.volume;
    }

    // ---- pointer ----

    pub fn hitAt(self: *const Ui, x: f32, y: f32) Hit {
        if (self.sheet_open) {
            const h = self.sheetHeight();
            const top = sheet_bottom - h;
            if (x < sheet_x or x >= sheet_x + sheet_w or y < top or y >= sheet_bottom) return .backdrop;
            const inner_x = x - sheet_x - s2;
            const inner_y = y - top - s2;
            const rows_h = @as(f32, @floatFromInt(self.rowsShown())) * pitch;
            if (inner_x >= 0 and inner_x < sheet_w - 2 * s2 and inner_y >= 0 and inner_y < rows_h) {
                const content = inner_y + self.scroll;
                const index: usize = @intFromFloat(@floor(content / pitch));
                if (index < self.row_count and content - @as(f32, @floatFromInt(index)) * pitch < row_height) return .{ .row = index };
            }
            return .sheet;
        }
        if (x >= sounds_x and x < sounds_x + sounds_width and y >= sounds_top and y < sounds_top + hit) return .sounds;
        if (seek_slider.contains(x, y)) return .seek;
        if (x >= s6 and x < s6 + play_size and y >= play_top and y < play_top + play_size) return .play;
        if (volume_slider.contains(x, y)) return .volume;
        return .none;
    }

    pub fn cursorAt(self: *const Ui, x: f32, y: f32) Cursor {
        return switch (self.hitAt(x, y)) {
            .play, .seek => if (self.hasSound()) .pointer else .default,
            .volume, .sounds => .pointer,
            .row => |i| if (self.rows[i].playable) .pointer else .default,
            else => .default,
        };
    }

    pub fn pointerMoved(self: *Ui, x: f32, y: f32) void {
        const now = self.hitAt(x, y);
        if (!now.eql(self.hover)) {
            self.hover = now;
            self.dirty = true;
        }
        if (self.seek.active and !self.seek.cancelled) {
            self.seek.preview = seek_slider.at(x, self.status.total);
            self.dirty = true;
        }
        if (self.volume.active and !self.volume.cancelled) {
            self.volume.preview = volume_slider.at(x, 100);
            self.setVolume(self.volume.preview);
            self.dirty = true;
        }
    }

    pub fn pointerLeft(self: *Ui) void {
        if (!self.hover.eql(.none)) self.dirty = true;
        self.hover = .none;
    }

    pub fn press(self: *Ui, x: f32, y: f32) void {
        const where = self.hitAt(x, y);
        self.pressed = where;
        self.pressed_list = self.list;
        self.dirty = true;
        switch (where) {
            // Closes the list without also pressing what was under it.
            .backdrop => {
                self.pressed = .none;
                self.showSheet(false);
            },
            // A disclosure opens on press. Actions wait for release.
            .sounds => self.showSheet(!self.sheet_open),
            .seek => if (self.hasSound()) {
                self.seek = .{ .active = true, .preview = seek_slider.at(x, self.status.total) };
            },
            .volume => {
                self.volume = .{ .active = true, .preview = volume_slider.at(x, 100) };
                self.setVolume(self.volume.preview);
            },
            else => {},
        }
    }

    pub fn release(self: *Ui, x: f32, y: f32) void {
        const where = self.hitAt(x, y);
        if (self.seek.active) {
            self.seek.active = false;
            if (!self.seek.cancelled) {
                self.seek.preview = seek_slider.at(x, self.status.total);
                self.seekTo(self.seek.preview);
            }
        }
        if (self.volume.active) {
            self.volume.active = false;
            if (!self.volume.cancelled) self.setVolume(volume_slider.at(x, 100));
        }
        // A click happens on release inside what was pressed, so sliding off cancels.
        switch (self.pressed) {
            .play => if (where.eql(.play)) self.toggle(),
            .row => |i| if (where.eql(.{ .row = i }) and self.list == self.pressed_list) self.choose(i),
            else => {},
        }
        self.pressed = .none;
        self.dirty = true;
    }

    /// A wheel turn over the list, in pixels.
    pub fn wheel(self: *Ui, x: f32, y: f32, by: f32) void {
        if (!self.sheet_open or self.row_count <= self.rowsShown()) return;
        switch (self.hitAt(x, y)) {
            .row, .sheet => {
                self.scroll = std.math.clamp(self.scroll + by, 0, self.maxScroll());
                self.dirty = true;
            },
            else => {},
        }
    }

    // ---- keys ----

    /// A key press. `repeat` is a held key repeating.
    pub fn key(self: *Ui, k: Key, repeat: bool) void {
        self.dirty = true;
        switch (k) {
            .tab, .backtab => {
                self.keyboard = true;
                if (self.sheet_open) self.showSheet(false);
                self.moveFocus(k == .tab);
                return;
            },
            .escape => {
                if (self.cancelDrag()) return;
                if (self.sheet_open) return self.showSheet(false);
                self.keyboard = false;
                self.focus = .none;
                return;
            },
            .quit => return self.request(.quit),
            else => {},
        }
        if (self.sheet_open) switch (k) {
            .down, .up => {
                self.keyboard = true;
                const most = self.row_count -| 1;
                self.cursor = if (k == .down) @min(self.cursor + 1, most) else self.cursor -| 1;
                self.reveal();
                return;
            },
            .enter, .space => {
                if (!repeat) self.choose(self.cursor);
                return;
            },
            else => {},
        };
        // The focused control first.
        switch (self.focus) {
            .play => if (k == .space or k == .enter) {
                if (!repeat) self.toggle();
                return;
            },
            .sounds => if (k == .space or k == .enter) {
                if (!repeat) self.showSheet(!self.sheet_open);
                return;
            },
            .seek => if (k == .left or k == .right) {
                const v = self.status.seconds;
                self.seekTo(if (k == .left) v -| seek_slider.step else @min(self.status.total, v + seek_slider.step));
                return;
            },
            .volume => if (k == .left or k == .right) {
                const v: u64 = self.status.volume;
                self.setVolume(if (k == .left) v -| volume_slider.step else @min(100, v + volume_slider.step));
                return;
            },
            .none => {},
        }
        switch (k) {
            .space => if (!repeat) self.toggle(),
            .left => self.nudge(-30),
            .right => self.nudge(30),
            .up => self.louder(5),
            .down => self.louder(-5),
            else => {},
        }
    }

    fn cancelDrag(self: *Ui) bool {
        if (self.seek.active and !self.seek.cancelled) {
            self.seek.cancelled = true;
            self.seek.active = false;
            return true;
        }
        if (self.volume.active and !self.volume.cancelled) {
            self.volume.cancelled = true;
            self.volume.active = false;
            return true;
        }
        return false;
    }

    fn moveFocus(self: *Ui, forward: bool) void {
        const order = [_]Focus{ .none, .sounds, .seek, .play, .volume };
        var at: usize = std.mem.findScalar(Focus, &order, self.focus) orelse 0;
        for (0..order.len) |_| {
            at = if (forward) (at + 1) % order.len else (at + order.len - 1) % order.len;
            const candidate = order[at];
            const enabled = switch (candidate) {
                .seek, .play => self.hasSound(),
                else => true,
            };
            if (enabled) {
                self.focus = candidate;
                return;
            }
        }
    }

    // ---- drawing ----

    /// Draws everything inside the canvas's clip. `ring` is the ring's latest frame.
    pub fn draw(self: *const Ui, c: *Canvas, fonts: *const Fonts, ring: []const u32, ring_side: usize) void {
        c.fill(ground);
        c.image(ring_left, ring_top, ring_size, ring, ring_side);
        // lull's name is lowercase everywhere it is shown.
        _ = c.text(fonts, .display, mark_size, s6, mark_top, quiet, "lull", null, s1);
        var upper: [256]u8 = undefined;
        var detail_buf: [256]u8 = undefined;
        const lines = view.lines(self.status, self.name[0..self.name_len], &detail_buf);
        const heading = upperAscii(&upper, lines.heading);
        _ = c.text(fonts, .display, title_size, s6, title_top, ink, heading, width - s6 - s3 - sounds_width, 0);
        _ = c.text(fonts, .body, body_size, s6, detail_top, if (lines.alert) ink else quiet, lines.detail, width - 2 * s6, 0);
        self.drawSoundsButton(c, fonts);
        self.drawSlider(c, seek_slider, self.seekShown(), self.status.total, self.hasSound(), self.focus == .seek, self.hover.eql(.seek) or self.seek.active);
        if (self.hasSound()) {
            var buf: [24]u8 = undefined;
            _ = c.text(fonts, .mono, time_size, s6, time_top, if (self.seek.active) ink else quiet, timecode.format(&buf, self.seekShown()), null, 0);
            const total = timecode.format(&buf, self.status.total);
            const w = Canvas.measure(fonts, .mono, time_size, 0, total);
            _ = c.text(fonts, .mono, time_size, width - s6 - w, time_top, quiet, total, null, 0);
        }
        self.drawPlay(c);
        _ = c.text(fonts, .body, label_size, volume_left, volume_label_top, quiet, "Volume", null, 0);
        var percent_buf: [8]u8 = undefined;
        const percent = std.fmt.bufPrint(&percent_buf, "{d}%", .{self.volumeShown()}) catch unreachable;
        const pw = Canvas.measure(fonts, .mono, time_size, 0, percent);
        _ = c.text(fonts, .mono, time_size, width - s6 - pw, volume_label_top, ink, percent, null, 0);
        self.drawSlider(c, volume_slider, self.volumeShown(), 100, true, self.focus == .volume, self.hover.eql(.volume) or self.volume.active);
        if (self.sheet_open) self.drawSheet(c, fonts);
    }

    fn drawSoundsButton(self: *const Ui, c: *Canvas, fonts: *const Fonts) void {
        if (self.keyboard and self.focus == .sounds) c.box(sounds_x, sounds_top, sounds_width, hit, radius_small, ink, focus_width);
        const lit = self.hover.eql(.sounds) or self.sheet_open;
        const colour = if (lit) ink else quiet;
        const tw = Canvas.measure(fonts, .body, label_size, 0, "Sounds");
        const lh = Canvas.lineHeight(fonts, .body, label_size);
        _ = c.text(fonts, .body, label_size, sounds_x + sounds_width - s3 - 2 * s2 - tw, sounds_top + (hit - lh) / 2, colour, "Sounds", null, 0);
        const ax = sounds_x + sounds_width - s3 - 10;
        const ay = sounds_top + (hit - 6) / 2;
        const down = [_][2]f32{ .{ 0, 0 }, .{ 10, 0 }, .{ 5, 6 } };
        const up = [_][2]f32{ .{ 0, 6 }, .{ 5, 0 }, .{ 10, 6 } };
        c.path(ax, ay, 10, 6, 10, 6, &.{if (self.sheet_open) &up else &down}, colour);
    }

    fn drawSlider(self: *const Ui, c: *Canvas, s: Slider, value: u64, maximum: u64, enabled: bool, focused: bool, lit: bool) void {
        if (self.keyboard and focused) c.box(s.x, s.y + (hit - s6) / 2, s.w, s6, radius_small, ink, focus_width);
        const part: f32 = if (maximum > 0) std.math.clamp(@as(f32, @floatFromInt(value)) / @as(f32, @floatFromInt(maximum)), 0, 1) else 0;
        const line_y = s.y + (hit - line_width) / 2;
        c.box(s.x + thumb / 2, line_y, s.span(), line_width, line_width / 2, track_colour, 0);
        if (part > 0) c.box(s.x + thumb / 2, line_y, s.span() * part, line_width, line_width / 2, if (enabled) self.tone else track_colour, 0);
        if (enabled) c.box(s.x + s.span() * part, s.y + (hit - thumb) / 2, thumb, thumb, thumb / 2, if (lit) white else ink, 0);
    }

    fn drawPlay(self: *const Ui, c: *Canvas) void {
        const enabled = self.hasSound();
        if (self.keyboard and self.focus == .play) {
            const ring = play_size + 2 * s1;
            c.box(s6 - s1, play_top - s1, ring, ring, ring / 2, ink, focus_width);
        }
        const pressed = self.pressed.eql(.play) and self.hover.eql(.play);
        const fill = if (!enabled) track_colour else if (pressed) self.tone.darker(0.18) else if (self.hover.eql(.play)) self.tone.brighter(0.10) else self.tone;
        c.box(s6, play_top, play_size, play_size, play_size / 2, fill, 0);
        const icon = 26.0;
        const ix = s6 + (play_size - icon) / 2;
        const iy = play_top + (play_size - icon) / 2;
        const colour = if (enabled) on_tone else quiet;
        if (self.playing()) {
            const left = [_][2]f32{ .{ 6, 3 }, .{ 10, 3 }, .{ 10, 21 }, .{ 6, 21 } };
            const right = [_][2]f32{ .{ 14, 3 }, .{ 18, 3 }, .{ 18, 21 }, .{ 14, 21 } };
            c.path(ix, iy, icon, icon, 24, 24, &.{ &left, &right }, colour);
        } else {
            const triangle = [_][2]f32{ .{ 7, 3 }, .{ 21, 12 }, .{ 7, 21 } };
            c.path(ix, iy, icon, icon, 24, 24, &.{&triangle}, colour);
        }
    }

    fn drawSheet(self: *const Ui, c: *Canvas, fonts: *const Fonts) void {
        const h = self.sheetHeight();
        const top = sheet_bottom - h;
        c.box(sheet_x, top, sheet_w, h, radius, edge, 0);
        c.box(sheet_x + 1, top + 1, sheet_w - 2, h - 2, radius - 1, raised, 0);
        if (self.row_count == 0) {
            const lh = Canvas.lineHeight(fonts, .body, body_size);
            _ = c.text(fonts, .body, body_size, sheet_x + 2 * s3 - s1, top + s2 + (hit - lh) / 2, ink, "No sounds yet", null, 0);
        }
        const rows_x = sheet_x + s2;
        const rows_y = top + s2;
        const rows_w = sheet_w - 2 * s2;
        const rows_h = @as(f32, @floatFromInt(self.rowsShown())) * pitch;
        const saved_clip = c.clip;
        c.clip = c.clip.meet(c.cover(rows_x, rows_y, rows_w, rows_h, 0));
        for (self.rows[0..self.row_count], 0..) |*row, index| {
            const y = rows_y + @as(f32, @floatFromInt(index)) * pitch - self.scroll;
            if (y + row_height < rows_y or y > rows_y + rows_h) continue;
            const hovered = self.hover.eql(.{ .row = index }) and row.playable;
            c.box(rows_x, y, rows_w, row_height, radius_small, if (hovered) row_hover else row_colour, 0);
            if (self.keyboard and index == self.cursor) c.box(rows_x, y, rows_w, row_height, radius_small, ink, focus_width);
            if (row.current) {
                const check = [_][2]f32{ .{ 1, 5 }, .{ 4.5, 8.5 }, .{ 11, 1.5 } };
                c.stroke(rows_x + s3, y + (row_height - 10) / 2, 12, 10, 12, 10, &check, 2, self.tone);
            }
            const length = row.length[0..row.length_len];
            const lw = Canvas.measure(fonts, .body, label_size, 0, length);
            const llh = Canvas.lineHeight(fonts, .body, label_size);
            _ = c.text(fonts, .body, label_size, rows_x + rows_w - s3 - lw, y + (row_height - llh) / 2, quiet, length, null, 0);
            const text_x = 2 * s3 + s2;
            const text_w = rows_w - text_x - lw - 2 * s3;
            const nlh = Canvas.lineHeight(fonts, .body, body_size);
            const has_detail = row.detail_len > 0;
            const name_y = if (has_detail) y + s1 else y + (row_height - nlh) / 2;
            _ = c.text(fonts, .body, body_size, rows_x + text_x, name_y, if (row.playable) ink else quiet, row.title[0..row.title_len], text_w, 0);
            if (has_detail) {
                const dlh = Canvas.lineHeight(fonts, .body, time_size);
                _ = c.text(fonts, .body, time_size, rows_x + text_x, y + row_height - dlh - s1, quiet, row.detail[0..row.detail_len], text_w, 0);
            }
        }
        c.clip = saved_clip;
        const footer = if (self.row_count == 0) "Add .opus files to ~/Music." else "More appear as you add them to ~/Music.";
        const fx = sheet_x + 2 * s3 - s1;
        const flh = Canvas.lineHeight(fonts, .body, label_size);
        _ = c.text(fonts, .body, label_size, fx, top + h - hit + s1 + (hit - s2 - flh) / 2, quiet, footer, sheet_w - 2 * (fx - sheet_x), 0);
    }

    /// The areas the accent colour paints, so a new tone redraws only those.
    pub fn toneArea(self: *const Ui, c: *const Canvas) Rect {
        var area = c.cover(s6 - s1, play_top - s1, play_size + 2 * s1, play_size + 2 * s1, 1);
        area = area.join(c.cover(seek_slider.x, seek_slider.y, seek_slider.w, hit, 1));
        area = area.join(c.cover(volume_slider.x, volume_slider.y, volume_slider.w, hit, 1));
        if (self.sheet_open) area = area.join(c.cover(sheet_x, sheet_bottom - self.sheetHeight(), sheet_w, self.sheetHeight(), 1));
        return area;
    }
};

fn upperAscii(buf: *[256]u8, text: []const u8) []const u8 {
    const len = @min(text.len, buf.len);
    for (buf[0..len], text[0..len]) |*out, ch| out.* = std.ascii.toUpper(ch);
    return buf[0..len];
}

// ---- The Rust window's promises, in memory ----

const testing = std.testing;
const rain = "Rain on Window with Thunder (8h)";

fn rainUi(playback: link.Playback) Ui {
    var ui: Ui = .{};
    ui.receive(.{ .title = rain });
    ui.receive(.{ .status = .{ .playback = playback, .seconds = 2846, .total = 28_813, .volume = 45 } });
    return ui;
}

/// The requests since the last call, answered as the sound process would.
fn taken(ui: *Ui, out: []link.Request) []link.Request {
    const n = ui.outbox_len;
    for (ui.outbox[0..n], 0..) |entry, i| out[i] = entry.request;
    ui.outbox_len = 0;
    return out[0..n];
}

fn click(ui: *Ui, x: f32, y: f32) void {
    ui.pointerMoved(x, y);
    ui.press(x, y);
    ui.release(x, y);
}

fn answer(ui: *Ui, playback: link.Playback) void {
    ui.receive(.{ .status = .{ .playback = playback, .seconds = 2846, .total = 28_813, .volume = 45, .handled = ui.sent } });
}

test "play and pause" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    click(&ui, 56, 480);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .set_playing = true }}), taken(&ui, &buf));
    try testing.expect(ui.playing());
    click(&ui, 56, 480);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .set_playing = false }}), taken(&ui, &buf));
    ui.pointerMoved(56, 480);
    ui.press(56, 480);
    ui.pointerMoved(220, 250);
    ui.release(220, 250);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
}

test "seek commits on release" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    ui.pointerMoved(60, 393);
    ui.press(60, 393);
    ui.pointerMoved(180, 393);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    ui.release(180, 393);
    const got = taken(&ui, &buf);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expect(@max(got[0].seek, 14_406) - @min(got[0].seek, 14_406) < 150);

    ui.press(60, 393);
    ui.pointerMoved(300, 393);
    ui.key(.escape, false);
    ui.release(300, 393);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);

    ui.press(180, 393);
    ui.pointerMoved(900, 393);
    ui.release(900, 393);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .seek = 28_813 }}), taken(&ui, &buf));
}

test "volume follows the drag" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    ui.pointerMoved(150, 494);
    ui.press(150, 494);
    ui.pointerMoved(224, 494);
    const sent = taken(&ui, &buf);
    try testing.expect(sent.len >= 2 and sent[sent.len - 1].volume >= 48 and sent[sent.len - 1].volume <= 52);
    ui.release(224, 494);
}

test "keys" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    ui.key(.space, false);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .set_playing = true }}), taken(&ui, &buf));
    ui.key(.right, false);
    ui.key(.left, false);
    try testing.expectEqualDeep(@as([]const link.Request, &.{ .{ .seek = 2876 }, .{ .seek = 2846 } }), taken(&ui, &buf));
    ui.key(.up, false);
    ui.key(.down, false);
    try testing.expectEqualDeep(@as([]const link.Request, &.{ .{ .volume = 50 }, .{ .volume = 45 } }), taken(&ui, &buf));
    ui.key(.quit, false);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.quit}), taken(&ui, &buf));
    ui.key(.space, true);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
}

test "every control is reachable by tab" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    var reached_list = false;
    var reached_play = false;
    var seen: [5]Focus = undefined;
    for (0..4) |step| {
        ui.key(.tab, false);
        try testing.expect(ui.focus != .none);
        for (seen[0..step]) |before| try testing.expect(before != ui.focus);
        seen[step] = ui.focus;
        ui.key(.space, false);
        for (taken(&ui, &buf)) |r| switch (r) {
            .list => reached_list = true,
            .set_playing => reached_play = true,
            else => {},
        };
        if (ui.sheet_open) {
            ui.key(.escape, false);
            for (0..step + 1) |_| ui.key(.tab, false);
        }
    }
    try testing.expect(reached_list and reached_play);
}

test "sounds list" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    ui.pointerMoved(300, 327);
    ui.press(300, 327);
    try testing.expect(ui.sheet_open);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.list}), taken(&ui, &buf));
    ui.release(300, 327);
    ui.receive(link.ToWindow.decode("M\t7\t5100\t0\tOcean\t28813\t1\t" ++ rain).?);
    answer(&ui, .paused);
    click(&ui, 56, 480);
    try testing.expect(!ui.sheet_open);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    click(&ui, 300, 327);
    ui.receive(.{ .status = .{} }); // An old snapshot changes nothing.
    click(&ui, 120, 185);
    try testing.expectEqualDeep(@as([]const link.Request, &.{ .list, .{ .open = .{ .list = 7, .row = 0 } } }), taken(&ui, &buf));
    try testing.expect(!ui.sheet_open);
}

test "a row pressed, then replaced by a new list before release, is no click" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    click(&ui, 300, 327);
    ui.receive(link.ToWindow.decode("M\t7\t5100\t0\tOcean\t28813\t0\t" ++ rain).?);
    _ = taken(&ui, &buf);
    ui.pointerMoved(120, 185);
    ui.press(120, 185);
    // The list is refreshed under the pointer: row 0 is another sound now.
    ui.receive(link.ToWindow.decode("M\t8\t2400\t0\tBrown noise\t5100\t0\tOcean").?);
    ui.release(120, 185);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    // A fresh press on the new list works.
    click(&ui, 120, 185);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .open = .{ .list = 8, .row = 0 } }}), taken(&ui, &buf));
}

test "old snapshots never undo a press" {
    var ui = rainUi(.paused);
    click(&ui, 56, 480);
    ui.receive(.{ .status = .{ .playback = .paused, .total = 28_813, .handled = 0 } });
    try testing.expect(ui.playing());
    answer(&ui, .paused);
    try testing.expect(!ui.playing());
}

test "play is off with no sound, and an unplayable row can't be opened" {
    var empty: Ui = .{};
    var buf: [8]link.Request = undefined;
    empty.receive(.{ .status = .{ .playback = .empty, .problem = .no_sounds } });
    click(&empty, 56, 480);
    try testing.expectEqual(@as(usize, 0), taken(&empty, &buf).len);

    var long = rainUi(.paused);
    click(&long, 300, 327);
    long.receive(link.ToWindow.decode("M\t2\t1700\t0\tFocus sound 1\t28813\t1\tLong\t0\t0\tBroken download\t3400\t0\tFocus sound 2").?);
    click(&long, 120, 48.0 + 8.0 + 2.0 * 52.0 + 24.0);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.list}), taken(&long, &buf));
}

/// Draws the window as the Rust screenshot shows it. With LULL_SHOTS set to a folder, writes PPMs there.
fn shot(ui: *const Ui, name: []const u8, ring: []const u32) !void {
    const fonts_mod = @import("fonts.zig");
    const sys = @import("../sys.zig");
    var body: []const u8 = undefined;
    const fonts = fonts_mod.load(&body);
    const pixels = try testing.allocator.alloc(u32, 360 * 540);
    defer testing.allocator.free(pixels);
    var c: Canvas = .{ .pixels = pixels, .width = 360, .height = 540, .scale = 1, .clip = .{ .x1 = 360, .y1 = 540 } };
    ui.draw(&c, &fonts, ring, 300);
    // The ground shows where nothing is drawn, and the play button is the tone.
    try testing.expectEqual(ground.pixel(), pixels[530 * 360 + 200]);
    try testing.expectEqual((if (ui.hasSound()) ui.tone else track_colour).pixel(), pixels[480 * 360 + 40]);
    const folder = std.mem.span(std.c.getenv("LULL_SHOTS") orelse return);
    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}.ppm", .{ folder, name }, 0);
    const fd = try sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, "P6\n360 540\n255\n");
    var row: [360 * 3]u8 = undefined;
    for (0..540) |y| {
        for (0..360) |x| {
            const p = pixels[y * 360 + x];
            row[x * 3] = @truncate(p >> 16);
            row[x * 3 + 1] = @truncate(p >> 8);
            row[x * 3 + 2] = @truncate(p);
        }
        try sys.writeAll(fd, &row);
    }
}

test "draws every state" {
    const ring = try testing.allocator.alloc(u32, 300 * 300);
    defer testing.allocator.free(ring);
    @memset(ring, ground.pixel());
    var ui = rainUi(.paused);
    ui.receive(.{ .status = .{ .playback = .paused, .seconds = 2840, .total = 28_813, .volume = 45 } });
    try shot(&ui, "paused", ring);
    ui.receive(.{ .status = .{ .playback = .playing, .seconds = 2846, .total = 28_813, .volume = 45 } });
    ui.keyboard = true;
    ui.focus = .play;
    try shot(&ui, "playing-focus", ring);
    ui.focus = .none;
    ui.showSheet(true);
    ui.receive(link.ToWindow.decode("M\t7\t5100\t0\tOcean Waves\t28813\t1\t" ++ rain ++ "\t0\t0\tBroken download\t2400\t0\tBrown noise\t600\t0\tFan (deep)").?);
    ui.pointerMoved(120, 185);
    try shot(&ui, "sheet", ring);
    var empty: Ui = .{};
    empty.receive(.{ .status = .{ .playback = .empty, .problem = .no_sounds } });
    try shot(&empty, "empty", ring);
    empty.showSheet(true);
    try shot(&empty, "empty-sheet", ring);
}

test "fuzz: nothing the sound process sends can crash the window" {
    const fuzz = @import("../fuzz.zig");
    const fonts_mod = @import("fonts.zig");
    var rng = fuzz.Rng.init(0x77696e64);
    var body: []const u8 = undefined;
    const fonts = fonts_mod.load(&body);
    const ring = try testing.allocator.alloc(u32, 300 * 300);
    defer testing.allocator.free(ring);
    @memset(ring, ground.pixel());
    // Room for the window at 3x.
    const pixels = try testing.allocator.alloc(u32, 1080 * 1620);
    defer testing.allocator.free(pixels);
    const samples = [_][]const u8{
        "S\t2\t0\t2846\t28813\t45\t3",
        "S\t0\t5\t0\t0\t0\t0",
        // At the limit of what is accepted, and past it.
        "S\t1\t0\t4294967296\t4294967296\t100\t18446744073709551615",
        "S\t1\t0\t18446744073709551615\t18446744073709551615\t45\t1",
        "G\t18446744073709551615",
        "T\t" ++ rain,
        "T\t\u{96e8}\u{306e}\u{97f3} \u{1f327}\u{fe0f} " ++ "very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name very long name ",
        "M\t7\t5100\t0\tOcean Waves\t28813\t1\t" ++ rain ++ "\t0\t0\tBroken download\t2400\t0\tBrown noise",
        "M\t1",
        "M\t2\t\t\t\t",
        "M\t3\t99999999999999999999\t1\tx",
        "L\t120\t" ++ "fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
        "L\t0\t" ++ "000000000000000000000000000000000000000000000000000000000000000000000000000",
    };
    var line_buf: [4096]u8 = undefined;
    var ui: Ui = .{};
    for (0..fuzz.rounds * 20) |round| {
        const line = rng.text(&line_buf, &samples);
        if (link.ToWindow.decode(line)) |message| ui.receive(message);
        // And the person, at the same time.
        const x: f32 = @floatFromInt(@as(i32, @intCast(rng.below(420))) - 30);
        const y: f32 = @floatFromInt(@as(i32, @intCast(rng.below(600))) - 30);
        switch (rng.below(8)) {
            0 => ui.pointerMoved(x, y),
            1 => ui.press(x, y),
            2 => ui.release(x, y),
            3 => ui.wheel(x, y, @floatFromInt(@as(i32, @intCast(rng.below(400))) - 200)),
            4 => ui.key(rng.pick(Key, &.{ .left, .right, .up, .down, .space, .enter, .escape, .tab, .backtab, .quit }), rng.boolean()),
            5 => ui.pointerLeft(),
            else => {},
        }
        ui.outbox_len = 0;
        if (round % 97 == 0) {
            const scale = rng.pick(f32, &.{ 1, 1.25, 1.5, 2, 3 });
            const w: usize = @intFromFloat(@round(360 * scale));
            const h: usize = @intFromFloat(@round(540 * scale));
            var c: Canvas = .{ .pixels = pixels[0 .. w * h], .width = w, .height = h, .scale = scale, .clip = .{ .x1 = @intCast(w), .y1 = @intCast(h) } };
            ui.draw(&c, &fonts, ring, 300);
        }
    }
}
