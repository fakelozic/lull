//! The window's controls: layout, drawing, pointer and keys. No display and no socket, so tests can
//! drive it. A press shows at once; snapshots older than the last press are ignored until it is answered.
//!
//! The layout and colours are the Rust lull's Slint files (ui/theme.slint, app.slint, controls.slint,
//! sounds.slint), value for value. The Timer pill and drawer are lull's own, in the same style.

const std = @import("std");
const link = @import("../link.zig");
const view = @import("view.zig");
const timecode = @import("../timecode.zig");
const track = @import("../track.zig");
const canvas_mod = @import("canvas.zig");
const draw_mod = @import("zui").draw;
const plan = @import("../timer/plan.zig");
const fields = @import("../timer/fields.zig");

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
// The floating glass's colours: a focus, a break, and either paused.
const focus_colour = Colour.hex(0xfe8019);
const break_colour = Colour.hex(0x8ec07c);
const paused_colour = Colour.hex(0xfabd2f);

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
const play_size: f32 = 56;
const thumb: f32 = 14;
const line_width: f32 = 4;
const radius: f32 = 12;
const radius_small: f32 = 8;
const focus_width: f32 = 2;

pub const width: f32 = 360;
pub const height: f32 = 470;
const mark_top: f32 = 22;
pub const ring_left: f32 = (width - ring_size) / 2;
pub const ring_top: f32 = 18;
pub const ring_size: f32 = 300;

/// The ring's width in device pixels where `Canvas.image` puts it. A picture this size is copied
/// as it is; one a pixel off is resampled every frame, which costs sixty times as much.
pub fn ringAcross(scale: draw_mod.Scale) usize {
    return canvas_mod.squareOf(scale, ring_left, ring_top, ring_size).snap(scale).width();
}
const title_top: f32 = 310;
const detail_top: f32 = 352;
const sounds_top: f32 = 305;
const sounds_width: f32 = 92;
// ---- the one row: Play, the seek bar on its centre line with the times under its ends, and the
// speaker that opens the volume panel above it ----
const play_top: f32 = 386;
const row_mid: f32 = play_top + play_size / 2;
const bar_left: f32 = s6 + play_size + 18;
const bar_right: f32 = width - 60;
const time_top: f32 = 424;
const speaker_size: f32 = 24;
const speaker_x: f32 = width - 46;
/// The speaker's hit box: a finger's width around it, on the row.
const speaker_hit_x: f32 = speaker_x - 10;
const speaker_hit_w: f32 = speaker_size + 20;
/// The volume panel: flat, 8 px corners, quieter than the window, the slider and the number on
/// one line. The slider ends where its knob, all the way up, leaves "100%" clear.
const panel_w: f32 = 180;
const panel_x: f32 = width - 16 - panel_w;
const panel_y: f32 = 352;
const panel_h: f32 = 34;
const panel_mid: f32 = panel_y + panel_h / 2;
const panel_bar_left: f32 = panel_x + 14;
const panel_bar_right: f32 = panel_x + panel_w - 64;
const panel_number_size: f32 = 12;
const panel_ground = Colour.hex(0x111612);
const panel_edge = Colour.hex(0x1d231e);
const panel_track = Colour.hex(0x232823);
const panel_knob = Colour.hex(0xdfe4d9);
const folder_face: canvas_mod.Face = .strong;
const folder_colour = ink;
/// Half the height of Inter's digits (1490 of 2048 units), in ems: puts a number's middle on a line.
const digit_middle: f32 = 0.364;
const sheet_bottom: f32 = 300;
const sheet_rows: usize = 4;
const pitch: f32 = row_height + s1;

// ---- the timer ----
/// The pill sits at the top right, level with "lull", its chevron above the Sounds one.
const pill_w: f32 = 104;
const pill_x: f32 = width - s3 - pill_w;
const pill_y: f32 = 11;
const pill_line: f32 = 28;
const square: f32 = 7;
/// The drawer covers what the Sounds sheet does at its tallest.
const drawer_x: f32 = s3;
const drawer_w: f32 = width - 2 * s3;
const drawer_top: f32 = 56;
const drawer_h: f32 = sheet_bottom - drawer_top;
const pane_x: f32 = drawer_x + 2 * s3 - s1;
const pane_w: f32 = drawer_w - 2 * (pane_x - drawer_x);
const heading_top: f32 = drawer_top + s3;
/// The two fields share the row with the round Start button, the same gap between all three.
const field_w: f32 = (pane_w - start_w - 2 * s3) / 2;
const field_h: f32 = 40;
const field_pitch: f32 = field_h + s2;
const fields_top: f32 = 90;
/// The round Start button: as tall as the fields.
const start_w: f32 = field_h;
const link_top: f32 = fields_top + 3 * field_pitch;
const switch_w: f32 = 40;
const switch_h: f32 = 22;
const big_size: f32 = 56;
const big_top: f32 = 94;
const bar_top: f32 = 172;
const button_top: f32 = 190;
const button_w: f32 = (pane_w - s3) / 2;
const hint_top: f32 = 250;

/// What the Rust window starts with, before the ring sets it.
pub const first_tone = Colour.hex(0x98bc66);
/// The most rows kept, as the sound process sends at most 200.
const most_rows = 200;

pub const Key = union(enum) {
    space,
    enter,
    escape,
    tab,
    backtab,
    left,
    right,
    up,
    down,
    quit,
    /// Ctrl+W: the window goes away.
    close,
    /// `t`: the Timer drawer.
    timer,
    /// '0' to '9', from either row of keys.
    digit: u8,
    backspace,
    delete,
    home,
    end,
    /// Ctrl+A.
    select_all,
    other,
};

/// Where the pointer is, topmost first.
pub const Hit = union(enum) {
    none,
    play,
    /// The ring: a click plays or pauses, as Play does.
    ring,
    seek,
    /// The volume panel's slider.
    volume,
    /// The speaker after the seek bar: pointing at it opens the volume panel.
    speaker,
    /// The open volume panel off its slider, and the gap down to the speaker: keeps it open.
    panel,
    sounds,
    row: usize,
    /// Inside the list but between rows: swallowed.
    sheet,
    /// Outside the open list or drawer: a press closes it.
    backdrop,
    /// The Timer pill.
    timer,
    /// Inside the drawer but on nothing: swallowed.
    drawer,
    /// One of the six fields: focus, break, focus, break, ...
    field: u8,
    /// A row's Play.
    start: u8,
    link,
    pause,
    stop,

    fn eql(a: Hit, b: Hit) bool {
        return std.meta.eql(a, b);
    }
};

pub const Cursor = enum { default, pointer, text };

const Focus = union(enum) {
    none,
    timer,
    sounds,
    seek,
    play,
    volume,
    field: u8,
    start: u8,
    link,
    pause,
    stop,

    fn eql(a: Focus, b: Focus) bool {
        return std.meta.eql(a, b);
    }
};

/// What the six fields hold to begin with.
fn typedFrom(slots: plan.Slots) [3][2]fields.Text {
    var typed: [3][2]fields.Text = undefined;
    for (&typed, slots.slot) |*row, slot| row.* = .{ .fromNumber(slot.focus), .fromNumber(slot.rest) };
    return typed;
}

/// A field's place: its row, and focus (0) or break (1).
fn fieldBox(index: u8) [2]f32 {
    const row: f32 = @floatFromInt(index / 2);
    const x = if (index % 2 == 0) pane_x else pane_x + field_w + s3;
    return .{ x, fields_top + row * field_pitch };
}

fn startX() f32 {
    return pane_x + pane_w - start_w;
}

fn inside(x: f32, y: f32, bx: f32, by: f32, bw: f32, bh: f32) bool {
    return x >= bx and x < bx + bw and y >= by and y < by + bh;
}

/// MM:SS, minutes as long as they need.
fn clockText(buf: *[16]u8, seconds: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ seconds / 60, seconds % 60 }) catch unreachable;
}

fn phaseColour(t: link.Timer) Colour {
    if (t.paused) return paused_colour;
    return if (t.phase == .focus) focus_colour else break_colour;
}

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

/// Inside the ring's circle (the square it is drawn in, less its corners).
fn onRing(x: f32, y: f32) bool {
    const r = ring_size / 2;
    const dx = x - (ring_left + r);
    const dy = y - (ring_top + r);
    return dx * dx + dy * dy < r * r;
}

/// Points along each edge of a speaker wave.
const arc_steps = 12;

/// How far a press is pulled before it moves the window, in logical pixels: a click that shakes a
/// little stays a click.
const pull: f32 = 5;

/// A touchpad's pixels to one wheel notch over the volume.
const wheel_notch_px: f32 = 15;

