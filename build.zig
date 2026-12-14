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

    // The MCP echo server the integration test spawns over stdio. It is
    // installed next to zigharness and its path reaches the test through
    // the ZIGHARNESS_MCP_ECHO env var (like zom's kill-writer pattern).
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
    const run_echo = b.addRunArtifact(echo_server);
    run_echo.step.dependOn(b.getInstallStep());
    run_echo.setEnvironmentVariable(
        "ZIGHARNESS_MCP_ECHO",
        b.fmt("{s}/zig-out/bin", .{b.root.root_dir.path orelse "."}),
    );
    test_step.dependOn(&run_echo.step);
}
