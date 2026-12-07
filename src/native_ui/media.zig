//! Native `<video>` (docs/native-ui-reference.md, "Video"): what the
//! backends' players share. The page drives a player through
//! `host.media(id, op, value)` (engine_js.zig `oriel_nui_media`, then the
//! backend's `Backend.media`); the backend samples each player about four
//! times a second and right after each operation (`Sample`), and a
//! `Tracker` turns the change since the last sample into the page's media
//! events, sent as `__oriel.event(id, "media", [[name, time, ...], ...])`
//! (main.js, `case "media"`).
//!
//! Sampling instead of the platforms' own notifications keeps the events in
//! the same order on GTK, Media Foundation and AVFoundation, and never calls
//! into the page from inside a platform callback that the page itself
//! caused (GTK notifies `playing` synchronously inside set_playing).

const std = @import("std");

/// What the page asks of a player (host.media's `op`).
pub const Op = enum {
    /// Load `text` (an http(s): or file: URL; "" unloads).
    src,
    play,
    pause,
    /// Seek to `value` seconds.
    seek,
    /// `value` 0 or 1.
    muted,
    /// `value` 0…1.
    volume,
    /// `value`: the playback rate (1 normal).
    rate,
    /// `value` 0 or 1.
    loop,
    /// Read the position now (out: seconds), for currentTime between samples.
    time,
};

/// How often a playing player is sampled (timeupdate's rate: browsers fire
/// it every 15 to 250 ms).
pub const sample_ms = 250;

/// The longest src a player takes.
pub const max_url_len = 8192;

/// Whether `url` is one a player opens: http(s): or file: with something
/// after the `//`, no control characters, at most `max_url_len` long.
pub fn validUrl(url: []const u8) bool {
    if (url.len == 0 or url.len > max_url_len) return false;
    for (url) |c| if (c < 0x20 or c == 0x7f) return false;
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return false;
    const scheme = url[0..colon];
    const rest = url[colon + 1 ..];
    const known = std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "file");
    return known and std.mem.startsWith(u8, rest, "//") and rest.len > 2;
}

/// HTMLMediaElement's error codes (MediaError.code).
pub const ErrorCode = enum(u8) { aborted = 1, network = 2, decode = 3, src_not_supported = 4 };

/// A player as the backend reads it now.
pub const Sample = struct {
    /// Metadata is known: duration and size (loadedmetadata).
    ready: bool = false,
    /// The position, in seconds.
    time: f64 = 0,
    /// Seconds; NaN unknown, inf for a live stream.
    duration: f64 = std.math.nan(f64),
    width: u32 = 0,
    height: u32 = 0,
    /// The platform is still seeking (false where it can't tell).
    seeking: bool = false,
    /// Playback reached the end (and doesn't loop).
    ended: bool = false,
    /// It failed: the code and a message (the backend's, alive until the
    /// next sample).
    err: ?ErrorCode = null,
    message: []const u8 = "",
};

