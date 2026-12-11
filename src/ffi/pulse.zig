//! One PulseAudio playback stream (PipeWire serves this API on Fedora), wrapped.
//!
//! It uses the plain main loop on the caller's thread, not pa_simple: every wait has a timeout,
//! so a stuck sound server can't hang play, pause or quit, and underruns can be counted.

const std = @import("std");
const why = @import("../why.zig");
const sys = @import("zui").os.sys;
const rate = @import("../timecode.zig").rate;
const Library = @import("zui").os.Library;

const Ptr = *anyopaque;
const Notify = ?*const fn (?Ptr, ?Ptr) callconv(.c) void;
const Free = ?*const fn (?Ptr) callconv(.c) void;
const PollFn = *const fn ([*]std.os.linux.pollfd, c_ulong, c_int, ?Ptr) callconv(.c) c_int;

const SampleSpec = extern struct {
    format: c_int,
    rate: u32,
    channels: u8,
};

const BufferAttr = extern struct {
    maxlength: u32,
    tlength: u32,
    prebuf: u32,
    minreq: u32,
    fragsize: u32,
};

comptime {
    std.debug.assert(@sizeOf(SampleSpec) == 12 and @sizeOf(BufferAttr) == 20);
}

const Api = struct {
    pa_mainloop_new: *const fn () callconv(.c) ?Ptr,
    pa_mainloop_free: *const fn (Ptr) callconv(.c) void,
    pa_mainloop_get_api: *const fn (Ptr) callconv(.c) Ptr,
    pa_mainloop_prepare: *const fn (Ptr, c_int) callconv(.c) c_int,
    pa_mainloop_poll: *const fn (Ptr) callconv(.c) c_int,
    pa_mainloop_dispatch: *const fn (Ptr) callconv(.c) c_int,
    pa_mainloop_set_poll_func: *const fn (Ptr, PollFn, ?Ptr) callconv(.c) void,
    pa_context_new: *const fn (Ptr, [*:0]const u8) callconv(.c) ?Ptr,
    pa_context_connect: *const fn (Ptr, ?[*:0]const u8, c_uint, ?*const anyopaque) callconv(.c) c_int,
    pa_context_disconnect: *const fn (Ptr) callconv(.c) void,
    pa_context_unref: *const fn (Ptr) callconv(.c) void,
    pa_context_get_state: *const fn (Ptr) callconv(.c) c_int,
    pa_context_errno: *const fn (Ptr) callconv(.c) c_int,
    pa_strerror: *const fn (c_int) callconv(.c) ?[*:0]const u8,
    pa_stream_new: *const fn (Ptr, [*:0]const u8, *const SampleSpec, ?*const anyopaque) callconv(.c) ?Ptr,
    pa_stream_connect_playback: *const fn (Ptr, ?[*:0]const u8, *const BufferAttr, c_uint, ?*const anyopaque, ?Ptr) callconv(.c) c_int,
    pa_stream_disconnect: *const fn (Ptr) callconv(.c) c_int,
    pa_stream_unref: *const fn (Ptr) callconv(.c) void,
    pa_stream_get_state: *const fn (Ptr) callconv(.c) c_int,
    pa_stream_get_buffer_attr: *const fn (Ptr) callconv(.c) ?*const BufferAttr,
    pa_stream_get_device_name: *const fn (Ptr) callconv(.c) ?[*:0]const u8,
    pa_stream_writable_size: *const fn (Ptr) callconv(.c) usize,
    pa_stream_write: *const fn (Ptr, *const anyopaque, usize, Free, i64, c_int) callconv(.c) c_int,
    pa_stream_set_underflow_callback: *const fn (Ptr, Notify, ?Ptr) callconv(.c) void,
};

const lib = Library(Api, "libpulse.so.0");

/// The library's functions. A failure becomes lull's own `.library` failure, with the loader's words.
fn loaded() why.Error!*const Api {
    return lib.get() catch {
        var buf: [256]u8 = undefined;
        return why.fail(.library, "{s}", .{lib.failure(&buf)});
    };
}

/// Loads the library now, so a missing one stops startup instead of the first play.
pub fn check() why.Error!void {
    _ = try loaded();
}

const float32le = 5;
const context_ready = 4;
const context_failed = 5;
const stream_ready = 2;
const stream_failed = 3;
/// Never start a second sound server if PipeWire is down.
const no_autospawn: c_uint = 1;
/// Makes the buffer target cover the whole delay, device included.
const adjust_latency: c_uint = 0x2000;
const seek_relative = 0;
const frame_bytes = 8;
/// With no real device, PipeWire moves streams to this sink, which discards everything.
/// Playing into it would lose the listener's place.
const dummy_sink = "auto_null";