const seek_slider: Slider = .{ .x = bar_left - thumb / 2, .y = row_mid - hit / 2, .w = bar_right - bar_left + thumb, .step = 30 };
const volume_slider: Slider = .{ .x = panel_bar_left - thumb / 2, .y = panel_mid - hit / 2, .w = panel_bar_right - panel_bar_left + thumb, .step = 5 };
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
    /// Where the button went down on nothing, or on the ring, until it is let go or pulled away:
    /// pulled, it moves the window, as there is no title bar to do that with.
    grip: ?[2]f32 = null,
    /// The grip was pulled: the window should move with the pointer.
    move_asked: bool = false,
    /// Escape with nothing left to close: the window should go away.
    away_asked: bool = false,
    /// The list shown when a row was pressed. A row of a list that has since been replaced is not
    /// the row under the pointer any more, so its release is no click.
    pressed_list: u64 = 0,
    seek: Drag = .{},
    volume: Drag = .{},
    /// The pointer opened the volume panel (on the speaker, the panel or the gap between).
    volume_open: bool = false,
    /// Where the pointer left the speaker for the panel. While it stays in the triangle from here to
    /// the panel's bottom edge, the panel stays open, so a slanted way up over the seek bar doesn't
    /// close it (Floating UI's safe polygon, as Radix and Headless UI menus use).
    bridge: ?[2]f32 = null,
    /// The pointer's last place, in logical pixels.
    pointer: [2]f32 = .{ -1, -1 },
    /// How far the list is scrolled, in pixels.
    scroll: f32 = 0,
    /// A wheel's turn over the volume not yet a whole notch, in 120ths of one (a high-resolution
    /// wheel sends parts), and a touchpad's in pixels.
    wheel_steps: i32 = 0,
    wheel_px: f32 = 0,
    tone: Colour = first_tone,
    ctrl: bool = false,
    shift: bool = false,

    /// The timer's slots and link as the sound process keeps them.
    timer_plan: plan.Saved = .{},
    timer: link.TimerView = .off,
    drawer_open: bool = false,
    /// The six fields, as typed. A half typed row keeps the saved slot until it is whole.
    typed: [3][2]fields.Text = typedFrom(.default),
    caret: fields.Caret = .{},
    /// Only the timer's seconds changed: the pill, and the drawer if open, are drawn again.
    timer_dirty: bool = false,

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
            .timer_plan => |saved| {
                if (saved.eql(self.timer_plan)) return;
                self.timer_plan = saved;
                // What is being typed stays. The rest shows what is saved.
                for (0..6) |i| {
                    const index: u8 = @intCast(i);
                    if (self.focus.eql(.{ .field = index })) continue;
                    self.typed[index / 2][index % 2] = .fromNumber(savedLength(saved.slots, index));
                }
            },
            .timer_state => |v| return self.timerState(v),
            .open_timer => self.showDrawer(true),
            .levels, .grant => return,
        }
        self.dirty = true;
    }

    fn timerState(self: *Ui, v: link.TimerView) void {
        if (v.eql(self.timer)) return;
        const before = self.timer;
        self.timer = v;
        // The same phase counting down: only the time is drawn again.
        if (before == .on and v == .on) {
            const a = before.on;
            const b = v.on;
            if (a.phase == b.phase and a.paused == b.paused and a.total == b.total and std.meta.eql(a.next, b.next)) {
                self.timer_dirty = true;
                return;
            }
        }
        // The drawer's controls changed: focus on one that went away is let go.
        if (!self.focusShown(self.focus)) self.setFocus(.none);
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
        if (show and self.drawer_open) self.showDrawer(false);
        if (show) self.volume_open = false;
        self.sheet_open = show;
        self.dirty = true;
        if (show) {
            self.cursor = 0;
            self.scroll = 0;
            self.request(.list);
        }
        self.setFocus(.none);
    }

    // ---- the timer ----

    fn showDrawer(self: *Ui, show: bool) void {
        if (show and self.sheet_open) self.showSheet(false);
        if (show) self.volume_open = false;
        self.drawer_open = show;
        self.dirty = true;
        self.setFocus(.none);
    }

    fn running(self: *const Ui) bool {
        return self.timer == .on;
    }

    /// Moves focus. A field left with something that can't start goes back to what is saved.
    fn setFocus(self: *Ui, to: Focus) void {
        switch (self.focus) {
            .field => |index| if (!to.eql(self.focus)) {
                const text = &self.typed[index / 2][index % 2];
                if (!fields.valid(text.slice())) text.* = .fromNumber(savedLength(self.timer_plan.slots, index));
            },
            else => {},
        }
        if (to == .field and !to.eql(self.focus)) self.caret = .all(&self.typed[to.field / 2][to.field % 2]);
        self.focus = to;
        self.dirty = true;
    }

    /// Whether the volume panel shows: the pointer is on the speaker or the panel, a drag in it
    /// goes on, or the keyboard is on the volume.
    fn panelOpen(self: *const Ui) bool {
        return self.volume_open or self.volume.active or (self.keyboard and self.focus == .volume);
    }

    /// Opens or closes the panel as the pointer comes to `where`; a drag keeps it open.
    fn followPanel(self: *Ui, where: Hit) void {
        const on = switch (where) {
            .speaker, .volume, .panel => true,
            else => false,
        };
        if (self.volume.active or on == self.volume_open) return;
        self.volume_open = on;
        self.dirty = true;
    }

    /// Starts the way up to the panel when the pointer leaves the speaker (or the gap above it)
    /// toward the panel, and ends it on the panel, back on the speaker, or out of the triangle.
    fn followBridge(self: *Ui, was: [2]f32, x: f32, y: f32) void {
        if (!self.volume_open) {
            self.bridge = null;
            return;
        }
        const on_panel = inside(x, y, panel_x, panel_y, panel_w, panel_h);
        if (self.bridge) |apex| {
            if (on_panel or !inBridge(apex, x, y) or self.hitAt(x, y).eql(.speaker)) self.bridge = null;
            return;
        }
        const from_below = self.hover.eql(.speaker) or (self.hover.eql(.panel) and !inside(was[0], was[1], panel_x, panel_y, panel_w, panel_h));
        if (!from_below or on_panel) return;
        if (inBridge(was, x, y)) self.bridge = was;
    }

    /// Whether `x, y` is in the triangle from `apex` up to the panel's bottom edge, a little wider.
    fn inBridge(apex: [2]f32, x: f32, y: f32) bool {
        const base_y = panel_y + panel_h;
        if (y > apex[1] or y < base_y - 1) return false;
        const a = [2]f32{ panel_x - 4, base_y };
        const b = [2]f32{ panel_x + panel_w + 4, base_y };
        const side = struct {
            fn of(p: [2]f32, q: [2]f32, r: [2]f32) f32 {
                return (q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0]);
            }
        }.of;
        const at = [2]f32{ x, y };
        const d1 = side(apex, a, at);
        const d2 = side(a, b, at);
        const d3 = side(b, apex, at);
        const negative = d1 < 0 or d2 < 0 or d3 < 0;
        const positive = d1 > 0 or d2 > 0 or d3 > 0;
        return !(negative and positive);
    }

    /// Whether a control is on screen now, so it can have focus.
    fn focusShown(self: *const Ui, f: Focus) bool {
        return switch (f) {
            .none, .timer, .sounds, .volume => true,
            .seek, .play => self.hasSound(),
            .field, .start, .link => self.drawer_open and !self.running(),
            .pause, .stop => self.drawer_open and self.running(),
        };
    }

    /// Saves the slots if what is typed changed them.
    fn saveTyped(self: *Ui) void {
        const merged = fields.merge(self.timer_plan.slots, self.typed);
        if (merged.eql(self.timer_plan.slots)) return;
        self.timer_plan.slots = merged;
        self.request(.{ .timer_save = merged });
    }

    fn startRow(self: *Ui, row: u8) void {
        const typed = self.typed[row];
        const slot = fields.slot(typed[0].slice(), typed[1].slice()) orelse self.timer_plan.slots.slot[row];
        self.setFocus(.none);
        self.request(.{ .timer_start = slot });
    }

    fn pauseOrResume(self: *Ui) void {
        if (self.timer != .on) return;
        self.request(if (self.timer.on.paused) .timer_resume else .timer_pause);
    }

    fn toggleLink(self: *Ui) void {
        self.timer_plan.link_sound = !self.timer_plan.link_sound;
        self.dirty = true;
        self.request(.{ .timer_link = self.timer_plan.link_sound });
    }

    /// A key for the focused field. False if the field leaves it to the window.
    fn fieldKey(self: *Ui, index: u8, k: Key, repeat: bool) bool {
        const text = &self.typed[index / 2][index % 2];
        const c = &self.caret;
        var edited = false;
        switch (k) {
            .tab, .backtab, .escape, .quit => return false,
            .digit => |d| edited = c.digit(text, d),
            .backspace => edited = c.back(text),
            .delete => edited = c.forward(text),
            .left, .right => c.step(text, k == .right, self.shift),
            .home, .up => c.move(text, 0, self.shift),
            .end, .down => c.move(text, text.len, self.shift),
            .select_all => c.* = .all(text),
            .enter => if (!repeat) self.startRow(index / 2),
            // Every other key is the field's, and does nothing.
            else => {},
        }
        if (edited) self.saveTyped();
        return true;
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
        if (self.drawer_open) {
            if (inside(x, y, pill_x, pill_y, pill_w, hit)) return .timer;
            if (!inside(x, y, drawer_x, drawer_top, drawer_w, drawer_h)) return .backdrop;
            if (self.running()) {
                if (inside(x, y, pane_x, button_top, button_w, hit)) return .pause;
                if (inside(x, y, pane_x + button_w + s3, button_top, button_w, hit)) return .stop;
                return .drawer;
            }
            for (0..6) |i| {
                const at = fieldBox(@intCast(i));
                if (inside(x, y, at[0], at[1], field_w, field_h)) return .{ .field = @intCast(i) };
            }
            for (0..3) |row| {
                const top = fields_top + @as(f32, @floatFromInt(row)) * field_pitch;
                if (inside(x, y, startX(), top, start_w, field_h)) return .{ .start = @intCast(row) };
            }
            if (inside(x, y, pane_x, link_top, pane_w, hit)) return .link;
            return .drawer;
        }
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
        if (inside(x, y, pill_x, pill_y, pill_w, hit)) return .timer;
        if (x >= sounds_x and x < sounds_x + sounds_width and y >= sounds_top and y < sounds_top + hit) return .sounds;
        if (self.panelOpen()) {
            if (inside(x, y, panel_x, panel_y, panel_w, panel_h))
                return if (x >= volume_slider.x and x < volume_slider.x + volume_slider.w) .volume else .panel;
            // The gap between the panel and the speaker, so the way up doesn't close it.
            if (x >= speaker_hit_x and x < speaker_hit_x + speaker_hit_w and y >= panel_y + panel_h and y < row_mid - hit / 2) return .panel;
        }
        if (x >= speaker_hit_x and x < speaker_hit_x + speaker_hit_w and y >= row_mid - hit / 2 and y < row_mid + hit / 2) return .speaker;
        if (self.panelOpen()) if (self.bridge) |apex| if (inBridge(apex, x, y)) return .panel;
        if (seek_slider.contains(x, y)) return .seek;
        if (x >= s6 and x < s6 + play_size and y >= play_top and y < play_top + play_size) return .play;
        if (onRing(x, y)) return .ring;
        return .none;
    }

    pub fn cursorAt(self: *const Ui, x: f32, y: f32) Cursor {
        return switch (self.hitAt(x, y)) {
            .play, .seek, .ring => if (self.hasSound()) .pointer else .default,
            .volume, .sounds, .timer, .start, .link, .pause, .stop => .pointer,
            .speaker, .panel => .default,
            .field => .text,
            .row => |i| if (self.rows[i].playable) .pointer else .default,
            else => .default,
        };
    }

    pub fn pointerMoved(self: *Ui, x: f32, y: f32) void {
        const was = self.pointer;
        self.pointer = .{ x, y };
        if (self.grip) |from| if (std.math.hypot(x - from[0], y - from[1]) >= pull) {
            // The compositor takes the pointer from here on, so no release comes: no click either.
            self.grip = null;
            self.pressed = .none;
            self.move_asked = true;
        };
        self.followBridge(was, x, y);
        var now = self.hitAt(x, y);
        // Onto the speaker opens the panel, and then what is under the pointer may be it.
        self.followPanel(now);
        now = self.hitAt(x, y);
        self.followPanel(now);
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
        self.wheelAway();
        self.bridge = null;
        self.grip = null;
        self.pointer = .{ -1, -1 };
        self.followPanel(.none);
        if (!self.hover.eql(.none)) self.dirty = true;
        self.hover = .none;
    }

    pub fn press(self: *Ui, x: f32, y: f32) void {
        const where = self.hitAt(x, y);
        self.pressed = where;
        self.pressed_list = self.list;
        self.grip = switch (where) {
            // Around an open list or drawer too: the press closes it, a pull still moves the window.
            .none, .ring, .backdrop, .sheet, .drawer => .{ x, y },
            else => null,
        };
        self.dirty = true;
        // A press anywhere but the field it is in lets the field go.
        if (self.focus == .field and !where.eql(.{ .field = self.focus.field })) self.setFocus(.none);
        switch (where) {
            // Closes the list or drawer without also pressing what was under it.
            .backdrop => {
                self.pressed = .none;
                if (self.drawer_open) self.showDrawer(false) else self.showSheet(false);
            },
            // A disclosure opens on press. Actions wait for release.
            .sounds => self.showSheet(!self.sheet_open),
            .timer => self.showDrawer(!self.drawer_open),
            .field => |index| self.setFocus(.{ .field = index }),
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
        self.grip = null;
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
            // Let go off the panel, it closes.
            self.followPanel(where);
        }
        // A click happens on release inside what was pressed, so sliding off cancels.
        switch (self.pressed) {
            .play => if (where.eql(.play)) self.toggle(),
            .ring => if (where.eql(.ring)) self.toggle(),
            .row => |i| if (where.eql(.{ .row = i }) and self.list == self.pressed_list) self.choose(i),
            .start => |row| if (where.eql(.{ .start = row }) and !self.running()) self.startRow(row),
            .link => if (where.eql(.link)) self.toggleLink(),
            .pause => if (where.eql(.pause)) self.pauseOrResume(),
            .stop => if (where.eql(.stop) and self.running()) self.request(.timer_stop),
            else => {},
        }
        self.pressed = .none;
        self.dirty = true;
    }

    /// A wheel turn: `by` in pixels, and `steps120` its notches in 120ths when a wheel made it
    /// (0 from a touchpad). Over the Sounds list it scrolls. Over the speaker or its open panel,
    /// each notch is one 5% step, as the keys and the tray take, up louder, with the panel showing
    /// it; a touchpad counts 15 px a notch, as zui counts a notch without pixels.
    pub fn wheel(self: *Ui, x: f32, y: f32, by: f32, steps120: i32) void {
        const where = self.hitAt(x, y);
        switch (where) {
            .row, .sheet => if (self.row_count > self.rowsShown()) {
                self.scroll = std.math.clamp(self.scroll + by, 0, self.maxScroll());
                self.dirty = true;
            },
            .speaker, .volume, .panel => {
                self.followPanel(where);
                self.wheelVolume(by, steps120);
            },
            else => self.wheelAway(),
        }
    }

    fn wheelVolume(self: *Ui, by: f32, steps120: i32) void {
        if (steps120 != 0) {
            self.wheel_px = 0;
            self.wheel_steps +|= steps120;
        } else {
            self.wheel_px = std.math.clamp(self.wheel_px + by, -100 * wheel_notch_px, 100 * wheel_notch_px);
            const whole = @trunc(self.wheel_px / wheel_notch_px);
            self.wheel_px -= whole * wheel_notch_px;
            self.wheel_steps +|= @as(i32, @intFromFloat(whole)) * 120;
        }
        const notches = @divTrunc(self.wheel_steps, 120);
        self.wheel_steps -= notches * 120;
        if (notches != 0) self.louder(-@as(i64, notches) * @as(i64, @intCast(volume_slider.step)));
    }

    /// The wheel turned elsewhere: a part notch left over the volume doesn't count later.
    fn wheelAway(self: *Ui) void {
        self.wheel_steps = 0;
        self.wheel_px = 0;
    }

    // ---- keys ----

    /// A key press. `repeat` is a held key repeating.
    pub fn key(self: *Ui, k: Key, repeat: bool) void {
        self.dirty = true;
        // A field takes every key but the ones that leave it.
        if (self.focus == .field) if (self.fieldKey(self.focus.field, k, repeat)) return;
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
                if (self.drawer_open) return self.showDrawer(false);
                if (!self.keyboard and self.focus == .none) {
                    self.away_asked = true;
                    return;
                }
                self.keyboard = false;
                self.setFocus(.none);
                return;
            },
            .quit => return self.request(.quit),
            .timer => {
                if (!repeat) self.showDrawer(!self.drawer_open);
                return;
            },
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
        const pressed = k == .space or k == .enter;
        switch (self.focus) {
            .timer => if (pressed) {
                if (!repeat) self.showDrawer(!self.drawer_open);
                return;
            },
            .start => |row| if (pressed) {
                if (!repeat and !self.running()) self.startRow(row);
                return;
            },
            .link => if (pressed) {
                if (!repeat) self.toggleLink();
                return;
            },
            .pause => if (pressed) {
                if (!repeat) self.pauseOrResume();
                return;
            },
            .stop => if (pressed) {
                if (!repeat and self.running()) self.request(.timer_stop);
                return;
            },
            .field => {},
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

    /// Every control in reading order: the pill, the drawer's when it is open, then the player's.
    const focus_order = [_]Focus{
        .none,           .timer,          .{ .field = 0 }, .{ .field = 1 }, .{ .start = 0 }, .{ .field = 2 }, .{ .field = 3 }, .{ .start = 1 },
        .{ .field = 4 }, .{ .field = 5 }, .{ .start = 2 }, .link,           .pause,          .stop,           .sounds,         .seek,
        .play,           .volume,
    };

    fn moveFocus(self: *Ui, forward: bool) void {
        const order = focus_order;
        var at: usize = for (order, 0..) |f, i| {
            if (f.eql(self.focus)) break i;
        } else 0;
        for (0..order.len) |_| {
            at = if (forward) (at + 1) % order.len else (at + order.len - 1) % order.len;
            if (self.focusShown(order[at])) return self.setFocus(order[at]);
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
            _ = c.text(fonts, .figures, time_size, bar_left, time_top, if (self.seek.active) ink else quiet, timecode.format(&buf, self.seekShown()), null, 0);
            const total = timecode.format(&buf, self.status.total);
            const w = Canvas.measure(fonts, .figures, time_size, 0, total);
            _ = c.text(fonts, .figures, time_size, bar_right - w, time_top, quiet, total, null, 0);
        }
        self.drawPlay(c);
        self.drawSpeaker(c);
        self.drawPill(c, fonts);
        if (self.panelOpen()) self.drawPanel(c, fonts);
        if (self.drawer_open) self.drawDrawer(c, fonts);
        if (self.sheet_open) self.drawSheet(c, fonts);
    }

    fn drawChevron(c: *Canvas, x: f32, y: f32, up: bool, colour: Colour) void {
        const down_shape = [_][2]f32{ .{ 0, 0 }, .{ 10, 0 }, .{ 5, 6 } };
        const up_shape = [_][2]f32{ .{ 0, 6 }, .{ 5, 0 }, .{ 10, 6 } };
        c.path(x, y, 10, 6, 10, 6, &.{if (up) &up_shape else &down_shape}, colour);
    }

    /// "Timer ▾" when idle, the time left when one runs.
    fn drawPill(self: *const Ui, c: *Canvas, fonts: *const Fonts) void {
        if (self.keyboard and self.focus == .timer) c.box(pill_x, pill_y, pill_w, hit, radius_small, ink, focus_width);
        const lit = self.hover.eql(.timer) or self.drawer_open;
        const colour = if (lit) ink else quiet;
        const ax = pill_x + pill_w - s3 - 10;
        drawChevron(c, ax, pill_y + (hit - 6) / 2, self.drawer_open, colour);
        switch (self.timer) {
            .off => {
                const tw = Canvas.measure(fonts, .body, label_size, 0, "Timer");
                const lh = Canvas.lineHeight(fonts, .body, label_size);
                const tx = ax - 2 * s2 - tw;
                _ = c.text(fonts, .body, label_size, tx, pill_y + (hit - lh) / 2, colour, "Timer", null, 0);
                c.box(tx - s2 - square, pill_y + (hit - square) / 2, square, square, 1.5, quiet, 0);
            },
            .on => |t| {
                const tint = phaseColour(t);
                const line_y = pill_y + (hit - pill_line) / 2;
                c.box(pill_x + s1, line_y, pill_w - 2 * s1, pill_line, pill_line / 2, tint.mix(ground, if (lit) 0.2 else 0.5), 1.5);
                var buf: [16]u8 = undefined;
                const time = clockText(&buf, t.seconds);
                const tw = Canvas.measure(fonts, .figures, label_size, 0, time);
                const lh = Canvas.lineHeight(fonts, .figures, label_size);
                const tx = ax - s2 - tw;
                _ = c.text(fonts, .figures, label_size, tx, pill_y + (hit - lh) / 2, ink, time, null, 0);
                c.box(tx - s2 - square, pill_y + (hit - square) / 2, square, square, 1.5, tint, 0);
            },
        }
    }

    fn drawDrawer(self: *const Ui, c: *Canvas, fonts: *const Fonts) void {
        c.box(drawer_x, drawer_top, drawer_w, drawer_h, radius, edge, 0);
        c.box(drawer_x + 1, drawer_top + 1, drawer_w - 2, drawer_h - 2, radius - 1, raised, 0);
        switch (self.timer) {
            .off => self.drawSlots(c, fonts),
            .on => |t| self.drawRunning(c, fonts, t),
        }
    }

    fn drawSlots(self: *const Ui, c: *Canvas, fonts: *const Fonts) void {
        _ = c.text(fonts, .body, label_size, pane_x, heading_top, quiet, "Focus", null, 0);
        _ = c.text(fonts, .body, label_size, pane_x + field_w + s3, heading_top, quiet, "Break", null, 0);
        for (0..6) |i| self.drawField(c, fonts, @intCast(i));
        for (0..3) |i| {
            const row: u8 = @intCast(i);
            const row_top = fields_top + @as(f32, @floatFromInt(row)) * field_pitch;
            // Round, like the player's play button.
            const d = start_w;
            const top = row_top;
            const x = startX();
            if (self.keyboard and self.focus.eql(.{ .start = row })) c.box(x - s1, top - s1, d + 2 * s1, d + 2 * s1, d / 2 + s1, ink, focus_width);
            const down = self.pressed.eql(.{ .start = row }) and self.hover.eql(.{ .start = row });
            const fill = if (down) focus_colour.darker(0.18) else if (self.hover.eql(.{ .start = row })) focus_colour.brighter(0.10) else focus_colour;
            c.box(x, top, d, d, d / 2, fill, 0);
            // The player's icon at the player's proportion (26 in 64).
            const icon = 16;
            const triangle = [_][2]f32{ .{ 7, 3 }, .{ 21, 12 }, .{ 7, 21 } };
            c.path(x + (d - icon) / 2, top + (d - icon) / 2, icon, icon, 24, 24, &.{&triangle}, on_tone);
        }
        // The link: a switch on a row of its own.
        const linked = self.timer_plan.link_sound;
        if (self.keyboard and self.focus == .link) c.box(pane_x - s1, link_top, pane_w + 2 * s1, hit, radius_small, ink, focus_width);
        const lit = self.hover.eql(.link);
        _ = c.text(fonts, .body, label_size, pane_x, link_top + s1, if (lit) white else ink, "Link sound", null, 0);
        _ = c.text(fonts, .body, time_size, pane_x, link_top + s1 + 20, quiet, "Play focus \u{00b7} pause break", pane_w - switch_w - s3, 0);
        const sx = pane_x + pane_w - switch_w;
        const sy = link_top + (hit - switch_h) / 2;
        c.box(sx, sy, switch_w, switch_h, switch_h / 2, if (linked) focus_colour else track_colour, 0);
        const knob = switch_h - 2 * 3;
        c.box(if (linked) sx + switch_w - 3 - knob else sx + 3, sy + 3, knob, knob, knob / 2, if (linked) on_tone else quiet, 0);
    }

    fn drawField(self: *const Ui, c: *Canvas, fonts: *const Fonts, index: u8) void {
        const at = fieldBox(index);
        const text = &self.typed[index / 2][index % 2];
        const focused = self.focus.eql(.{ .field = index });
        const hovered = self.hover.eql(.{ .field = index });
        c.box(at[0], at[1], field_w, field_h, radius_small, if (focused) ink else edge, if (focused) focus_width else 1);
        c.box(at[0] + 2, at[1] + 2, field_w - 4, field_h - 4, radius_small - 2, if (hovered and !focused) row_hover else row_colour, 0);
        const size = body_size;
        const lh = Canvas.lineHeight(fonts, .figures, size);
        const tx = at[0] + s3;
        const ty = at[1] + (field_h - lh) / 2;
        const shown = text.slice();
        if (focused and self.caret.selected()) {
            const r = self.caret.range();
            const x0 = tx + Canvas.measure(fonts, .figures, size, 0, shown[0..r[0]]);
            const x1 = tx + Canvas.measure(fonts, .figures, size, 0, shown[0..r[1]]);
            c.box(x0, ty, x1 - x0, lh, 2, focus_colour.mix(row_colour, 0.55), 0);
        }
        _ = c.text(fonts, .figures, size, tx, ty, if (fields.valid(shown)) ink else quiet, shown, null, 0);
        if (focused and !self.caret.selected()) {
            const cx = tx + Canvas.measure(fonts, .figures, size, 0, shown[0..@min(self.caret.at, text.len)]);
            c.box(cx, ty + 2, 2, lh - 4, 0, ink, 0);
        }
        const unit = "min";
        const uw = Canvas.measure(fonts, .body, time_size, 0, unit);
        const ulh = Canvas.lineHeight(fonts, .body, time_size);
        _ = c.text(fonts, .body, time_size, at[0] + field_w - s3 - uw, at[1] + (field_h - ulh) / 2, quiet, unit, null, 0);
    }

    fn drawRunning(self: *const Ui, c: *Canvas, fonts: *const Fonts, t: link.Timer) void {
        const tint = phaseColour(t);
        const lh = Canvas.lineHeight(fonts, .body, body_size);
        c.box(pane_x, heading_top + (lh - square) / 2, square, square, 1.5, tint, 0);
        const label = if (t.paused) "Paused" else if (t.phase == .focus) "Focus" else "Break";
        _ = c.text(fonts, .body, body_size, pane_x + square + s2, heading_top, ink, label, null, 0);
        var then_buf: [32]u8 = undefined;
        const then = if (t.next) |minutes| std.fmt.bufPrint(&then_buf, "then {d} min break", .{minutes}) catch unreachable else "then stop";
        const thw = Canvas.measure(fonts, .body, label_size, 0, then);
        const thl = Canvas.lineHeight(fonts, .body, label_size);
        _ = c.text(fonts, .body, label_size, pane_x + pane_w - thw, heading_top + (lh - thl) / 2, quiet, then, null, 0);
        var buf: [16]u8 = undefined;
        const time = clockText(&buf, t.seconds);
        const bw = Canvas.measure(fonts, .clock, big_size, 0, time);
        _ = c.text(fonts, .clock, big_size, (width - bw) / 2, big_top, if (t.paused) quiet else ink, time, null, 0);
        // How much of the phase has gone.
        c.box(pane_x, bar_top, pane_w, line_width, line_width / 2, track_colour, 0);
        const part: f32 = if (t.total > 0) std.math.clamp(1 - @as(f32, @floatFromInt(t.seconds)) / @as(f32, @floatFromInt(t.total)), 0, 1) else 0;
        if (part > 0) c.box(pane_x, bar_top, @max(pane_w * part, line_width), line_width, line_width / 2, tint, 0);
        self.drawButton(c, fonts, .pause, pane_x, if (t.paused) "Resume" else "Pause", tint);
        self.drawButton(c, fonts, .stop, pane_x + button_w + s3, "Stop", null);
        const hint_text = "Drag the floating timer to move it";
        const hw = Canvas.measure(fonts, .body, time_size, 0, hint_text);
        _ = c.text(fonts, .body, time_size, @max(pane_x, pane_x + (pane_w - hw) / 2), hint_top, quiet, hint_text, pane_w, 0);
    }

    /// One of the two equal buttons. `tone` fills it; without one it is quiet.
    fn drawButton(self: *const Ui, c: *Canvas, fonts: *const Fonts, which: Hit, x: f32, label: []const u8, tone: ?Colour) void {
        const focus_now: Focus = if (which == .pause) .pause else .stop;
        if (self.keyboard and self.focus.eql(focus_now)) c.box(x - s1, button_top - s1, button_w + 2 * s1, hit + 2 * s1, radius_small + s1, ink, focus_width);
        const hovered = self.hover.eql(which);
        const down = hovered and self.pressed.eql(which);
        const base = tone orelse row_colour;
        const fill = if (down) base.darker(0.18) else if (hovered) base.brighter(if (tone == null) 0.3 else 0.1) else base;
        c.box(x, button_top, button_w, hit, radius_small, fill, 0);
        const tw = Canvas.measure(fonts, .body, body_size, 0, label);
        const lh = Canvas.lineHeight(fonts, .body, body_size);
        _ = c.text(fonts, .body, body_size, x + (button_w - tw) / 2, button_top + (hit - lh) / 2, if (tone == null) ink else on_tone, label, null, 0);
    }

    /// What the timer's seconds paint: the pill, and the drawer while it is open.
    pub fn timerArea(self: *const Ui, c: *const Canvas) Rect {
        var area = c.cover(pill_x, pill_y, pill_w, hit, 1);
        if (self.drawer_open) area = area.join(c.cover(drawer_x, drawer_top, drawer_w, drawer_h, 1));
        return area;
    }

    fn drawSoundsButton(self: *const Ui, c: *Canvas, fonts: *const Fonts) void {
        if (self.keyboard and self.focus == .sounds) c.box(sounds_x, sounds_top, sounds_width, hit, radius_small, ink, focus_width);
        const lit = self.hover.eql(.sounds) or self.sheet_open;
        const colour = if (lit) ink else quiet;
        const tw = Canvas.measure(fonts, .body, label_size, 0, "Sounds");
        const lh = Canvas.lineHeight(fonts, .body, label_size);
        _ = c.text(fonts, .body, label_size, sounds_x + sounds_width - s3 - 2 * s2 - tw, sounds_top + (hit - lh) / 2, colour, "Sounds", null, 0);
        drawChevron(c, sounds_x + sounds_width - s3 - 10, sounds_top + (hit - 6) / 2, self.sheet_open, colour);
    }

    fn drawSlider(self: *const Ui, c: *Canvas, s: Slider, value: u64, maximum: u64, enabled: bool, focused: bool, lit: bool) void {
        if (self.keyboard and focused) c.box(s.x, s.y + (hit - s6) / 2, s.w, s6, radius_small, ink, focus_width);
        const part: f32 = if (maximum > 0) std.math.clamp(@as(f32, @floatFromInt(value)) / @as(f32, @floatFromInt(maximum)), 0, 1) else 0;
        const line_y = s.y + (hit - line_width) / 2;
        c.box(s.x + thumb / 2, line_y, s.span(), line_width, line_width / 2, track_colour, 0);
        if (part > 0) c.box(s.x + thumb / 2, line_y, s.span() * part, line_width, line_width / 2, if (enabled) self.tone else track_colour, 0);
        if (enabled) c.box(s.x + s.span() * part, s.y + (hit - thumb) / 2, thumb, thumb, thumb / 2, if (lit) white else ink, 0);
    }

    /// The speaker, with no wave at 0, one to half way, two above.
    fn drawSpeaker(self: *const Ui, c: *Canvas) void {
        const lit = self.panelOpen() or self.hover.eql(.speaker);
        const body = rounded(.{ .{ 1, 9 }, .{ 4.5, 9 }, .{ 9, 5 }, .{ 9, 19 }, .{ 4.5, 15 }, .{ 1, 15 } }, 1.1);
        const level = self.volumeShown();
        const low = arc(3.5, 46);
        const mid = arc(7.5, 48);
        const high = arc(11.5, 50);
        // Off: a cross where the waves go.
        const cross_a = capsule(.{ 13.5, 9 }, .{ 19.5, 15 });
        const cross_b = capsule(.{ 13.5, 15 }, .{ 19.5, 9 });
        const shapes: []const []const [2]f32 = if (level == 0) &.{ &body, &cross_a, &cross_b } else if (level <= 33) &.{ &body, &low } else if (level <= 66) &.{ &body, &low, &mid } else &.{ &body, &low, &mid, &high };
        c.path(speaker_x, row_mid - speaker_size / 2, speaker_size, speaker_size, 24, 24, shapes, if (lit) ink else quiet);
    }

    const corner_steps = 4;
    const cap_steps = 5;

    /// A polygon with each corner turned into an arc of radius `r`.
    fn rounded(comptime corners: [6][2]f32, r: f32) [6 * (corner_steps + 1)][2]f32 {
        var out: [6 * (corner_steps + 1)][2]f32 = undefined;
        for (corners, 0..) |p, i| {
            const a = corners[(i + 5) % 6];
            const b = corners[(i + 1) % 6];
            const u = unitOf(.{ a[0] - p[0], a[1] - p[1] });
            const v = unitOf(.{ b[0] - p[0], b[1] - p[1] });
            const half = std.math.acos(std.math.clamp(u[0] * v[0] + u[1] * v[1], -1, 1)) / 2;
            const d = r / @tan(half);
            const bis = unitOf(.{ u[0] + v[0], u[1] + v[1] });
            const centre = [2]f32{ p[0] + bis[0] * r / @sin(half), p[1] + bis[1] * r / @sin(half) };
            const t1 = [2]f32{ p[0] + u[0] * d, p[1] + u[1] * d };
            const t2 = [2]f32{ p[0] + v[0] * d, p[1] + v[1] * d };
            const a1 = std.math.atan2(t1[1] - centre[1], t1[0] - centre[0]);
            var a2 = std.math.atan2(t2[1] - centre[1], t2[0] - centre[0]);
            if (a2 - a1 > std.math.pi) a2 -= 2 * std.math.pi;
            if (a1 - a2 > std.math.pi) a2 += 2 * std.math.pi;
            for (0..corner_steps + 1) |k| {
                const t = a1 + (a2 - a1) * @as(f32, @floatFromInt(k)) / corner_steps;
                out[i * (corner_steps + 1) + k] = .{ centre[0] + r * @cos(t), centre[1] + r * @sin(t) };
            }
        }
        return out;
    }

    fn unitOf(v: [2]f32) [2]f32 {
        const l = @sqrt(v[0] * v[0] + v[1] * v[1]);
        return .{ v[0] / l, v[1] / l };
    }

    /// A line 2 units thick from `p0` to `p1`, with round ends.
    fn capsule(p0: [2]f32, p1: [2]f32) [2 * (cap_steps + 1)][2]f32 {
        var out: [2 * (cap_steps + 1)][2]f32 = undefined;
        const dir = std.math.atan2(p1[1] - p0[1], p1[0] - p0[0]);
        for (0..cap_steps + 1) |k| {
            const t = dir - std.math.pi / 2.0 + std.math.pi * @as(f32, @floatFromInt(k)) / cap_steps;
            out[k] = .{ p1[0] + @cos(t), p1[1] + @sin(t) };
            out[cap_steps + 1 + k] = .{ p0[0] + @cos(t + std.math.pi), p0[1] + @sin(t + std.math.pi) };
        }
        return out;
    }

    /// One of the speaker's waves: a band 2 units thick around `r`, `degrees` either side of level,
    /// centred where the speaker's cone ends, with round ends.
    fn arc(r: f32, degrees: f32) [2 * (arc_steps + 1) + 2 * (cap_steps - 1)][2]f32 {
        var out: [2 * (arc_steps + 1) + 2 * (cap_steps - 1)][2]f32 = undefined;
        const cx: f32 = 10;
        const cy: f32 = 12;
        const span = degrees * std.math.pi / 180;
        var n: usize = 0;
        // Outside edge, top to bottom.
        for (0..arc_steps + 1) |i| {
            const t = (@as(f32, @floatFromInt(i)) / arc_steps * 2 - 1) * span;
            out[n] = .{ cx + (r + 1) * @cos(t), cy + (r + 1) * @sin(t) };
            n += 1;
        }
        // The bottom end's cap: a half circle around the band's middle.
        for (1..cap_steps) |k| {
            const e = [2]f32{ cx + r * @cos(span), cy + r * @sin(span) };
            const t = span + std.math.pi * @as(f32, @floatFromInt(k)) / cap_steps;
            out[n] = .{ e[0] + @cos(t), e[1] + @sin(t) };
            n += 1;
        }
        // Inside edge, bottom to top.
        for (0..arc_steps + 1) |i| {
            const t = (1 - @as(f32, @floatFromInt(i)) / arc_steps * 2) * span;
            out[n] = .{ cx + (r - 1) * @cos(t), cy + (r - 1) * @sin(t) };
            n += 1;
        }
        // The top end's cap.
        for (1..cap_steps) |k| {
            const e = [2]f32{ cx + r * @cos(-span), cy + r * @sin(-span) };
            const t = -span + std.math.pi + std.math.pi * @as(f32, @floatFromInt(k)) / cap_steps;
            out[n] = .{ e[0] + @cos(t), e[1] + @sin(t) };
            n += 1;
        }
        return out;
    }

    /// The volume panel: a flat box, the slider, and the number centred on the slider's line.
    fn drawPanel(self: *const Ui, c: *Canvas, fonts: *const Fonts) void {
        c.box(panel_x, panel_y, panel_w, panel_h, radius_small, panel_ground, 0);
        c.box(panel_x, panel_y, panel_w, panel_h, radius_small, panel_edge, 1);
        const s = volume_slider;
        const value = self.volumeShown();
        const part = @as(f32, @floatFromInt(value)) / 100;
        if (self.keyboard and self.focus == .volume) c.box(s.x, panel_mid - s6 / 2, s.w, s6, radius_small, ink, focus_width);
        c.box(s.x + thumb / 2, panel_mid - line_width / 2, s.span(), line_width, line_width / 2, panel_track, 0);
        if (part > 0) c.box(s.x + thumb / 2, panel_mid - line_width / 2, s.span() * part, line_width, line_width / 2, self.tone, 0);
        const lit = self.hover.eql(.volume) or self.volume.active;
        c.box(s.x + s.span() * part, panel_mid - thumb / 2, thumb, thumb, thumb / 2, if (lit) white else panel_knob, 0);
        var buf: [8]u8 = undefined;
        const percent = std.fmt.bufPrint(&buf, "{d}%", .{value}) catch unreachable;
        const w = Canvas.measure(fonts, .figures, panel_number_size, 0, percent);
        const top = panel_mid - Canvas.ascent(fonts, .figures, panel_number_size) + digit_middle * panel_number_size;
        _ = c.text(fonts, .figures, panel_number_size, panel_x + panel_w - 12 - w, top, quiet, percent, null, 0);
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
        const icon = 24.0;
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
        // Under "No sounds yet" one line; under the rows "Add more to" on the left and the folder,
        // heavier and brighter, on the right, ending where the lengths do.
        const inset = 2 * s3 - s1;
        const fit = sheet_w - 2 * inset;
        const flh = Canvas.lineHeight(fonts, .body, label_size);
        const fy = top + h - hit + s1 + (hit - s2 - flh) / 2;
        if (self.row_count == 0) {
            _ = c.text(fonts, .body, label_size, sheet_x + inset, fy, quiet, "Add .opus files to ~/Music/lull.", fit, 0);
        } else {
            const folder = "~/Music/lull";
            const fw = @min(fit, Canvas.measure(fonts, folder_face, label_size, 0, folder));
            _ = c.text(fonts, folder_face, label_size, sheet_x + sheet_w - inset - fw, fy, folder_colour, folder, fit, 0);
            _ = c.text(fonts, .body, label_size, sheet_x + inset, fy, quiet, "Add more to", fit - fw - s6, 0);
        }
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

/// A field's saved length: focus for even fields, break for odd.
fn savedLength(slots: plan.Slots, index: u8) u16 {
    const slot = slots.slot[index / 2];
    return if (index % 2 == 0) slot.focus else slot.rest;
}

fn upperAscii(buf: *[256]u8, text: []const u8) []const u8 {
    const len = @min(text.len, buf.len);
    for (buf[0..len], text[0..len]) |*out, ch| out.* = std.ascii.toUpper(ch);
    return buf[0..len];
}

// ---- The Rust window's promises, in memory ----

const testing = std.testing;
/// The window in whole pixels at 1x, for the tests' pictures.
const test_w: usize = @intFromFloat(width);
const test_h: usize = @intFromFloat(height);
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
    click(&ui, 52, 414);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .set_playing = true }}), taken(&ui, &buf));
    try testing.expect(ui.playing());
    click(&ui, 52, 414);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .set_playing = false }}), taken(&ui, &buf));
    ui.pointerMoved(52, 414);
    ui.press(52, 414);
    ui.pointerMoved(220, 250);
    ui.release(220, 250);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
}