/// What the page has been told about one player; turns samples into events.
pub const Tracker = struct {
    /// The page asked it to play (play() since the last pause() or end).
    want_play: bool = false,
    /// loadedmetadata sent.
    ready: bool = false,
    duration: f64 = std.math.nan(f64),
    width: u32 = 0,
    height: u32 = 0,
    /// The position at the last sample, and when it last moved.
    last_time: f64 = 0,
    moved_ms: i64 = 0,
    /// "playing" sent since the last play(), waiting or seek.
    advancing: bool = false,
    /// "waiting" sent (frames stopped while it should play).
    waiting: bool = false,
    /// A seek the page asked for, to where, when; "seeked" not sent yet.
    seeking: bool = false,
    seek_to: f64 = 0,
    seek_ms: i64 = 0,
    ended: bool = false,
    failed: bool = false,
    /// The last "time" sent.
    sent_time: f64 = -1,

    /// A seek gives up waiting for the platform after this long.
    const seek_timeout_ms = 3000;
    /// Frames that stop for this long while playing: "waiting".
    const stall_ms = 1000;

    /// A new src: everything known goes (the page reset its element too).
    pub fn reset(t: *Tracker) void {
        t.* = .{};
    }

    pub fn play(t: *Tracker, now_ms: i64) void {
        if (!t.want_play) t.advancing = false;
        t.want_play = true;
        t.moved_ms = now_ms;
        // play() after the end starts again (main.js seeks to 0 first).
        t.ended = false;
    }

    pub fn pause(t: *Tracker) void {
        t.want_play = false;
        t.advancing = false;
        t.waiting = false;
    }

    pub fn seek(t: *Tracker, to: f64, now_ms: i64) void {
        t.seeking = true;
        t.seek_to = to;
        t.seek_ms = now_ms;
        t.ended = false;
        t.advancing = false;
        t.moved_ms = now_ms;
    }

    /// The events for sample `s` taken at `now_ms`, as a JSON array of
    /// `[name, time, ...]` into `w`. False (and nothing written) when there
    /// are none.
    pub fn update(t: *Tracker, s: Sample, now_ms: i64, w: *std.Io.Writer) std.Io.Writer.Error!bool {
        var out: Events = .{ .w = w };
        if (s.err) |code| {
            if (!t.failed) {
                t.failed = true;
                t.want_play = false;
                try out.begin("error", s.time);
                try w.print(",{d},", .{@intFromEnum(code)});
                try std.json.Stringify.value(s.message, .{}, w);
                try w.writeByte(']');
            }
            return out.end();
        }
        if (!s.ready) return out.end();
        if (!t.ready) {
            t.ready = true;
            t.duration = s.duration;
            t.width = s.width;
            t.height = s.height;
            t.last_time = s.time;
            t.moved_ms = now_ms;
            try out.begin("meta", s.time);
            try w.writeByte(',');
            try number(w, s.duration);
            try w.print(",{d},{d}]", .{ s.width, s.height });
        } else {
            if (!sameDuration(t.duration, s.duration)) {
                t.duration = s.duration;
                try out.begin("dur", s.time);
                try w.writeByte(',');
                try number(w, s.duration);
                try w.writeByte(']');
            }
            if (s.width != t.width or s.height != t.height) {
                t.width = s.width;
                t.height = s.height;
                try out.begin("size", s.time);
                try w.print(",{d},{d}]", .{ s.width, s.height });
            }
        }
        const moved = @abs(s.time - t.last_time) > 0.0005;
        t.last_time = s.time;
        if (moved) t.moved_ms = now_ms;
        if (t.seeking) {
            const there = @abs(s.time - t.seek_to) < 0.5 or s.ended;
            if ((!s.seeking and (there or moved)) or now_ms - t.seek_ms >= seek_timeout_ms) {
                t.seeking = false;
                try out.simple("seeked", s.time);
                t.sent_time = s.time;
            } else return out.end();
        }
        if (s.ended and !t.ended) {
            t.ended = true;
            t.want_play = false;
            t.advancing = false;
            t.waiting = false;
            t.sent_time = s.time;
            try out.simple("ended", s.time);
            return out.end();
        }
        if (t.want_play and !s.ended) {
            if (moved) {
                if (!t.advancing) try out.simple("playing", s.time);
                t.advancing = true;
                t.waiting = false;
            } else if (!t.waiting and now_ms - t.moved_ms >= stall_ms) {
                t.waiting = true;
                t.advancing = false;
                try out.simple("waiting", s.time);
            }
        }
        if (moved and s.time != t.sent_time) {
            t.sent_time = s.time;
            try out.simple("time", s.time);
        }
        return out.end();
    }

    fn sameDuration(a: f64, b: f64) bool {
        if (std.math.isNan(a) or std.math.isNan(b)) return std.math.isNan(a) and std.math.isNan(b);
        return a == b or @abs(a - b) < 0.001;
    }
};

/// A JSON number, or null (NaN), or "Infinity" (a live stream).
fn number(w: *std.Io.Writer, v: f64) std.Io.Writer.Error!void {
    if (std.math.isNan(v)) return w.writeAll("null");
    if (std.math.isInf(v)) return w.writeAll("\"Infinity\"");
    try w.print("{d}", .{v});
}

