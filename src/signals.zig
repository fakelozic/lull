//! Stop signals as a readable descriptor (signalfd), so they wake main's `poll` like a key press.
//! The Rust Lull sets an atomic from a handler (signal-hook); signalfd needs no handler at all.
//! Blocked first thing in main, before any thread starts, so every thread inherits the block and
//! no thread can be killed by a signal meant for main.

const std = @import("std");
const sys = @import("sys.zig");
const linux = std.os.linux;

const watched = [_]linux.SIG{ .TERM, .INT, .HUP };

fn set() linux.sigset_t {
    var s = linux.sigemptyset();
    for (watched) |sig| linux.sigaddset(&s, sig);
    return s;
}

/// Blocks the signals and returns a descriptor that becomes readable when one arrives.
pub fn block() sys.Error!sys.fd_t {
    const s = set();
    _ = try sys.check(linux.sigprocmask(linux.SIG.BLOCK, &s, null));
    return @intCast(try sys.check(linux.signalfd(-1, &s, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC)));
}

/// The signal that came, if one did. Takes it, so it isn't seen twice.
pub fn take(fd: sys.fd_t) ?u32 {
    var info: linux.signalfd_siginfo = undefined;
    const got = sys.read(fd, std.mem.asBytes(&info)) catch return null;
    if (got != @sizeOf(linux.signalfd_siginfo)) return null;
    return info.signo;
}

/// In a forked child: the signals behave normally again, SIGPIPE included.
pub fn unblockForChild() void {
    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &default, null);
    const s = set();
    _ = linux.sigprocmask(linux.SIG.UNBLOCK, &s, null);
}

/// A peer that hangs up mid-write must not kill the process: the write fails with EPIPE instead.
/// Rust's runtime does the same before `main`.
pub fn ignorePipe() void {
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &ignore, null);
}