test "seek commits on release" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    ui.pointerMoved(130, 414);
    ui.press(130, 414);
    ui.pointerMoved(199, 414);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    ui.release(199, 414);
    const got = taken(&ui, &buf);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expect(@max(got[0].seek, 14_406) - @min(got[0].seek, 14_406) < 150);

    ui.press(130, 414);
    ui.pointerMoved(280, 414);
    ui.key(.escape, false);
    ui.release(280, 414);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);

    ui.press(199, 414);
    ui.pointerMoved(900, 414);
    ui.release(900, 414);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .seek = 28_813 }}), taken(&ui, &buf));
}

test "the speaker opens the volume panel, and the volume follows a drag in it" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    // Closed, the panel's place is the window's: nothing to drag there.
    try testing.expect(!ui.hitAt(202, 369).eql(.volume));
    ui.pointerMoved(326, 414);
    try testing.expect(ui.panelOpen() and ui.hitAt(202, 369).eql(.volume));
    // The gap on the way up, and the number's end of the panel, keep it open.
    ui.pointerMoved(326, 389);
    ui.pointerMoved(330, 369);
    try testing.expect(ui.panelOpen());
    ui.pointerMoved(202, 369);
    ui.press(202, 369);
    ui.pointerMoved(229, 369);
    const sent = taken(&ui, &buf);
    try testing.expect(sent.len >= 2 and sent[sent.len - 1].volume >= 48 and sent[sent.len - 1].volume <= 52);
    // A drag off the panel keeps it open; let go there, it closes.
    ui.pointerMoved(229, 250);
    try testing.expect(ui.panelOpen());
    ui.release(229, 250);
    try testing.expect(!ui.panelOpen());
    // Onto the seek bar from the panel closes it too, and so does leaving the window.
    ui.pointerMoved(326, 414);
    ui.pointerMoved(202, 369);
    ui.pointerMoved(199, 414);
    try testing.expect(!ui.panelOpen());
    ui.pointerMoved(326, 414);
    ui.pointerLeft();
    try testing.expect(!ui.panelOpen());
    // The Sounds list or the Timer drawer closes it.
    ui.pointerMoved(326, 414);
    ui.showSheet(true);
    try testing.expect(!ui.panelOpen());
}