fn countUnderflow(_: ?Ptr, data: ?Ptr) callconv(.c) void {
    const counter: *std.atomic.Value(u64) = @ptrCast(@alignCast(data.?));
    _ = counter.fetchAdd(1, .monotonic);
}

/// One connected playback stream: f32 stereo at 48 kHz, following the default device.
/// Create, use and destroy it on the audio thread. Lives on the heap: the library keeps a pointer
/// to its underflow counter.
pub const Output = struct {
    api: *const Api,
    main_loop: ?Ptr = null,
    context: ?Ptr = null,
    stream: ?Ptr = null,
    underflows: std.atomic.Value(u64) = .init(0),
    /// Also watched while waiting (the audio thread's command queue), so a command ends a wait at once.
    watch_fd: sys.fd_t = -1,

    /// Connects and waits until ready, for at most `timeout_ns`.
    /// `buffer_frames` is how much audio the server keeps queued. `title` shows in the system mixer.
    /// `request_frames` is how much it asks for at a time: bigger means fewer wakeups.
    /// `watch_fd` (or -1) also ends a `wait` when it becomes readable.
    pub fn connect(title: []const u8, buffer_frames: u32, request_frames: u32, watch_fd: sys.fd_t, timeout_ns: u64) why.Error!*Output {
        const api = try loaded();
        const deadline = sys.monoNs() + timeout_ns;
        const out = std.heap.c_allocator.create(Output) catch return why.fail(.output, "out of memory", .{});
        out.* = .{ .api = api };
        errdefer out.destroy();
        try out.openContext(deadline);
        try out.openStream(title, buffer_frames, request_frames, deadline);
        // Only now: connecting waits in short steps and must not spin on a command it doesn't take.
        out.watch_fd = watch_fd;
        return out;
    }

    fn openContext(self: *Output, deadline: u64) why.Error!void {
        const main_loop = self.api.pa_mainloop_new() orelse return why.fail(.output, "out of memory", .{});
        self.main_loop = main_loop;
        self.api.pa_mainloop_set_poll_func(main_loop, pollAlso, self);
        // The name the mixer shows for the app: lowercase, as the user asked.
        const context = self.api.pa_context_new(self.api.pa_mainloop_get_api(main_loop), "lull") orelse
            return why.fail(.output, "out of memory", .{});
        self.context = context;
        if (self.api.pa_context_connect(context, null, no_autospawn, null) < 0) return self.failure();
        while (true) {
            const state = self.api.pa_context_get_state(context);
            if (state == context_ready) return;
            if (state >= context_failed) return self.failure();
            try self.waitBefore(deadline);
        }
    }

    fn openStream(self: *Output, title: []const u8, buffer_frames: u32, request_frames: u32, deadline: u64) why.Error!void {
        var name_buf: [256]u8 = undefined;
        const kept = title[0..@min(title.len, name_buf.len - 1)];
        for (kept, 0..) |c, i| name_buf[i] = if (c == 0) ' ' else c;
        name_buf[kept.len] = 0;
        const spec: SampleSpec = .{ .format = float32le, .rate = @intCast(rate), .channels = 2 };
        const auto = std.math.maxInt(u32);
        const attr: BufferAttr = .{ .maxlength = auto, .tlength = buffer_frames *| frame_bytes, .prebuf = auto, .minreq = request_frames *| frame_bytes, .fragsize = auto };
        const stream = self.api.pa_stream_new(self.context.?, name_buf[0..kept.len :0], &spec, null) orelse return self.failure();
        self.stream = stream;
        self.api.pa_stream_set_underflow_callback(stream, countUnderflow, &self.underflows);
        // A null device means "follow the default".
        if (self.api.pa_stream_connect_playback(stream, null, &attr, adjust_latency, null, null) < 0) return self.failure();
        while (!try self.isReady()) try self.waitBefore(deadline);
        try self.checkDevice();
    }

    fn isReady(self: *Output) why.Error!bool {
        const context = self.api.pa_context_get_state(self.context.?);
        const stream = self.api.pa_stream_get_state(self.stream.?);
        if (context >= context_failed or stream >= stream_failed) return self.failure();
        return stream == stream_ready;
    }

    /// Fails while the stream points at the dummy sink. The library updates the name when a stream moves.
    fn checkDevice(self: *Output) why.Error!void {
        if (self.device()) |name| {
            if (std.mem.eql(u8, name, dummy_sink)) return why.fail(.no_device, "", .{});
        }
    }

    fn waitBefore(self: *Output, deadline: u64) why.Error!void {
        if (sys.monoNs() >= deadline) return why.fail(.output, "the sound server did not answer in time", .{});
        return self.wait(50 * std.time.ns_per_ms);
    }

    /// The main loop's poll, plus `watch_fd`. Returns what poll returns; the library only reads its own entries.
    fn pollAlso(fds: [*]std.os.linux.pollfd, count: c_ulong, timeout_ms: c_int, data: ?Ptr) callconv(.c) c_int {
        const self: *Output = @ptrCast(@alignCast(data.?));
        const linux = std.os.linux;
        var all: [16]linux.pollfd = undefined;
        // More than 15 of its own never happens with one stream; then it just waits without ours.
        const n: usize = @intCast(count);
        if (self.watch_fd < 0 or n >= all.len) return pollRaw(fds[0..n], timeout_ms);
        @memcpy(all[0..n], fds[0..n]);
        all[n] = .{ .fd = self.watch_fd, .events = linux.POLL.IN, .revents = 0 };
        const result = pollRaw(all[0 .. n + 1], timeout_ms);
        for (fds[0..n], all[0..n]) |*to, from| to.revents = from.revents;
        if (result < 0) return result;
        // The library only counts its own.
        return result - @intFromBool(all[n].revents != 0);
    }

    fn pollRaw(fds: []std.os.linux.pollfd, timeout_ms: c_int) c_int {
        return std.c.poll(@ptrCast(fds.ptr), @intCast(fds.len), timeout_ms);
    }

    /// Handles server events, sleeping for at most `timeout_ns` if there are none.
    pub fn wait(self: *Output, timeout_ns: u64) why.Error!void {
        const micros: c_int = @intCast(@min(timeout_ns / 1000, std.math.maxInt(c_int)));
        const loop = self.main_loop.?;
        // Order: prepare, poll, dispatch.
        var code = self.api.pa_mainloop_prepare(loop, micros);
        if (code >= 0) code = self.api.pa_mainloop_poll(loop);
        if (code >= 0) code = self.api.pa_mainloop_dispatch(loop);
        if (code < 0) return self.failure();
    }

    /// Frames the server wants now. Fails if the stream is gone.
    pub fn writable(self: *Output) why.Error!usize {
        _ = try self.isReady();
        try self.checkDevice();
        const bytes = self.api.pa_stream_writable_size(self.stream.?);
        if (bytes == std.math.maxInt(usize)) return self.failure();
        return bytes / frame_bytes;
    }

    /// Queues interleaved stereo samples. The library copies them, so the buffer is free afterwards.
    pub fn write(self: *Output, samples: []const f32) why.Error!void {
        // A null free callback means "copy now".
        if (self.api.pa_stream_write(self.stream.?, samples.ptr, samples.len * @sizeOf(f32), null, 0, seek_relative) < 0) return self.failure();
    }

    /// How much audio the server really keeps queued. It may differ from what was asked for.
    pub fn queueFrames(self: *Output) ?u32 {
        const attr = self.api.pa_stream_get_buffer_attr(self.stream.?) orelse return null;
        const frames = attr.tlength / frame_bytes;
        return if (frames > 0) frames else null;
    }

    /// The device the stream is on now. It changes when the system moves the stream, so copy it
    /// before the next `wait`.
    pub fn device(self: *Output) ?[]const u8 {
        const name = self.api.pa_stream_get_device_name(self.stream.?) orelse return null;
        return std.mem.span(name);
    }

    /// How many times the server ran out of audio on this stream.
    pub fn underflowCount(self: *const Output) u64 {
        return self.underflows.load(.monotonic);
    }

    fn failure(self: *Output) why.Error {
        const context = self.context orelse return why.fail(.output, "no connection", .{});
        const text = self.api.pa_strerror(self.api.pa_context_errno(context)) orelse return why.fail(.output, "the sound server failed", .{});
        return why.fail(.output, "{s}", .{std.mem.span(text)});
    }

    /// Releases everything in reverse order, then itself.
    pub fn destroy(self: *Output) void {
        if (self.stream) |stream| {
            _ = self.api.pa_stream_disconnect(stream);
            self.api.pa_stream_unref(stream);
        }
        if (self.context) |context| {
            self.api.pa_context_disconnect(context);
            self.api.pa_context_unref(context);
        }
        if (self.main_loop) |loop| self.api.pa_mainloop_free(loop);
        std.heap.c_allocator.destroy(self);
    }
};
