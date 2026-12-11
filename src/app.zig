//! The sound process's brain: intent (playing or not), saving, and the main loop.
//! It answers the window, the terminal (`--no-window`), and the tray, media keys and second launches.
//!
//! Main sleeps in one `poll` on the signals, its mailbox, the window's socket, the bus thread's
//! mailbox and the terminal, so any of them wakes it at once. Nothing here ever waits on the window.
//! The focus timer's glass joins the same poll while a timer runs, and is closed when none does.

const std = @import("std");
const sys = @import("zui").os.sys;
const sync = @import("zui").os.sync;
const why = @import("why.zig");
const log = @import("zui").os.log;
const keys = @import("keys.zig");
const link = @import("link.zig");
const track_mod = @import("track.zig");
const signals = @import("zui").os.signals;
const runinfo = @import("runinfo.zig");
const timecode = @import("timecode.zig");
const state_mod = @import("state.zig");
const private_file = @import("zui").os.private_file;
const player_mod = @import("audio/player.zig");
const sounds = @import("sounds.zig");
const host = @import("host.zig");
const front = @import("front.zig");
const remote_mod = @import("remote/mod.zig");
const keeper_mod = @import("timer/keeper.zig");
const cue = @import("timer/cue.zig");
const plan = @import("timer/plan.zig");
const Phase = @import("timer/timer.zig").Phase;
const Opened = sounds.Opened;
const Terminal = @import("terminal.zig").Terminal;
const linux = std.os.linux;

const rate = timecode.rate;
const clock = timecode.clock;
const ms = std.time.ns_per_ms;
const save_every: u64 = 30 * std.time.ns_per_s;
const tick: u64 = 250 * ms;
/// Asks from the bus handled before main looks at signals and the window again.
const asks_per_wake = 32;
/// Covers a connect in progress (3 s) plus the fade and its tail (1 s).
const shutdown_grace: u64 = 6 * std.time.ns_per_s;
/// The audio thread takes up to 40 ms to act on a seek. Show the target until then.
const seek_settles: u64 = 200 * ms;
const seek_step: i64 = 30 * rate;
const volume_step: u8 = 5;
/// A position change bigger than this (1.5 s) that playing doesn't explain is a jump, for MPRIS.
const jump: u64 = rate * 3 / 2;
/// Show requests closer than this are one request: a double-click on the tray, or another program
/// calling in a loop, which would otherwise start a window process each time.
const show_gap: u64 = 300 * ms;
/// The first health line comes after 5 minutes, then hourly.
const first_health: u64 = 300 * std.time.ns_per_s;
const health_every: u64 = 3600 * std.time.ns_per_s;
/// A volume or seek drag is logged once it settles, so holding a key can't fill the log.
const settles: u64 = std.time.ns_per_s;
/// Underruns come in storms, so they get at most a line a minute.
const underrun_every: u64 = 60 * std.time.ns_per_s;
/// Waiting messages above which replaceable news is dropped.
const drop_above = 128;
/// Exists once the "still in the tray" notice has been shown.
const hint_marker = "tray-notice-shown";
/// A chime that is still playing is looked at this often, to be reaped.
const chime_check: u64 = 500 * ms;

/// Something the timer did, as the sound hears of it.
pub const TimerChange = enum { started, paused, resumed, rested, ended, stopped };

/// What the sound does when the timer changes: play, pause, or null to leave it as it is.
/// Only a timer that leads the sound touches it. A pause or resume during the break leaves it, and
/// so do a stop and the break's end: the break already paused it, and what the person did since wins.
pub fn soundFor(change: TimerChange, phase: ?Phase, linked: bool) ?bool {
    if (!linked) return null;
    return switch (change) {
        .started => true,
        .paused => if (phase == .focus) false else null,
        .resumed => if (phase == .focus) true else null,
        .rested => false,
        .ended, .stopped => null,
    };
}

/// What the window shows about trouble. The terminal shows it through the log lines.
pub const Problem = link.Problem;

/// Main's mailbox: news from the audio thread. Rare, important news always fits; floods are dropped.
pub const Inbox = struct {
    queue: sync.Queue(player_mod.Event, 512) = .{},
    /// Important news that didn't fit. Should stay 0.
    lost: std.atomic.Value(u32) = .init(0),

    fn sendFn(context: *anyopaque, event: player_mod.Event, important: bool) void {
        const self: *Inbox = @ptrCast(@alignCast(context));
        const fitted = if (important) self.queue.push(event) else self.queue.pushBelow(event, drop_above);
        if (!fitted and important) _ = self.lost.fetchAdd(1, .monotonic);
    }

    pub fn reporter(self: *Inbox) player_mod.Reporter {
        return .{ .context = self, .send_fn = sendFn };
    }
};

const Session = struct {
    player: player_mod.Player,
    title: [256]u8,
    title_len: usize,
    total: u64,

    fn name(self: *const Session) []const u8 {
        return self.title[0..self.title_len];
    }
};

/// The switch under way. There is never more than one, so each `opened` can only mean this one.
const Coming = struct {
    path: sys.Path,
    title: [256]u8,
    title_len: usize,
    total: u64,
};