test "at 100% the knob leaves the number clear" {
    const fonts_mod = @import("fonts.zig");
    var used: fonts_mod.Used = undefined;
    const fonts = fonts_mod.load(&used);
    const w = Canvas.measure(&fonts, .figures, panel_number_size, 0, "100%");
    const knob_right = volume_slider.x + volume_slider.w;
    try testing.expect(panel_x + panel_w - 12 - w - knob_right >= 8);
}

test "pulling on nothing, or on the ring, moves the window" {
    var buf: [8]link.Request = undefined;
    // Beside the title, under the seek bar, in a corner beside the ring, and on the ring.
    for ([_][2]f32{ .{ 120, 340 }, .{ 200, 458 }, .{ 40, 60 }, .{ 180, 168 } }) |at| {
        var ui = rainUi(.paused);
        ui.pointerMoved(at[0], at[1]);
        ui.press(at[0], at[1]);
        // A hand that shakes a little doesn't.
        ui.pointerMoved(at[0] + 3, at[1] + 3);
        try testing.expect(!ui.move_asked);
        ui.pointerMoved(at[0] + 4, at[1] + 4);
        try testing.expect(ui.move_asked);
        // Once a pull, and the ring takes it for no click.
        ui.move_asked = false;
        ui.pointerMoved(at[0] + 20, at[1] + 4);
        ui.release(at[0] + 2, at[1]);
        try testing.expect(!ui.move_asked);
        try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
        // Moving with nothing pressed doesn't.
        ui.pointerMoved(at[0] + 60, at[1]);
        try testing.expect(!ui.move_asked);
    }
    // A pull on a control is the control's.
    for ([_][2]f32{ .{ 52, 414 }, .{ 130, 414 }, .{ 326, 414 }, .{ 300, 327 }, .{ 300, 33 } }) |at| {
        var ui = rainUi(.paused);
        ui.pointerMoved(at[0], at[1]);
        ui.press(at[0], at[1]);
        ui.pointerMoved(at[0] + 30, at[1] - 30);
        ui.release(at[0] + 30, at[1] - 30);
        try testing.expect(!ui.move_asked);
    }
    // Around an open drawer or list the press closes it, and the same press can pull.
    for ([_]bool{ true, false }) |sheet| {
        var ui = rainUi(.paused);
        if (sheet) ui.showSheet(true) else ui.showDrawer(true);
        ui.pointerMoved(120, 340);
        ui.press(120, 340);
        ui.pointerMoved(140, 340);
        try testing.expect(ui.move_asked and !ui.sheet_open and !ui.drawer_open);
    }
}

