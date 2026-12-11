//! The glass: a small frosted timer that floats above every window.
//!
//! Clicks pass through it. While it is movable it can be dragged, and it remembers where it was
//! left. It never takes keyboard focus. It follows KDE between smoked (dark) and light, live.
//!
//! There are two surfaces. The **pill** is what you see, and no click ever lands on it. While the
//! glass is movable there is also a **catcher**: an invisible surface over the whole monitor that
//! takes clicks only where the pill is. Dragging moves the pill under a catcher that stays put, so
//! pointer positions never shift mid-drag.
//!
//! Taken from the Zig tomat. Here it lives on lull's main thread: its sockets join main's `poll`,
//! nothing here waits except while it opens, and it exists only while a timer runs, so an idle
//! lull holds no connection and none of its memory.
//!
//! On zui: the pill is a `LayerSurface`, the catcher zui's `Catcher` (zui took both from this
//! file), the pointer zui's `Seat`. What stays here is the glass's own: where it sits and is
//! saved, the drag, the look, and coming back after the compositor takes it away.

const std = @import("std");
const zui = @import("zui");
const sys = zui.os.sys;
const log = zui.os.log;
const surface = zui.surface;
const input = zui.input;
const wl = zui.wl;
const config = @import("../config.zig");
const theme = @import("theme.zig");
const paint = @import("glass/paint.zig");
const shape = @import("glass/shape.zig");
const place = @import("glass/place.zig");
const Phase = @import("timer.zig").Phase;

const Pair = place.Pair;
const Face = paint.Face;

/// KDE keeps "dock" surfaces up during Show Desktop. Any other name gets hidden.
const scope = "dock";
/// Moves are sent at most this often, however fast the mouse reports.
const move_every: u64 = 8 * std.time.ns_per_ms;
/// How long to wait before coming back after the compositor closed the glass.
const come_back: u64 = std.time.ns_per_s;
const left_button: u32 = 0x110;

/// What the glass shows.
pub const Showing = struct {
    phase: Phase,
    paused: bool,
    /// The time left, in ns, shown rounded up to the second.
    left: u64,
};

pub const Error = surface.layer.Error || surface.display.Error || input.seat.Error || error{OutOfMemory};

/// Where it reads the desktop's colours and keeps its place.
pub const Files = struct {
    /// The desktop's config folder, with `kdeglobals`. Only read.
    config: sys.Path,
    /// The saved place.
    position: sys.Path,
};

/// Its memory comes from the system and goes straight back: nothing of it stays once it is closed.
const gpa = std.heap.page_allocator;

const Drag = struct {
    from: [2]f32,
    start: Pair,
    point: Pair,
    moved: bool = false,
    sent: ?u64 = null,
};

