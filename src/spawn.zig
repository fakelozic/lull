//! Starting other programs with fork and exec, and collecting them afterwards: what Rust's
//! `std::process::Command` did for the Rust lull, written out. Taken from the Zig tomat.
//! After fork the child makes only system calls, so the audio thread's locks can't trip it.

const std = @import("std");
const sys = @import("sys.zig");
const signals = @import("signals.zig");
const linux = std.os.linux;

pub const pid_t = linux.pid_t;

pub const Options = struct {
    /// Given to the child as its stdin; null means /dev/null. stdout is always /dev/null.
    stdin: ?sys.fd_t = null,
    /// Given to the child as its stderr; null means /dev/null.
    stderr: ?sys.fd_t = null,
    /// Environment variables taken away.
    remove: []const []const u8 = &.{},
    /// One variable set, after the removals.
    set: ?struct { name: []const u8, value: []const u8 } = null,
    /// Its own process group, so a Ctrl-C meant for us doesn't reach it.
    own_group: bool = false,
    /// Its own session (setsid).
    own_session: bool = false,
};

pub const Error = sys.Error || error{ TooBig, NotStarted };

/// Starts `path` with `argv` (argv[0] included). Fails if the program could not be executed.
pub fn spawn(path: [*:0]const u8, argv: []const [*:0]const u8, options: Options) Error!pid_t {
    // Everything the child needs is built before fork: after it, only system calls.
    var args: [16:null]?[*:0]const u8 = @splat(null);
    if (argv.len > args.len) return error.TooBig;
    for (argv, 0..) |arg, i| args[i] = arg;

    var env: [512:null]?[*:0]const u8 = @splat(null);
    var count: usize = 0;
    var extra: [4096]u8 = undefined;
    for (sys.environ) |maybe| {
        const entry = maybe orelse continue;
        const text = std.mem.span(entry);
        const name = text[0 .. std.mem.findScalar(u8, text, '=') orelse text.len];
        // A Wayland socket handed to us is ours alone (see wayland/wire.zig).
        var drop = std.mem.eql(u8, name, "WAYLAND_SOCKET");
        for (options.remove) |gone| if (std.mem.eql(u8, name, gone)) {
            drop = true;
        };
        if (options.set) |s| if (std.mem.eql(u8, name, s.name)) {
            drop = true;
        };
        if (drop) continue;
        if (count == env.len) return error.TooBig;
        env[count] = entry;
        count += 1;
    }
    if (options.set) |s| {
        if (count == env.len or s.name.len + s.value.len + 2 > extra.len) return error.TooBig;
        const text = std.fmt.bufPrintSentinel(&extra, "{s}={s}", .{ s.name, s.value }, 0) catch return error.TooBig;
        env[count] = text.ptr;
    }

    const devnull = try sys.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    defer sys.close(devnull);
    // A pipe that closes on exec: if exec fails, the child writes its errno into it.
    var report: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&report, .{ .CLOEXEC = true }));
    defer sys.close(report[0]);

    const forked = sys.check(linux.fork()) catch |err| {
        sys.close(report[1]);
        return err;
    };
    if (forked == 0) {
        const in = options.stdin orelse devnull;
        // Group or session first, so a Ctrl-C can't reach it in between, then the signals.
        if (options.own_session) _ = linux.setsid() else if (options.own_group) {
            const rc = linux.setpgid(0, 0);
            if (linux.errno(rc) != .SUCCESS) childFailed(report[1], rc);
        }
        signals.unblockForChild();
        for ([_][2]sys.fd_t{ .{ in, 0 }, .{ devnull, 1 }, .{ options.stderr orelse devnull, 2 } }) |pair| {
            // dup2 onto itself keeps close-on-exec, which would leave the child without it.
            const rc = if (pair[0] == pair[1]) linux.fcntl(pair[1], linux.F.SETFD, 0) else linux.dup2(pair[0], pair[1]);
            if (linux.errno(rc) != .SUCCESS) childFailed(report[1], rc);
        }
        childFailed(report[1], linux.execve(path, &args, &env));
    }
    sys.close(report[1]);
    const pid: pid_t = @intCast(forked);
    // Waits for the exec itself, as posix_spawn does: the child makes only system calls before it,
    // so this lasts as long as execve of a program that is already running here.
    var errno: u32 = 0;
    const got = while (true) break sys.read(report[0], std.mem.asBytes(&errno)) catch |err| switch (err) {
        error.Interrupted => continue,
        else => 0,
    };
    if (got != 0) {
        var status: i32 = 0;
        _ = linux.waitpid(pid, &status, 0);
        sys.last = @fromBackingInt(@intCast(errno));
        return error.NotStarted;
    }
    return pid;
}

/// In the child: tells the parent why it couldn't start, and leaves.
fn childFailed(report: sys.fd_t, rc: usize) noreturn {
    const errno: u32 = @backingInt(linux.errno(rc));
    _ = linux.write(report, std.mem.asBytes(&errno), 4);
    linux.exit_group(127);
}

pub const Exit = union(enum) {
    code: u8,
    signal: u32,

    pub fn success(self: Exit) bool {
        return self == .code and self.code == 0;
    }

    /// As Rust prints an `ExitStatus`: `exit status: 1` or `signal: 11 (SIGSEGV)`.
    pub fn format(self: Exit, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .code => |c| try w.print("exit status: {d}", .{c}),
            .signal => |s| {
                const name = std.enums.tagName(linux.SIG, @fromBackingInt(@intCast(s))) orelse "?";
                try w.print("signal: {d} (SIG{s})", .{ s, name });
            },
        }
    }
};

/// Whether `pid` has exited, without waiting. null while it runs; error.Failed if it isn't ours.
pub fn tryWait(pid: pid_t) sys.Error!?Exit {
    var status: i32 = 0;
    const rc = try sys.check(linux.waitpid(pid, &status, linux.W.NOHANG));
    if (rc == 0) return null;
    return exitOf(@bitCast(status));
}

/// Waits for `pid` to exit.
pub fn wait(pid: pid_t) sys.Error!Exit {
    var status: i32 = 0;
    while (true) {
        _ = sys.check(linux.waitpid(pid, &status, 0)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        return exitOf(@bitCast(status));
    }
}

fn exitOf(status: u32) Exit {
    if (linux.W.IFEXITED(status)) return .{ .code = linux.W.EXITSTATUS(status) };
    return .{ .signal = @backingInt(linux.W.TERMSIG(status)) };
}

pub fn kill(pid: pid_t) void {
    _ = linux.kill(pid, .KILL);
}

/// Whether `path` is a file someone may run.
pub fn runnable(path: [*:0]const u8) bool {
    const s = sys.stat(path, true) catch return false;
    return s.kind == .file and s.mode & 0o111 != 0;
}

/// Finds `name` in `$PATH`, like a shell would.
pub fn onPath(name: []const u8) ?sys.Path {
    const path = sys.getenv("PATH") orelse return null;
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = sys.Path.join(&.{ dir, name }) catch continue;
        if (runnable(candidate.z())) return candidate;
    }
    return null;
}

test "it runs a program and sees how it ended" {
    const ok = try spawn("/usr/bin/true", &.{"true"}, .{});
    try std.testing.expect((try wait(ok)).success());
    const bad = try spawn("/usr/bin/false", &.{"false"}, .{});
    try std.testing.expectEqual(Exit{ .code = 1 }, try wait(bad));
    try std.testing.expectError(error.NotStarted, spawn("/nonexistent/program", &.{"x"}, .{}));
}