/// A sound to open once the switch under way is done. Where it starts belongs to it, not to
/// whichever sound happens to be fading in when the ask comes.
const Wanted = struct { path: sys.Path, start: ?u64 };

/// A list the window was sent, by number: a press may be on the one just replaced.
const SentList = struct {
    number: u64,
    files: track_mod.List,
};

pub const App = struct {
    terminal: Terminal,
    windowed: ?*front.Windowed = null,
    remote: ?*remote_mod.Remote = null,
    inbox: *Inbox,
    store: state_mod.Store,
    state: state_mod.State,
    saved: ?state_mod.State = null,
    music: sys.Path = .{},
    /// The state folder.
    folder: sys.Path = .{},
    hint_due: bool = false,
    window_changed: ?u64 = null,
    /// What the bus was last told: track, position, when, and whether it was playing.
    told: ?struct { track: u64, position: u64, at: u64, playing: bool } = null,
    session: ?Session = null,
    /// The audio thread has been joined, so nothing but main holds the inbox any more.
    audio_stopped: bool = false,
    coming: ?Coming = null,
    /// Asked for during a switch: only the latest is kept, with where it starts.
    wanted: ?Wanted = null,
    track: u64 = 0,
    lists: [2]?SentList = .{ null, null },
    next_list: u64 = 1,
    /// Writes routine saves off main. Made with the first.
    saver: ?*state_mod.Saver = null,
    /// Builds Sounds lists off main. Made when the first is asked for.
    scanner: ?*sounds.Scanner = null,
    /// The window can't come back. The sound plays on until it stops.
    windowless: bool = false,
    playing: bool = false,
    reconnecting: bool = false,
    watched: bool = false,
    closed: bool = false,
    problem: Problem = .none,
    last_loss: ?struct { why: why.Why, retry_ms: u64 } = null,
    seeking: ?struct { frame: u64, until: u64 } = null,
    handled: u64 = 0,
    started: u64,
    next_health: u64,
    volume_changed: ?u64 = null,
    seek_changed: ?u64 = null,
    underruns: u64 = 0,
    underrun_logged: ?u64 = null,
    /// Set when a stop signal or an error ended the loop.
    failure: ?why.Why = null,
    news: host.News = .{},
    /// The current window has requests buffered that the last read had no room for.
    window_more: bool = false,
    /// The focus timer, its glass and its chime.
    keeper: keeper_mod.Keeper = .{},

    pub fn init(terminal: Terminal, inbox: *Inbox, store: state_mod.Store, saved: state_mod.State) App {
        const now = sys.monoNs();
        return .{ .terminal = terminal, .inbox = inbox, .store = store, .state = saved, .started = now, .next_health = now + first_health };
    }

    /// The folders it reads sounds from and keeps its marker in.
    pub fn setFolders(self: *App, music: []const u8, folder: []const u8) void {
        self.music = sys.Path.from(music) catch .{};
        self.folder = sys.Path.from(folder) catch .{};
        const marker = sys.Path.join(&.{ folder, hint_marker }) catch return;
        self.hint_due = if (sys.stat(marker.z(), false)) |_| false else |_| true;
    }

    /// Shows a problem found while starting.
    pub fn setProblem(self: *App, problem: Problem) void {
        self.problem = problem;
    }

    /// Sends what is known so far, so the window's first frame is the whole picture.
    pub fn showNow(self: *App) void {
        self.sendTitle();
        self.refresh();
        if (self.windowed) |w| if (w.window) |win| win.flush();
    }

    /// Starts a focus now, in place of any timer that runs: `--focus`.
    pub fn startFocus(self: *App, slot: plan.Slot) void {
        self.startTimer(slot, true);
    }

    /// The first window opens at the Timer drawer: `--timer`.
    pub fn openTimerAtStart(self: *App) void {
        if (self.windowed) |w| w.openTimer();
    }

    /// Starts the audio thread on a sound, paused.
    pub fn load(self: *App, opened: Opened) why.Error!void {
        var p = player_mod.Player.start(opened.sound, self.inbox.reporter()) catch |e| {
            opened.sound.destroy();
            return e;
        };
        self.track = 0;
        self.told = null;
        _ = p.send(.{ .watch = self.watched });
        log.notef("track.loaded", "path={s} volume={d}", .{ opened.path.slice(), self.state.volume });
        self.state.track = opened.path;
        self.state.position = p.position();
        var session: Session = .{ .player = p, .title = undefined, .title_len = opened.sound.title_len, .total = opened.total };
        @memcpy(session.title[0..session.title_len], opened.sound.title());
        self.terminal.intro(session.name());
        log.eventf("app.ready", "at={f} of={f}", .{ clock(self.state.position), clock(opened.total) });
        self.session = session;
    }

    /// Runs until quit, a signal or an error, then fades out and saves.
    pub fn run(self: *App, signal_fd: sys.fd_t, play: bool) why.Error!void {
        if (play) self.setPlaying(true);
        var next_save = sys.monoNs() + save_every;
        var next_tick = sys.monoNs();
        var stopped_by: ?u32 = null;
        while (!self.closed) {
            const now = sys.monoNs();
            // Only for the poll: handling asks below can retire and free this window.
            const window = if (self.windowed) |w| w.window else null;
            const polled_id: ?u64 = if (window) |w| w.id else null;
            // Only for the poll too: a timer that stops below closes it.
            const glass = self.keeper.glass;
            var fds = [_]linux.pollfd{
                .{ .fd = signal_fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = self.inbox.queue.wake_fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (self.terminal.input_open) 0 else -1, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (window) |w| w.socket else -1, .events = linux.POLL.IN | if (window != null and window.?.wantsWrite()) @as(i16, linux.POLL.OUT) else 0, .revents = 0 },
                .{ .fd = if (window) |w| w.stderr else -1, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (self.remote) |r| r.wake_fd else -1, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (self.scanner) |sc| sc.wake_fd else -1, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (glass) |g| g.displayFd() else -1, .events = linux.POLL.IN | if (glass != null and glass.?.blocked) @as(i16, linux.POLL.OUT) else 0, .revents = 0 },
                .{ .fd = if (glass) |g| g.themeFd() else -1, .events = linux.POLL.IN, .revents = 0 },
            };
            const wake_at = self.nextWake(next_tick, next_save);
            const more = self.window_more and polled_id != null;
            sys.poll(&fds, if (more or wake_at <= now) 0 else wake_at - now) catch {};
            if (fds[0].revents != 0) {
                if (signals.take(signal_fd)) |signal| {
                    // Closing the terminal it was started from mustn't stop a player that lives in the
                    // tray. Logging out sends SIGTERM.
                    if (signal == 1 and self.hasTray()) {
                        log.note("app.terminal_closed", "carrying on in the tray");
                    } else {
                        stopped_by = signal;
                        break;
                    }
                }
            }
            // First, while the glass polled is surely the one that is open.
            if (glass != null and self.keeper.glass == glass) self.keeper.glassReady(fds[7].revents != 0, fds[8].revents != 0);
            if (fds[2].revents != 0) self.terminal.readKeys(self, onKey);
            if (fds[1].revents != 0) sys.drain(self.inbox.queue.wake_fd);
            while (self.inbox.queue.pop()) |event| self.onAudio(event);
            if (fds[5].revents != 0) if (self.remote) |r| {
                sys.drain(r.wake_fd);
                // A bounded batch, so a flood can't keep signals waiting. The rest stays queued.
                var taken: usize = 0;
                while (taken < asks_per_wake) : (taken += 1) {
                    const ask = r.take() orelse break;
                    self.onAsk(ask);
                }
                if (taken == asks_per_wake) sys.wake(r.wake_fd);
            };
            if (fds[6].revents != 0) if (self.scanner) |sc| if (sc.take()) |done| self.listReady(done);
            // The window polled above, if it is still the current one. Its readiness says nothing
            // about a window that replaced it.
            if (self.windowed) |wd| if (wd.window) |w| if (polled_id != null and w.id == polled_id.?) {
                if (fds[4].revents != 0) w.readStderr();
                if (fds[3].revents != 0 or more) self.readWindow(w) catch break;
            };
            if (self.session) |*session| {
                if (!session.player.isRunning()) {
                    self.failure = why.Why.make(.output, "audio stopped unexpectedly. Your place was saved", .{});
                    break;
                }
            }
            // Nothing is playing and there is no way to start it.
            if (self.windowless and !self.playing) self.closed = true;
            if (self.windowed) |w| if (w.isStuckStarting()) {
                log.warn("window.stuck", "it didn't come up in 15 s");
                self.windowGone() catch break;
            };
            self.followTimer();
            self.periodicLog();
            if (sys.monoNs() >= next_save) {
                self.save();
                next_save = sys.monoNs() + save_every;
            }
            self.refresh();
            if (self.windowed) |w| {
                if (w.window) |win| win.flush();
                _ = w.reap();
            }
            if (sys.monoNs() >= next_tick) next_tick = sys.monoNs() + tick;
        }
        const reason = if (stopped_by) |signal| switch (signal) {
            1 => "SIGHUP",
            2 => "SIGINT",
            15 => "SIGTERM",
            else => "signal",
        } else if (self.failure != null) "error" else "quit, or closed with no tray";
        if (self.remote) |r| {
            r.stopping();
            // Launches still waiting will never be taken: say so, and they start afresh.
            while (r.take()) |ask| if (ask == .launch) r.answer(ask.launch.caller, false);
        }
        // Gone at once. The sound takes its second to fade. A timer that runs carries on next time.
        if (self.windowed) |w| w.putAway();
        self.keeper.finish();
        const finished = self.finish(reason);
        if (self.windowed) |w| w.finish();
        for (&self.lists) |*l| if (l.*) |*sent| {
            sent.files.deinit();
            l.* = null;
        };
        if (self.scanner) |sc| sc.destroy();
        self.scanner = null;
        if (self.failure) |f| {
            why.Why.last = f;
            return f.err();
        }
        return finished;
    }

    fn onKey(self: *App, action: keys.Action) void {
        if (action == .back or action == .forward) self.seek_changed = sys.monoNs();
        switch (action) {
            .toggle => self.setPlaying(!self.playing),
            .back => self.send(.{ .seek_by = -seek_step }),
            .forward => self.send(.{ .seek_by = seek_step }),
            .louder => self.setVolume(@min(self.state.volume +| volume_step, 100)),
            .quieter => self.setVolume(self.state.volume -| volume_step),
            .quit => self.closed = true,
        }
    }

    fn send(self: *App, command: player_mod.Command) void {
        if (self.session) |*session| _ = session.player.send(command);
    }

    fn setPlaying(self: *App, playing: bool) void {
        self.changePlaying(playing, true);
    }

    /// Plays or pauses. The timer's changes aren't logged: the line's time would say when it ran.
    fn changePlaying(self: *App, playing: bool, logged: bool) void {
        const session = if (self.session) |*s| s else return;
        if (!session.player.send(if (playing) .play else .pause)) {
            log.warn("audio.busy", "a press was dropped: the audio thread is not answering");
            return;
        }
        if (playing and (self.problem == .unreadable or self.problem == .missing)) self.problem = .none;
        if (!playing) {
            self.reconnecting = false;
            self.last_loss = null;
            if (self.problem == .no_device or self.problem == .no_server) self.problem = .none;
        }
        self.playing = playing;
        if (logged) log.notef(if (playing) "user.play" else "user.pause", "at={f}", .{clock(session.player.position())});
    }

    fn setVolume(self: *App, volume: u8) void {
        self.state.volume = volume;
        self.volume_changed = sys.monoNs();
        self.send(.{ .set_volume = volume });
    }

    /// Opens `path` in place of the open sound, or first if none is open, at `start` (frames).
    fn open(self: *App, path: []const u8, start: ?u64) why.Error!void {
        if (self.coming != null) {
            self.wanted = .{ .path = sys.Path.from(path) catch return, .start = start };
            return;
        }
        log.notef("user.open", "path={s} start={?d}", .{ path, start });
        const opened = Opened.open(path, start orelse 0, self.state.volume, self.music.slice()) catch {
            log.errf("audio.failed", "{f}", .{&why.Why.last});
            self.problem = .unreadable;
            return;
        };
        self.problem = .none;
        self.seeking = null;
        if (self.session) |*session| {
            var coming: Coming = .{ .path = opened.path, .title = undefined, .title_len = opened.sound.title_len, .total = opened.total };
            @memcpy(coming.title[0..coming.title_len], opened.sound.title());
            if (session.player.send(.{ .open = opened.sound })) {
                self.coming = coming;
            } else {
                opened.sound.destroy();
                log.warn("audio.busy", "a switch was dropped: the audio thread is not answering");
            }
        } else {
            try self.load(opened);
            self.sendTitle();
        }
    }

    fn seekTo(self: *App, frame_in: u64) void {
        const session = if (self.session) |*s| s else return;
        // During a switch the position belongs to the sound fading in.
        const total = if (self.coming) |c| c.total else session.total;
        const frame = @min(frame_in, total);
        _ = session.player.send(.{ .seek_to = frame });
        const now = sys.monoNs();
        self.seek_changed = now;
        self.seeking = .{ .frame = frame, .until = now + seek_settles };
    }

    fn onAudio(self: *App, event: player_mod.Event) void {
        switch (event) {
            .connected => {
                const name = if (self.reconnecting) "audio.restored" else "audio.connected";
                log.eventf(name, "at={f}", .{clock(self.position())});
                self.reconnecting = false;
                self.last_loss = null;
                if (self.problem == .no_device or self.problem == .no_server) self.problem = .none;
            },
            .lost => |loss| self.onLost(loss.why, loss.retry_ms),
            .paused => {
                log.eventf("audio.paused", "at={f}", .{clock(self.position())});
                self.save();
            },
            .failed => |failure| {
                self.playing = false;
                self.reconnecting = false;
                self.problem = .unreadable;
                log.errf("audio.failed", "{f}", .{&failure});
            },
            .opened => {
                _ = self.adoptSwitch();
                self.sendTitle();
                self.save();
                if (self.wanted) |wanted| {
                    self.wanted = null;
                    if (!std.mem.eql(u8, self.state.track.slice(), wanted.path.slice())) {
                        self.open(wanted.path.slice(), wanted.start) catch log.errf("audio.failed", "{f}", .{&why.Why.last});
                    } else if (wanted.start) |frame| self.seekTo(frame);
                }
            },
            .underrun => |count| self.onUnderrun(count),
            .device => |device| log.notef("audio.device", "name={s}", .{device.buf[0..device.len]}),
            .levels => |heard| {
                const w = self.windowed orelse return;
                const delay_ms: u16 = @intCast(@min((heard.at -| sys.monoNs()) / ms, 1000));
                w.sendLevels(delay_ms, heard.levels);
                return;
            },
        }
        self.terminal.invalidate();
    }

    fn onLost(self: *App, failure: why.Why, retry_ms: u64) void {
        // A retry that was already failing when pause was pressed.
        if (!self.playing) return;
        self.reconnecting = true;
        self.problem = if (failure.kind == .no_device) .no_device else .no_server;
        // Retries settle at one every 5 s and can run all night, so log changes only.
        if (self.last_loss) |last| {
            if (last.why.eql(&failure) and last.retry_ms == retry_ms) return;
        }
        log.warnf("audio.lost", "{f}. Trying again in {d} ms", .{ &failure, retry_ms });
        self.last_loss = .{ .why = failure, .retry_ms = retry_ms };
    }

    fn onUnderrun(self: *App, count: u64) void {
        self.underruns += 1;
        const now = sys.monoNs();
        if (self.underrun_logged == null or now - self.underrun_logged.? >= underrun_every) {
            self.underrun_logged = now;
            log.warnf("audio.underrun", "count={d} this_run={d}", .{ count, self.underruns });
        }
    }

    // ---- the window ----

    fn readWindow(self: *App, w: *host.Window) why.Error!void {
        const id = w.id;
        w.read(&self.news);
        self.window_more = self.news.more;
        for (self.news.requests[0..self.news.count]) |numbered| {
            // A request can replace or close the window: what follows is from one already gone.
            const windowed = self.windowed orelse return;
            if (!windowed.isCurrent(id)) return;
            if (numbered.request == .hello) {
                windowed.saidHello();
                log.event("window.opened", "");
            }
            self.handled = numbered.number;
            try self.answer(numbered.request);
        }
        if (self.news.gone) if (self.windowed) |windowed| if (windowed.isCurrent(id)) try self.windowGone();
    }

    fn windowGone(self: *App) why.Error!void {
        const windowed = self.windowed orelse return;
        const after = windowed.crashed();
        self.handled = 0;
        self.watch(false);
        if (after == .restarted) {
            log.warn("window.restarted", "it closed unexpectedly");
        } else if (self.hasTray()) {
            log.err("window.gave_up", "still in the tray. A click there tries again");
        } else if (self.playing) {
            // A UI failure must never stop the sound.
            self.windowless = true;
            log.err("window.gave_up", "still playing. `pkill -TERM -x lull` fades out and quits");
        } else {
            const what = if (after == .never_opened) "it would not open" else "it kept crashing";
            self.failure = why.Why.make(.window, "{s}. lull --no-window still works", .{what});
            return self.failure.?.err();
        }
    }

    fn answer(self: *App, request: link.Request) why.Error!void {
        switch (request) {
            // The window follows with Watch, once it knows whether it animates at all.
            .hello => self.sendTitle(),
            .set_playing => |on| self.setPlaying(on),
            .volume => |v| self.setVolume(@min(v, 100)),
            .watch => |on| self.watch(on),
            .closed => self.putAway(),
            .quit => self.closed = true,
            .focused => |on| if (self.windowed) |w| w.setFocused(on),
            .seek => |seconds| self.seekTo(seconds *| rate),
            .list => self.sendList(),
            .timer_save => |slots| _ = self.keeper.saveSlots(slots),
            .timer_link => |on| _ = self.keeper.setLink(on),
            // A start while one runs is a press on a drawer that hadn't caught up: ignored.
            .timer_start => |slot| self.startTimer(slot, false),
            .timer_pause => self.pauseTimer(true),
            .timer_resume => self.pauseTimer(false),
            .timer_stop => self.stopTimer(),
            .open => |o| {
                for (&self.lists) |*l| if (l.*) |*sent| if (sent.number == o.list) {
                    if (o.row >= sent.files.paths.items.len) return;
                    var path: sys.Path = sys.Path.from(sent.files.paths.items[o.row]) catch return;
                    return self.open(path.slice(), null);
                };
            },
        }
    }

    /// Asks for a Sounds list. It comes back through `listReady`, built off main.
    fn sendList(self: *App) void {
        const windowed = self.windowed orelse return;
        const w = windowed.window orelse return;
        if (self.scanner == null) self.scanner = sounds.Scanner.create(self.music.slice());
        const scanner = self.scanner orelse return log.err("sounds.scan_failed", "out of memory");
        var a: sounds.Scanner.Ask = .{ .number = self.next_list, .window = w.id };
        self.next_list += 1;
        if (self.state.hasTrack()) {
            a.current = self.state.track;
            a.has_current = true;
        }
        scanner.ask(a);
    }

    /// A list is built. It goes to the window that asked, if that one is still up.
    fn listReady(self: *App, done: sounds.Scanner.Done) void {
        var made = done.made;
        const windowed = self.windowed orelse return made.deinit();
        if (!windowed.isCurrent(done.window)) return made.deinit();
        // Keep the newest two, for the rows the window opens.
        if (self.lists[0]) |*oldest| oldest.files.deinit();
        self.lists[0] = self.lists[1];
        self.lists[1] = .{ .number = done.number, .files = made.files };
        windowed.sendList(made.line);
    }

    fn watch(self: *App, watched: bool) void {
        self.watched = watched;
        self.send(.{ .watch = watched });
    }

    fn sendTitle(self: *App) void {
        const windowed = self.windowed orelse return;
        const session = if (self.session) |*s| s else return;
        windowed.sendTitle(session.name());
    }

    /// Brings the window up, with focus if the desktop gave permission.
    fn bringUp(self: *App, token: ?[]const u8) void {
        const windowed = self.windowed orelse return;
        windowed.bringUp(token) catch |err| {
            log.errf("window.start_failed", "{s}", .{sys.describe(err)});
            return;
        };
        self.windowless = false;
        self.handled = 0;
        self.sendTitle();
        self.refresh();
    }

    /// The window was closed, or hidden from the tray. Without a tray there would be no way back, so quit.
    fn putAway(self: *App) void {
        if (!self.hasTray()) {
            self.closed = true;
            return;
        }
        if (self.windowed) |w| w.putAway();
        self.handled = 0;
        self.watch(false);
        log.note("window.hidden", "to the tray");
        self.save();
        if (self.hint_due) {
            self.hint_due = false;
            if (self.remote) |r| r.sayStillHere();
            const marker = sys.Path.join(&.{ self.folder.slice(), hint_marker }) catch return;
            private_file.replace(marker.slice(), "") catch |err| log.warn("tray.notice_not_saved", sys.describe(err));
        }
    }

    fn hasTray(self: *const App) bool {
        return if (self.remote) |r| r.hasTray() else false;
    }

    // ---- the bus ----

    fn onAsk(self: *App, ask: remote_mod.Ask) void {
        switch (ask) {
            .play => self.setPlaying(true),
            .pause => self.setPlaying(false),
            .toggle => self.setPlaying(!self.playing),
            .seek_by => |frames| {
                const to = @as(i64, @intCast(@min(self.headingFor(), std.math.maxInt(i63)))) +| frames;
                self.seekTo(@intCast(@max(to, 0)));
            },
            .seek_to => |s| if (s.track == self.track) self.seekTo(s.frame),
            .volume => |v| self.setVolume(@min(v, 100)),
            .volume_by => |step| self.setVolume(@intCast(std.math.clamp(@as(i32, self.state.volume) + step, 0, 100))),
            .show => |token| self.showFromOutside(token.get()),
            .show_or_hide => |token| {
                if (self.windowJustChanged()) return;
                self.window_changed = sys.monoNs();
                const focused = if (self.windowed) |w| w.isFocused() else false;
                log.notef("tray.clicked", "focused={} token={}", .{ focused, token.get() != null });
                if (focused) self.putAway() else self.bringUp(token.get());
            },
            .launch => |launch| {
                self.onLaunch(&launch);
                if (self.remote) |r| r.answer(launch.caller, true);
            },
            .open => |path| {
                if (self.openFromOutside(path.slice(), null)) self.setPlaying(true);
            },
            .timer_pause => self.pauseTimer(true),
            .timer_resume => self.pauseTimer(false),
            .timer_stop => self.stopTimer(),
            .quit => self.closed = true,
        }
    }

    fn onLaunch(self: *App, launch: *const remote_mod.Launch) void {
        log.notef("app.launched_again", "play={} at={?d} file={s} timer={}", .{ launch.play, launch.at, if (launch.file) |f| f.slice() else "None", launch.timer });
        // The window first: it is what the person is waiting to see.
        self.showFromOutside(launch.token.get());
        if (launch.timer) if (self.windowed) |w| w.openTimer();
        // Started after the sound below has its place, so the focus plays the sound asked for.
        defer if (launch.focus) |slot| self.startTimer(slot, true);
        const start: ?u64 = if (launch.at) |seconds| seconds *| rate else null;
        if (launch.file) |file| {
            // Where to start goes with the file, so it can't land on another sound.
            if (!self.openFromOutside(file.slice(), start)) return;
        } else if (start) |frame| self.seekTo(frame);
        if (launch.play) self.setPlaying(true);
    }

    // ---- the timer ----

    fn startTimer(self: *App, slot: plan.Slot, replace: bool) void {
        if (!self.keeper.start(slot, sys.wallNs(), replace)) return;
        self.timerMoved(.started);
    }

    fn pauseTimer(self: *App, on: bool) void {
        if (!self.keeper.setPaused(on, sys.wallNs())) return;
        self.timerMoved(if (on) .paused else .resumed);
    }

    fn stopTimer(self: *App) void {
        if (!self.keeper.stop()) return;
        self.timerMoved(.stopped);
    }

    /// The sound follows the timer, if the timer leads it and something is loaded.
    fn timerMoved(self: *App, change: TimerChange) void {
        const want = soundFor(change, self.keeper.phase(), self.keeper.saved.link_sound) orelse return;
        if (want == self.playing or self.session == null) return;
        self.changePlaying(want, false);
    }

    /// Counts the timer, says when a phase ended, and keeps the glass in step.
    fn followTimer(self: *App) void {
        const k = &self.keeper;
        switch (k.tick(sys.wallNs())) {
            .same => {},
            .rest => self.timerEnded(.{ .focus = k.left() }, .rested),
            .over => self.timerEnded(.round, .ended),
        }
        _ = k.reapChimes();
        k.followGlass(if (self.windowed) |w| w.isUp() else false, sys.monoNs());
    }

    /// A chime, a popup that leaves no history, and the sound follows.
    fn timerEnded(self: *App, ending: cue.Ending, change: TimerChange) void {
        self.keeper.ring();
        var buf: [32]u8 = undefined;
        const words = cue.popup(ending, &buf);
        if (self.remote) |r| r.notify(words.title, words.body);
        self.timerMoved(change);
    }

    fn windowJustChanged(self: *const App) bool {
        return if (self.window_changed) |at| sys.monoNs() - at < show_gap else false;
    }

    fn showFromOutside(self: *App, token: ?[]const u8) void {
        // A hidden window always opens at once. Only replacing one that is already up is spaced out.
        const up = if (self.windowed) |w| w.isUp() else false;
        if (up and self.windowJustChanged()) return;
        self.window_changed = sys.monoNs();
        self.bringUp(token);
    }

    /// True if that sound is now open or on its way.
    fn openFromOutside(self: *App, path: []const u8, start: ?u64) bool {
        if (self.session != null and self.coming == null and std.mem.eql(u8, self.state.track.slice(), path)) {
            if (start) |frame| self.seekTo(frame);
            return true;
        }
        self.open(path, start) catch {
            log.errf("audio.failed", "{f}", .{&why.Why.last});
            return false;
        };
        return self.problem != .unreadable;
    }

    /// Where a seek that is still under way is going, else the position.
    fn headingFor(self: *const App) u64 {
        if (self.seeking) |s| if (sys.monoNs() < s.until) return s.frame;
        return self.position();
    }

    fn tellRemote(self: *App, playback: link.Playback, position_now: u64, total: u64) void {
        const r = self.remote orelse return;
        var buf: [256]u8 = undefined;
        const split: track_mod.Headline = if (self.session) |*s| track_mod.headline(s.name(), &buf) else .{ .title = "", .detail = "" };
        const now = sys.monoNs();
        var jumped = false;
        if (self.told) |told| if (told.track == self.track) {
            const played: f64 = if (told.playing) @as(f64, @floatFromInt(now - told.at)) / std.time.ns_per_s * rate else 0;
            const moved = @as(f64, @floatFromInt(position_now)) - @as(f64, @floatFromInt(told.position)) - played;
            jumped = @abs(moved) > @as(f64, @floatFromInt(jump));
        };
        self.told = .{ .track = self.track, .position = position_now, .at = now, .playing = playback == .playing };
        r.update(.{
            .playback = playback,
            .problem = self.problem,
            .title = split.title,
            .detail = split.detail,
            .track = self.track,
            .position = position_now,
            .total = total,
            .volume = self.state.volume,
            .timer = self.keeper.tray(),
        }, jumped);
    }

    // ---- time ----

    /// Catches up with a switch the audio thread has made and returns the position, read in the
    /// same instant, so one sound's position is never saved under the other's name.
    fn adoptSwitch(self: *App) u64 {
        const session = if (self.session) |*s| s else return self.state.position;
        const now = session.player.current();
        if (now.track != self.track) {
            self.track = now.track;
            if (self.coming) |coming| {
                self.coming = null;
                log.notef("track.switched", "path={s}", .{coming.path.slice()});
                @memcpy(session.title[0..coming.title_len], coming.title[0..coming.title_len]);
                session.title_len = coming.title_len;
                session.total = coming.total;
                self.state.track = coming.path;
            }
        }
        return now.position;
    }

    /// When main must wake with nothing else happening. The clock needs a tick only while it moves
    /// on screen; everything else is a deadline, so a paused or hidden lull sleeps for seconds.
    fn nextWake(self: *const App, next_tick: u64, next_save: u64) u64 {
        var at = @min(next_save, self.next_health);
        const shown = self.terminal.interactive or (if (self.windowed) |w| w.isUp() else false) or self.remote != null;
        if (shown and (self.playing or self.reconnecting)) at = @min(at, next_tick);
        if (self.volume_changed) |changed| at = @min(at, changed + settles);
        if (self.seek_changed) |changed| at = @min(at, changed + settles);
        if (self.seeking) |s| at = @min(at, s.until);
        const now = sys.monoNs();
        if (self.keeper.nextWake(now)) |timer_at| at = @min(at, timer_at);
        if (self.keeper.cue) |c| if (c.count > 0) {
            at = @min(at, now + chime_check);
        };
        if (self.windowed) |w| {
            if (w.starting) |since| at = @min(at, since + 15 * std.time.ns_per_s + ms);
            // Closed windows are collected, and a slow one's outbox retried.
            if (w.leaving_count > 0) at = @min(at, sys.monoNs() + 50 * ms);
            if (w.window) |win| if (win.wantsWrite()) {
                at = @min(at, sys.monoNs() + 500 * ms);
            };
        }
        return at;
    }

    fn position(self: *const App) u64 {
        return if (self.session) |*s| s.player.position() else self.state.position;
    }

    fn refresh(self: *App) void {
        const now = sys.monoNs();
        if (self.seeking) |s| if (now >= s.until) {
            self.seeking = null;
        };
        const at = if (self.seeking) |s| s.frame else self.position();
        const total = if (self.session) |s| s.total else 0;
        const playback: link.Playback = if (self.session == null) .empty else if (!self.playing) .paused else if (self.reconnecting) .waiting else .playing;
        self.tellRemote(playback, at, total);
        if (self.windowed) |w| {
            w.show(.{
                .playback = playback,
                .problem = self.problem,
                .seconds = if (self.session != null) at / rate else 0,
                .total = total / rate,
                .volume = self.state.volume,
                .handled = self.handled,
            });
            w.showTimer(self.keeper.saved, self.keeper.view());
        } else {
            const label = switch (playback) {
                .playing => "Playing",
                .waiting => "Reconnecting",
                .paused, .empty => "Paused",
            };
            self.terminal.status(label, at, total, self.state.volume);
        }
    }

    fn periodicLog(self: *App) void {
        const now = sys.monoNs();
        if (self.volume_changed) |changed| if (now - changed >= settles) {
            self.volume_changed = null;
            log.notef("user.volume", "percent={d}", .{self.state.volume});
        };
        if (self.seek_changed) |changed| if (now - changed >= settles) {
            self.seek_changed = null;
            log.notef("user.seek", "to={f}", .{clock(self.position())});
        };
        if (now < self.next_health) return;
        self.next_health = now + health_every;
        const window_pid: ?i32 = if (self.windowed) |w| w.pid() else null;
        log.notef("app.health", "up={d}s playing={} waiting={} at={f} underruns={d} pss={d}MB window_pss={d}MB", .{
            (now - self.started) / std.time.ns_per_s, self.playing,                     self.reconnecting,                              clock(self.position()),
            self.underruns,                           runinfo.memoryMb(linux.getpid()), if (window_pid) |p| runinfo.memoryMb(p) else 0,
        });
    }

    /// Saves the place if it changed, off main: the saver thread writes it and logs a failure.
    fn save(self: *App) void {
        // With nothing open the saved place still belongs to the sound that was there before.
        self.state.position = self.adoptSwitch();
        if (self.saved) |saved| if (saved.eql(&self.state)) return;
        if (self.saver == null) self.saver = state_mod.Saver.create(self.store);
        if (self.saver) |saver| saver.post(&self.state) else {
            self.store.save(&self.state) catch log.errf("state.save_failed", "{f}", .{&why.Why.last});
        }
        self.saved = self.state;
    }

    /// The last save, here and now, whatever was saved before, since its result is the exit's.
    /// False if it could not be written. The file then still holds the save before.
    fn saveLast(self: *App) bool {
        self.state.position = self.adoptSwitch();
        if (self.saver) |saver| {
            // A write under way must end first: both use the same temporary file.
            if (!saver.settle(5 * std.time.ns_per_s)) {
                why.Why.last = why.Why.make(.state, "the disk did not finish the last write in 5 s", .{});
                log.errf("state.save_failed", "{f}", .{&why.Why.last});
                return false;
            }
            saver.destroy();
            self.saver = null;
        }
        if (self.store.save(&self.state)) {
            self.saved = self.state;
            return true;
        } else |_| {
            log.errf("state.save_failed", "{f}", .{&why.Why.last});
            return false;
        }
    }

    fn finish(self: *App, reason: []const u8) why.Error!void {
        log.eventf("shutdown.start", "reason={s}", .{reason});
        const clean = if (self.session) |*s| s.player.shutdown(shutdown_grace) else true;
        // The last save is the one that counts: a failure here is not a clean exit.
        const saved = self.saveLast();
        const failure = if (saved) null else why.Why.last;
        if (clean) {
            if (self.session) |*s| s.player.deinit();
            self.session = null;
            self.audio_stopped = true;
        }
        if (!clean) {
            log.err("shutdown.forced", "the audio thread did not stop cleanly");
            if (failure) |f| return why.fail(.state, "{s}. Audio also stopped unexpectedly", .{f.detail()});
            return why.fail(.output, "audio stopped unexpectedly. Your place was saved", .{});
        }
        log.eventf("shutdown.done", "at={f}", .{clock(self.state.position)});
        if (failure) |f| {
            why.Why.last = f;
            return f.err();
        }
    }
};

const testing = std.testing;

test "the timer leads the sound: focus plays, the break pauses, the rest is left alone" {
    try testing.expectEqual(@as(?bool, true), soundFor(.started, .focus, true));
    try testing.expectEqual(@as(?bool, false), soundFor(.paused, .focus, true));
    try testing.expectEqual(@as(?bool, true), soundFor(.resumed, .focus, true));
    try testing.expectEqual(@as(?bool, false), soundFor(.rested, .rest, true));
    // In the break, the person's play or pause wins.
    try testing.expectEqual(@as(?bool, null), soundFor(.paused, .rest, true));
    try testing.expectEqual(@as(?bool, null), soundFor(.resumed, .rest, true));
    // The break's end keeps it paused, and a stop leaves it as it is.
    try testing.expectEqual(@as(?bool, null), soundFor(.ended, null, true));
    try testing.expectEqual(@as(?bool, null), soundFor(.stopped, null, true));
    // Unlinked, the timer never touches it.
    for (std.enums.values(TimerChange)) |change| {
        try testing.expectEqual(@as(?bool, null), soundFor(change, .focus, false));
    }
}
