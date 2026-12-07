//! A video player for the GTK backend's <video> (gtk.zig, media.zig):
//! GStreamer's playbin with an appsink, loaded at run time
//! (libgstreamer-1.0.so.0, looked up with dlopen: an app that never plays a
//! video doesn't need GStreamer installed, and the build needs no headers).
//!
//! Not GtkMediaFile: from GTK 4.14 or so it reads every GFile through GIO
//! (giostreamsrc), so an HLS playlist's segments can't be fetched (they
//! are relative to a URI the stream doesn't have) and http(s) needs gvfs;
//! and GtkMediaStream has no playback rate. playbin opens the URI itself
//! (souphttpsrc, hlsdemux, filesrc) and seeks at any rate.
//!
//! The UI thread calls everything here; GStreamer's own threads stay
//! inside GStreamer (the bus is popped, frames are pulled: `pump`, `frame`).

const std = @import("std");

const GstState = enum(c_int) { void_pending = 0, null = 1, ready = 2, paused = 3, playing = 4 };
const format_time: c_int = 3;
const seek_flush: c_int = 1 << 0;
const seek_accurate: c_int = 1 << 1;
const seek_type_set: c_int = 1;
const seek_type_none: c_int = 0;
const map_read: c_int = 1;
const msg_eos: c_int = 1 << 0;
const msg_error: c_int = 1 << 1;
const msg_buffering: c_int = 1 << 5;
const msg_state_changed: c_int = 1 << 6;
const msg_duration_changed: c_int = 1 << 20;
const msg_async_done: c_int = 1 << 21;
const second: f64 = 1e9;

const GError = extern struct { domain: u32, code: c_int, message: ?[*:0]const u8 };
/// GstMiniObject then GstMessage's first fields (gstminiobject.h,
/// gstmessage.h; GStreamer 1.x keeps them stable).
const GstMessage = extern struct {
    mini_type: usize,
    refcount: c_int,
    lockstate: c_int,
    flags: c_uint,
    copy: ?*anyopaque,
    dispose: ?*anyopaque,
    free: ?*anyopaque,
    priv_uint: c_uint,
    priv_pointer: ?*anyopaque,
    type: c_int,
    timestamp: u64,
    src: ?*anyopaque,
};
pub const GstMapInfo = extern struct {
    memory: ?*anyopaque = null,
    flags: c_int = 0,
    data: ?[*]u8 = null,
    size: usize = 0,
    maxsize: usize = 0,
    user_data: [4]?*anyopaque = @splat(null),
    reserved: [4]?*anyopaque = @splat(null),
};

// GObject: linked through GTK.
extern fn g_object_set(obj: *anyopaque, first: [*:0]const u8, ...) void;
extern fn g_signal_emit_by_name(instance: *anyopaque, signal: [*:0]const u8, ...) void;
extern fn g_error_free(err: *anyopaque) void;
extern fn g_free(p: ?*anyopaque) void;

