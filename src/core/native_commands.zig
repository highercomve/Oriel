//! A native-renderer page's command (-Dnative_ui, docs/native-renderer.md),
//! answered the same way on every platform: the window commands, the
//! command policy, the renderer's own commands (`drop:path`), Oriel's
//! built-ins, then the app's sync commands. Each platform's bridge finds
//! the window, calls `dispatch`, and adds only its async path and its reply.

const std = @import("std");
const App = @import("App.zig");
const ipc = @import("ipc.zig");
const security = @import("security.zig");
const window_commands = @import("window_commands.zig");

const log = @import("log.zig").presenterScoped(.oriel);

/// The command's answer (JSON), or null when it is one of the app's async
/// commands: the bridge runs it on the worker pool. `engine` is the page's
/// `*native_ui.Engine` (its drop table answers `drop:path`).
pub fn dispatch(
    comptime api: App.Api,
    comptime config: App.Config,
    comptime local: security.Local,
    engine: anytype,
    arena: std.mem.Allocator,
    page_url: []const u8,
    label: []const u8,
    request: ipc.Request,
    args_json: []const u8,
    io: ?std.Io,
) ?anyerror![]const u8 {
    const cmd = request.cmd;
    if (window_commands.isWindowCommand(cmd))
        return window_commands.dispatch(config.security, local, arena, page_url, label, cmd, request.args);
    if (!security.commandAllowedForWindow(config.security, local, page_url, cmd, label)) {
        log.warn("native page: blocked command \"{f}\" (window: {s})", .{ std.zig.fmtString(cmd[0..@min(cmd.len, 64)]), label });
        return error.Forbidden;
    }
    // A dropped file's handle back to a path: only native pages hold drop
    // handles (a WebView's oriel.drop.path answers null without asking).
    if (std.mem.eql(u8, cmd, "drop:path")) return engine.dropPathCommand(arena, args_json);
    // A file the user picked for an <input type=file> (nui:pick_file's token).
    if (std.mem.eql(u8, cmd, "nui:picked_file")) return engine.pickedFileCommand(arena, args_json);
    if (ipc.isBuiltinCommand(cmd)) return ipc.dispatchBuiltin(config.security, arena, request);
    if (!ipc.isAsync(api.commands, cmd)) return ipc.dispatchRequest(api.commands, arena, request, io);
    return null;
}

const TestCommands = struct {
    var calls: usize = 0;
    pub fn ping(_: std.mem.Allocator) u32 {
        calls += 1;
        return 7;
    }
    pub fn other(_: std.mem.Allocator) u32 {
        calls += 1;
        return 8;
    }
    pub fn slow(_: std.mem.Allocator) u32 {
        return 9;
    }
    pub const async_commands = .{"slow"};
};

/// Stands in for `native_ui.Engine`: only the drop table's two commands.
const TestEngine = struct {
    pub fn dropPathCommand(_: *TestEngine, arena: std.mem.Allocator, _: []const u8) anyerror![]const u8 {
        return arena.dupe(u8, "\"/dropped\"");
    }
    pub fn pickedFileCommand(_: *TestEngine, arena: std.mem.Allocator, _: []const u8) anyerror![]const u8 {
        return arena.dupe(u8, "\"picked\"");
    }
};

fn testCall(comptime config: App.Config, cmd: []const u8) ?anyerror![]const u8 {
    var engine: TestEngine = .{};
    return dispatch(.{ .commands = TestCommands }, config, .{}, &engine, std.testing.allocator, security.app_origin ++ "/", "main", .{ .cmd = cmd }, "{}", null);
}

fn expectAnswer(comptime config: App.Config, cmd: []const u8, answer: []const u8) !void {
    const result = testCall(config, cmd) orelse return error.TestUnexpectedResult;
    const json = try result;
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(answer, json);
}

fn expectForbidden(comptime config: App.Config, cmd: []const u8) !void {
    const result = testCall(config, cmd) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.Forbidden, result);
}

test "native dispatch: no local_commands allows every command, as before" {
    TestCommands.calls = 0;
    const config: App.Config = .{ .app = .{ .id = "test" } };
    try expectAnswer(config, "ping", "7");
    try expectAnswer(config, "other", "8");
    try expectAnswer(config, "drop:path", "\"/dropped\"");
    try std.testing.expect(testCall(config, "slow") == null);
}

test "native dispatch: local_commands limits the page but not the runtime's commands" {
    // The blocked-command warning is expected here.
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
    TestCommands.calls = 0;
    const config: App.Config = .{ .app = .{ .id = "test" }, .security = .{ .local_commands = &.{ "ping", "slow" } } };
    try expectAnswer(config, "ping", "7");
    try std.testing.expect(testCall(config, "slow") == null); // listed async: left to the bridge's worker pool
    try expectForbidden(config, "other");
    try expectForbidden(config, "open_external");
    try expectForbidden(config, "permissions:request");
    try expectAnswer(config, "drop:path", "\"/dropped\"");
    try expectAnswer(config, "nui:picked_file", "\"picked\"");
    // An unlisted async command is refused before it reaches a worker.
    const only_ping: App.Config = .{ .app = .{ .id = "test" }, .security = .{ .local_commands = &.{"ping"} } };
    try expectForbidden(only_ping, "slow");
    // The window API answers by its own policy: allowed here, so it isn't Forbidden.
    try expectAnswer(only_ping, "oriel:window:all", "[]");
    try std.testing.expectEqual(@as(usize, 1), TestCommands.calls);
}
