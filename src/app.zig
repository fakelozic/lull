//! The sound process's brain: intent (playing or not), saving, and the main loop.
//! Step 1 of the port: the terminal front end. The window, tray and media keys join in steps 2 and 3.
//!
//! Main sleeps in one `poll` on the signals, the terminal and its mailbox, so a key, a signal or
//! news from the audio thread each wake it at once.

const std = @import("std");
const sys = @import("sys.zig");
const sync = @import("sync.zig");
const why = @import("why.zig");
const log = @import("log.zig");
const keys = @import("keys.zig");
const signals = @import("signals.zig");
const runinfo = @import("runinfo.zig");
const timecode = @import("timecode.zig");
const state_mod = @import("state.zig");
const player_mod = @import("audio/player.zig");
const Opened = @import("sounds.zig").Opened;
const Terminal = @import("terminal.zig").Terminal;
const linux = std.os.linux;

const rate = timecode.rate;
const clock = timecode.clock;
const ms = std.time.ns_per_ms;
const save_every: u64 = 30 * std.time.ns_per_s;
const tick: u64 = 250 * ms;
/// Covers a connect in progress (3 s) plus the fade and its tail (1 s).
const shutdown_grace: u64 = 6 * std.time.ns_per_s;
const seek_step: i64 = 30 * rate;
const volume_step: u8 = 5;
/// The first health line comes after 5 minutes, then hourly.
const first_health: u64 = 300 * std.time.ns_per_s;
const health_every: u64 = 3600 * std.time.ns_per_s;
/// A volume or seek drag is logged once it settles, so holding a key can't fill the log.
const settles: u64 = std.time.ns_per_s;
/// Underruns come in storms, so they get at most a line a minute.
const underrun_every: u64 = 60 * std.time.ns_per_s;
/// Waiting messages above which replaceable news is dropped.
const drop_above = 128;

/// What the window would show about trouble. The terminal shows it through the log lines.
pub const Problem = enum { none, no_sounds, missing, unreadable, no_device, no_server };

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
};

