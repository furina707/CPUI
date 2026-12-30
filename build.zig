const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const release = b.option(bool, "release", "optimize for end users") orelse true;
    const optimize: std.builtin.OptimizeMode = if (release) .ReleaseFast else .Debug;

    // Pure-Zig CPUI UI library (Windows: user32/gdi32/dwmapi/kernel32)
    const mod = b.createModule(.{
        .root_source_file = b.path("src/cpui.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    for ([_][]const u8{ "user32", "gdi32", "dwmapi", "kernel32" }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }
    const cpui_lib = b.addLibrary(.{ .name = "cpui", .root_module = mod });
    b.installArtifact(cpui_lib);

    // Offline showcase generator: zig build demo
    const demo_mod = b.createModule(.{
        .root_source_file = b.path("src/demo.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "cpui", .module = mod }},
    });
    const demo_exe = b.addExecutable(.{ .name = "cpui-demo", .root_module = demo_mod });
    const demo_run = b.addRunArtifact(demo_exe);
    const demo_step = b.step("demo", "Render component showcase PNGs (widgets.png, graphics.png)");
    demo_step.dependOn(&demo_run.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    for ([_][]const u8{ "user32", "gdi32", "kernel32" }) |lib| {
        test_mod.linkSystemLibrary(lib, .{});
    }
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run CPUI unit tests");
    test_step.dependOn(&run_tests.step);
}
