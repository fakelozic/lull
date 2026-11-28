//! `zig build` builds lull into zig-out/bin, `zig build test` runs every test.
//! Release: `-Doptimize=safe`. Links glibc: libopusfile and libpulse are loaded with dlopen.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const release = optimize != .debug;
    const strip = b.option(bool, "strip", "Leave out symbols (default: in release builds)") orelse release;

    const version = b.option([]const u8, "version", "The version lull reports") orelse "0.1.0";
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
    });
    module.addOptions("build_options", options);
    module.addAnonymousImport("noise.opus", .{ .root_source_file = b.path("tests/fixtures/noise.opus") });
    const exe = b.addExecutable(.{ .name = "lull", .root_module = module });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Run every test").dependOn(&b.addRunArtifact(tests).step);
}
