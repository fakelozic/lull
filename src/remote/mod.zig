//! lull on the session bus: the tray, the media controls (MPRIS) and "show yourself" for a second
//! launch.
//!
//! Main never waits for the bus. It leaves a snapshot and a nudge, and this module's thread does the
//! talking. What comes in becomes an `Ask` in main's bounded mailbox. The bus is open to the user's
//! own programs, so every argument is bounded here and paths must be inside ~/Music (docs/api.md).

const std = @import("std");
const sys = @import("../sys.zig");
const sync = @import("../sync.zig");
const log = @import("../log.zig");
const link = @import("../link.zig");
const media = @import("../media.zig");
const plan = @import("../timer/plan.zig");
const keeper = @import("../timer/keeper.zig");
const linux = std.os.linux;

/// lull's name on the bus. MPRIS fixes the prefix.
pub const name = "org.mpris.MediaPlayer2.lull";
/// The one object path MPRIS allows.
pub const object = "/org/mpris/MediaPlayer2";

/// Wayland's permission to take focus, if one came.
pub const Token = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn get(self: *const Token) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }

    /// Takes a token from outside, if it looks like one: 1 to 256 visible ASCII characters.
    pub fn from(text: []const u8) Token {
        var t: Token = .{};
        if (text.len == 0 or text.len > t.buf.len) return t;
        for (text) |c| if (c <= 0x20 or c >= 0x7f) return t;
        @memcpy(t.buf[0..text.len], text);
        t.len = text.len;
        return t;
    }
};

/// Who is waiting for an answer to a call: its unique name on the bus and the call's serial.
pub const Caller = struct {
    serial: u32 = 0,
    name: [64]u8 = undefined,
    /// 0: nobody is waiting.
    len: u8 = 0,

    pub fn from(name_text: []const u8, serial: u32) Caller {
        var c: Caller = .{ .serial = serial };
        // Unique names are short (":1.234"). One that doesn't fit gets no answer, and times out.
        if (name_text.len == 0 or name_text.len > c.name.len) return c;
        @memcpy(c.name[0..name_text.len], name_text);
        c.len = @intCast(name_text.len);
        return c;
    }

    pub fn sender(self: *const Caller) []const u8 {
        return self.name[0..self.len];
    }
};

/// Main's word on a launch: the second lull hears yes only once main has really taken it.
pub const Answer = struct { caller: Caller, taken: bool };

/// What a second `lull` passes to the first.
pub const Launch = struct {
    /// The second lull, waiting to hear that this one took over.
    caller: Caller = .{},
    token: Token = .{},
    /// `--play`.
    play: bool = false,
    /// `--at`, in seconds.
    at: ?u64 = null,
    /// A file, inside ~/Music.
    file: ?sys.Path = null,
    /// `--timer`: open at the Timer drawer.
    timer: bool = false,
    /// `--focus`: start this slot now.
    focus: ?plan.Slot = null,
};

/// Something asked of lull from outside its window.
pub const Ask = union(enum) {
    play,
    pause,
    toggle,
    /// Move by this many frames.
    seek_by: i64,
    /// Go to this frame, if this sound is still the open one.
    seek_to: struct { track: u64, frame: u64 },
    /// 0-100.
    volume: u8,
    /// This much louder or quieter.
    volume_by: i16,
    /// Bring the window up.
    show: Token,
    /// Tray click: hide the window if it has focus, else bring it up.
    show_or_hide: Token,
    /// A second launch: show, and do what its arguments said.
    launch: Launch,
    /// Open this file, already checked to be in ~/Music, and play it.
    open: sys.Path,
    /// Fade out and quit.
    quit,
    /// The tray's timer items.
    timer_pause,
    timer_resume,
    timer_stop,
};

/// The timer as the tray shows it.
pub const TrayTimer = keeper.Tray;

/// What the bus shows.
pub const Snapshot = struct {
    playback: link.Playback = .empty,
    problem: link.Problem = .none,
    /// The big line.
    title: []const u8 = "",
    /// The line under it.
    detail: []const u8 = "",
    /// Goes up with each switch.
    track: u64 = 0,
    /// In frames.
    position: u64 = 0,
    /// In frames.
    total: u64 = 0,
    /// 0-100.
    volume: u8 = 0,
    timer: TrayTimer = .{},
};

