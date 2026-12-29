const std = @import("std");
const oriel = @import("oriel");

/// Test fixture that opens the terminal without a configured Zig UI driver,
/// so window creation fails after the presenter enters the alternate screen.
pub fn build(b: *std.Build) void {
    const target = oriel.resolveTarget(b, b.standardTargetOptions(.{}));
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("oriel", .{
        .target = target,
        .tui = true,
        .optimize = optimize,
        .native_ui = true,
        .zig_ui = true,
    });
    _ = oriel.addApp(b, dep, .{
        .name = "oriel-tui-setup-failure-fixture",
        .root_source_file = b.path("main.zig"),
        .frontend = .{
            .dir = "views",
            .dist = ".",
            .build_command = null,
            .install_command = null,
            .dev = null,
            .types_path = null,
        },
        .package = .{
            .id = "dev.oriel.TuiSetupFailureFixture",
            .name = "TUI Setup Failure Fixture",
            .summary = "Test-only fixture for fatal TUI setup failure diagnostics",
            .version = "0.1.0",
        },
    });
}
