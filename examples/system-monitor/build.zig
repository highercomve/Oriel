const std = @import("std");
const oriel = @import("oriel");

/// Live telemetry with WebView, JavaScript/native, or compiled .oriel views.
pub fn build(b: *std.Build) void {
    const version: []const u8 = @import("build.zig.zon").version;
    const target = oriel.resolveTarget(b, b.standardTargetOptions(.{}));
    const optimize = b.standardOptimizeOption(.{});
    const Renderer = enum { webview, native, oriel };
    const tui = b.option(bool, "tui", "Run the compiled .oriel view in a terminal") orelse false;
    const selected = b.option(Renderer, "renderer", "Renderer: oriel (.oriel views, the default), native, or webview") orelse .oriel;
    const renderer: Renderer = if (tui) .oriel else selected;
    const heap_leak_check = b.option(bool, "heap_leak_check", "Check the Zigward heap after sampler tests and clean app shutdown") orelse false;
    const dep = b.dependency("oriel", .{
        .heap_leak_check = heap_leak_check,
        .target = target,
        .tui = tui,
        .optimize = optimize,
        .checked_heap = b.option(bool, "checked_heap", "zigward, which finds memory misuse, as oriel.gpa (Oriel's default: on, except on Android)"),
        .native_ui = renderer != .webview,
        .zig_ui = renderer == .oriel,
        .native_ui_prof = b.option(bool, "native_ui_prof", "Log the native renderer's stage timings") orelse false,
        .clipboard = !tui,
    });
    const model_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/monitor_model.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const test_step = b.step("test", "Test histories, process filtering/sorting and optional heap checks");
    test_step.dependOn(&b.addRunArtifact(model_tests).step);
    if (heap_leak_check) {
        const heap_tests = b.addTest(.{
            .name = "sampler-heap-test",
            .filters = &.{"sampler releases the Oriel heap"},
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/heap_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "oriel_heap", .module = dep.module("oriel_heap") }},
            }),
            .use_llvm = true,
            .use_lld = target.result.ofmt != .macho,
        });
        test_step.dependOn(&b.addRunArtifact(heap_tests).step);
    }
    // The .oriel views, embedded by name (@embedFile("monitor.oriel")):
    // views/ is outside src/, the app module's root.
    const view_names = [_][]const u8{ "monitor", "process", "application", "disk", "gpu", "gpu_process", "settings", "actions", "confirm" };
    var imports: [view_names.len + 1]std.Build.Module.Import = undefined;
    for (view_names, imports[0..view_names.len]) |name, *view| view.* = .{
        .name = b.fmt("{s}.oriel", .{name}),
        .module = b.createModule(.{ .root_source_file = b.path(b.fmt("views/{s}.oriel", .{name})) }),
    };
    // The version (build.zig.zon's: it ships with each Oriel release, so it
    // follows Oriel's) and the renderer, for "Check for updates": a copy
    // updates from its own renderer's entry in system-monitor-latest.json.
    const build_info = b.addOptions();
    build_info.addOption([]const u8, "version", version);
    build_info.addOption([]const u8, "renderer", if (tui) "tui" else @tagName(renderer));
    imports[view_names.len] = .{ .name = "monitor_build", .module = build_info.createModule() };
    const app = oriel.addApp(b, dep, .{
        .name = "oriel-system-monitor",
        .root_source_file = b.path("src/main.zig"),
        .imports = &imports,
        .frontend = .{
            .dir = if (renderer == .oriel) "views" else "web",
            .dist = ".",
            .build_command = null,
            .install_command = null,
            .dev = null,
            .types_path = null,
        },
        .package = .{
            .id = "dev.oriel.SystemMonitor",
            .name = "Oriel System Monitor",
            .summary = "Live CPU, memory, graphics and process monitor with Oriel and native_ui",
            .description = "A fast, lightweight desktop system monitor featuring direct kernel telemetry and native rendering.",
            .categories = "System;Monitor;",
            .version = version,
        },
        // Oriel's release key (variable ORIEL_UPDATE_PUBLIC_KEY): the
        // system monitor's update manifests are signed with ORIEL_UPDATE_KEY.
        .update_public_key = "BLCr3rtmVSQhkO1YFKomcAEhlvWs8P3OeFQvc7teY4o=",
    });
    // The .oriel view driver, compiled for the desktop or, with -Dtui, for a
    // terminal: the tests use the selected app's own module.
    if (renderer == .oriel) {
        const view_tests = b.addTest(.{ .name = "view", .root_module = app.exe.root_module, .use_llvm = true });
        const view_step = b.step("test-view", "Test the compiled .oriel view driver");
        view_step.dependOn(&b.addRunArtifact(view_tests).step);
        test_step.dependOn(view_step);
    }
}
