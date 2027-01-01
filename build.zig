const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const release = b.option(bool, "release", "optimize for end users") orelse true;
    const optimize: std.builtin.OptimizeMode = if (release) .ReleaseFast else .Debug;
    // Opt-in frame instrumentation (`-Dprofile=true`). Off by default so release
    // builds contain no timers, counters or log writer.
    const profile = b.option(bool, "profile", "compile in frame profiling / perf.log") orelse false;
    const build_options = b.addOptions();
    build_options.addOption(bool, "profile", profile);

    // Pure-Zig CPUI UI library (Windows: user32/gdi32/dwmapi/kernel32)
    // Exported as a package module so downstream projects can use
    // `b.dependency("cpui", ...).module("cpui")`.
    const mod = b.addModule("cpui", .{
        .root_source_file = b.path("src/cpui.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    mod.addOptions("build_options", build_options);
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
    demo_mod.addOptions("build_options", build_options);
    const demo_exe = b.addExecutable(.{ .name = "cpui-demo", .root_module = demo_mod });
    const demo_run = b.addRunArtifact(demo_exe);
    const demo_step = b.step("demo", "Render showcase previews (widgets.png animated APNG, graphics.png)");
    demo_step.dependOn(&demo_run.step);

    // Interactive showcase window: zig build app [-Dprofile=true]
    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/app.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
        .imports = &.{.{ .name = "cpui", .module = mod }},
    });
    app_mod.addOptions("build_options", build_options);
    for ([_][]const u8{ "user32", "gdi32", "dwmapi", "kernel32" }) |lib| {
        app_mod.linkSystemLibrary(lib, .{});
    }
    const app_exe = b.addExecutable(.{
        .name = "cpui-app",
        .root_module = app_mod,
    });
    // GUI subsystem: no console window behind the UI (win32 host refuses CUI).
    app_exe.subsystem = .windows;
    b.installArtifact(app_exe);
    const app_cmd = b.addRunArtifact(app_exe);
    app_cmd.setCwd(b.path("."));
    const app_step = b.step("app", "Launch the interactive CPUI showcase window");
    app_step.dependOn(&app_cmd.step);
    const app_only = b.step("app-build", "Build the showcase window without launching it");
    app_only.dependOn(&b.addInstallArtifact(app_exe, .{}).step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    test_mod.addOptions("build_options", build_options);
    for ([_][]const u8{ "user32", "gdi32", "kernel32" }) |lib| {
        test_mod.linkSystemLibrary(lib, .{});
    }
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run CPUI unit tests");
    test_step.dependOn(&run_tests.step);
}
