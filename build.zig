//! `zig build` builds lull into zig-out/bin, `zig build test` runs every test.
//! Release: `-Doptimize=safe`. Links glibc: libopusfile and libpulse are loaded with dlopen.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const release = optimize != .debug;
    const strip = b.option(bool, "strip", "Leave out symbols (default: in release builds)") orelse release;

    const version = b.option([]const u8, "version", "The version lull reports") orelse @import("zui").packageVersion(b, @embedFile("build.zig.zon"));
    const fuzz_rounds = b.option(usize, "fuzz-rounds", "Rounds per fuzz test (default 300)") orelse 300;
    const tsan = b.option(bool, "sanitize-thread", "Build with ThreadSanitizer, to look for races") orelse false;
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    options.addOption(usize, "fuzz_rounds", fuzz_rounds);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .sanitize_thread = tsan,
        // Canaries on stack buffers, the way C programs are built with -fstack-protector-strong.
        .stack_protector = if (release) true else null,
    });
    module.addOptions("build_options", options);
    const zui_dep = b.dependency("zui", .{ .target = target, .optimize = optimize, .@"fuzz-rounds" = fuzz_rounds });
    module.addImport("zui", zui_dep.module("zui"));
    module.addAnonymousImport("barlow.ttf", .{ .root_source_file = b.path("assets/BarlowCondensed-Medium.ttf") });
    module.addAnonymousImport("plex-mono.ttf", .{ .root_source_file = b.path("assets/IBMPlexMono-Regular.ttf") });
    module.addAnonymousImport("digits.ttf", .{ .root_source_file = b.path("assets/digits.ttf") });
    module.addAnonymousImport("prototype-ring.rgb", .{ .root_source_file = b.path("tests/fixtures/prototype-ring.rgb") });
    module.addAnonymousImport("noise.opus", .{ .root_source_file = b.path("tests/fixtures/noise.opus") });
    const exe = b.addExecutable(.{ .name = "lull", .root_module = module });
    // Loaded at a random address (ASLR), with full RELRO and BIND_NOW (on by default).
    exe.pie = true;
    b.installArtifact(exe);

    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};
    const tests = b.addTest(.{ .root_module = module, .filters = filters });
    b.step("test", "Run every test").dependOn(&b.addRunArtifact(tests).step);
}
