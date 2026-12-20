const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "fzhist",
        .root_module = mod,
    });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // The hint plugin is a Linux shared object for 64-bit targets and its source refuses any other host or pointer size at compile time, so only a 64-bit Linux target builds and tests it.
    if (target.result.os.tag == .linux and target.result.ptrBitWidth() == 64) {
        const plugin_mod = b.createModule(.{
            .root_source_file = b.path("src/plugin.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true, // The plugin is a C ABI loadable builtin for bash.
        });

        const plugin = b.addLibrary(.{
            .name = "fzhist_hint",
            .linkage = .dynamic,
            .root_module = plugin_mod,
        });
        b.installArtifact(plugin);

        const plugin_tests = b.addTest(.{ .root_module = plugin_mod });
        const run_plugin_tests = b.addRunArtifact(plugin_tests);
        test_step.dependOn(&run_plugin_tests.step);
    }
}
