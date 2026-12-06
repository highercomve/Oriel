//! Whether the desktop shows tray icons (the "tray host"), and a watch that
//! reports when that changes.
//!
//! Platform-neutral: the Linux backend feeds `Monitor` with a probe of the
//! StatusNotifierWatcher over D-Bus; Windows and macOS always have a tray
//! (`AlwaysPresentWatch`). Nothing here touches the OS, so the decisions are
//! unit-tested on any host.

const std = @import("std");

const log = std.log.scoped(.tray);

/// Why asking the desktop failed. Not "there is no host": that is `false`.
pub const HostError = error{
    /// There is no session bus to ask (Linux).
    SessionBusUnavailable,
    /// The bus did not answer, or answered with a failure that says nothing
    /// about the host (a timeout, a lost connection).
    DBusCallFailed,
};

/// Called on the main thread when the host appears (`true`) or goes away
/// (`false`).
pub const Callback = *const fn (available: bool) void;

/// What the desktop said about the two things that make a tray host: a
/// StatusNotifierWatcher owning its bus name, and that watcher reporting a
/// registered host (`IsStatusNotifierHostRegistered`).
pub const Answers = struct {
    watcher_owned: bool,
    /// Null: the watcher gave no usable answer (it lacks the property, or
    /// sent something that isn't a boolean).
    host_registered: ?bool,
};

/// Icons show only when a watcher exists and a host is registered with it.
/// A watcher that can't say is treated as having no host: hiding a window
/// that nothing can bring back is worse than closing it.
pub fn decide(answers: Answers) bool {
    if (!answers.watcher_owned) return false;
    return answers.host_registered orelse false;
}

test "decide: icons show only with a watcher and a registered host" {
    try std.testing.expect(!decide(.{ .watcher_owned = false, .host_registered = null }));
    // A stale property from a watcher that is gone does not count.
    try std.testing.expect(!decide(.{ .watcher_owned = false, .host_registered = true }));
    try std.testing.expect(!decide(.{ .watcher_owned = true, .host_registered = false }));
    try std.testing.expect(!decide(.{ .watcher_owned = true, .host_registered = null }));
    try std.testing.expect(decide(.{ .watcher_owned = true, .host_registered = true }));
}

/// Asks the desktop now. `ctx` is whatever the backend needs (a bus).
pub const Probe = *const fn (ctx: ?*anyopaque) HostError!bool;

/// Remembers the last answer and reports changes. A value: it holds no
/// pointer to itself, so it can live inside a larger struct.
pub const Monitor = struct {
    probe: Probe,
    ctx: ?*anyopaque,
    callback: ?Callback,
    available: bool,

    /// Probes once. Errors from the probe propagate.
    pub fn init(probe: Probe, ctx: ?*anyopaque, callback: ?Callback) HostError!Monitor {
        return .{ .probe = probe, .ctx = ctx, .callback = callback, .available = try probe(ctx) };
    }

    /// Probe again (a bus name appeared or vanished, a host registered) and
    /// call the callback if the answer changed. A failed probe keeps the
    /// last answer and returns its error; the next trigger asks again.
    pub fn refresh(self: *Monitor) HostError!void {
        const now = try self.probe(self.ctx);
        if (now == self.available) return;
        self.available = now;
        if (self.callback) |f| f(now);
    }
};

/// A host that never changes: Windows' notification area and the macOS menu
/// bar are always there. Same API as the Linux watch.
pub const AlwaysPresentWatch = struct {
    gpa: std.mem.Allocator,
    monitor: Monitor,

    pub fn create(gpa: std.mem.Allocator, callback: ?Callback) error{OutOfMemory}!*AlwaysPresentWatch {
        const self = try gpa.create(AlwaysPresentWatch);
        self.* = .{
            .gpa = gpa,
            .monitor = .{ .probe = &present, .ctx = null, .callback = callback, .available = true },
        };
        return self;
    }

    pub fn deinit(self: *AlwaysPresentWatch) void {
        self.gpa.destroy(self);
    }

    pub fn available(self: *const AlwaysPresentWatch) bool {
        return self.monitor.available;
    }

    fn present(_: ?*anyopaque) HostError!bool {
        return true;
    }
};

// --- tests ------------------------------------------------------------------

const Script = struct {
    var answers: [8]HostError!bool = undefined;
    var next: usize = 0;
    var seen: [8]bool = undefined;
    var seen_len: usize = 0;

    fn reset(list: []const HostError!bool) void {
        next = 0;
        seen_len = 0;
        for (list, 0..) |a, i| answers[i] = a;
    }

    fn probe(_: ?*anyopaque) HostError!bool {
        const a = answers[next];
        next += 1;
        return a;
    }

    fn onChange(available: bool) void {
        seen[seen_len] = available;
        seen_len += 1;
    }
};

test "Monitor reports changes once and keeps the last answer on failure" {
    Script.reset(&.{ false, false, true, true, error.DBusCallFailed });
    var m = try Monitor.init(&Script.probe, null, &Script.onChange);
    try std.testing.expect(!m.available);

    try m.refresh(); // still false: no callback
    try std.testing.expectEqual(@as(usize, 0), Script.seen_len);

    try m.refresh(); // false -> true
    try std.testing.expect(m.available);
    try std.testing.expectEqual(@as(usize, 1), Script.seen_len);
    try std.testing.expect(Script.seen[0]);

    try m.refresh(); // still true
    try std.testing.expectEqual(@as(usize, 1), Script.seen_len);

    // The bus failing says nothing about the host: keep what we knew.
    try std.testing.expectError(error.DBusCallFailed, m.refresh());
    try std.testing.expect(m.available);
    try std.testing.expectEqual(@as(usize, 1), Script.seen_len);
}

test "Monitor goes back to false when the host disappears" {
    Script.reset(&.{ true, false, true });
    var m = try Monitor.init(&Script.probe, null, &Script.onChange);
    try std.testing.expect(m.available);
    try m.refresh();
    try m.refresh();
    try std.testing.expectEqual(@as(usize, 2), Script.seen_len);
    try std.testing.expect(!Script.seen[0]);
    try std.testing.expect(Script.seen[1]);
}

test "Monitor.init propagates the probe's error and needs no callback" {
    Script.reset(&.{error.SessionBusUnavailable});
    try std.testing.expectError(error.SessionBusUnavailable, Monitor.init(&Script.probe, null, &Script.onChange));

    Script.reset(&.{ true, false });
    var m = try Monitor.init(&Script.probe, null, null);
    try m.refresh();
    try std.testing.expect(!m.available);
}

fn createAlwaysPresent(gpa: std.mem.Allocator) !void {
    const w = try AlwaysPresentWatch.create(gpa, null);
    defer w.deinit();
    try std.testing.expect(w.available());
}

test "AlwaysPresentWatch: every allocation failure propagates and frees" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, createAlwaysPresent, .{});
}
