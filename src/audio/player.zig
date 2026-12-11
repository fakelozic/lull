//! The audio thread. It decodes and writes, nothing else: no disk writes, no logging, no UI.
//! While paused it holds no stream and sleeps until a command arrives.
//! If the sound server goes away it retries with backoff and resumes at the same place.

const std = @import("std");
const sys = @import("zui").os.sys;
const sync = @import("zui").os.sync;
const why = @import("../why.zig");
const rate = @import("../timecode.zig").rate;
const Output = @import("../ffi/pulse.zig").Output;
const Opus = @import("../ffi/opusfile.zig").Opus;
const engine_mod = @import("engine.zig");
const Spectrum = @import("spectrum.zig").Spectrum;
const Levels = @import("../visual/ripples.zig").Levels;

pub const Engine = engine_mod.Engine(Opus);

/// Audio kept queued at the sound server (300 ms).
pub const buffer_frames: u32 = 14_400;
/// Silence sent before closing, so the buffered fade is heard in full (500 ms).
const tail_frames: u64 = 24_000;
/// What the server asks for at a time (100 ms): a third of the queue, so 200 ms are always left.
const request_frames: u32 = 4_800;
/// Most frames written at once (40 ms).
const chunk = 1_920;
const connect_timeout: u64 = 3 * std.time.ns_per_s;
/// Longest sleep while streaming. Commands and the server's requests end it sooner, so this only
/// bounds how late a stall is noticed.
const wait_ns: u64 = 500 * std.time.ns_per_ms;
/// A stream that takes no audio for this long is replaced.
const stall_ns: u64 = 4 * std.time.ns_per_s;
/// Commands that may wait. Key repeat is 30 a second, so this is far more than anyone can type.
const mailbox = 1_024;
/// Commands handled between two fills, so a seek storm can't starve the speakers.
const commands_per_fill = 16;
/// The position shares an atomic with the number of the sound it belongs to, so they can't be read
/// mismatched. 48 bits of frames is 185 years.
const track_shift = 48;
/// Audio accepted before the retry delay resets.
const healthy_frames: u64 = 48_000;