pub const App = struct {
    terminal: Terminal,
    inbox: *Inbox,
    store: state_mod.Store,
    state: state_mod.State,
    saved: ?state_mod.State = null,
    session: ?Session = null,
    track: u64 = 0,
    playing: bool = false,
    reconnecting: bool = false,
    closed: bool = false,
    problem: Problem = .none,
    last_loss: ?struct { why: why.Why, retry_ms: u64 } = null,
    started: u64,
    next_health: u64,
    volume_changed: ?u64 = null,
    seek_changed: ?u64 = null,
    underruns: u64 = 0,
    underrun_logged: ?u64 = null,

    pub fn init(terminal: Terminal, inbox: *Inbox, store: state_mod.Store, saved: state_mod.State) App {
        const now = sys.monoNs();
        return .{ .terminal = terminal, .inbox = inbox, .store = store, .state = saved, .started = now, .next_health = now + first_health };
    }

    /// Starts the audio thread on a sound, paused.
    pub fn load(self: *App, opened: Opened) why.Error!void {
        var p = player_mod.Player.start(opened.sound, self.inbox.reporter()) catch |e| {
            opened.sound.destroy();
            return e;
        };
        self.track = 0;
        log.notef("track.loaded", "path={s} volume={d}", .{ opened.path.slice(), self.state.volume });
        self.state.track = opened.path;
        self.state.position = p.position();
        var session: Session = .{ .player = p, .title = undefined, .title_len = opened.sound.title_len, .total = opened.total };
        @memcpy(session.title[0..session.title_len], opened.sound.title());
        self.terminal.intro(session.title[0..session.title_len]);
        log.eventf("app.ready", "at={f} of={f}", .{ clock(self.state.position), clock(opened.total) });
        self.session = session;
        _ = &p;
    }

    /// Runs until quit, a signal or an error, then fades out and saves.
    pub fn run(self: *App, signal_fd: sys.fd_t, play: bool) why.Error!void {
        if (play) self.setPlaying(true);
        var next_save = sys.monoNs() + save_every;
        var next_tick = sys.monoNs();
        var stopped_by: ?u32 = null;
        var failure: ?why.Why = null;
        while (!self.closed) {
            const now = sys.monoNs();
            var fds = [_]linux.pollfd{
                .{ .fd = signal_fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = self.inbox.queue.wake_fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (self.terminal.input_open) 0 else -1, .events = linux.POLL.IN, .revents = 0 },
            };
            const wake_at = self.nextWake(next_tick, next_save);
            sys.poll(&fds, if (wake_at > now) wake_at - now else 0) catch {};
            if (fds[0].revents != 0) {
                if (signals.take(signal_fd)) |signal| {
                    // No tray yet, so a closed terminal (SIGHUP) stops Lull like any other signal.
                    stopped_by = signal;
                    break;
                }
            }
            if (fds[2].revents != 0) self.terminal.readKeys(self, onKey);
            if (fds[1].revents != 0) sys.drain(self.inbox.queue.wake_fd);
            while (self.inbox.queue.pop()) |event| self.onAudio(event);
            if (self.session) |*session| {
                if (!session.player.isRunning()) {
                    failure = why.Why.make(.output, "audio stopped unexpectedly. Your place was saved", .{});
                    break;
                }
            }
            self.periodicLog();
            if (sys.monoNs() >= next_save) {
                _ = self.save();
                next_save = sys.monoNs() + save_every;
            }
            self.refresh();
            if (sys.monoNs() >= next_tick) next_tick = sys.monoNs() + tick;
        }
        const reason = if (stopped_by) |signal| switch (signal) {
            1 => "SIGHUP",
            2 => "SIGINT",
            15 => "SIGTERM",
            else => "signal",
        } else if (failure != null) "error" else "quit, or closed with no tray";
        const finished = self.finish(reason);
        if (failure) |f| {
            why.last = f;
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
        log.notef(if (playing) "user.play" else "user.pause", "at={f}", .{clock(session.player.position())});
    }

    fn setVolume(self: *App, volume: u8) void {
        self.state.volume = volume;
        self.volume_changed = sys.monoNs();
        self.send(.{ .set_volume = volume });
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
                _ = self.save();
            },
            .failed => |failure| {
                self.playing = false;
                self.reconnecting = false;
                self.problem = .unreadable;
                log.errf("audio.failed", "{f}", .{&failure});
            },
            .opened => {
                _ = self.adoptSwitch();
                _ = self.save();
            },
            .underrun => |count| self.onUnderrun(count),
            .device => |device| log.notef("audio.device", "name={s}", .{device.buf[0..device.len]}),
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

    /// Catches up with a switch the audio thread has made and returns the position, read in the
    /// same instant, so one sound's position is never saved under the other's name.
    fn adoptSwitch(self: *App) u64 {
        const session = if (self.session) |*s| s else return self.state.position;
        const now = session.player.current();
        self.track = now.track;
        return now.position;
    }

    /// When main must wake with nothing else happening. The status clock needs a tick only while it
    /// moves on screen; everything else is a deadline, so a paused or headless lull sleeps for seconds.
    fn nextWake(self: *const App, next_tick: u64, next_save: u64) u64 {
        var at = @min(next_save, self.next_health);
        if (self.terminal.interactive and (self.playing or self.reconnecting)) at = @min(at, next_tick);
        if (self.volume_changed) |changed| at = @min(at, changed + settles);
        if (self.seek_changed) |changed| at = @min(at, changed + settles);
        return at;
    }

    fn position(self: *const App) u64 {
        return if (self.session) |*s| s.player.position() else self.state.position;
    }

    fn refresh(self: *App) void {
        const label = if (self.session == null or !self.playing) "Paused" else if (self.reconnecting) "Reconnecting" else "Playing";
        const total = if (self.session) |s| s.total else 0;
        self.terminal.status(label, self.position(), total, self.state.volume);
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
        log.notef("app.health", "up={d}s playing={} waiting={} at={f} underruns={d} pss={d}MB window_pss=0MB", .{
            (now - self.started) / std.time.ns_per_s, self.playing,                     self.reconnecting, clock(self.position()),
            self.underruns,                           runinfo.memoryMb(linux.getpid()),
        });
    }

    /// False if it could not be written. The file then still holds the save before.
    fn save(self: *App) bool {
        // With nothing open the saved place still belongs to the sound that was there before.
        self.state.position = self.adoptSwitch();
        if (self.saved) |saved| if (saved.eql(&self.state)) return true;
        if (self.store.save(&self.state)) {
            self.saved = self.state;
            return true;
        } else |_| {
            log.errf("state.save_failed", "{f}", .{&why.last});
            return false;
        }
    }

    fn finish(self: *App, reason: []const u8) why.Error!void {
        log.eventf("shutdown.start", "reason={s}", .{reason});
        const clean = if (self.session) |*s| s.player.shutdown(shutdown_grace) else true;
        // The last save is the one that counts: a failure here is not a clean exit.
        const saved = self.save();
        const failure = if (saved) null else why.last;
        if (!clean) {
            log.err("shutdown.forced", "the audio thread did not stop cleanly");
            if (failure) |f| return why.fail(.state, "{s}. Audio also stopped unexpectedly", .{f.detail()});
            return why.fail(.output, "audio stopped unexpectedly. Your place was saved", .{});
        }
        log.eventf("shutdown.done", "at={f}", .{clock(self.state.position)});
        if (failure) |f| {
            why.last = f;
            return f.err();
        }
    }
};