/// The events' array, opened by the first.
const Events = struct {
    w: *std.Io.Writer,
    any: bool = false,

    fn begin(e: *Events, name: []const u8, time: f64) std.Io.Writer.Error!void {
        try e.w.writeAll(if (e.any) ",[\"" else "[[\"");
        e.any = true;
        try e.w.writeAll(name);
        try e.w.writeAll("\",");
        try number(e.w, if (std.math.isFinite(time)) time else 0);
    }

    fn simple(e: *Events, name: []const u8, time: f64) std.Io.Writer.Error!void {
        try e.begin(name, time);
        try e.w.writeByte(']');
    }

    fn end(e: *Events) std.Io.Writer.Error!bool {
        if (e.any) try e.w.writeByte(']');
        return e.any;
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

fn run(t: *Tracker, s: Sample, now_ms: i64) ![]const u8 {
    const S = struct {
        var buf: [1024]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&S.buf);
    if (!try t.update(s, now_ms, &w)) return "";
    return w.buffered();
}

test "validUrl: http(s) and file only, nothing odd" {
    try testing.expect(validUrl("https://cdn.example.com/a/playback.m3u8"));
    try testing.expect(validUrl("HTTP://127.0.0.1:8000/clip.mp4"));
    try testing.expect(validUrl("file:///tmp/clip.mp4"));
    try testing.expect(!validUrl(""));
    try testing.expect(!validUrl("https://"));
    try testing.expect(!validUrl("/tmp/clip.mp4"));
    try testing.expect(!validUrl("javascript:alert(1)"));
    try testing.expect(!validUrl("app://app/clip.mp4"));
    try testing.expect(!validUrl("https://a/b\nc"));
}

test "Tracker: metadata, playing, timeupdates, pause" {
    var t: Tracker = .{};
    try testing.expectEqualStrings("", try run(&t, .{}, 0));
    try testing.expectEqualStrings("[[\"meta\",0,12.5,640,360]]", try run(&t, .{ .ready = true, .duration = 12.5, .width = 640, .height = 360 }, 10));
    t.play(20);
    // Not moving yet: nothing (no waiting before a second).
    try testing.expectEqualStrings("", try run(&t, .{ .ready = true, .duration = 12.5, .width = 640, .height = 360 }, 270));
    try testing.expectEqualStrings("[[\"playing\",0.25],[\"time\",0.25]]", try run(&t, .{ .ready = true, .time = 0.25, .duration = 12.5, .width = 640, .height = 360 }, 520));
    try testing.expectEqualStrings("[[\"time\",0.5]]", try run(&t, .{ .ready = true, .time = 0.5, .duration = 12.5, .width = 640, .height = 360 }, 770));
    t.pause();
    try testing.expectEqualStrings("", try run(&t, .{ .ready = true, .time = 0.5, .duration = 12.5, .width = 640, .height = 360 }, 5000));
}

test "Tracker: waiting when frames stop, playing when they come back" {
    var t: Tracker = .{};
    const base: Sample = .{ .ready = true, .duration = std.math.inf(f64), .width = 2, .height = 2 };
    try testing.expectEqualStrings("[[\"meta\",0,\"Infinity\",2,2]]", try run(&t, base, 0));
    t.play(0);
    var s = base;
    s.time = 1;
    try testing.expectEqualStrings("[[\"playing\",1],[\"time\",1]]", try run(&t, s, 250));
    try testing.expectEqualStrings("", try run(&t, s, 1000));
    try testing.expectEqualStrings("[[\"waiting\",1]]", try run(&t, s, 1300));
    try testing.expectEqualStrings("", try run(&t, s, 1600));
    s.time = 1.2;
    try testing.expectEqualStrings("[[\"playing\",1.2],[\"time\",1.2]]", try run(&t, s, 1850));
}

test "Tracker: seeked once the platform is there, ended once" {
    var t: Tracker = .{};
    var s: Sample = .{ .ready = true, .duration = 4, .width = 2, .height = 2 };
    _ = try run(&t, s, 0);
    t.seek(3, 10);
    s.seeking = true;
    try testing.expectEqualStrings("", try run(&t, s, 20));
    s.seeking = false;
    s.time = 3;
    try testing.expectEqualStrings("[[\"seeked\",3]]", try run(&t, s, 40));
    t.play(50);
    s.time = 3.5;
    try testing.expectEqualStrings("[[\"playing\",3.5],[\"time\",3.5]]", try run(&t, s, 300));
    s.time = 4;
    s.ended = true;
    try testing.expectEqualStrings("[[\"ended\",4]]", try run(&t, s, 550));
    try testing.expect(!t.want_play);
    try testing.expectEqualStrings("", try run(&t, s, 800));
    // A seek with no seeking flag gives up after a while.
    t.seek(1, 1000);
    s.ended = false;
    s.time = 4;
    try testing.expectEqualStrings("", try run(&t, s, 1100));
    try testing.expectEqualStrings("[[\"seeked\",4]]", try run(&t, s, 1000 + Tracker.seek_timeout_ms));
}

test "Tracker: an error once, with its code and message" {
    var t: Tracker = .{};
    t.play(0);
    const s: Sample = .{ .err = .src_not_supported, .message = "no \"decoder\"" };
    try testing.expectEqualStrings("[[\"error\",0,4,\"no \\\"decoder\\\"\"]]", try run(&t, s, 10));
    try testing.expectEqualStrings("", try run(&t, s, 20));
    try testing.expect(!t.want_play);
}

test "Tracker: duration and size changes after the metadata" {
    var t: Tracker = .{};
    var s: Sample = .{ .ready = true, .width = 2, .height = 2 };
    try testing.expectEqualStrings("[[\"meta\",0,null,2,2]]", try run(&t, s, 0));
    s.duration = 8;
    s.width = 4;
    try testing.expectEqualStrings("[[\"dur\",0,8],[\"size\",0,4,2]]", try run(&t, s, 10));
}
