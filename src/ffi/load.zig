//! Loads a system C library at run time and fills a struct of function pointers by field name,
//! so building needs no -devel packages and no sudo. The Rust Lull's `c_api!` macro, as comptime.

const std = @import("std");
const why = @import("../why.zig");
const sync = @import("../sync.zig");

/// Loads `soname` once into an `Api` (a struct of `*const fn` fields named like the C symbols).
/// Every thread sees the same result; a failure is remembered and repeated.
pub fn Library(comptime Api: type, comptime soname: [:0]const u8) type {
    return struct {
        var mutex: sync.Mutex = .{};
        var tried = false;
        var api: Api = undefined;
        var failure: why.Why = .{};

        pub fn get() why.Error!*const Api {
            mutex.lock();
            defer mutex.unlock();
            if (!tried) {
                tried = true;
                load() catch {
                    failure = why.last;
                };
            }
            if (failure.len > 0) {
                why.last = failure;
                return failure.err();
            }
            return &api;
        }

        fn load() why.Error!void {
            // Never unloaded: the pointers must stay good for the life of the process.
            const handle = std.c.dlopen(soname, .{ .NOW = true }) orelse {
                const text = if (std.c.dlerror()) |e| std.mem.span(e) else "not found";
                return why.fail(.library, "{s} ({s})", .{ soname, text });
            };
            const info = @typeInfo(Api).@"struct";
            inline for (info.field_names, info.field_types) |name, Field| {
                const symbol = @call(.never_tail, std.c.dlsym, .{ handle, name }) orelse
                    return why.fail(.library, "{s} ({s} is missing)", .{ soname, name });
                @field(api, name) = @ptrCast(@alignCast(symbol));
                _ = Field;
            }
        }
    };
}