/// GStreamer's functions, looked up once (`api`).
const Api = struct {
    init_check: *const fn (?*c_int, ?*anyopaque, ?*?*anyopaque) callconv(.c) c_int,
    element_factory_make: *const fn ([*:0]const u8, ?[*:0]const u8) callconv(.c) ?*anyopaque,
    element_set_state: *const fn (*anyopaque, GstState) callconv(.c) c_int,
    element_query_position: *const fn (*anyopaque, c_int, *i64) callconv(.c) c_int,
    element_query_duration: *const fn (*anyopaque, c_int, *i64) callconv(.c) c_int,
    element_seek: *const fn (*anyopaque, f64, c_int, c_int, c_int, i64, c_int, i64) callconv(.c) c_int,
    element_get_bus: *const fn (*anyopaque) callconv(.c) ?*anyopaque,
    bus_pop_filtered: *const fn (*anyopaque, c_int) callconv(.c) ?*GstMessage,
    message_parse_error: *const fn (*GstMessage, ?*?*GError, ?*?[*:0]u8) callconv(.c) void,
    message_parse_buffering: *const fn (*GstMessage, *c_int) callconv(.c) void,
    message_parse_state_changed: *const fn (*GstMessage, ?*GstState, ?*GstState, ?*GstState) callconv(.c) void,
    mini_object_unref: *const fn (*anyopaque) callconv(.c) void,
    object_unref: *const fn (*anyopaque) callconv(.c) void,
    object_ref_sink: *const fn (*anyopaque) callconv(.c) *anyopaque,
    caps_from_string: *const fn ([*:0]const u8) callconv(.c) ?*anyopaque,
    caps_get_structure: *const fn (*anyopaque, c_uint) callconv(.c) ?*anyopaque,
    structure_get_int: *const fn (*anyopaque, [*:0]const u8, *c_int) callconv(.c) c_int,
    sample_get_buffer: *const fn (*anyopaque) callconv(.c) ?*anyopaque,
    sample_get_caps: *const fn (*anyopaque) callconv(.c) ?*anyopaque,
    buffer_map: *const fn (*anyopaque, *GstMapInfo, c_int) callconv(.c) c_int,
    buffer_unmap: *const fn (*anyopaque, *GstMapInfo) callconv(.c) void,
    element_get_static_pad: *const fn (*anyopaque, [*:0]const u8) callconv(.c) ?*anyopaque,
    pad_get_current_caps: *const fn (*anyopaque) callconv(.c) ?*anyopaque,
};

var api_state: enum { untried, ok, missing } = .untried;
var api: Api = undefined;

/// GStreamer, loaded and initialized; false when it isn't installed (or a
/// function is missing).
fn load() bool {
    switch (api_state) {
        .ok => return true,
        .missing => return false,
        .untried => {},
    }
    api_state = .missing;
    // Already in the process (GTK links it), else the library itself.
    const lib = std.c.dlopen("libgstreamer-1.0.so.0", .{ .LAZY = true }) orelse return false;
    inline for (@typeInfo(Api).@"struct".fields) |f| {
        const sym = std.c.dlsym(lib, "gst_" ++ f.name) orelse {
            std.log.scoped(.native_ui).warn("video: GStreamer has no gst_{s}", .{f.name});
            return false;
        };
        @field(api, f.name) = @ptrCast(@alignCast(sym));
    }
    if (api.init_check(null, null, null) == 0) return false;
    api_state = .ok;
    return true;
}

/// A decoded frame, BGRA (premultiplied: video is opaque), kept mapped until
/// `release`.
pub const Frame = struct {
    sample: *anyopaque,
    buffer: *anyopaque,
    map: GstMapInfo,
    width: u32,
    height: u32,

    pub fn data(f: *const Frame) []const u8 {
        return (f.map.data orelse return &.{})[0..f.map.size];
    }

    pub fn release(f: *Frame) void {
        api.buffer_unmap(f.buffer, &f.map);
        api.mini_object_unref(f.sample);
    }
};

