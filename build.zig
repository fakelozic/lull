//! `zig build` builds lull into zig-out/bin, `zig build test` runs every test.
//! Release: `-Doptimize=safe`. Links glibc: libopusfile and libpulse are loaded with dlopen.

const std = @import("std");

/// The Wayland protocols the window speaks, turned into Zig at build time (tools/scanner.zig).
const protocols = [_][]const u8{
    "protocols/wayland.xml",
    "protocols/xdg-shell.xml",
    "protocols/viewporter.xml",
    "protocols/xdg-decoration-unstable-v1.xml",
    "protocols/fractional-scale-v1.xml",
    "protocols/cursor-shape-v1.xml",
    "protocols/xdg-activation-v1.xml",
    // The timer's floating glass.
    "protocols/wlr-layer-shell-unstable-v1.xml",
    "protocols/ext-background-effect-v1.xml",
    "protocols/xdg-output-unstable-v1.xml",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const release = optimize != .debug;
    const strip = b.option(bool, "strip", "Leave out symbols (default: in release builds)") orelse release;

    const version = b.option([]const u8, "version", "The version lull reports") orelse "0.1.0";
    const fuzz_rounds = b.option(usize, "fuzz-rounds", "Rounds per fuzz test (default 300)") orelse 300;
    const tsan = b.option(bool, "sanitize-thread", "Build with ThreadSanitizer, to look for races") orelse false;
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    options.addOption(usize, "fuzz_rounds", fuzz_rounds);

    const scanner = b.addExecutable(.{
        .name = "scanner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/scanner.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const scan = b.addRunArtifact(scanner);
    const generated = scan.addOutputFileArg("protocol.zig");
    for (protocols) |xml| scan.addFileArg(b.path(xml));
    const protocol = b.createModule(.{ .root_source_file = generated });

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
    module.addImport("protocol", protocol);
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
