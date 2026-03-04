const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // --- Static library (Zig core) ---
    const lib = b.addLibrary(.{
        .name = "inert",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    // macOS system frameworks
    lib.root_module.linkFramework("CoreFoundation", .{});
    lib.root_module.linkFramework("CoreText", .{});
    lib.root_module.linkFramework("CoreGraphics", .{});
    lib.root_module.linkFramework("Metal", .{});
    lib.root_module.linkFramework("QuartzCore", .{});

    // C API header path
    lib.root_module.addIncludePath(b.path("include"));

    b.installArtifact(lib);

    // --- Tests ---
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
