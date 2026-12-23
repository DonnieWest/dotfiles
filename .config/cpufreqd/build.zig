// CPU power preferences and turbo daemon. Install with ./install.sh
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = b.standardOptimizeOption(.{}),
        .link_libc = true,
    });
    b.installArtifact(b.addExecutable(.{ .name = "cpufreqd", .root_module = mod }));

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/policy.zig"),
        .target = target,
    });
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = test_mod }));
    b.step("test", "Run tests").dependOn(&tests.step);
}
