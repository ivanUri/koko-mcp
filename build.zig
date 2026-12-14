const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("mcp", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{ .name = "koko-mcp", .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize }) });
    exe.root_module.addImport("mcp", module);
    b.installArtifact(exe);
    const bench = b.addExecutable(.{ .name = "koko-mcp-bench", .root_module = b.createModule(.{ .root_source_file = b.path("src/bench.zig"), .target = target, .optimize = optimize }) });
    bench.root_module.addImport("mcp", module);
    const run_bench = b.addRunArtifact(bench);
    b.step("bench", "Measure in-process ping dispatch").dependOn(&run_bench.step);
    const tests = b.addTest(.{ .root_module = module });
    const run_tests = b.addRunArtifact(tests);
    const step = b.step("test", "Run JSON-RPC and MCP protocol tests");
    step.dependOn(&run_tests.step);
}