test "Escape with nothing open puts the window away" {
    var ui = rainUi(.playing);
    ui.showSheet(true);
    ui.key(.escape, false);
    try testing.expect(!ui.sheet_open and !ui.away_asked);
    ui.showDrawer(true);
    ui.key(.escape, false);
    try testing.expect(!ui.drawer_open and !ui.away_asked);
    // A drag, and the keyboard's ring, go first.
    ui.pointerMoved(130, 414);
    ui.press(130, 414);
    ui.key(.escape, false);
    ui.release(130, 414);
    try testing.expect(!ui.away_asked);
    ui.key(.tab, false);
    ui.key(.escape, false);
    try testing.expect(!ui.away_asked);
    ui.key(.escape, false);
    try testing.expect(ui.away_asked);
}

test "the keyboard on the volume shows the panel" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    ui.keyboard = true;
    ui.setFocus(.volume);
    try testing.expect(ui.panelOpen());
    ui.key(.right, false);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .volume = 50 }}), taken(&ui, &buf));
    ui.setFocus(.none);
    try testing.expect(!ui.panelOpen());
}

test "a click on the ring plays or pauses" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    try testing.expectEqual(Cursor.pointer, ui.cursorAt(180, 168));
    ui.press(180, 168);
    ui.release(200, 200);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .set_playing = true }}), taken(&ui, &buf));
    // Slid off before letting go: nothing.
    ui.press(180, 168);
    ui.release(180, 420);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    // The square's corner isn't the ring; the Timer pill over its edge is the pill's.
    try testing.expect(ui.hitAt(74, 22).eql(.none));
    try testing.expect(ui.hitAt(pill_x + 4, pill_y + 30).eql(.timer));
    // With the Sounds list or the Timer drawer open, a click on the ring only closes it.
    for ([_]bool{ true, false }) |sheet| {
        if (sheet) ui.showSheet(true) else ui.showDrawer(true);
        _ = taken(&ui, &buf);
        // Where the ring shows past the drawer and the list (the drawer covers 56 to 300).
        ui.press(180, 40);
        ui.release(180, 40);
        try testing.expect(!ui.sheet_open and !ui.drawer_open);
        for (taken(&ui, &buf)) |r| try testing.expect(r != .set_playing);
    }
    // Closed, the ring is the ring again: playing since the first click, it pauses.
    ui.press(180, 40);
    ui.release(180, 40);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .set_playing = false }}), taken(&ui, &buf));
    // With no sound, it does nothing and shows no hand.
    var empty: Ui = .{};
    try testing.expectEqual(Cursor.default, empty.cursorAt(180, 168));
    empty.press(180, 168);
    empty.release(180, 168);
    try testing.expectEqual(@as(usize, 0), taken(&empty, &buf).len);
}