/// A snapshot that owns its words, for the bus thread.
pub const Held = struct {
    playback: link.Playback = .empty,
    problem: link.Problem = .none,
    title: [256]u8 = undefined,
    title_len: usize = 0,
    detail: [256]u8 = undefined,
    detail_len: usize = 0,
    track: u64 = 0,
    position: u64 = 0,
    total: u64 = 0,
    volume: u8 = 0,
    timer: TrayTimer = .{},

    pub fn of(s: Snapshot) Held {
        var h: Held = .{ .playback = s.playback, .problem = s.problem, .track = s.track, .position = s.position, .total = s.total, .volume = s.volume, .timer = s.timer };
        h.title_len = @min(s.title.len, h.title.len);
        @memcpy(h.title[0..h.title_len], s.title[0..h.title_len]);
        h.detail_len = @min(s.detail.len, h.detail.len);
        @memcpy(h.detail[0..h.detail_len], s.detail[0..h.detail_len]);
        return h;
    }

    pub fn titleText(h: *const Held) []const u8 {
        return h.title[0..h.title_len];
    }

    pub fn detailText(h: *const Held) []const u8 {
        return h.detail[0..h.detail_len];
    }

    /// Equal but for the position, which is only ever read.
    pub fn sameButPosition(a: *const Held, b: *const Held) bool {
        return a.playback == b.playback and a.problem == b.problem and a.track == b.track and a.total == b.total and
            a.volume == b.volume and a.timer.eql(b.timer) and std.mem.eql(u8, a.titleText(), b.titleText()) and std.mem.eql(u8, a.detailText(), b.detailText());
    }
};

/// A short popup that leaves no history: the timer's "Focus done" and "Break over".
pub const Popup = struct {
    title: [32]u8 = undefined,
    title_len: usize = 0,
    body: [32]u8 = undefined,
    body_len: usize = 0,

    pub fn of(title: []const u8, body: []const u8) Popup {
        var p: Popup = .{};
        p.title_len = @min(title.len, p.title.len);
        @memcpy(p.title[0..p.title_len], title[0..p.title_len]);
        p.body_len = @min(body.len, p.body.len);
        @memcpy(p.body[0..p.body_len], body[0..p.body_len]);
        return p;
    }

    pub fn titleText(p: *const Popup) []const u8 {
        return p.title[0..p.title_len];
    }

    pub fn bodyText(p: *const Popup) []const u8 {
        return p.body[0..p.body_len];
    }
};

/// The one way a path gets in from the bus: absolute, existing, and really inside `music`.
pub fn insideMusic(path: []const u8, music: []const u8, out: *sys.Path) bool {
    if (path.len == 0 or path.len > 4096 or path[0] != '/') return false;
    var real_buf: [4096]u8 = undefined;
    const real = media.realPath(path, &real_buf) catch return false;
    var root_buf: [4096]u8 = undefined;
    const root = media.realPath(music, &root_buf) catch return false;
    if (!(real.len > root.len and std.mem.startsWith(u8, real, root) and real[root.len] == '/')) return false;
    const p = sys.Path.from(real) catch return false;
    const meta = sys.stat(p.z(), true) catch return false;
    if (meta.kind != .file) return false;
    out.* = p;
    return true;
}

