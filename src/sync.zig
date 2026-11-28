//! What the threads share: a lock and a fixed-size queue that can wake a `poll`.
//! Zig 0.17 moved its mutex into `std.Io`, which wants an Io instance threaded through every call,
//! so this is a small futex lock instead (Drepper's three-state mutex, "Futexes Are Tricky").

const std = @import("std");
const sys = @import("sys.zig");
const linux = std.os.linux;

pub const Mutex = struct {
    /// 0 free, 1 taken, 2 taken and someone waits.
    state: u32 = 0,

    pub fn lock(m: *Mutex) void {
        if (@cmpxchgStrong(u32, &m.state, 0, 1, .acquire, .monotonic) == null) return;
        while (@atomicRmw(u32, &m.state, .Xchg, 2, .acquire) != 0) {
            _ = linux.futex_4arg(&m.state, .{ .cmd = .WAIT, .private = true }, 2, null);
        }
    }

    pub fn unlock(m: *Mutex) void {
        if (@atomicRmw(u32, &m.state, .Sub, 1, .release) != 1) {
            @atomicStore(u32, &m.state, 0, .release);
            _ = linux.futex_3arg(&m.state, .{ .cmd = .WAKE, .private = true }, 1);
        }
    }
};

/// A first-in first-out queue of at most `capacity` items, never allocating.
/// With a wake descriptor, every push wakes whoever polls it.
pub fn Queue(comptime T: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        mutex: Mutex = .{},
        items: [capacity]T = undefined,
        head: usize = 0,
        len: usize = 0,
        wake_fd: sys.fd_t = -1,

        /// Adds `item` unless more than `limit` are waiting. False if it didn't fit.
        pub fn pushBelow(self: *Self, item: T, limit: usize) bool {
            self.mutex.lock();
            const fits = self.len < @min(limit, capacity);
            if (fits) {
                self.items[(self.head + self.len) % capacity] = item;
                self.len += 1;
            }
            self.mutex.unlock();
            if (fits and self.wake_fd >= 0) sys.wake(self.wake_fd);
            return fits;
        }

        pub fn push(self: *Self, item: T) bool {
            return self.pushBelow(item, capacity);
        }

        pub fn pop(self: *Self) ?T {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.len == 0) return null;
            const item = self.items[self.head];
            self.head = (self.head + 1) % capacity;
            self.len -= 1;
            return item;
        }

        pub fn count(self: *Self) usize {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.len;
        }
    };
}

test "the queue keeps order, refuses past its limit and survives two threads" {
    var q: Queue(u32, 8) = .{};
    for (0..8) |i| try std.testing.expect(q.push(@intCast(i)));
    try std.testing.expect(!q.push(99));
    try std.testing.expectEqual(@as(?u32, 0), q.pop());
    try std.testing.expect(!q.pushBelow(5, 4));

    var big: Queue(u64, 64) = .{};
    const Pusher = struct {
        fn run(queue: *Queue(u64, 64)) void {
            var i: u64 = 0;
            while (i < 20_000) {
                if (queue.push(i)) i += 1;
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Pusher.run, .{&big});
    var expected: u64 = 0;
    while (expected < 20_000) {
        if (big.pop()) |got| {
            try std.testing.expectEqual(expected, got);
            expected += 1;
        }
    }
    thread.join();
}
