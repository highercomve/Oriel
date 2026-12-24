//! Shared helper: connect to the Wayland compositor and list its globals.

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;

pub const Global = struct {
    name: u32,
    interface: []const u8,
    version: u32,
};

pub const Globals = struct {
    display: *wl.Display,
    registry: *wl.Registry,
    list: std.ArrayList(Global) = .empty,
    gpa: std.mem.Allocator,

    /// Connect and do one roundtrip so every global has been announced.
    /// The registry listener keeps a pointer to `self`: initialize the
    /// `Globals` where it will live and never copy or move it afterwards.
    pub fn init(self: *Globals, gpa: std.mem.Allocator) !void {
        self.* = .{ .display = try wl.Display.connect(null), .registry = undefined, .gpa = gpa };
        errdefer self.display.disconnect();
        self.registry = try self.display.getRegistry();
        errdefer self.registry.destroy();
        self.registry.setListener(*Globals, listener, self);
        errdefer self.freeList();
        if (self.display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
    }

    pub fn deinit(self: *Globals) void {
        self.freeList();
        self.registry.destroy();
        self.display.disconnect();
    }

    /// Handle events until `done(ctx)` holds (true) or `timeout_ms` passed.
    pub fn waitFor(self: *Globals, ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool, timeout_ms: u32) !bool {
        const deadline = monotonicMs() + timeout_ms;
        while (true) {
            if (self.display.dispatchPending() != .SUCCESS) return error.WaylandDispatch;
            if (done(ctx)) return true;
            _ = self.display.flush();
            const left = deadline - monotonicMs();
            if (left <= 0) return false;
            var pfd = [_]std.c.pollfd{.{ .fd = self.display.getFd(), .events = std.c.POLL.IN, .revents = 0 }};
            const ready = std.c.poll(&pfd, 1, @intCast(left));
            if (ready < 0) {
                if (std.posix.errno(ready) == .INTR) continue;
                return error.Poll;
            }
            if (ready == 0) return false;
            if (self.display.dispatch() != .SUCCESS) return error.WaylandDispatch;
        }
    }

    fn monotonicMs() i64 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
    }

    fn freeList(self: *Globals) void {
        for (self.list.items) |g| self.gpa.free(g.interface);
        self.list.deinit(self.gpa);
    }

    pub fn find(self: *const Globals, interface: []const u8) ?Global {
        for (self.list.items) |g| {
            if (std.mem.eql(u8, g.interface, interface)) return g;
        }
        return null;
    }

    /// Bind the global implementing `T`, if the compositor offers it.
    pub fn bind(self: *const Globals, comptime T: type, version: u32) !?*T {
        const g = self.find(std.mem.span(T.interface.name)) orelse return null;
        return try self.registry.bind(g.name, T, @min(version, g.version));
    }

    fn listener(_: *wl.Registry, event: wl.Registry.Event, self: *Globals) void {
        switch (event) {
            .global => |g| {
                const interface = self.gpa.dupe(u8, std.mem.span(g.interface)) catch return;
                self.list.append(self.gpa, .{ .name = g.name, .interface = interface, .version = g.version }) catch {
                    self.gpa.free(interface);
                };
            },
            .global_remove => {},
        }
    }
};
