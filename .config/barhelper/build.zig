// Status bar helper for i3status-rs, and the lock screen glitch.
// Install: zig build --release=safe -p ~/.local
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const Root = struct {
        fn module(builder: *std.Build, path: []const u8, t: std.Build.ResolvedTarget, o: std.lang.OptimizeMode) *std.Build.Module {
            const mod = builder.createModule(.{ .root_source_file = builder.path(path), .target = t, .optimize = o, .link_libc = true });
            return mod;
        }
    };

    const helper = Root.module(b, "src/main.zig", target, optimize);
    helper.linkSystemLibrary("libsystemd", .{});
    b.installArtifact(b.addExecutable(.{ .name = "barhelper", .root_module = helper }));

    b.installArtifact(lockglitch(b, Root.module(b, "src/glitch.zig", target, .fast), target));

    // Tests have their own root: the test runner brings its own `main`.
    const test_root = Root.module(b, "src/tests.zig", target, optimize);
    test_root.linkSystemLibrary("libsystemd", .{});
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = test_root }));
    b.step("test", "Run tests").dependOn(&tests.step);
}

/// Adds the Wayland client and the screen capture protocol bindings.
fn lockglitch(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const headers = b.addTranslateC(.{ .root_source_file = b.path("src/wl.h"), .target = target, .optimize = .fast });
    const protocols = [_][]const u8{
        "ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1",
        "ext-image-capture-source/ext-image-capture-source-v1",
        "ext-image-copy-capture/ext-image-copy-capture-v1",
    };
    for (protocols) |protocol| {
        const xml = b.fmt("/usr/share/wayland-protocols/staging/{s}.xml", .{protocol});
        const name = std.fs.path.basename(protocol);

        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header", xml });
        headers.addIncludePath(header.addOutputFileArg(b.fmt("{s}.h", .{name})).dirname());

        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code", xml });
        mod.addCSourceFile(.{ .file = code.addOutputFileArg(b.fmt("{s}.c", .{name})) });
    }
    mod.addImport("wl", headers.createModule());
    mod.linkSystemLibrary("wayland-client", .{});
    return b.addExecutable(.{ .name = "lockglitch", .root_module = mod });
}