test "the wheel over the speaker turns the volume, 5% a notch, with the panel showing" {
    var ui = rainUi(.paused);
    var buf: [32]link.Request = undefined;
    // On the speaker: a notch up is louder, two down quieter, and the panel opens.
    ui.wheel(326, 414, -15, -120);
    try testing.expect(ui.panelOpen());
    ui.wheel(326, 414, 30, 240);
    try testing.expectEqualDeep(@as([]const link.Request, &.{ .{ .volume = 50 }, .{ .volume = 40 } }), taken(&ui, &buf));
    // A high-resolution wheel: four quarter notches make one.
    for (0..3) |_| ui.wheel(326, 414, -3.75, -30);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    ui.wheel(326, 414, -3.75, -30);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .volume = 45 }}), taken(&ui, &buf));
    // A touchpad: 15 px a notch, the rest kept.
    ui.wheel(326, 414, -10, 0);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    ui.wheel(326, 414, -10, 0);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .volume = 50 }}), taken(&ui, &buf));
    // Over the open panel too; over the ring not, and a part notch is forgotten there.
    ui.wheel(202, 369, 15, 120);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .volume = 45 }}), taken(&ui, &buf));
    ui.wheel(326, 414, -60, -60);
    ui.wheel(220, 150, -60, -60);
    ui.wheel(326, 414, -60, -60);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    // It stops at the ends.
    for (0..30) |_| ui.wheel(326, 414, -15, -120);
    try testing.expectEqual(@as(u8, 100), ui.status.volume);
    // With the Sounds list open, the speaker is behind it: the wheel does nothing there.
    ui.status.volume = 45;
    _ = taken(&ui, &buf);
    ui.showSheet(true);
    ui.wheel(326, 414, -15, -120);
    try testing.expectEqual(@as(u8, 45), ui.status.volume);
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
        for (seen[0..step]) |before| try testing.expect(!before.eql(ui.focus));
        seen[step] = ui.focus;
        ui.key(.space, false);
        for (taken(&ui, &buf)) |r| switch (r) {
            .list => reached_list = true,
            .set_playing => reached_play = true,
            else => {},
        };
        if (ui.sheet_open or ui.drawer_open) {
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
    click(&ui, 52, 414);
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
    click(&ui, 52, 414);
    ui.receive(.{ .status = .{ .playback = .paused, .total = 28_813, .handled = 0 } });
    try testing.expect(ui.playing());
    answer(&ui, .paused);
    try testing.expect(!ui.playing());
}

test "play is off with no sound, and an unplayable row can't be opened" {
    var empty: Ui = .{};
    var buf: [8]link.Request = undefined;
    empty.receive(.{ .status = .{ .playback = .empty, .problem = .no_sounds } });
    click(&empty, 52, 414);
    try testing.expectEqual(@as(usize, 0), taken(&empty, &buf).len);

    var long = rainUi(.paused);
    click(&long, 300, 327);
    long.receive(link.ToWindow.decode("M\t2\t1700\t0\tFocus sound 1\t28813\t1\tLong\t0\t0\tBroken download\t3400\t0\tFocus sound 2").?);
    click(&long, 120, 48.0 + 8.0 + 2.0 * 52.0 + 24.0);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.list}), taken(&long, &buf));
}

// ---- The timer ----

const focus_1500: link.Timer = .{ .phase = .focus, .paused = false, .seconds = 1500, .total = 1500, .next = 5 };

/// The middle of a field, a row's Play, and the two buttons.
fn fieldAt(index: u8) [2]f32 {
    const at = fieldBox(index);
    return .{ at[0] + 10, at[1] + field_h / 2 };
}

fn typeText(ui: *Ui, text: []const u8) void {
    for (text) |c| ui.key(.{ .digit = c }, false);
}

test "the pill opens the drawer, and the drawer and the Sounds sheet never both show" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    // Level with "lull", at the top right.
    try testing.expect(ui.hitAt(300, 33).eql(.timer));
    try testing.expectEqual(Cursor.pointer, ui.cursorAt(300, 33));
    click(&ui, 300, 33);
    try testing.expect(ui.drawer_open);
    // Outside it, a press only closes it.
    click(&ui, 52, 414);
    try testing.expect(!ui.drawer_open);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    ui.key(.timer, false);
    try testing.expect(ui.drawer_open);
    ui.key(.escape, false);
    try testing.expect(!ui.drawer_open);
    click(&ui, 300, 327);
    try testing.expect(ui.sheet_open);
    ui.key(.timer, false);
    try testing.expect(ui.drawer_open and !ui.sheet_open);
    ui.key(.timer, true);
    try testing.expect(ui.drawer_open);
    // The sound process can open it too: `lull --timer`.
    ui.key(.timer, false);
    ui.receive(link.ToWindow.decode("O").?);
    try testing.expect(ui.drawer_open);
}

test "slots are typed, saved as they are typed, and started" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    ui.receive(.{ .timer_plan = .{} });
    ui.key(.timer, false);
    _ = taken(&ui, &buf);
    const f0 = fieldAt(0);
    try testing.expectEqual(Cursor.text, ui.cursorAt(f0[0], f0[1]));
    click(&ui, f0[0], f0[1]);
    try testing.expect(ui.focus.eql(.{ .field = 0 }));
    // The field takes keys the window would: t, space, the arrows.
    ui.key(.timer, false);
    ui.key(.space, false);
    try testing.expect(ui.drawer_open and !ui.playing());
    // Selected on focus, so typing replaces what was there.
    typeText(&ui, "45");
    try testing.expectEqualStrings("45", ui.typed[0][0].slice());
    const first = taken(&ui, &buf);
    try testing.expectEqual(@as(usize, 2), first.len);
    try testing.expect(first[1].timer_save.slot[0].focus == 45);
    // Each edit that can start is saved. An empty field can't, and leaving it puts back what was.
    ui.key(.backspace, false);
    try testing.expect(taken(&ui, &buf)[0].timer_save.slot[0].focus == 4);
    ui.key(.backspace, false);
    try testing.expectEqual(@as(usize, 0), taken(&ui, &buf).len);
    click(&ui, 200, 70);
    try testing.expect(ui.focus == .none);
    try testing.expectEqualStrings("4", ui.typed[0][0].slice());
    click(&ui, f0[0], f0[1]);
    typeText(&ui, "45");
    _ = taken(&ui, &buf);
    // Ctrl+A, then the keypad's digits, in the break field.
    const f1 = fieldAt(1);
    click(&ui, f1[0], f1[1]);
    ui.key(.end, false);
    ui.key(.select_all, false);
    typeText(&ui, "7");
    try testing.expect(taken(&ui, &buf)[0].timer_save.slot[0].rest == 7);
    // Enter starts the row being typed in.
    ui.key(.enter, false);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .timer_start = .{ .focus = 45, .rest = 7 } }}), taken(&ui, &buf));
    // A row's Play.
    click(&ui, startX() + 10, fields_top + field_pitch + 10);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .timer_start = .{ .focus = 30, .rest = 5 } }}), taken(&ui, &buf));
    // A plan from the sound process shows, but leaves the field being typed in alone.
    click(&ui, f0[0], f0[1]);
    typeText(&ui, "9");
    _ = taken(&ui, &buf);
    ui.receive(.{ .timer_plan = .{ .slots = .{ .slot = .{ .{ .focus = 9, .rest = 7 }, .{ .focus = 50, .rest = 10 }, .{ .focus = 60, .rest = 10 } } } } });
    try testing.expectEqualStrings("9", ui.typed[0][0].slice());
    try testing.expectEqualStrings("50", ui.typed[1][0].slice());
}

