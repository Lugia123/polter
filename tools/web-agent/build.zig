const std = @import("std");

/// Standalone build for the fixed version/status probe host. This directory is
/// deliberately not wired into the repository's top-level build: the component
/// is a self-contained Chrome Native Messaging host and nothing else in the
/// tree may depend on it.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "chrome-gemini-web-native-host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("../../plugins/web-agent/native-host/src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    // `-Dtest-filter` mirrors the repository's test option so the same
    // baseline habit (a filter that matches nothing) is available here.
    const test_filters = b.option(
        [][]const u8,
        "test-filter",
        "Filter unit tests by name",
    ) orelse &.{};

    const tests = b.addTest(.{
        // Kept short so the repository's zig-test-watchdog can match it:
        // tools/zig-test-watchdog --watch native-host-test -- zig build test
        .name = "native-host-test",
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("host.test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    tests.root_module.addImport("host", b.createModule(.{
        .root_source_file = b.path("../../plugins/web-agent/native-host/src/main.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the host unit tests");
    test_step.dependOn(&run_tests.step);
}