/// A sound ready to play, with its name for the system mixer. Owned by whoever holds the pointer.
pub const Sound = struct {
    engine: Engine,
    title_buf: [256]u8 = undefined,
    title_len: usize = 0,

    pub fn title(self: *const Sound) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn setTitle(self: *Sound, text: []const u8) void {
        self.title_len = @min(text.len, self.title_buf.len);
        @memcpy(self.title_buf[0..self.title_len], text[0..self.title_len]);
    }

    pub fn destroy(self: *Sound) void {
        self.engine.current.deinit();
        self.engine.incoming.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

/// What the rest of the app may ask of the audio thread.
pub const Command = union(enum) {
    /// Fade in and play.
    play,
    /// Fade out, then release the device.
    pause,
    /// Move by this many frames.
    seek_by: i64,
    /// Move to this frame.
    seek_to: u64,
    /// Set the 0-100 volume.
    set_volume: u8,
    /// Report levels, or stop: only the window wants them.
    watch: bool,
    /// Fade out, swap to this sound and carry on as before. The audio thread owns it from here.
    open: *Sound,
    /// Fade out, close and end the thread.
    shutdown,
};

/// What the audio thread reports.
pub const Event = union(enum) {
    /// A stream opened.
    connected,
    /// The stream failed. A retry follows after `retry_ms`.
    lost: struct { why: why.Why, retry_ms: u64 },
    /// The stream is on this device (at connect, and whenever the system moves it).
    device: struct { buf: [128]u8, len: usize },
    /// The fade out was heard and the stream is closed. Position is now final.
    paused,
    /// The sound can't be read. Playback stopped.
    failed: why.Why,
    /// The sound asked for with `open` is now the one playing.
    opened,
    /// The buffer ran empty, with the running count for this stream.
    underrun: u64,
    /// What the ring should show at `at` (monotonic ns), when this audio is heard. Only while watched.
    levels: struct { at: u64, levels: Levels },
};

/// Where events go. `send` is for rare news that must arrive, `sendOrDrop` for news the next one
/// replaces. Neither may ever wait: the audio thread calls them.
pub const Reporter = struct {
    context: *anyopaque,
    send_fn: *const fn (*anyopaque, Event, bool) void,

    fn send(self: Reporter, event: Event) void {
        self.send_fn(self.context, event, true);
    }

    fn sendOrDrop(self: Reporter, event: Event) void {
        self.send_fn(self.context, event, false);
    }
};

/// The handle main holds: send commands, read the position, shut down.
pub const Player = struct {
    shared: *Shared,
    thread: ?std.Thread,

    /// Starts the thread on `sound`, paused. The thread owns the sound from here.
    pub fn start(sound: *Sound, report: Reporter) why.Error!Player {
        // Each thing taken is given back if a later step fails. Once the thread runs, it owns them.
        const shared = std.heap.c_allocator.create(Shared) catch return why.fail(.usage, "Can't start a thread: out of memory", .{});
        errdefer std.heap.c_allocator.destroy(shared);
        shared.* = .{};
        shared.commands.wake_fd = sys.eventFd() catch return why.fail(.usage, "Can't start a thread: {s}", .{sys.describe(error.Failed)});
        errdefer sys.close(shared.commands.wake_fd);
        shared.position.store(sound.engine.getPosition(), .release);
        const worker = std.heap.c_allocator.create(Worker) catch return why.fail(.usage, "Can't start a thread: out of memory", .{});
        errdefer std.heap.c_allocator.destroy(worker);
        worker.* = .{ .sound = sound, .shared = shared, .report = report, .retry_at = sys.monoNs(), .spectrum = undefined };
        worker.spectrum.init();
        const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Worker.run, .{worker}) catch |e|
            return why.fail(.usage, "Can't start a thread: {s}", .{@errorName(e)});
        return .{ .shared = shared, .thread = thread };
    }

    /// Sends a command without ever waiting. False if it could not be taken: the mailbox is full
    /// (the sound server is stuck) or the thread has ended, which `isRunning` reports.
    pub fn send(self: *Player, command: Command) bool {
        if (!self.isRunning()) return false;
        return self.shared.commands.push(command);
    }

    /// The position in frames, updated as audio is written.
    pub fn position(self: *const Player) u64 {
        return self.current().position;
    }

    /// Which sound is playing (0 for the first, one more for each `opened`) and its position.
    /// Read together, so a position is never saved under another sound's name.
    pub fn current(self: *const Player) struct { track: u64, position: u64 } {
        const value = self.shared.position.load(.acquire);
        return .{ .track = value >> track_shift, .position = value & ((@as(u64, 1) << track_shift) - 1) };
    }

    /// False if the audio thread ended.
    pub fn isRunning(self: *const Player) bool {
        return self.thread != null and !self.shared.finished.load(.acquire);
    }

    /// Fades out and waits up to `grace_ns`. False if it had to give up.
    pub fn shutdown(self: *Player, grace_ns: u64) bool {
        const thread = self.thread orelse return true;
        const deadline = sys.monoNs() + grace_ns;
        var told = false;
        while (!self.shared.finished.load(.acquire)) {
            if (!told) told = self.shared.commands.push(.shutdown);
            if (sys.monoNs() >= deadline) return false;
            sys.sleepNs(20 * std.time.ns_per_ms);
        }
        thread.join();
        self.thread = null;
        return true;
    }

    /// Frees what main and the thread shared, once `shutdown` has joined the thread. A thread that
    /// had to be left behind may still be using it, so then it is kept.
    pub fn deinit(self: *Player) void {
        if (self.thread != null) return;
        sys.close(self.shared.commands.wake_fd);
        std.heap.c_allocator.destroy(self.shared);
    }
};

const Shared = struct {
    commands: sync.Queue(Command, mailbox) = .{},
    position: std.atomic.Value(u64) = .init(0),
    finished: std.atomic.Value(bool) = .init(false),
};

const Stream = struct {
    output: *Output,
    written: u64 = 0,
    silence: u64 = 0,
    underflows: u64 = 0,
    /// What the server really queues.
    queue: u32,
    last_write: u64,
    device_buf: [128]u8 = undefined,
    device_len: usize = 0,
};

const Next = struct {
    sound: *Sound,
    play: bool,
};

const Worker = struct {
    sound: *Sound,
    shared: *Shared,
    report: Reporter,
    stream: ?Stream = null,
    retry_at: u64,
    failures: u32 = 0,
    quitting: bool = false,
    samples: [chunk * 2]f32 = undefined,
    watched: bool = false,
    /// Waiting for the fade out before it takes over.
    next: ?Next = null,
    /// Goes up at each switch.
    track: u64 = 0,
    /// What the ring listens to. Fed only while the window watches.
    spectrum: Spectrum,

    fn engine(self: *Worker) *Engine {
        return &self.sound.engine;
    }

    fn run(self: *Worker) void {
        while (true) {
            if (self.stream != null) {
                self.takeCommands();
                self.streamOnce();
            } else if (self.quitting) {
                break;
            } else {
                self.withoutStream();
            }
            self.publish();
        }
        if (self.next) |next| next.sound.destroy();
        self.sound.destroy();
        const shared = self.shared;
        std.heap.c_allocator.destroy(self);
        shared.finished.store(true, .release);
    }

    fn publish(self: *Worker) void {
        self.shared.position.store(self.track << track_shift | self.engine().getPosition(), .release);
    }

    fn takeCommands(self: *Worker) void {
        for (0..commands_per_fill) |_| {
            const command = self.shared.commands.pop() orelse return;
            self.apply(command);
        }
    }

    fn apply(self: *Worker, command: Command) void {
        switch (command) {
            .play => if (!self.quitting) {
                if (self.next) |*next| next.play = true else self.engine().setPlaying(true);
            },
            .pause => {
                self.engine().setPlaying(false);
                if (self.next) |*next| next.play = false;
            },
            .set_volume => |percent| {
                self.engine().setVolume(percent);
                if (self.next) |next| next.sound.engine.setVolume(percent);
            },
            .seek_by => |frames| self.seek(.{ .by = frames }),
            .seek_to => |frame| self.seek(.{ .to = frame }),
            .watch => |watched| self.watched = watched,
            .open => |sound| {
                const play = if (self.next) |next| next.play else self.engine().isPlaying();
                // Only the latest waits: one asked for during a switch replaces the one before.
                if (self.next) |next| next.sound.destroy();
                self.engine().setPlaying(false);
                self.next = .{ .sound = sound, .play = play };
                self.takeOverIfSilent();
            },
            .shutdown => {
                self.quitting = true;
                self.engine().setPlaying(false);
            },
        }
    }

    const Seek = union(enum) { by: i64, to: u64 };

    fn seek(self: *Worker, how: Seek) void {
        if (self.next) |next| {
            // The sound fading out is not to blame. The new one tries again when it takes over.
            go(&next.sound.engine, how) catch next.sound.engine.halt();
        } else {
            go(self.engine(), how) catch self.fail(why.Why.last);
        }
    }

    fn go(e: *Engine, how: Seek) why.Error!void {
        switch (how) {
            .by => |frames| try e.seekBy(frames),
            .to => |frame| try e.seekTo(frame),
        }
    }

    fn takeOverIfSilent(self: *Worker) void {
        if (self.quitting or !self.engine().isSilent()) return;
        const next = self.next orelse return;
        self.next = null;
        self.sound.destroy();
        self.sound = next.sound;
        self.engine().setPlaying(next.play);
        self.track += 1;
        self.publish();
        self.report.send(.opened);
    }

    fn withoutStream(self: *Worker) void {
        var timeout: ?u64 = null;
        if (self.engine().isPlaying()) {
            const now = sys.monoNs();
            if (now >= self.retry_at) {
                // Act on a queued pause or quit before spending time connecting.
                self.takeCommands();
                if (self.engine().isPlaying()) self.connect();
                return;
            }
            timeout = self.retry_at - now;
        }
        const command = self.shared.commands.pop() orelse {
            var fds = [_]std.os.linux.pollfd{.{ .fd = self.shared.commands.wake_fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
            // No timeout means sleep until a command comes: a day at a time.
            sys.poll(&fds, timeout orelse 86_400 * std.time.ns_per_s) catch {};
            sys.drain(self.shared.commands.wake_fd);
            return;
        };
        // A fresh press of play shouldn't sit out an old retry delay.
        if (command == .play and !self.engine().isPlaying()) {
            self.retry_at = sys.monoNs();
            self.failures = 0;
        }
        const pausing = command == .pause;
        self.apply(command);
        // Without a stream there is no fade to wait for.
        if (pausing and !self.engine().isPlaying()) self.reportPaused();
    }

    fn connect(self: *Worker) void {
        const output = Output.connect(self.sound.title(), buffer_frames, request_frames, self.shared.commands.wake_fd, connect_timeout) catch {
            self.lost(why.Why.last, 0);
            return;
        };
        self.stream = .{ .output = output, .queue = output.queueFrames() orelse buffer_frames, .last_write = sys.monoNs() };
        self.report.send(.connected);
    }

    fn closeStream(self: *Worker) u64 {
        const stream = self.stream orelse return 0;
        self.stream = null;
        stream.output.destroy();
        return @min(stream.written, stream.queue);
    }

    fn streamOnce(self: *Worker) void {
        self.pump() catch {
            const failure = why.Why.last;
            const unheard = self.closeStream();
            self.lost(failure, unheard);
        };
    }

    /// Fills what the server asks for, then sleeps until it wants more.
    fn pump(self: *Worker) why.Error!void {
        self.takeOverIfSilent();
        const stream = if (self.stream) |*s| s else return;
        var wanted = try stream.output.writable();
        // Once this fill is written the queue is full again, which dates every frame in it.
        var tap: Tap = .{ .worker = self, .total_asked = wanted, .queue = stream.queue, .queued_at = sys.monoNs() };
        while (wanted > 0) {
            // Typed: @min with a constant would narrow `count` to the constant's 11 bits.
            const count: usize = @min(wanted, chunk);
            const samples = self.samples[0 .. count * 2];
            const was_silent = self.engine().isSilent();
            tap.written = tap.total_asked - wanted;
            self.engine().renderWithTap(samples, &tap) catch {
                const failure = why.Why.last;
                self.engine().halt();
                self.report.send(.{ .failed = failure });
            };
            try stream.output.write(samples);
            stream.written += count;
            stream.silence = if (was_silent) stream.silence + count else 0;
            stream.last_write = sys.monoNs();
            wanted -= count;
        }
        if (stream.written >= healthy_frames) self.failures = 0;
        const finished = self.next == null or self.quitting;
        // A larger queue than asked for needs a longer tail, or the end of the fade is never heard.
        if (finished and self.engine().isSilent() and stream.silence >= @max(tail_frames, stream.queue + tail_frames / 2)) {
            _ = self.closeStream();
            self.reportPaused();
            return;
        }
        if (sys.monoNs() - stream.last_write > stall_ns) return why.fail(.output, "the sound server stopped taking audio", .{});
        // Commands left over from a storm (more than one fill handles) mean no sleep at all.
        try stream.output.wait(if (self.shared.commands.count() > 0) 0 else wait_ns);
        sys.drain(self.shared.commands.wake_fd);
        if (stream.output.device()) |name| {
            if (!std.mem.eql(u8, name, stream.device_buf[0..stream.device_len])) {
                stream.device_len = @min(name.len, stream.device_buf.len);
                @memcpy(stream.device_buf[0..stream.device_len], name[0..stream.device_len]);
                stream.queue = stream.output.queueFrames() orelse stream.queue;
                var event: Event = .{ .device = .{ .buf = undefined, .len = stream.device_len } };
                @memcpy(event.device.buf[0..stream.device_len], stream.device_buf[0..stream.device_len]);
                self.report.send(event);
            }
        }
        const underflows = stream.output.underflowCount();
        if (underflows > stream.underflows) {
            stream.underflows = underflows;
            self.report.sendOrDrop(.{ .underrun = underflows });
        }
    }

    /// Hands the sound to the analyser and dates each result to when it will be heard.
    const Tap = struct {
        worker: *Worker,
        total_asked: u64,
        queue: u64,
        queued_at: u64,
        /// Frames of this fill written before the current chunk.
        written: u64 = 0,
        offset: usize = 0,

        pub fn heard(self: *Tap, offset: usize, sound: []const f32) void {
            if (!self.worker.watched) return;
            self.offset = offset;
            self.worker.spectrum.push(sound, self);
        }

        pub fn levels(self: *Tap, frame: usize, result: Levels) void {
            const after = self.total_asked -| (self.written + self.offset + frame);
            const wait = self.queue -| after;
            self.worker.report.sendOrDrop(.{ .levels = .{ .at = self.queued_at + wait * std.time.ns_per_s / rate, .levels = result } });
        }
    };

    fn lost(self: *Worker, failure: why.Why, unheard: u64) void {
        self.engine().recover(unheard) catch self.fail(why.Why.last);
        // The old sound is cut to zero now, so a waiting one can take over.
        self.takeOverIfSilent();
        if (!self.engine().isPlaying()) {
            self.reportPaused();
            return;
        }
        // 0.25, 0.5, 1, 2, 4, then every 5 s for as long as it takes.
        const retry_ms: u64 = @min(@as(u64, 250) << @intCast(@min(self.failures, 5)), 5_000);
        self.failures +|= 1;
        self.retry_at = sys.monoNs() + retry_ms * std.time.ns_per_ms;
        self.report.send(.{ .lost = .{ .why = failure, .retry_ms = retry_ms } });
    }

    fn reportPaused(self: *Worker) void {
        // Publish first: main saves the position when it receives this.
        self.publish();
        self.report.send(.paused);
    }

    fn fail(self: *Worker, failure: why.Why) void {
        self.engine().halt();
        self.report.send(.{ .failed = failure });
    }
};