pub const Player = struct {
    playbin: *anyopaque,
    sink: *anyopaque,
    bus: *anyopaque,
    /// Prerolled once: the duration and size are known, seeks work.
    prepared: bool = false,
    want_play: bool = false,
    /// Network buffering below 100%: held paused until it fills.
    buffering: bool = false,
    eos: bool = false,
    loop: bool = false,
    /// A seek (flushing) in flight, until its ASYNC_DONE.
    seeking: bool = false,
    pending_seek: ?f64 = null,
    rate: f64 = 1,
    width: u32 = 0,
    height: u32 = 0,
    /// The first error, as GStreamer told it.
    failed: bool = false,
    message_buf: [256]u8 = undefined,
    message_len: usize = 0,

    pub const Error = error{ NoGStreamer, NoElement, OutOfMemory };

    pub fn open(gpa: std.mem.Allocator, uri: [:0]const u8) Error!*Player {
        if (!load()) return error.NoGStreamer;
        const playbin = api.element_factory_make("playbin", null) orelse return error.NoElement;
        _ = api.object_ref_sink(playbin);
        errdefer api.object_unref(playbin);
        const sink = api.element_factory_make("appsink", null) orelse return error.NoElement;
        const caps = api.caps_from_string("video/x-raw,format=BGRA") orelse return error.NoElement;
        // One frame queued, the oldest dropped: the UI pulls the newest.
        g_object_set(sink, "caps", caps, "max-buffers", @as(c_uint, 1), "drop", @as(c_int, 1), "sync", @as(c_int, 1), @as(?*anyopaque, null));
        api.mini_object_unref(caps);
        // playbin takes the sink (floating) and the URI.
        g_object_set(playbin, "uri", uri.ptr, "video-sink", sink, @as(?*anyopaque, null));
        const bus = api.element_get_bus(playbin) orelse return error.NoElement;
        const p = gpa.create(Player) catch {
            api.object_unref(bus);
            return error.OutOfMemory;
        };
        p.* = .{ .playbin = playbin, .sink = sink, .bus = bus };
        // Paused: it prerolls (the metadata, the first frame) without playing.
        _ = api.element_set_state(playbin, .paused);
        return p;
    }

    pub fn close(p: *Player, gpa: std.mem.Allocator) void {
        _ = api.element_set_state(p.playbin, .null);
        api.object_unref(p.bus);
        api.object_unref(p.playbin);
        gpa.destroy(p);
    }

    fn target(p: *const Player) GstState {
        return if (p.want_play and !p.buffering) .playing else .paused;
    }

    pub fn play(p: *Player) void {
        p.want_play = true;
        if (p.eos) {
            // From the start again (the page seeks first; this is for loop).
            p.eos = false;
            p.seekTo(0);
        }
        _ = api.element_set_state(p.playbin, p.target());
    }

    pub fn pause(p: *Player) void {
        p.want_play = false;
        _ = api.element_set_state(p.playbin, .paused);
    }

    pub fn seekTo(p: *Player, t: f64) void {
        const to = std.math.clamp(t, 0, 1e7);
        p.eos = false;
        if (!p.prepared) {
            p.pending_seek = to;
            return;
        }
        if (api.element_seek(p.playbin, p.rate, format_time, seek_flush | seek_accurate, seek_type_set, @intFromFloat(to * second), seek_type_none, -1) != 0) p.seeking = true;
    }

    pub fn setRate(p: *Player, rate: f64) void {
        // GStreamer plays backwards only with what a demuxer supports:
        // forwards, at least a sixteenth.
        const r = std.math.clamp(rate, 0.0625, 16);
        if (r == p.rate) return;
        p.rate = r;
        if (p.prepared) p.seekTo(p.position());
    }

    pub fn setMuted(p: *Player, muted: bool) void {
        g_object_set(p.playbin, "mute", @as(c_int, @intFromBool(muted)), @as(?*anyopaque, null));
    }

    pub fn setVolume(p: *Player, volume: f64) void {
        g_object_set(p.playbin, "volume", std.math.clamp(volume, 0, 1), @as(?*anyopaque, null));
    }

    pub fn position(p: *const Player) f64 {
        var ns: i64 = 0;
        if (api.element_query_position(p.playbin, format_time, &ns) == 0 or ns < 0) return 0;
        return @as(f64, @floatFromInt(ns)) / second;
    }

    /// Seconds; NaN unknown (not prerolled), inf live (no duration).
    pub fn duration(p: *const Player) f64 {
        if (!p.prepared) return std.math.nan(f64);
        var ns: i64 = 0;
        if (api.element_query_duration(p.playbin, format_time, &ns) == 0 or ns <= 0) return std.math.inf(f64);
        return @as(f64, @floatFromInt(ns)) / second;
    }

    /// The video's size once prerolled (the sink's caps), 0 before.
    pub fn videoSize(p: *Player) [2]u32 {
        if (p.width == 0 and p.prepared) if (api.element_get_static_pad(p.sink, "sink")) |pad| {
            defer api.object_unref(pad);
            if (api.pad_get_current_caps(pad)) |caps| {
                defer api.mini_object_unref(caps);
                if (api.caps_get_structure(caps, 0)) |st| {
                    var w: c_int = 0;
                    var h: c_int = 0;
                    _ = api.structure_get_int(st, "width", &w);
                    _ = api.structure_get_int(st, "height", &h);
                    p.width = @intCast(@max(0, w));
                    p.height = @intCast(@max(0, h));
                }
            }
        };
        return .{ p.width, p.height };
    }

    pub fn message(p: *const Player) []const u8 {
        return p.message_buf[0..p.message_len];
    }

    /// Handle what the pipeline said since the last call.
    pub fn pump(p: *Player) void {
        const mask = msg_eos | msg_error | msg_buffering | msg_state_changed | msg_duration_changed | msg_async_done;
        var budget: usize = 64;
        while (budget > 0) : (budget -= 1) {
            const m = api.bus_pop_filtered(p.bus, mask) orelse return;
            defer api.mini_object_unref(m);
            switch (m.type) {
                msg_error => if (!p.failed) {
                    p.failed = true;
                    var err: ?*GError = null;
                    var debug: ?[*:0]u8 = null;
                    api.message_parse_error(m, &err, &debug);
                    const text: []const u8 = if (err) |e| (if (e.message) |s| std.mem.span(s) else "") else "";
                    p.message_len = @min(text.len, p.message_buf.len);
                    @memcpy(p.message_buf[0..p.message_len], text[0..p.message_len]);
                    if (err) |e| g_error_free(e);
                    g_free(debug);
                },
                msg_eos => if (p.loop) {
                    p.seekTo(0);
                } else {
                    p.eos = true;
                    p.want_play = false;
                },
                msg_buffering => {
                    var percent: c_int = 100;
                    api.message_parse_buffering(m, &percent);
                    const was = p.buffering;
                    p.buffering = percent < 100;
                    if (was != p.buffering and p.want_play) _ = api.element_set_state(p.playbin, p.target());
                },
                msg_async_done => {
                    p.seeking = false;
                    if (!p.prepared) {
                        p.prepared = true;
                        if (p.pending_seek) |t| {
                            p.pending_seek = null;
                            p.seekTo(t);
                        } else if (p.rate != 1) p.seekTo(0);
                    }
                },
                else => {},
            }
        }
    }

    /// The newest decoded frame since the last call (a paused pipeline's
    /// preroll after a seek), or null.
    pub fn frame(p: *Player) ?Frame {
        var sample: ?*anyopaque = null;
        g_signal_emit_by_name(p.sink, "try-pull-sample", @as(u64, 0), &sample);
        if (sample == null) g_signal_emit_by_name(p.sink, "try-pull-preroll", @as(u64, 0), &sample);
        const s = sample orelse return null;
        const buffer = api.sample_get_buffer(s) orelse {
            api.mini_object_unref(s);
            return null;
        };
        var w: c_int = 0;
        var h: c_int = 0;
        if (api.sample_get_caps(s)) |caps| if (api.caps_get_structure(caps, 0)) |st| {
            _ = api.structure_get_int(st, "width", &w);
            _ = api.structure_get_int(st, "height", &h);
        };
        var f: Frame = .{ .sample = s, .buffer = buffer, .map = .{}, .width = @intCast(@max(0, w)), .height = @intCast(@max(0, h)) };
        if (f.width == 0 or f.height == 0 or api.buffer_map(buffer, &f.map, map_read) == 0) {
            api.mini_object_unref(s);
            return null;
        }
        if (f.map.size < @as(usize, f.width) * f.height * 4) {
            f.release();
            return null;
        }
        p.width = f.width;
        p.height = f.height;
        return f;
    }
};
