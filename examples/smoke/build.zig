const std = @import("std");
const oriel = @import("oriel");

pub fn build(b: *std.Build) void {
    const target = oriel.resolveTarget(b, b.standardTargetOptions(.{}));
    const optimize = b.standardOptimizeOption(.{});
    // Every module and plugin is enabled by default; the smoke test checks them all.
    const dep = b.dependency("oriel", .{
        .target = target,
        .optimize = optimize,
        .checked_heap = b.option(bool, "checked_heap", "zigward, which finds memory misuse, as oriel.gpa (Oriel's default: on, except on Android)"),
        .deep_link = true,
    });

    // -Disolation=false: the same checks without the isolation pattern.
    const isolation = b.option(bool, "isolation", "Build with the isolation hook (default: true)") orelse true;

    _ = oriel.addApp(b, dep, .{
        .name = "oriel-smoke",
        .root_source_file = b.path("main.zig"),
        .icon = b.path("web/icon.png"),
        // A static page: no npm, no dev server, embedded as-is.
        .frontend = .{
            .dir = "web",
            .dist = ".",
            .build_command = null,
            .install_command = null,
            .dev = null,
            .types_path = null,
        },
        .package = .{
            .id = "dev.oriel.Smoke",
            .name = "Oriel Smoke",
            .summary = "Oriel framework smoke test",
            .description = "Smoke-test app checking modules and security inside a webview.",
            .categories = "Utility;Development;",
            .version = "0.1.0",
        },
        // The permission checks expect exactly these: the camera stays undeclared.
        .url_schemes = &.{"smoke-scheme"},
        .permissions = .{ .microphone = "The smoke test checks microphone access.", .notifications = "" },
        .isolation = if (isolation) .{ .hook = b.path("isolation/hook.js") } else null,
    });
}
