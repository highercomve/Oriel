//! Whether modifier keys are down, on Wayland.
//!
//! The compositor tells only the surface with the keyboard focus, and it adds
//! the keys the user holds to those of a virtual keyboard: Ctrl+C sent while
//! the user's Ctrl+Alt+A is still down reaches the app as Ctrl+Alt+C, or not
//! at all. So this takes the focus for a moment with an invisible 1x1 layer
//! surface, waits there until the modifiers are up, and gives the focus back.

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const Globals = @import("../wayland_globals.zig").Globals;
const ModifierWait = @import("common.zig").ModifierWait;

/// How long the compositor gets to give the surface the keyboard.
const focus_timeout_ms = 250;

/// What the surface knows of the keyboard.
pub const State = struct {
    /// Shift, Control, Mod1 (Alt), Mod4 (Super), Mod5 (AltGr) of the standard
    /// XKB keymaps; Caps Lock and Num Lock are not in the way.
    const mask: u32 = 1 | 4 | 8 | 64 | 128;

    configured: bool = false,
    focused: bool = false,
    /// Null until the compositor sent them for the current focus.
    depressed: ?u32 = null,
    closed: bool = false,

    pub fn enter(self: *State) void {
        self.focused = true;
        self.depressed = null; // `modifiers` follows
    }

    pub fn leave(self: *State) void {
        self.focused = false;
        self.depressed = null;
    }

    pub fn known(self: *State) bool {
        return self.closed or (self.focused and self.depressed != null);
    }

    /// Nothing left to wait for: the modifiers are up, or can't be known.
    pub fn settled(self: *State) bool {
        if (self.closed or !self.focused) return true;
        return (self.depressed orelse return false) & mask == 0;
    }

    pub fn result(self: *State) ModifierWait {
        if (self.closed or !self.focused) return .unknown;
        return if ((self.depressed orelse return .unknown) & mask == 0) .up else .held;
    }
};

/// Blocks up to `timeout_ms` (plus the time to get the focus). Any thread.
pub fn wait(gpa: std.mem.Allocator, timeout_ms: u32) !ModifierWait {
    var globals: Globals = undefined;
    globals.init(gpa) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .unknown,
    };
    defer globals.deinit();

    const compositor = (try globals.bind(wl.Compositor, 4)) orelse return .unknown;
    defer compositor.destroy();
    const shm = (try globals.bind(wl.Shm, 1)) orelse return .unknown;
    defer shm.destroy();
    const seat = (try globals.bind(wl.Seat, 5)) orelse return .unknown;
    defer seat.destroy();
    const shell = (try globals.bind(zwlr.LayerShellV1, 1)) orelse return .unknown;
    defer shell.destroy();

    const buffer = try transparentPixel(shm);
    defer buffer.destroy();

    var state: State = .{};
    const keyboard = try seat.getKeyboard();
    defer keyboard.destroy();
    keyboard.setListener(*State, onKeyboard, &state);

    const surface = try compositor.createSurface();
    defer surface.destroy();
    const layer = try shell.getLayerSurface(surface, null, .overlay, "oriel-modifiers");
    // Gone, and the focus back, before the caller sends its keys.
    defer _ = globals.display.roundtrip();
    defer layer.destroy();
    layer.setListener(*State, onLayer, &state);
    layer.setSize(1, 1);
    layer.setAnchor(.{ .top = true, .left = true });
    layer.setExclusiveZone(-1);
    layer.setKeyboardInteractivity(exclusive);
    const nowhere = try compositor.createRegion();
    surface.setInputRegion(nowhere); // clicks go to what is below
    nowhere.destroy();
    surface.commit();

    if (!try globals.waitFor(&state, configuredOrClosed, focus_timeout_ms) or state.closed) return .unknown;
    surface.attach(buffer, 0, 0);
    surface.damage(0, 0, 1, 1);
    surface.commit();

    if (!try globals.waitFor(&state, State.known, focus_timeout_ms)) return .unknown;
    _ = try globals.waitFor(&state, State.settled, timeout_ms);
    return state.result();
}

const exclusive = switch (@typeInfo(@typeInfo(@TypeOf(zwlr.LayerSurfaceV1.setKeyboardInteractivity)).@"fn".params[1].type.?)) {
    .@"enum" => .exclusive,
    else => 1,
};

fn configuredOrClosed(state: *State) bool {
    return state.configured or state.closed;
}

fn transparentPixel(shm: *wl.Shm) !*wl.Buffer {
    const fd = try std.posix.memfd_create("oriel-pixel", 0);
    defer _ = std.c.close(fd);
    if (std.c.ftruncate(fd, 4) != 0) return error.ShmFailed; // zeros: ARGB, transparent
    const pool = try shm.createPool(fd, 4);
    defer pool.destroy();
    return pool.createBuffer(0, 1, 1, 4, .argb8888);
}

fn onLayer(layer: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, state: *State) void {
    switch (event) {
        .configure => |c| {
            layer.ackConfigure(c.serial);
            state.configured = true;
        },
        .closed => state.closed = true,
    }
}

fn onKeyboard(_: *wl.Keyboard, event: wl.Keyboard.Event, state: *State) void {
    switch (event) {
        .keymap => |k| _ = std.c.close(k.fd),
        .enter => state.enter(),
        .leave => state.leave(),
        .modifiers => |m| state.depressed = m.mods_depressed,
        else => {},
    }
}

test "the modifiers are up once the focused surface was told so" {
    const alt_ctrl = 8 | 4;
    var s: State = .{};
    try std.testing.expect(!s.known());
    try std.testing.expectEqual(ModifierWait.unknown, s.result());

    s.enter();
    try std.testing.expect(!s.known()); // the modifiers come after `enter`
    try std.testing.expect(!s.settled());
    s.depressed = alt_ctrl;
    try std.testing.expect(s.known() and !s.settled());
    try std.testing.expectEqual(ModifierWait.held, s.result());
    s.depressed = 4; // one key at a time
    try std.testing.expect(!s.settled());
    s.depressed = 2 | 16; // Caps Lock and Num Lock stay
    try std.testing.expect(s.settled());
    try std.testing.expectEqual(ModifierWait.up, s.result());
}

test "a surface without the focus knows nothing" {
    var s: State = .{};
    s.enter();
    s.depressed = 0;
    s.leave();
    try std.testing.expect(s.settled());
    try std.testing.expectEqual(ModifierWait.unknown, s.result());
    s.closed = true;
    try std.testing.expect(s.known());
    try std.testing.expectEqual(ModifierWait.unknown, s.result());
}
