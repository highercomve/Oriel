//! <video> in the native renderer, checked: the page (web/app.js) plays
//! each URL it gets from `urls`, logs the media events, and calls `report`,
//! which writes the result and ends the app (status 0 when every video sent
//! loadedmetadata and timeupdate, else 1).
//!
//!   ORIEL_VIDEO_MP4=file:///…/media/clip.mp4    (default: ./media/clip.mp4)
//!   ORIEL_VIDEO_HLS=http://127.0.0.1:8000/hls/index.m3u8
//!   ORIEL_VIDEO_RESULT=result.json              (also written there)
//!   ORIEL_VIDEO_HOLD_MS=20000                   (keep playing first, for a screenshot)

const std = @import("std");
const oriel = @import("oriel");
const app = @import("oriel_app");

var mp4: []const u8 = "";
var hls: []const u8 = "";
var result_path: []const u8 = "";
var hold_ms: u32 = 0;
var passed = false;
var io: std.Io = undefined;

pub const Commands = struct {
    pub fn urls(_: std.mem.Allocator) !struct { mp4: []const u8, hls: []const u8, hold_ms: u32 } {
        return .{ .mp4 = mp4, .hls = hls, .hold_ms = hold_ms };
    }

    /// Write the result; then end the app unless `exit` is false (a
    /// screenshot's run keeps playing, then calls `quit`).
    pub fn report(_: std.mem.Allocator, args: struct { ok: bool, text: []const u8, exit: bool = true }) !void {
        std.log.info("video-native: {s} {s}", .{ if (args.ok) "PASS" else "FAIL", args.text });
        if (result_path.len > 0) {
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = result_path, .data = args.text }) catch |err|
                std.log.err("video-native: can't write {s}: {t}", .{ result_path, err });
        }
        passed = args.ok;
        if (args.exit) std.process.exit(if (args.ok) 0 else 1);
    }

    pub fn quit(_: std.mem.Allocator) !void {
        std.process.exit(if (passed) 0 else 1);
    }
};
pub const Events = struct {};

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    const env = init.environ_map;
    hls = env.get("ORIEL_VIDEO_HLS") orelse "";
    result_path = env.get("ORIEL_VIDEO_RESULT") orelse "";
    hold_ms = std.fmt.parseInt(u32, env.get("ORIEL_VIDEO_HOLD_MS") orelse "0", 10) catch 0;
    mp4 = env.get("ORIEL_VIDEO_MP4") orelse blk: {
        // ./media/clip.mp4 as a file: URL.
        const cwd = std.process.currentPathAlloc(io, init.arena.allocator()) catch break :blk "";
        var path = std.ArrayList(u8).empty;
        const a = init.arena.allocator();
        try path.appendSlice(a, if (cwd.len > 0 and cwd[0] == '/') "file://" else "file:///");
        for (cwd) |c| try path.append(a, if (c == '\\') '/' else c);
        try path.appendSlice(a, "/media/clip.mp4");
        break :blk path.items;
    };
    return oriel.main(init, .{ .commands = Commands, .events = Events }, .{
        .app = app.build,
        .window = .{ .title = "Oriel native video", .width = 720, .height = 480 },
    });
}