test "a running timer has exactly two buttons, and the link is a switch" {
    var ui = rainUi(.paused);
    var buf: [8]link.Request = undefined;
    ui.key(.timer, false);
    click(&ui, pane_x + 10, link_top + 20);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.{ .timer_link = false }}), taken(&ui, &buf));
    try testing.expect(!ui.timer_plan.link_sound);
    ui.receive(.{ .timer_state = .{ .on = focus_1500 } });
    try testing.expect(ui.hitAt(pane_x + 10, button_top + 10).eql(.pause));
    try testing.expect(ui.hitAt(pane_x + pane_w - 10, button_top + 10).eql(.stop));
    // Nothing else in the drawer answers a click: no fields, no third button.
    var y: f32 = drawer_top;
    while (y < sheet_bottom) : (y += 4) {
        var x: f32 = drawer_x;
        while (x < drawer_x + drawer_w) : (x += 4) switch (ui.hitAt(x, y)) {
            .pause, .stop, .drawer, .timer => {},
            else => return error.TestUnexpectedResult,
        };
    }
    click(&ui, pane_x + 10, button_top + 10);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.timer_pause}), taken(&ui, &buf));
    var paused = focus_1500;
    paused.paused = true;
    ui.receive(.{ .timer_state = .{ .on = paused } });
    click(&ui, pane_x + 10, button_top + 10);
    click(&ui, pane_x + pane_w - 10, button_top + 10);
    try testing.expectEqualDeep(@as([]const link.Request, &.{ .timer_resume, .timer_stop }), taken(&ui, &buf));
    // Tab reaches both, and Space presses them.
    ui.keyboard = true;
    ui.setFocus(.timer);
    ui.key(.tab, false);
    try testing.expect(ui.focus == .pause);
    ui.key(.tab, false);
    ui.key(.space, false);
    try testing.expectEqualDeep(@as([]const link.Request, &.{.timer_stop}), taken(&ui, &buf));
}

test "a second of the timer redraws the pill, not the window" {
    var ui = rainUi(.paused);
    ui.dirty = false;
    ui.receive(.{ .timer_state = .{ .on = focus_1500 } });
    try testing.expect(ui.dirty);
    ui.dirty = false;
    var next = focus_1500;
    next.seconds = 1499;
    ui.receive(.{ .timer_state = .{ .on = next } });
    try testing.expect(!ui.dirty and ui.timer_dirty);
    // The same second again changes nothing.
    ui.timer_dirty = false;
    ui.receive(.{ .timer_state = .{ .on = next } });
    try testing.expect(!ui.dirty and !ui.timer_dirty);
    next.phase = .rest;
    ui.receive(.{ .timer_state = .{ .on = next } });
    try testing.expect(ui.dirty);
    var pixels: [test_w * test_h]u32 = undefined;
    const fonts: Fonts = .{};
    var painter: canvas_mod.TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    const c: Canvas = .init(&pixels, test_w, test_h, .one, &painter.renderer);
    const area = ui.timerArea(&c);
    try testing.expect(area.x0 >= 230 and area.y1 <= 60);
}

test "tab walks the drawer's fields and Plays in reading order" {
    var ui = rainUi(.paused);
    ui.key(.timer, false);
    const want = [_]Focus{ .timer, .{ .field = 0 }, .{ .field = 1 }, .{ .start = 0 }, .{ .field = 2 }, .{ .field = 3 }, .{ .start = 1 }, .{ .field = 4 }, .{ .field = 5 }, .{ .start = 2 }, .link, .sounds, .seek, .play, .volume, .none };
    for (want) |f| {
        ui.key(.tab, false);
        try testing.expect(ui.focus.eql(f));
    }
    ui.key(.backtab, false);
    try testing.expect(ui.focus == .volume);
}

/// Draws the window as the Rust screenshot shows it. With LULL_SHOTS set to a folder, writes PPMs there.
fn shot(ui: *const Ui, name: []const u8, ring: []const u32) !void {
    const fonts_mod = @import("fonts.zig");
    const sys = @import("zui").os.sys;
    var used: fonts_mod.Used = undefined;
    const fonts = fonts_mod.load(&used);
    const pixels = try testing.allocator.alloc(u32, test_w * test_h);
    defer testing.allocator.free(pixels);
    var painter: canvas_mod.TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    var c: Canvas = .init(pixels, test_w, test_h, .one, &painter.renderer);
    ui.draw(&c, &fonts, ring, 300);
    // The ground shows where nothing is drawn, and the play button is the tone.
    try testing.expectEqual(ground.pixel(), pixels[460 * test_w + 200]);
    try testing.expectEqual((if (ui.hasSound()) ui.tone else track_colour).pixel(), pixels[414 * test_w + 30]);
    const folder = std.mem.span(std.c.getenv("LULL_SHOTS") orelse return);
    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}.ppm", .{ folder, name }, 0);
    const fd = try sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, std.fmt.comptimePrint("P6\n{d} {d}\n255\n", .{ test_w, test_h }));
    var row: [test_w * 3]u8 = undefined;
    for (0..test_h) |y| {
        for (0..test_w) |x| {
            const p = pixels[y * test_w + x];
            row[x * 3] = @truncate(p >> 16);
            row[x * 3 + 1] = @truncate(p >> 8);
            row[x * 3 + 2] = @truncate(p);
        }
        try sys.writeAll(fd, &row);
    }
}

test "the list's hint ends where the lengths do" {
    const fonts_mod = @import("fonts.zig");
    var used: fonts_mod.Used = undefined;
    const fonts = fonts_mod.load(&used);
    var painter: canvas_mod.TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    const pixels = try testing.allocator.alloc(u32, test_w * test_h);
    defer testing.allocator.free(pixels);
    const ring = try testing.allocator.alloc(u32, 300 * 300);
    defer testing.allocator.free(ring);
    @memset(ring, ground.pixel());
    var ui = rainUi(.paused);
    ui.showSheet(true);
    ui.receive(link.ToWindow.decode("M\t7\t5100\t0\tOcean Waves\t28813\t1\t" ++ rain).?);
    var c: Canvas = .init(pixels, test_w, test_h, .one, &painter.renderer);
    ui.draw(&c, &fonts, ring, 300);
    const top = sheet_bottom - ui.sheetHeight();
    // The rightmost ink on a band, against what is under it.
    const right = struct {
        fn of(px: []const u32, y0: f32, y1: f32, x1: f32, under: Colour) usize {
            const ya: usize = @intFromFloat(y0);
            const yb: usize = @intFromFloat(y1);
            const xa: usize = @intFromFloat(sheet_x + 2);
            const xb: usize = @intFromFloat(x1);
            var most: usize = 0;
            for (ya..yb) |y| for (xa..xb) |x| {
                if (px[y * test_w + x] != under.pixel()) most = @max(most, x);
            };
            return most;
        }
    }.of;
    // Inside the first row, clear of its corners; and the strip under the rows.
    const length_end = right(pixels, top + s2 + 12, top + s2 + row_height - 12, sheet_x + sheet_w - s2 - 2, row_colour);
    const hint_end = right(pixels, top + ui.sheetHeight() - hit + s1, top + ui.sheetHeight() - s2, sheet_x + sheet_w - 2, raised);
    try testing.expect(length_end > 0 and hint_end > 0);
    try testing.expect(@max(length_end, hint_end) - @min(length_end, hint_end) <= 1);
}

test "the ring's picture fits its box exactly at every scale" {
    for (120..361) |per120| {
        const scale: draw_mod.Scale = .{ .per120 = @intCast(per120) };
        const box = canvas_mod.squareOf(scale, ring_left, ring_top, ring_size).snap(scale);
        try testing.expectEqual(box.width(), box.height());
        try testing.expectEqual(box.width(), ringAcross(scale));
        // Within a pixel of the size it is meant to have.
        try testing.expectApproxEqAbs(scale.px(ring_size), @as(f32, @floatFromInt(box.width())), 1.01);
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
    ui.keyboard = false;
    ui.pointerMoved(326, 414);
    try shot(&ui, "volume", ring);
    ui.pointerLeft();
    ui.showSheet(true);
    ui.receive(link.ToWindow.decode("M\t7\t5100\t0\tOcean Waves\t28813\t1\t" ++ rain ++ "\t0\t0\tBroken download\t2400\t0\tBrown noise\t600\t0\tFan (deep)").?);
    ui.pointerMoved(120, 185);
    try shot(&ui, "sheet", ring);
    var empty: Ui = .{};
    empty.receive(.{ .status = .{ .playback = .empty, .problem = .no_sounds } });
    try shot(&empty, "empty", ring);
    empty.showSheet(true);
    try shot(&empty, "empty-sheet", ring);
    var timer = rainUi(.playing);
    timer.receive(.{ .timer_state = .{ .on = focus_1500 } });
    try shot(&timer, "timer-pill", ring);
    timer.showDrawer(true);
    try shot(&timer, "timer-running", ring);
    timer.receive(.{ .timer_state = .off });
    timer.setFocus(.{ .field = 2 });
    try shot(&timer, "timer-slots", ring);
}

test "the big digits draw at every scale" {
    const fonts_mod = @import("fonts.zig");
    var used: fonts_mod.Used = undefined;
    const fonts = fonts_mod.load(&used);
    var painter: canvas_mod.TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    const pixels = try testing.allocator.alloc(u32, test_w * 3 * test_h * 3);
    defer testing.allocator.free(pixels);
    const ring = try testing.allocator.alloc(u32, 300 * 300);
    defer testing.allocator.free(ring);
    @memset(ring, ground.pixel());
    var ui = rainUi(.playing);
    ui.receive(.{ .timer_state = .{ .on = focus_1500 } });
    ui.showDrawer(true);
    for ([_]f32{ 1, 2, 3 }) |scale| {
        const w: usize = @intFromFloat(width * scale);
        const h: usize = @intFromFloat(height * scale);
        var c: Canvas = .init(pixels[0 .. w * h], w, h, .{ .per120 = @intFromFloat(@round(scale * 120)) }, &painter.renderer);
        ui.draw(&c, &fonts, ring, 300);
        // Ink in the middle of the big time.
        var inked: usize = 0;
        const y0: usize = @intFromFloat((big_top + 10) * scale);
        const y1: usize = @intFromFloat((big_top + 50) * scale);
        for (y0..y1) |y| for (0..w) |x| {
            if (pixels[y * w + x] == ink.pixel()) inked += 1;
        };
        try testing.expect(inked > @as(usize, @intFromFloat(200 * scale * scale)));
    }
}

test "a slanted way from the speaker to anywhere on the slider keeps the panel open" {
    var ui = rainUi(.playing);
    ui.receive(.{ .status = .{ .playback = .playing, .seconds = 60, .total = 28_813, .volume = 45 } });
    // From the speaker's middle and its four corners, to the slider's ends and middle, in 1 px and
    // 12 px steps (a quick hand sends few events).
    const starts = [_][2]f32{ .{ speaker_x + speaker_size / 2, row_mid }, .{ speaker_hit_x + 1, row_mid - hit / 2 + 1 }, .{ speaker_hit_x + 1, row_mid + hit / 2 - 1 }, .{ speaker_hit_x + speaker_hit_w - 1, row_mid - hit / 2 + 1 }, .{ speaker_hit_x + speaker_hit_w - 1, row_mid + hit / 2 - 1 } };
    const ends = [_]f32{ panel_bar_left, (panel_bar_left + panel_bar_right) / 2, panel_bar_right };
    for (starts) |from| for (ends) |to_x| for ([_]f32{ 1, 12 }) |step| {
        ui.pointerLeft();
        ui.pointerMoved(from[0], from[1]);
        try testing.expect(ui.panelOpen());
        const dx = to_x - from[0];
        const dy = panel_mid - from[1];
        const n: usize = @intFromFloat(@ceil(@sqrt(dx * dx + dy * dy) / step));
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            ui.pointerMoved(from[0] + dx * t, from[1] + dy * t);
            try testing.expect(ui.panelOpen());
            // On the way, the seek bar under the triangle doesn't light up.
            try testing.expect(!ui.hover.eql(.seek));
        }
        try testing.expect(ui.hover.eql(.volume));
        try testing.expect(ui.bridge == null);
    };
}

