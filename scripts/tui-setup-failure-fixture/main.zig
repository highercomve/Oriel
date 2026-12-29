const std = @import("std");
const oriel = @import("oriel");
const app = @import("oriel_app");

pub fn main(init: std.process.Init) !u8 {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.skip();
    if (args.next()) |gate| {
        worker_gate = gate;
        worker_io = init.io;
        reply_path = args.next();
        oriel.ui.configure(.{ .boot = boot, .timer = timer, .resolved = resolved });
    }
    return oriel.main(init, .{ .commands = struct {} }, .{
        .app = app.build,
        .security = .{ .local_commands = &.{} },
        .command_workers = 1,
        .window = .{ .title = "TUI Setup Failure Fixture", .width = 640, .height = 480 },
    });
}

var worker_gate: []const u8 = undefined;
var worker_io: std.Io = undefined;
var reply_path: ?[]const u8 = null;
const request_id = 1;
const gate_timer = 2;

fn boot(e: *oriel.ui.Engine) !void {
    const View = oriel.ui.View(@embedFile("views/app.oriel"));
    try View.prepare(&e.tree, 10000);
    _ = try View.mount(&e.tree, 100, 10000, &.{});
    if (reply_path != null) {
        e.backend.add_timer(e.backend.ctx, e, gate_timer, 10);
    } else {
        try oriel.App.spawn(failWorker, .{});
    }
}

fn timer(e: *oriel.ui.Engine, id: u32) !void {
    if (id != gate_timer) return;
    std.Io.Dir.accessAbsolute(worker_io, worker_gate, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            e.backend.add_timer(e.backend.ctx, e, gate_timer, 10);
            return;
        },
        else => return err,
    };
    try oriel.ui.invoke(e, request_id, "fixture:denied", .{});
}

fn resolved(_: *oriel.ui.Engine, id: u32, ok: bool, value: []const u8) !void {
    if (id != request_id) return;
    if (ok or !std.mem.eql(u8, value, "Forbidden")) return error.UnexpectedCommandReply;
    const path = reply_path orelse return error.MissingReplyPath;
    // Creating the marker tells the PTY test that dispatch returned while
    // stdout and stderr were still full.
    const file = try std.Io.Dir.createFileAbsolute(worker_io, path, .{ .exclusive = true });
    file.close(worker_io);
}

fn failWorker() !void {
    for (0..300) |_| {
        if (std.Io.Dir.accessAbsolute(worker_io, worker_gate, .{})) |_| {
            return error.ExpectedWorkerFailure;
        } else |err| switch (err) {
            error.FileNotFound => try std.Io.sleep(worker_io, .fromMilliseconds(10), .awake),
            else => return err,
        }
    }
    return error.WorkerGateTimedOut;
}