pub const Glass = struct {
    display: surface.Display,
    seat: input.Seat,
    painter: paint.Painter,

    showing: Showing,
    look: theme.Look,
    movable: bool = false,
    blur: bool = false,
    /// The output the pill is on, once known.
    on: ?u32 = null,
    /// What you see: no click ever lands on it.
    pill: surface.LayerSurface = undefined,
    pill_up: bool = false,
    drawn: ?Face = null,
    placed: ?Pair = null,
    /// While movable: over the whole output, catching clicks only where the pill is.
    catcher: surface.Catcher = undefined,
    catcher_up: bool = false,
    /// The output size and pill position the catcher was last set up for.
    catcher_for: ?[2]Pair = null,
    /// Where the pointer is on the catcher.
    pointer_at: [2]f32 = .{ 0, 0 },
    spot: ?place.Spot = null,
    file: sys.Path,
    drag: ?Drag = null,
    reopen: ?u64 = null,
    watch: theme.Watch,
    config: sys.Path,
    /// The socket is full: the rest waits for room (poll for POLLOUT).
    blocked: bool = false,

    /// Puts a new glass on screen. Waits for the compositor's answers while it opens, a few ms.
    pub fn open(files: Files, showing: Showing) Error!*Glass {
        const self = try gpa.create(Glass);
        errdefer gpa.destroy(self);
        self.* = .{
            .display = undefined,
            .seat = undefined,
            .painter = undefined,
            .showing = showing,
            .look = .light,
            .file = files.position,
            .watch = .{ .fd = null },
            .config = files.config,
        };
        // Until it says otherwise the connection is closed, so a failure to connect has no words.
        self.display.conn = .{ .fd = -1 };
        // The globals, the outputs with their names and sizes, and the blur capability.
        try self.display.init(config.env);
        errdefer self.display.deinit();
        if (self.display.layer_shell == 0) return error.NoLayerShell;
        self.blur = self.display.blur;
        try self.seat.init(&self.display.conn, &self.display.globals, .{ .xkb = false, .cursor = .grab });
        errdefer self.seat.deinit();
        try self.painter.init(gpa);
        errdefer self.painter.deinit();
        // Watch first, so a change made while reading is still seen.
        self.watch = .init(files.config.slice());
        errdefer self.watch.deinit();
        self.look = theme.current(files.config.slice());
        self.spot = place.Spot.load(self.file.z());
        errdefer self.dropSurfaces();
        // The pill, its first configure, and the first frame.
        try self.update();
        try self.display.conn.roundtrip(self);
        try self.update();
        _ = try self.flush();
        return self;
    }

    /// Takes the glass off the screen and gives back all it held.
    pub fn close(self: *Glass) void {
        self.dropSurfaces();
        self.seat.deinit();
        self.painter.deinit();
        self.watch.deinit();
        self.display.deinit();
        gpa.destroy(self);
    }

    fn dropSurfaces(self: *Glass) void {
        self.dropCatcher();
        self.dropPill();
    }

    /// The Wayland error, if that is what went wrong, for the log.
    pub fn problemText(self: *const Glass) []const u8 {
        return self.display.conn.problemText();
    }

    /// The display's socket, for main's poll. Wants POLLOUT too while `blocked`.
    pub fn displayFd(self: *const Glass) sys.fd_t {
        return self.display.conn.fd;
    }

    /// The colour folder's watch, for main's poll, or -1.
    pub fn themeFd(self: *const Glass) sys.fd_t {
        return self.watch.fd orelse -1;
    }

    pub fn show(self: *Glass, showing: Showing) void {
        self.showing = showing;
    }

    /// Movable, it can be dragged. Otherwise every click passes through it.
    pub fn setMovable(self: *Glass, movable: bool) void {
        self.movable = movable;
    }

    /// Reads what the display sent and handles it, without waiting.
    pub fn fillAndDispatch(self: *Glass) Error!void {
        // Bounded, so a compositor that never stops sending can't hold main here.
        var fills: usize = 0;
        while (fills < 8 and try self.display.conn.fill()) : (fills += 1) try self.dispatch();
        try self.dispatch();
    }

    /// Handles what is already read but not yet handled, without touching the socket. Main calls
    /// it before each update: after a roundtrip, events can wait in the buffer with the socket quiet.
    pub fn dispatchBuffered(self: *Glass) Error!void {
        try self.dispatch();
    }

    /// The desktop's colours may have changed: follow them.
    pub fn themeChanged(self: *Glass) void {
        if (self.watch.changed()) self.look = theme.current(self.config.slice());
    }

    /// Sends what is waiting. Sets `blocked` when the socket is full and the rest must wait for room.
    pub fn flush(self: *Glass) Error!bool {
        self.display.conn.flush() catch |err| switch (err) {
            error.WouldBlock => {
                self.blocked = true;
                return true;
            },
            else => return err,
        };
        self.blocked = false;
        return false;
    }

    fn dispatch(self: *Glass) Error!void {
        while (try self.display.conn.nextBuffered()) |message| try self.handle(message);
    }

    pub const HandleError = Error;

    /// One message, handed to the state. Nothing is drawn here.
    pub fn handle(self: *Glass, m: wl.Message) Error!void {
        if (try self.display.handle(m)) |e| switch (e) {
            .output_removed => |o| if (self.on == o.id) self.closed(),
            .blur => |blur| {
                // Only losing it is worth a line. Having it at the start would mark every timer's start.
                if (self.blur and !blur) log.warn("glass.blur_off", "blur was switched off: the glass is nearly solid");
                self.blur = blur;
            },
            else => {},
        };
        if (self.pill_up) if (try self.pill.handle(m)) |e| {
            if (e == .closed) return self.closed();
        };
        if (self.catcher_up) if (try self.catcher.handle(m)) |e| {
            if (e == .closed) return self.closed();
        };
        if (try self.seat.handle(m)) |e| self.take(e);
    }

    /// Only the catcher takes input, so every position here is on the output.
    fn take(self: *Glass, e: input.Event) void {
        switch (e) {
            .pointer => |f| {
                if (f.entered or f.moved) self.pointerMoved(.{ f.x, f.y });
                for (f.buttons()) |b| if (b.code == left_button) {
                    if (b.pressed) self.press() else self.release();
                };
                if (f.left != 0 or f.cancelled) self.release();
            },
            .devices => |d| if (!d.pointer or d.pointer_left != 0) self.release(),
            else => {},
        }
    }

    /// The compositor took the glass away. It comes back by itself.
    fn closed(self: *Glass) void {
        log.warn("glass.closed", "the display took it away: it comes back by itself");
        self.drag = null;
        self.dropSurfaces();
        self.on = null;
        self.reopen = sys.monoNs() + come_back;
    }

    fn dropPill(self: *Glass) void {
        if (!self.pill_up) return;
        self.pill.deinit();
        self.pill_up = false;
        self.drawn = null;
        self.placed = null;
    }

    fn dropCatcher(self: *Glass) void {
        if (!self.catcher_up) return;
        self.catcher.deinit();
        self.catcher_up = false;
        self.catcher_for = null;
    }

    fn here(self: *Glass) ?struct { name: []const u8, screen: Pair } {
        const on = self.on orelse return null;
        const output = self.display.output(on) orelse return null;
        if (output.width <= 0 or output.height <= 0) return null;
        return .{ .name = output.name(), .screen = .{ output.width, output.height } };
    }

    /// Where the pill belongs now. null until its output is known: then it's top centre.
    fn point(self: *Glass) ?Pair {
        const h = self.here() orelse return null;
        if (self.drag) |d| return d.point;
        if (self.spot) |*s| return s.point(h.screen);
        return place.home(h.screen);
    }

    /// How long until this needs to run again without an event.
    pub fn due(self: *const Glass, now: u64) ?u64 {
        if (self.reopen) |reopen| return reopen -| now;
        const d = self.drag orelse return null;
        if (!self.pill_up) return null;
        const waiting = if (self.placed) |placed| !std.meta.eql(placed, d.point) else true;
        const sent = d.sent orelse return null;
        return if (waiting) (sent + move_every) -| now else null;
    }

    /// Brings what is on screen up to date with the state. Sends nothing until `flush`.
    pub fn update(self: *Glass) Error!void {
        const now = sys.monoNs();
        if (self.reopen) |reopen| if (now < reopen) return;
        self.reopen = null;
        if (!self.pill_up) return self.openPill();
        // Put where the compositor chose, until the saved output is found: learnt from `enter`.
        if (self.on == null and self.pill.entered != 0) self.on = self.pill.entered;
        try self.updateCatcher();

        const pill = &self.pill;
        if (!pill.surface.configured) return;
        var moved_now = false;
        if (self.point()) |at| {
            const moved = if (self.placed) |placed| !std.meta.eql(placed, at) else true;
            const too_soon = if (self.drag) |d| (if (d.sent) |sent| now < sent + move_every else false) else false;
            if (moved and !too_soon) {
                try pill.setAnchor(.{ .top = true, .left = true });
                try pill.setMargin(.{ .top = at[1], .left = at[0] });
                self.placed = at;
                moved_now = true;
                if (self.drag) |*d| d.sent = now;
            }
        }
        const face: Face = .init(self.showing.phase, self.showing.paused, self.showing.left, self.look, self.blur, pill.surface.wanted().per120);
        if (if (self.drawn) |drawn| !drawn.eql(face) else true) pill.surface.damageAll();
        // With a frame still on its way, its callback brings us back here.
        if (pill.wantsFrame()) if (try pill.begin()) |frame| {
            var drawing = face;
            drawing.scale = frame.scale.per120;
            var canvas = frame.canvas();
            paint.paint(&drawing, &self.painter, &canvas);
            try pill.present(&frame);
            self.drawn = drawing;
            return;
        };
        if (moved_now) try pill.apply();
    }

    fn openPill(self: *Glass) Error!void {
        self.on = null;
        if (self.spot) |*s| for (self.display.outputs()) |*o| {
            if (o.name_len > 0 and std.mem.eql(u8, o.name(), s.monitorName())) self.on = o.id;
        };
        try self.pill.init(&self.display, .{
            .layer = .overlay,
            .namespace = scope,
            .output = self.on orelse 0,
            .size = .{ shape.width, shape.height },
            .anchor = .{ .top = true },
            .margin = .{ .top = place.gap },
            .exclusive_zone = -1,
            .keyboard = .none,
            // Every click goes to what's underneath.
            .input = &.{},
            // It changes once a second: a frame callback each time would be one more wake-up.
            .surface = .{ .format = .argb8888, .max_scale = paint.most_scale, .min_scale = 60, .frame_callbacks = false },
        });
        self.pill_up = true;
        errdefer self.dropPill();
        // Wayland regions are only rectangles: the blur steps round the corners, one row each.
        var rows: [shape.height][4]i32 = undefined;
        for (shape.blurStrips(), &rows) |strip, *row| row.* = .{ strip.x, strip.y, strip.w, 1 };
        try self.pill.surface.setBlur(&rows);
        try self.pill.apply();
    }

    fn updateCatcher(self: *Glass) Error!void {
        const on = if (self.movable) self.on else null;
        const target = self.point();
        if (on == null or target == null) {
            if (self.catcher_up) {
                self.dropCatcher();
                self.release();
            }
            return;
        }
        if (!self.catcher_up) {
            // Until it knows where the pill is, it catches nothing.
            try self.catcher.init(&self.display, .{ .namespace = scope, .output = on.?, .region = &.{} });
            self.catcher_up = true;
        }
        const size = self.catcher.layer.size();
        // The press holds the pointer, so the region only needs to catch up after the drag.
        if (self.drag == null and size[0] > 0) {
            const set: [2]Pair = .{ .{ @intCast(size[0]), @intCast(size[1]) }, target.? };
            const same = if (self.catcher_for) |last| std.meta.eql(last, set) else false;
            if (!same) {
                const at = target.?;
                try self.catcher.setRegion(&.{.{ at[0], at[1], shape.width, shape.height }});
                self.catcher_for = set;
            }
        }
        try self.catcher.present();
    }

    fn showCursor(self: *Glass, which: input.Shape) void {
        _ = self.seat.setCursor(which) catch {};
    }

    fn press(self: *Glass) void {
        const start = self.point() orelse return;
        if (!self.catcher_up) return;
        self.drag = .{ .from = self.pointer_at, .start = start, .point = start };
        self.showCursor(.grabbing);
    }

    fn pointerMoved(self: *Glass, at: [2]f32) void {
        self.pointer_at = at;
        const h = self.here() orelse return;
        const drag = if (self.drag) |*one| one else return;
        const by: Pair = .{ @intFromFloat(@round(at[0] - drag.from[0])), @intFromFloat(@round(at[1] - drag.from[1])) };
        if (by[0] != 0 or by[1] != 0 or drag.moved) {
            drag.moved = true;
            drag.point = place.settle(.{ drag.start[0] + by[0], drag.start[1] + by[1] }, h.screen);
        }
    }

    /// The drag is over: remember where it ended.
    fn release(self: *Glass) void {
        const drag = self.drag orelse return;
        self.drag = null;
        self.showCursor(.grab);
        if (!drag.moved) return;
        const h = self.here() orelse return;
        const spot = place.Spot.init(drag.point, h.screen, h.name);
        spot.save(self.file.slice()) catch |problem| log.warn("glass.place_not_saved", sys.describe(problem));
        self.spot = spot;
    }
};
