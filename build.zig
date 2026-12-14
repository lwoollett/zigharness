const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zom_dep = b.dependency("zom", .{
        .target = target,
        .optimize = optimize,
    });
    const zom_mod = zom_dep.module("zom");

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        // Release binaries are stripped: ~25 MB with debug_info -> ~18
        // MB, and the harness has no crash-analysis workflow needing
        // symbols. (.small auto-strips.)
        .strip = optimize == .fast,
        .imports = &.{.{ .name = "zom", .module = zom_mod }},
    });
    const exe = b.addExecutable(.{
        .name = "zigharness",
        .root_module = exe_mod,
    });
    // Release artifacts are stripped: 25 MB with debug_info -> ~18 MB,
    // and the harness has no crash-analysis workflow that needs symbols.
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the harness");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zom", .module = zom_mod }},
    });
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // The MCP echo server the integration test spawns over stdio, and
    // the harness binary the pty tests drive. Both are installed next to
    // each other and their directory reaches the tests through the
    // ZIGHARNESS_MCP_ECHO env var. The test step depends on the install
    // step, so `zig build test` on a clean checkout builds them: the
    // tests FAIL when the binaries are missing, never silently skip.
    const echo_mod = b.createModule(.{
        .root_source_file = b.path("src/mcp_echo_server.zig"),
        .target = target,
        .optimize = optimize,
    });
    const echo_server = b.addExecutable(.{
        .name = "mcp-echo-server",
        .root_module = echo_mod,
    });
    b.installArtifact(echo_server);
    run_tests.step.dependOn(b.getInstallStep());
    const bin_dir = b.fmt("{s}/zig-out/bin", .{b.root.root_dir.path orelse "."});
    run_tests.setEnvironmentVariable("ZIGHARNESS_MCP_ECHO", bin_dir);

    // `zig build test` runs the test binary in the build runner's
    // listen mode and reports results in its summary. `zig build
    // test-direct` runs the same binary as a plain child with inherited
    // stdio: the runner prints its own "All N tests passed." and the
    // process exit code is the gate, so a crash in the runner itself
    // cannot be hidden behind a success summary (cycle 26).
    const direct = b.addRunFile(unit_tests.getEmittedBin());
    // The pty tests run zig-out/bin/zigharness, not this binary: without
    // this edge they tested whatever `zig build` last installed.
    direct.step.dependOn(b.getInstallStep());
    direct.setEnvironmentVariable("ZIGHARNESS_MCP_ECHO", bin_dir);
    direct.expectExitCode(0);
    b.step("test-direct", "Run the test binary directly (own summary, honest exit code)").dependOn(&direct.step);
}
