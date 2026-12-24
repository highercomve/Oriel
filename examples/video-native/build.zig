const std = @import("std");
const oriel = @import("oriel");

/// <video> in the native renderer: plays an MP4 and an HLS stream, logs the
/// media events and reports whether they came (CI's check on Linux,
/// Windows and macOS: .github/workflows/native-video.yml).
pub fn build(b: *std.Build) void {
    const target = oriel.resolveTarget(b, b.standardTargetOptions(.{}));
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("oriel", .{
        .target = target,
        .optimize = optimize,
        .checked_heap = b.option(bool, "checked_heap", "zigward, which finds memory misuse, as oriel.gpa (Oriel's default: on, except on Android)"),
        .native_ui = true,
    });
    _ = oriel.addApp(b, dep, .{
        .name = "oriel-video-native",
        .root_source_file = b.path("main.zig"),
        .frontend = .{
            .dir = "web",
            .dist = ".",
            .build_command = null,
            .install_command = null,
            .dev = null,
            .types_path = null,
        },
        .package = .{
            .id = "dev.oriel.VideoNative",
            .name = "Oriel Native Video",
            .summary = "<video> in the native renderer",
            .version = "0.1.0",
        },
    });
}