/// Main's handle on all of it. Shared with the bus thread.
pub const Remote = struct {
    /// Readable when asks are waiting.
    wake_fd: sys.fd_t,
    asks: sync.Queue(Ask, 32) = .{},
    /// From main to the bus thread: launches main took, or will never take.
    answers: sync.Queue(Answer, 32) = .{},
    lock: sync.Mutex = .{},
    snapshot: Held = .{},
    music: sys.Path,
    /// The bus thread waits on this for news from main.
    nudge_fd: sys.fd_t,
    tray_online: std.atomic.Value(bool) = .init(false),
    stopping_now: std.atomic.Value(bool) = .init(false),
    jumped: std.atomic.Value(bool) = .init(false),
    hint: std.atomic.Value(bool) = .init(false),
    /// A popup to show, under `lock`. Only the newest is kept: an older one is already stale.
    popup: ?Popup = null,

    /// Connects on its own thread, so launch never waits for the bus.
    pub fn start(music: []const u8) ?*Remote {
        const self = std.heap.c_allocator.create(Remote) catch return null;
        self.* = .{
            .wake_fd = sys.eventFd() catch {
                std.heap.c_allocator.destroy(self);
                return null;
            },
            .nudge_fd = sys.eventFd() catch {
                std.heap.c_allocator.destroy(self);
                return null;
            },
            .music = sys.Path.from(music) catch .{},
        };
        self.asks.wake_fd = self.wake_fd;
        self.answers.wake_fd = self.nudge_fd;
        const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, @import("bus.zig").serve, .{self}) catch |err| {
            log.warnf("remote.unavailable", "no media keys, tray or second launch: {s}", .{@errorName(err)});
            std.heap.c_allocator.destroy(self);
            return null;
        };
        thread.detach();
        return self;
    }

    /// From main: whether it took a launch. The bus thread passes it on.
    pub fn answer(self: *Remote, caller: Caller, taken: bool) void {
        if (caller.len == 0) return;
        // A full queue means the bus thread is stuck: the caller times out and starts afresh.
        _ = self.answers.push(.{ .caller = caller, .taken = taken });
    }

    /// The next ask from outside.
    pub fn take(self: *Remote) ?Ask {
        return self.asks.pop();
    }

    /// From the bus thread. Quit always fits; the rest may be dropped in a flood.
    /// False if it was dropped: shutting down, or main is behind.
    pub fn ask(self: *Remote, a: Ask) bool {
        if (self.stopping_now.load(.monotonic)) return false;
        return if (a == .quit) self.asks.push(a) else self.asks.pushBelow(a, 16);
    }

    /// Leaves the newest state for the bus. `jumped` means the position moved other than by playing.
    pub fn update(self: *Remote, snapshot: Snapshot, jumped: bool) void {
        const next = Held.of(snapshot);
        self.lock.lock();
        const changed = !self.snapshot.sameButPosition(&next);
        self.snapshot = next;
        self.lock.unlock();
        if (jumped) self.jumped.store(true, .monotonic);
        // Position alone is only ever read, so it doesn't wake anyone.
        if (changed or jumped) sys.wake(self.nudge_fd);
    }

    /// The newest state, for the bus thread.
    pub fn now(self: *Remote) Held {
        self.lock.lock();
        defer self.lock.unlock();
        return self.snapshot;
    }

    /// True if there is a tray icon to come back from.
    pub fn hasTray(self: *const Remote) bool {
        return self.tray_online.load(.monotonic);
    }

    /// Shows a short popup, sent by the bus thread with no `notify-send` started.
    pub fn notify(self: *Remote, title: []const u8, body: []const u8) void {
        self.lock.lock();
        self.popup = .of(title, body);
        self.lock.unlock();
        sys.wake(self.nudge_fd);
    }

    /// The popup waiting to be shown, taken, for the bus thread.
    pub fn takePopup(self: *Remote) ?Popup {
        self.lock.lock();
        defer self.lock.unlock();
        const p = self.popup;
        self.popup = null;
        return p;
    }

    /// Shows the "still in the tray" notification.
    pub fn sayStillHere(self: *Remote) void {
        self.hint.store(true, .monotonic);
        sys.wake(self.nudge_fd);
    }

    /// From here on a second launch is told to wait and start afresh, not to show a window that is going.
    /// The bus thread also gives up lull's name, so the next lull gets it at once rather than when
    /// this process ends: the name and the lock end together.
    pub fn stopping(self: *Remote) void {
        self.stopping_now.store(true, .monotonic);
        sys.wake(self.nudge_fd);
    }
};

test "tokens from outside are bounded" {
    try std.testing.expectEqualStrings("kwin-12_ab", Token.from("kwin-12_ab").get().?);
    for ([_][]const u8{ "", "has space", "nul\x00", &(@as([257]u8, @splat('x'))) }) |bad| {
        try std.testing.expect(Token.from(bad).get() == null);
    }
}

test "paths from the bus must be inside music" {
    const private_file = @import("../private_file.zig");
    const music = try private_file.testing_dir.make("bus-music");
    defer private_file.testing_dir.removeTree(music.slice()) catch {};
    const a = try sys.Path.join(&.{ music.slice(), "a.opus" });
    try private_file.replace(a.slice(), "");
    const evil = try sys.Path.join(&.{ music.slice(), "link.opus" });
    _ = linux.symlink("/etc/passwd", evil.z());
    var out: sys.Path = .{};
    try std.testing.expect(insideMusic(a.slice(), music.slice(), &out));
    const up = try sys.Path.join(&.{ music.slice(), "../../etc/passwd" });
    for ([_][]const u8{ evil.slice(), up.slice(), "relative.opus", "/etc/passwd" }) |bad| {
        try std.testing.expect(!insideMusic(bad, music.slice(), &out));
    }
}