test "leaving the speaker along the seek bar, or down, closes the panel" {
    var ui = rainUi(.playing);
    ui.receive(.{ .status = .{ .playback = .playing, .seconds = 60, .total = 28_813, .volume = 45 } });
    for ([_][2]f32{ .{ -1, 0 }, .{ -1, 0.1 }, .{ 0, 1 }, .{ -1, 1 } }) |dir| {
        ui.pointerLeft();
        ui.pointerMoved(speaker_x + speaker_size / 2, row_mid);
        try testing.expect(ui.panelOpen());
        var x: f32 = speaker_x + speaker_size / 2;
        var y: f32 = row_mid;
        for (0..40) |_| {
            x += dir[0] * 2;
            y += dir[1] * 2;
            ui.pointerMoved(x, y);
        }
        try testing.expect(!ui.panelOpen());
        try testing.expect(ui.bridge == null);
    }
    // Along the seek bar, the bar is what the pointer is on.
    ui.pointerLeft();
    ui.pointerMoved(speaker_x + speaker_size / 2, row_mid);
    ui.pointerMoved(speaker_hit_x - 20, row_mid);
    try testing.expect(ui.hover.eql(.seek));
}

test "the speaker draws at every volume: a cross when off, then one, two and three waves" {
    const fonts_mod = @import("fonts.zig");
    var used: fonts_mod.Used = undefined;
    const fonts = fonts_mod.load(&used);
    var painter: canvas_mod.TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    const pixels = try testing.allocator.alloc(u32, test_w * 3 * test_h * 3);
    defer testing.allocator.free(pixels);
    const ring = try testing.allocator.alloc(u32, 300 * 300);
    defer testing.allocator.free(ring);
    @memset(ring, ground.pixel());
    var ui = rainUi(.playing);
    for ([_]f32{ 1, 2, 3 }) |scale| {
        var last: usize = 0;
        for ([_]u8{ 0, 20, 50, 100 }, 0..) |volume, i| {
            ui.receive(.{ .status = .{ .playback = .playing, .seconds = 60, .total = 28_813, .volume = volume } });
            const w: usize = @intFromFloat(width * scale);
            const h: usize = @intFromFloat(height * scale);
            var c: Canvas = .init(pixels[0 .. w * h], w, h, .{ .per120 = @intFromFloat(@round(scale * 120)) }, &painter.renderer);
            ui.draw(&c, &fonts, ring, 300);
            // Ink in the speaker's box: its body (left of 10 of 24), and what is right of it.
            var body: usize = 0;
            var right: usize = 0;
            const x0: usize = @intFromFloat(speaker_x * scale);
            const y0: usize = @intFromFloat((row_mid - speaker_size / 2) * scale);
            const side: usize = @intFromFloat(speaker_size * scale);
            for (y0..y0 + side) |y| for (x0..x0 + side) |x| {
                if (pixels[y * w + x] == ground.pixel()) continue;
                if (x - x0 < side * 10 / 24) body += 1 else right += 1;
            };
            try testing.expect(body > @as(usize, @intFromFloat(30 * scale * scale)));
            try testing.expect(right > @as(usize, @intFromFloat(8 * scale * scale)));
            // Each wave adds ink.
            if (i >= 2) try testing.expect(right > last);
            last = right;
        }
    }
}

test "the volume number sits centred on the slider line at every scale" {
    const fonts_mod = @import("fonts.zig");
    var used: fonts_mod.Used = undefined;
    const fonts = fonts_mod.load(&used);
    var painter: canvas_mod.TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    const pixels = try testing.allocator.alloc(u32, test_w * 3 * test_h * 3);
    defer testing.allocator.free(pixels);
    const ring = try testing.allocator.alloc(u32, 300 * 300);
    defer testing.allocator.free(ring);
    @memset(ring, ground.pixel());
    var ui = rainUi(.playing);
    for ([_]u8{ 5, 45, 100 }) |volume| {
        ui.receive(.{ .status = .{ .playback = .playing, .seconds = 60, .total = 28_813, .volume = volume } });
        ui.pointerMoved(speaker_x + speaker_size / 2, row_mid);
        try testing.expect(ui.panelOpen());
        for ([_]f32{ 1, 1.25, 2, 3 }) |scale| {
            const w: usize = @intFromFloat(width * scale);
            const h: usize = @intFromFloat(height * scale);
            var c: Canvas = .init(pixels[0 .. w * h], w, h, .{ .per120 = @intFromFloat(@round(scale * 120)) }, &painter.renderer);
            ui.draw(&c, &fonts, ring, 300);
            // The rows the number inks, between the slider's end and the panel's right edge.
            const x0: usize = @intFromFloat((panel_bar_right + 8) * scale);
            const x1: usize = @intFromFloat((panel_x + panel_w - 4) * scale);
            const y0: usize = @intFromFloat((panel_y + 2) * scale);
            const y1: usize = @intFromFloat((panel_y + panel_h - 2) * scale);
            var top: ?usize = null;
            var bottom: usize = 0;
            for (y0..y1) |y| for (x0..x1) |x| {
                const p = pixels[y * w + x];
                const g = panel_ground.pixel();
                var diff: u32 = 0;
                inline for (.{ 0, 8, 16 }) |shift| {
                    const a: i32 = @intCast((p >> shift) & 0xff);
                    const b: i32 = @intCast((g >> shift) & 0xff);
                    diff += @abs(a - b);
                }
                if (diff > 24) {
                    if (top == null) top = y;
                    bottom = y + 1;
                }
            };
            const middle = (@as(f32, @floatFromInt(top.?)) + @as(f32, @floatFromInt(bottom))) / 2;
            // The track's rows near its right end (the knob's, at 100%; both centre on the line).
            const tx: usize = @intFromFloat((panel_bar_right - 3) * scale);
            var track_top: ?usize = null;
            var track_bottom: usize = 0;
            for (y0..y1) |y| if (pixels[y * w + tx] != panel_ground.pixel()) {
                if (track_top == null) track_top = y;
                track_bottom = y + 1;
            };
            const line = (@as(f32, @floatFromInt(track_top.?)) + @as(f32, @floatFromInt(track_bottom))) / 2;
            // Exact when the two heights share their parity; else half a device pixel is the best there is.
            try testing.expect(@abs(middle - line) <= 0.5);
            try testing.expect(@abs(line - panel_mid * scale) <= 0.5);
        }
    }
}

test "fuzz: nothing the sound process sends can crash the window" {
    const fuzz = @import("zui").os.fuzz;
    const fonts_mod = @import("fonts.zig");
    var rng = fuzz.Rng.init(0x77696e64);
    var used: fonts_mod.Used = undefined;
    const fonts = fonts_mod.load(&used);
    var painter: canvas_mod.TestPainter = undefined;
    try painter.init(&fonts);
    defer painter.deinit();
    const ring = try testing.allocator.alloc(u32, 300 * 300);
    defer testing.allocator.free(ring);
    @memset(ring, ground.pixel());
    // Room for the window at 3x.
    const pixels = try testing.allocator.alloc(u32, test_w * 3 * test_h * 3);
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
        "P\t15/5 30/5 60/10\t1",
        "P\t999/999 1/1 25/5\t0",
        "C\toff",
        "C\tfocus\t0\t1500\t1500\t5",
        "C\tbreak\t1\t61\t300\tstop",
        "C\tfocus\t0\t59940\t59940\t999",
        "O",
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
            3 => ui.wheel(x, y, @floatFromInt(@as(i32, @intCast(rng.below(400))) - 200), if (rng.boolean()) @as(i32, @intCast(rng.below(481))) - 240 else 0),
            4 => ui.key(rng.pick(Key, &.{
                .left,             .right,            .up,        .down,   .space, .enter, .escape,     .tab,   .backtab, .quit, .timer, .{ .digit = '0' },
                .{ .digit = '7' }, .{ .digit = '9' }, .backspace, .delete, .home,  .end,   .select_all, .other,
            }), rng.boolean()),
            5 => ui.pointerLeft(),
            else => {},
        }
        ui.outbox_len = 0;
        if (round % 97 == 0) {
            const scale = rng.pick(f32, &.{ 1, 1.25, 1.5, 2, 3 });
            const w: usize = @intFromFloat(@round(width * scale));
            const h: usize = @intFromFloat(@round(height * scale));
            var c: Canvas = .init(pixels[0 .. w * h], w, h, .{ .per120 = @intFromFloat(@round(scale * 120)) }, &painter.renderer);
            ui.draw(&c, &fonts, ring, 300);
        }
    }
}
