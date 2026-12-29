//! Decode VT input incrementally, including split UTF-8 and SGR mouse packets.
const std = @import("std");
const Engine = @import("../../native_ui/engine.zig").Engine;
const focus = @import("../../native_ui/focus.zig");
const native = @import("../../native_ui/tree.zig");
const Node = native.Node;
const screen = @import("screen.zig");
const eql = std.mem.eql;
const log = @import("../../core/log.zig").presenterScoped(.terminal);

/// Silence after which an unfinished sequence, an unterminated control string
/// and a directional key end. VT input marks none of them itself.
const sequence_ms = 35;
const control_ms = 150;
const hold_ms = 100;

const Key = struct { name: []const u8, mods: u8 = 0 };
const Mouse = struct { code: u16, col: u16, row: u16, release: bool };
const Event = union(enum) { key: Key, mouse: Mouse, control_string, ignore };
const Packet = struct { len: usize, event: Event };

/// Raw Ctrl+C and Ctrl+D interrupt even an unfinished escape sequence. The
/// POSIX writer uses the same scan when the terminal stops taking output.
export fn oriel_tty_quit_offset(bytes: [*]const u8, len: usize) usize {
    return std.mem.findAny(u8, bytes[0..len], "\x03\x04") orelse len;
}

fn decode(bytes: []const u8, timed_out: bool) ?Packet {
    const first = bytes[0];
    if (first == 27) return escape(bytes, timed_out);
    const name: ?[]const u8 = switch (first) {
        8, 127 => "Backspace",
        9 => "Tab",
        10, 13 => "Enter",
        else => null,
    };
    if (name) |key| return .{ .len = 1, .event = .{ .key = .{ .name = key } } };
    if (first < 32) return .{ .len = 1, .event = .ignore };
    const len = std.unicode.utf8ByteSequenceLength(first) catch return .{ .len = 1, .event = .ignore };
    if (len > bytes.len) return if (timed_out) .{ .len = bytes.len, .event = .ignore } else null;
    _ = std.unicode.utf8Decode(bytes[0..len]) catch return .{ .len = 1, .event = .ignore };
    return .{ .len = len, .event = .{ .key = .{ .name = bytes[0..len] } } };
}

fn escape(bytes: []const u8, timed_out: bool) ?Packet {
    if (bytes.len == 1) return if (timed_out) .{ .len = 1, .event = .{ .key = .{ .name = "Escape" } } } else null;
    if (bytes[1] == 27) return .{ .len = 1, .event = .{ .key = .{ .name = "Escape" } } };
    if (std.mem.indexOfScalar(u8, "]P_^X", bytes[1]) != null) return .{ .len = 2, .event = .control_string };
    if (bytes[1] != '[' and bytes[1] != 'O') return .{ .len = 2, .event = .ignore };
    for (bytes[2..], 2..) |byte, at| {
        if (byte < 0x40 or byte > 0x7e) continue;
        return .{ .len = at + 1, .event = csi(bytes[2..at], byte) };
    }
    return if (timed_out) .{ .len = bytes.len, .event = .ignore } else null;
}

fn csi(params: []const u8, end: u8) Event {
    if (params.len > 0 and params[0] == '<' and (end == 'M' or end == 'm')) {
        var parts = std.mem.splitScalar(u8, params[1..], ';');
        const code = number(&parts) orelse return .ignore;
        const col = number(&parts) orelse return .ignore;
        const row = number(&parts) orelse return .ignore;
        if (col == 0 or row == 0 or parts.next() != null) return .ignore;
        return .{ .mouse = .{ .code = code & ~@as(u16, 4 | 8 | 16), .col = col, .row = row, .release = end == 'm' } };
    }
    var fields = std.mem.splitScalar(u8, params, ';');
    const first = fields.next().?;
    const mods = if (fields.next()) |value| mods: {
        const encoded = std.fmt.parseInt(u8, value, 10) catch return .ignore;
        if (encoded < 1 or encoded > 16 or fields.next() != null) return .ignore;
        break :mods encoded - 1;
    } else 0;
    if (end != '~' and first.len > 0 and !eql(u8, first, "1")) return .ignore;
    const name: []const u8 = switch (end) {
        'A' => "ArrowUp",
        'B' => "ArrowDown",
        'C' => "ArrowRight",
        'D' => "ArrowLeft",
        'H' => "Home",
        'F' => "End",
        'Z' => "Tab",
        '~' => switch (std.fmt.parseInt(u8, first, 10) catch return .ignore) {
            1, 7 => "Home",
            3 => "Delete",
            4, 8 => "End",
            5 => "PageUp",
            6 => "PageDown",
            else => return .ignore,
        },
        else => return .ignore,
    };
    return .{ .key = .{ .name = name, .mods = mods | @as(u8, @intFromBool(end == 'Z')) } };
}

fn number(parts: anytype) ?u16 {
    return std.fmt.parseInt(u16, parts.next() orelse return null, 10) catch null;
}

const Press = struct {
    id: i64,
    binding: u64,
    labels: ?u64,

    fn of(e: *Engine, id: i64) ?Press {
        if (id == 0) return null;
        const node = e.tree.get(id) orelse return null;
        var hash = std.hash.Wyhash.init(0);
        var labels = std.hash.Wyhash.init(0);
        var explicit = false;
        var cursor: ?*const Node = node;
        while (cursor) |current| : (cursor = current.parent) {
            hash.update(std.mem.asBytes(&current.instance));
            if (e.driver.terminal_binding) |binding| {
                const revision = binding(e, current.id);
                hash.update(std.mem.asBytes(&revision));
                explicit = explicit or revision != 0;
            }
            if (!explicit) {
                const label = current.props.al orelse "";
                labels.update(std.mem.asBytes(&label.len));
                labels.update(label);
            }
        }
        return .{ .id = id, .binding = hash.final(), .labels = if (explicit) null else labels.final() };
    }

    fn matches(press: ?Press, target: ?Press) bool {
        const before = press orelse return false;
        const after = target orelse return false;
        return before.id == after.id and before.binding == after.binding and before.labels == after.labels;
    }
};

const Point = struct { x: f32, y: f32 };
const Pointer = struct { target: ?Press, point: Point };

pub const Route = struct {
    engine: *Engine,
    grid: *screen.Screen,
    visible: *const bool,

    fn target(r: Route, presented: bool, m: Mouse) i64 {
        if (!r.visible.*) return 0;
        if (!presented) {
            // A release may arrive before a dirty tree can be shown. Recheck
            // its current cell using the same projection as the next frame.
            // The caller still requires a press on an earlier presented frame.
            r.grid.draw(r.engine.tree.root, 0);
        }
        return r.grid.targetAt(m.col - 1, m.row - 1);
    }
};

pub const Input = struct {
    bytes: [128]u8 = undefined,
    len: usize = 0,
    last_byte: f64 = 0,
    down: ?Press = null,
    context_down: ?Press = null,
    /// The app heard a pointer "down" without its "up".
    pointer_down: ?Pointer = null,
    cancel_pointer: bool = false,
    presented: bool = false,
    partial_presented: bool = false,
    held: ?Key = null,
    held_until: f64 = 0,
    /// The window was hidden since the last settle, even if shown again.
    cancel_hold: bool = false,
    /// A focus the engine or app asked for, applied outside its calls.
    focus_request: i64 = 0,
    /// The field that last heard "focus" without "blur" (0: none).
    field: i64 = 0,
    slider_commit: i64 = 0,
    control: enum { none, body, escape } = .none,

    pub fn invalidateClicks(i: *Input) void {
        i.down = null;
        i.context_down = null;
        i.invalidateFrame();
    }

    pub fn invalidateFrame(i: *Input) void {
        i.presented = false;
        i.partial_presented = false;
    }

    /// Safe inside an engine callback: a held key's release waits for the
    /// next settle, which runs before any other input.
    pub fn hide(i: *Input) void {
        i.invalidateClicks();
        i.cancel_pointer = i.pointer_down != null;
        i.cancel_hold = true;
        i.slider_commit = 0;
    }

    /// Backend.focus runs inside engine calls, so only note the request.
    pub fn requestFocus(i: *Input, id: i64) void {
        i.focus_request = id;
    }

    /// Backend.removed: a new node with this id must not inherit the focus.
    pub fn nodeRemoved(i: *Input, e: *Engine, id: i64) void {
        if (i.focus_request == id) i.focus_request = 0;
        if (i.down != null and i.down.?.id == id) i.down = null;
        if (i.context_down != null and i.context_down.?.id == id) i.context_down = null;
        if (i.slider_commit == id) i.slider_commit = 0;
        if (i.field == id) i.field = 0;
        if (e.focus.id == id) e.focus.id = 0;
    }

    /// Apply a focus request and tell fields of "blur" and "focus", as the
    /// desktop backends do. Those callbacks can move the focus again.
    pub fn settleFocus(i: *Input, e: *Engine) void {
        if (e.busy()) return;
        if (i.cancel_pointer) i.endPointer(e, 0, i.pointer_down.?.point);
        // Bounded so two fields that refocus each other can't stop the loop.
        for (0..8) |_| {
            const request = i.focus_request;
            i.focus_request = 0;
            if (request != 0) {
                e.paintNow(); // focusable() needs the current layout
                if (request != e.focus.id) if (e.tree.get(request)) |n| if (focus.focusable(&e.tree, n)) {
                    e.focus.id = request;
                    e.focus.visible = true;
                    focus.updateRing(&e.tree, &e.focus, e.platform) catch |err| log.err("focus ring: {s}", .{@errorName(err)});
                    e.tree.paint_dirty = true;
                    e.paintNow();
                };
            }
            const field = if (e.tree.get(e.focus.id)) |n| if (focus.isField(n) and focus.focusable(&e.tree, n)) n.id else 0 else 0;
            if (field == i.field) return;
            const old = i.field;
            i.field = 0;
            if (old != 0) {
                _ = e.event(old, "blur", "null");
            } else {
                i.field = field;
                _ = e.event(field, "focus", "null");
            }
        }
    }

    /// When silence next changes the input state, for the shell's wait.
    pub fn deadline(i: *const Input) ?f64 {
        var due: ?f64 = null;
        if (i.held != null) due = i.held_until;
        if (i.control != .none) due = @min(due orelse std.math.inf(f64), i.last_byte + control_ms);
        if (i.len != 0) due = @min(due orelse std.math.inf(f64), i.last_byte + sequence_ms);
        return due;
    }

    fn settleHeld(i: *Input, route: ?Route, now: f64) void {
        const cancelled = i.cancel_hold;
        i.cancel_hold = false;
        const key = i.held orelse return;
        const r = route orelse {
            i.held = null;
            return;
        };
        if (!cancelled and r.visible.* and i.held_until > now) return;
        i.held = null;
        sendKey(r.engine, key, false, false);
    }

    fn settle(i: *Input, route: ?Route, now: f64) void {
        i.settleHeld(route, now);
        if (route) |r| i.settleFocus(r.engine);
    }

    pub fn feed(i: *Input, route: ?Route, bytes: []const u8, now: f64) bool {
        i.settle(route, now);
        defer i.settle(route, now);
        if (bytes.len == 0) {
            // Only an empty read shows silence. Bytes that follow a stalled
            // frame may have been queued behind the sequence all along.
            if (now - i.last_byte >= control_ms) i.control = .none;
            i.process(route, now);
            return false;
        }
        i.last_byte = now;
        const quit_offset = oriel_tty_quit_offset(bytes.ptr, bytes.len);
        var remaining = bytes[0..quit_offset];
        while (remaining.len != 0) {
            if (i.len == i.bytes.len) i.len = 0;
            if (i.len == 0) i.partial_presented = i.presented;
            const take = @min(remaining.len, i.bytes.len - i.len);
            @memcpy(i.bytes[i.len..][0..take], remaining[0..take]);
            i.len += take;
            remaining = remaining[take..];
            i.process(route, now);
        }
        return quit_offset < bytes.len;
    }

    fn process(i: *Input, route: ?Route, now: f64) void {
        var start: usize = 0;
        while (start < i.len) {
            if (i.control != .none) {
                const byte = i.bytes[start];
                start += 1;
                if (byte == 7 or (byte == '\\' and i.control == .escape)) {
                    i.control = .none;
                } else {
                    i.control = if (byte == 27) .escape else .body;
                }
                continue;
            }
            const from_presented = i.presented and (start != 0 or i.partial_presented);
            const packet = decode(i.bytes[start..i.len], now - i.last_byte >= sequence_ms) orelse {
                i.partial_presented = from_presented;
                break;
            };
            start += packet.len;
            i.settle(route, now);
            const visible = if (route) |r| r.visible.* else false;
            switch (packet.event) {
                .control_string => i.control = .body,
                .key => |key| if (visible) i.handleKey(route.?, key, now),
                .mouse => |m| if (visible) i.handleMouse(route.?, m, from_presented and i.presented),
                .ignore => {},
            }
        }
        std.mem.copyForwards(u8, i.bytes[0 .. i.len - start], i.bytes[start..i.len]);
        i.len -= start;
    }

    fn handleKey(i: *Input, route: Route, k: Key, now: f64) void {
        const e = route.engine;
        if (i.adjustControl(route, k, now) or edit(e, k)) return;
        if (k.mods == 0) for (e.driver.terminal_hold_keys) |name| {
            if (!eql(u8, k.name, name)) continue;
            const stable: Key = .{ .name = name };
            const repeat = if (i.held) |previous| eql(u8, previous.name, stable.name) else false;
            if (!repeat) if (i.held) |old| {
                i.held = null;
                sendKey(e, old, false, false);
                if (!route.visible.*) return;
            };
            sendKey(e, stable, true, repeat);
            i.held = stable;
            i.held_until = now + hold_ms;
            return;
        };
        sendKey(e, k, true, false);
        sendKey(e, k, false, false);
    }

    fn adjustControl(i: *Input, route: Route, key: Key, now: f64) bool {
        const action = adjustment(key) orelse return false;
        const e = route.engine;
        const id = e.focus.id;
        const node = e.tree.get(id) orelse return false;
        if (!isAdjustable(node) or !focus.focusable(&e.tree, node)) return false;
        // Release the app's held key before consuming this one. Its
        // callback can hide the window, move focus or replace the control.
        i.cancel_hold = i.held != null;
        i.settleHeld(route, now);
        i.settleFocus(e);
        if (!route.visible.* or e.focus.id != id) return true;
        const current = e.tree.get(id) orelse return true;
        if (!isAdjustable(current) or !focus.focusable(&e.tree, current)) return true;

        if (current.kind == .select) {
            adjustSelect(e, current, key, action);
        } else {
            i.adjustSlider(route, current, action);
        }
        return true;
    }

    fn adjustSelect(e: *Engine, node: *const Node, key: Key, action: Adjustment) void {
        // In a list, down moves forward and up moves back.
        const direction: Adjustment = if (eql(u8, key.name, "ArrowDown"))
            .next
        else if (eql(u8, key.name, "ArrowUp"))
            .previous
        else
            action;
        const options = node.props.options orelse return;
        const selected = screen.selectedOption(node);
        const next = optionAfter(options.len, selected, direction) orelse return;
        if (selected != null and next == selected.?) return;
        const json = std.json.Stringify.valueAlloc(e.gpa, options[next][0], .{}) catch |err| {
            log.err("select edit dropped: {s}", .{@errorName(err)});
            return;
        };
        defer e.gpa.free(json);
        e.tree.paint_dirty = true;
        _ = e.event(node.id, "change", json);
    }

    fn adjustSlider(i: *Input, route: Route, node: *const Node, action: Adjustment) void {
        const e = route.engine;
        const id = node.id;
        const range = native.Range.of(node);
        const old = range.parse(screen.fieldValue(node));
        const next = sliderAfter(range, old, action);
        var old_buf: [64]u8 = undefined;
        var next_buf: [64]u8 = undefined;
        const value = range.text(&next_buf, next);
        if (eql(u8, value, range.text(&old_buf, old))) return;
        var storage: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&storage);
        std.json.Stringify.value(value, .{}, &writer) catch unreachable;
        i.slider_commit = id;
        e.tree.paint_dirty = true;
        _ = e.event(id, "input", writer.buffered());
        const commit = i.slider_commit;
        i.slider_commit = 0;
        if (commit != id or !route.visible.*) return;
        const updated = e.tree.get(id) orelse return;
        if (isAdjustable(updated) and updated.kind == .input and
            focus.focusable(&e.tree, updated) and eql(u8, screen.fieldValue(updated), value))
        {
            _ = e.event(id, "change", writer.buffered());
        }
    }

    fn handleMouse(i: *Input, route: Route, m: Mouse, from_presented: bool) void {
        const e = route.engine;
        const point: Point = .{
            .x = @as(f32, @floatFromInt(m.col - 1)) * screen.cell_width + screen.cell_width / 2,
            .y = @as(f32, @floatFromInt(m.row - 1)) * screen.cell_height + screen.cell_height / 2,
        };
        if (m.code == 64 or m.code == 65) {
            const hit = if (from_presented) e.tree.get(route.target(true, m)) else e.tree.hit(point.x, point.y);
            if (@import("../../native_ui/engine_core.zig").scrollerFor(hit, focus.firstScroller(&e.tree))) |scroll|
                _ = e.scrollBy(scroll, if (m.code == 64) -48 else 48);
            return;
        }
        if (m.code & 32 != 0) {
            if (!from_presented) return;
            const target = enabledTarget(e, route.target(true, m));
            sendPointer(e, target, "move", point.x, point.y);
            if (route.visible.* and i.presented)
                _ = e.event(enabledTarget(e, route.target(true, m)), "hover", "null");
            return;
        }
        if (m.code == 2) {
            if (!m.release) {
                i.context_down = if (from_presented) Press.of(e, contextTarget(e, enabledTarget(e, route.target(true, m)))) else null;
                return;
            }
            const pressed = i.context_down orelse return;
            i.context_down = null;
            const target = enabledTarget(e, route.target(i.presented, m));
            if (Press.matches(pressed, Press.of(e, contextTarget(e, target)))) {
                var payload: [64]u8 = undefined;
                const data = std.fmt.bufPrint(&payload, "[{d:.0},{d:.0}]", .{ point.x, point.y }) catch unreachable;
                _ = e.event(pressed.id, "contextmenu", data);
            }
            return;
        }
        if (m.code != 0) return;
        if (m.release) {
            i.releasePointer(route, m, point);
        } else if (from_presented) {
            // A duplicate down cannot start a second gesture before the up.
            if (i.pointer_down != null) return;
            const target = enabledTarget(e, route.target(true, m));
            i.down = Press.of(e, clickTarget(e, target));
            i.pointer_down = .{ .target = Press.of(e, target), .point = point };
            if (i.field != 0) {
                const inside = if (focus.focusTarget(&e.tree, target)) |n| n.id == i.field else false;
                if (!inside and e.focus.id == i.field) e.focus.id = 0;
            }
            sendPointer(e, target, "down", point.x, point.y);
        } else {
            i.down = null;
        }
    }

    fn releasePointer(i: *Input, route: Route, m: Mouse, point: Point) void {
        const pointer = i.pointer_down orelse return;
        const e = route.engine;
        const target = enabledTarget(e, route.target(i.presented, m));
        const pressed = i.down;
        const matches = Press.matches(pressed, Press.of(e, clickTarget(e, target)));
        // The control that heard down may be gone. A neutral up balances the
        // app's gesture without sending the event to its replacement.
        const raw = if (pointer.target) |original| original.id else 0;
        const owner = if (raw != 0 and Press.matches(pointer.target, Press.of(e, enabledTarget(e, raw)))) raw else 0;
        i.endPointer(e, owner, point);
        defer i.down = null;
        if (!matches or !route.visible.* or !Press.matches(pressed, i.down)) return;
        const updated = enabledTarget(e, route.target(i.presented, m));
        if (!Press.matches(pressed, Press.of(e, clickTarget(e, updated)))) return;

        const id = pressed.?.id;
        const adjustable = if (e.tree.get(id)) |n| isAdjustable(n) else false;
        if (adjustable and i.focus_request == 0) i.requestFocus(id);
        _ = e.event(id, "click", "0");
        // A focus requested by the app wins over native widget focus.
        if (!adjustable and route.visible.* and i.focus_request == 0 and Press.matches(pressed, Press.of(e, id))) {
            if (focus.focusTarget(&e.tree, id)) |n| {
                if (focus.isNative(n)) i.requestFocus(n.id);
            }
        }
    }

    fn endPointer(i: *Input, e: *Engine, id: i64, point: Point) void {
        i.pointer_down = null;
        i.cancel_pointer = false;
        sendPointer(e, id, "up", point.x, point.y);
    }
};

const Adjustment = enum { previous, next, first, last };

fn isAdjustable(n: *const Node) bool {
    return n.kind == .select or (n.kind == .input and n.props.range != null);
}

fn adjustment(key: Key) ?Adjustment {
    if (key.mods != 0) return null;
    if (eql(u8, key.name, "ArrowLeft") or eql(u8, key.name, "ArrowDown")) return .previous;
    if (eql(u8, key.name, "ArrowRight") or eql(u8, key.name, "ArrowUp")) return .next;
    if (eql(u8, key.name, "Home")) return .first;
    if (eql(u8, key.name, "End")) return .last;
    return null;
}

fn optionAfter(count: usize, selected: ?usize, action: Adjustment) ?usize {
    if (count == 0) return null;
    return switch (action) {
        .previous => if (selected) |index| index -| 1 else count - 1,
        .next => if (selected) |index| @min(index + 1, count - 1) else 0,
        .first => 0,
        .last => count - 1,
    };
}

fn sliderAfter(range: native.Range, old: f64, action: Adjustment) f64 {
    const next = switch (action) {
        .previous => old - range.step,
        .next => old + range.step,
        .first => range.min,
        .last => range.max,
    };
    return range.snap(std.math.clamp(next, range.min, range.max));
}

fn sendPointer(e: *Engine, id: i64, phase: []const u8, x: f32, y: f32) void {
    var buffer: [96]u8 = undefined;
    const payload = std.fmt.bufPrint(&buffer, "[\"{s}\",{d:.0},{d:.0},0]", .{ phase, x, y }) catch unreachable;
    _ = e.event(id, "pointer", payload);
}

fn enabledTarget(e: *Engine, id: i64) i64 {
    const node = e.tree.get(id) orelse return 0;
    return if (Node.disabledUp(node)) 0 else id;
}

fn clickTarget(e: *Engine, id: i64) i64 {
    if (id == 0) return 0;
    var cursor = e.tree.get(id);
    while (cursor) |node| : (cursor = node.parent) {
        if (node.props.click or node.props.ctl != null or focus.focusable(&e.tree, node)) return node.id;
    }
    return id;
}

/// A context gesture can move between descendants of an explicitly bound row.
fn contextTarget(e: *Engine, id: i64) i64 {
    const control = clickTarget(e, id);
    if (control != id) return control;
    const binding = e.driver.terminal_binding orelse return id;
    var cursor = e.tree.get(id);
    while (cursor) |node| : (cursor = node.parent) {
        if (binding(e, node.id) != 0) return node.id;
    }
    return id;
}

fn sendKey(e: *Engine, key: Key, down: bool, repeat: bool) void {
    var storage: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    std.json.Stringify.value(.{ key.name, key.mods, repeat }, .{}, &writer) catch return;
    _ = e.event(e.focus.id, if (down) "key" else "keyup", writer.buffered());
}

fn edit(e: *Engine, key: Key) bool {
    const n = e.tree.get(e.focus.id) orelse return false;
    if (!screen.isField(n) or n.props.ro or !focus.focusable(&e.tree, n)) return false;
    const backspace = eql(u8, key.name, "Backspace");
    const newline = n.kind == .textarea and eql(u8, key.name, "Enter");
    const text = if (newline) "\n" else key.name;
    if (!backspace and !newline) {
        const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return false;
        if (len != text.len or text[0] < ' ') return false;
    }
    const value = screen.fieldValue(n);
    var cut = value.len;
    if (backspace) {
        if (cut == 0) return true;
        cut -= 1;
        while (cut > 0 and value[cut] & 0xc0 == 0x80) cut -= 1;
    }
    const json = editedJson(e.gpa, value[0..cut], if (backspace) "" else text) catch |err| {
        log.err("field edit dropped: {s}", .{@errorName(err)});
        return true;
    };
    defer e.gpa.free(json);
    e.tree.paint_dirty = true;
    _ = e.event(n.id, "input", json);
    return true;
}

/// A field's new value as the "input" event's JSON string.
fn editedJson(gpa: std.mem.Allocator, kept: []const u8, added: []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, kept.len + added.len + 2);
    defer out.deinit();
    writeEdited(&out.writer, kept, added) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeEdited(w: *std.Io.Writer, kept: []const u8, added: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    try std.json.Stringify.encodeJsonStringChars(kept, .{}, w);
    try std.json.Stringify.encodeJsonStringChars(added, .{}, w);
    try w.writeByte('"');
}

test "VT input waits for a complete sequence" {
    try std.testing.expect(decode("\x1b[<0;5;", false) == null);
    const event = decode("\x1b[<0;5;9m", false).?.event.mouse;
    try std.testing.expect(event.release and event.col == 5 and event.row == 9);
    try std.testing.expectEqualStrings("Escape", decode("\x1b", true).?.event.key.name);
    try std.testing.expectEqualStrings("é", decode("é", false).?.event.key.name);
}

test "raw quit bytes interrupt a split escape sequence" {
    for ([_][]const u8{ "\x1b", "\x1b[<0;5", "\x1b]title", "\xc3" }) |prefix| {
        for ([_][]const u8{ "\x03", "\x04" }) |quit_byte| {
            var state: Input = .{};
            try std.testing.expect(!state.feed(null, prefix, 0));
            try std.testing.expect(state.feed(null, quit_byte, 5));
        }
    }
}

test "control strings stay framed across reads and long batches" {
    var input_state: Input = .{};
    try std.testing.expect(!input_state.feed(null, "\x1b]ignored", 0));
    try std.testing.expect(!input_state.feed(null, &([_]u8{'a'} ** 512), 10));
    try std.testing.expect(!input_state.feed(null, "\x1b", 20));
    try std.testing.expect(!input_state.feed(null, "\\", 30));
    try std.testing.expect(input_state.control == .none);
    try std.testing.expect(input_state.feed(null, "\x03", 40));
}

test "terminal keys accept alternate Home and End and mouse modifiers" {
    try std.testing.expectEqualStrings("Home", decode("\x1b[1~", false).?.event.key.name);
    try std.testing.expectEqualStrings("End", decode("\x1b[4~", false).?.event.key.name);
    try std.testing.expectEqual(@as(u8, 4), decode("\x1b[1;5D", false).?.event.key.mods);
    try std.testing.expectEqual(@as(u16, 0), decode("\x1b[<20;4;8M", false).?.event.mouse.code);
}

test "silence ends unfinished sequences but queued bytes continue them" {
    var i: Input = .{};
    try std.testing.expectEqual(@as(?f64, null), i.deadline());
    try std.testing.expect(!i.feed(null, "\x1b]never closed", 0));
    try std.testing.expectEqual(@as(?f64, control_ms), i.deadline());
    try std.testing.expect(!i.feed(null, "", control_ms - 1));
    try std.testing.expect(i.control == .body);
    // Bytes read late (after a stalled frame) still belong to the string.
    try std.testing.expect(!i.feed(null, "payload", 400));
    try std.testing.expect(i.control == .body);
    try std.testing.expect(!i.feed(null, "", 400 + control_ms));
    try std.testing.expect(i.control == .none);
    try std.testing.expectEqual(@as(?f64, null), i.deadline());

    try std.testing.expect(!i.feed(null, "\x1b[<0;", 1000));
    try std.testing.expectEqual(@as(?f64, 1000 + sequence_ms), i.deadline());
    try std.testing.expect(!i.feed(null, "", 1000 + sequence_ms - 1));
    try std.testing.expectEqual(@as(usize, 5), i.len);
    try std.testing.expect(!i.feed(null, "2;2M", 2000));
    try std.testing.expectEqual(@as(usize, 0), i.len);
    try std.testing.expect(!i.feed(null, "\x1b[<0;", 3000));
    try std.testing.expect(!i.feed(null, "", 3000 + sequence_ms));
    try std.testing.expectEqual(@as(usize, 0), i.len);
}

test "a field edit allocates only its value and survives allocation failure" {
    const check = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const json = try editedJson(gpa, "say \"hé", "\n");
            defer gpa.free(json);
            try std.testing.expectEqualStrings("\"say \\\"hé\\n\"", json);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, check, .{});
    // Longer than any fixed edit buffer.
    const long = "x" ** 5000;
    const json = try editedJson(std.testing.allocator, long, "y");
    defer std.testing.allocator.free(json);
    try std.testing.expectEqual(@as(usize, 5003), json.len);
}

test "terminal input balances gestures and commits native select and slider values" {
    if (!@import("build_options").zig_ui) return error.SkipZigTest;
    const zig_engine = @import("../../native_ui/engine_zig.zig");
    const Fixture = struct {
        input: Input = .{},
        changed: std.Io.Writer,
        binding: u64 = 1,
        downs: usize = 0,
        ups: usize = 0,
        up_id: i64 = 0,
        clicks: usize = 0,
        contexts: usize = 0,
        mutation: enum { none, remove_on_down, disable_on_up, hide_on_down } = .none,
        fn from(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn revision(e: *const Engine, id: i64) u64 {
            return if (e.tree.root.?.id == id) from(e.backend.ctx).binding else 0;
        }
        fn laid(ctx: *anyopaque) void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.input.invalidateFrame();
        }
        fn removed(ctx: *anyopaque, n: *Node) void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            if (n.id == f.input.slider_commit) f.input.slider_commit = 0;
        }
        fn timer(_: *anyopaque, _: *Engine, _: u32, _: u32) void {}
        fn invoke(_: *anyopaque, _: *Engine, _: u32, _: []const u8, _: []const u8) void {}
        fn focused(ctx: *anyopaque, n: *Node) void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.input.requestFocus(n.id);
        }
        fn boot(_: *Engine) !void {}
        fn event(e: *Engine, id: i64, kind: []const u8, data: []const u8) bool {
            const f = from(e.backend.ctx);
            if (eql(u8, kind, "click")) f.clicks += 1;
            if (eql(u8, kind, "contextmenu")) f.contexts += 1;
            if (eql(u8, kind, "pointer")) {
                if (std.mem.startsWith(u8, data, "[\"down\"")) {
                    f.downs += 1;
                    if (f.mutation == .remove_on_down) e.tree.destroy(id);
                    if (f.mutation == .hide_on_down) f.input.hide();
                }
                if (std.mem.startsWith(u8, data, "[\"up\"")) {
                    f.ups += 1;
                    f.up_id = id;
                    if (id != 0 and f.mutation == .disable_on_up) e.tree.get(id).?.props.dis = true;
                }
            }
            for ([_][]const u8{ "key", "keyup", "input", "change" }) |name| {
                if (eql(u8, kind, name)) f.changed.print("{s}:{s}\n", .{ kind, data }) catch unreachable;
            }
            return false;
        }
    };
    const View = @import("../../native_ui/ui.zig").View(
        \\<column id="root">
        \\  <select id="mode" value="a" width="80" height="16">
        \\    <option value="a">Alpha</option><option value="b">Beta</option>
        \\  </select>
        \\  <slider id="range" min="2" max="3" step="0.25" value="2" width="80" height="16" />
        \\</column>
    );
    const gpa = std.testing.allocator;
    const grid = try gpa.create(screen.Screen);
    defer gpa.destroy(grid);
    grid.* = .{ .cols = 12, .rows = 4 };
    var events: [512]u8 = undefined;
    var f: Fixture = .{ .changed = .fixed(&events) };
    const saved = zig_engine.configured_driver;
    defer zig_engine.configured_driver = saved;
    zig_engine.configured_driver = .{ .boot = Fixture.boot, .event = Fixture.event, .terminal_hold_keys = &.{"ArrowLeft"}, .terminal_binding = Fixture.revision };
    const e = try Engine.create(gpa, .{
        .ctx = &f,
        .measure = screen.measure,
        .laid_out = Fixture.laid,
        .removed = Fixture.removed,
        .add_timer = Fixture.timer,
        .invoke = Fixture.invoke,
        .focus = Fixture.focused,
    }, &.{}, "{}", "main", "controls.oriel", grid.width(), grid.height());
    defer e.destroy();
    try View.prepare(&e.tree, 100);
    const root = try View.mount(&e.tree, 1, 100, &.{});
    e.tree.root = e.tree.get(root);
    e.paintNow();
    const mode = View.id("mode", 1);
    const slider = View.id("range", 1);
    const visible = true;
    const route: Route = .{ .engine = e, .grid = grid, .visible = &visible };
    try std.testing.expect(!f.input.feed(route, "\x1b[D", 0));
    try std.testing.expect(f.input.held != null);

    grid.draw(e.tree.root, 0);
    f.input.presented = true;
    try std.testing.expect(!f.input.feed(route, "\x1b[<0;2;1M\x1b[<0;2;1m\x1b[B", 5));
    try std.testing.expectEqual(mode, e.focus.id);
    try std.testing.expectEqualStrings("b", screen.fieldValue(e.tree.get(mode).?));
    try std.testing.expect(f.input.held == null);

    // Tab is still routed through the engine. Right steps the slider and End
    // clamps at the bound. Another Right produces no value event.
    try std.testing.expect(!f.input.feed(route, "\t\x1b[C\x1b[F\x1b[C", 10));
    try std.testing.expectEqual(slider, e.focus.id);
    try std.testing.expectEqualStrings("3", screen.fieldValue(e.tree.get(slider).?));
    try std.testing.expectEqualStrings(
        "key:[\"ArrowLeft\",0,false]\nkeyup:[\"ArrowLeft\",0,false]\nchange:\"b\"\n" ++
            "key:[\"Tab\",0,false]\nkeyup:[\"Tab\",0,false]\n" ++
            "input:\"2.25\"\nchange:\"2.25\"\ninput:\"3\"\nchange:\"3\"\n",
        f.changed.buffered(),
    );

    const down = "\x1b[<0;2;1M";
    const up = "\x1b[<0;2;1m";
    const right_down = "\x1b[<2;2;1M";
    const right_up = "\x1b[<2;2;1m";
    const click_count = f.clicks;

    // An unchanged binding survives a dirty repaint and label edit.
    grid.draw(e.tree.root, 0);
    f.input.presented = true;
    try std.testing.expect(!f.input.feed(route, down, 20));
    grid.draw(e.tree.root, 0);
    f.input.presented = true;
    try std.testing.expect(!f.input.feed(route, right_down, 20));
    try e.tree.setBound(mode, .label, "new label");
    e.tree.paint_dirty = true;
    e.paintNow();
    try std.testing.expect(!f.input.feed(route, right_up ++ up, 21));
    try std.testing.expectEqual(click_count + 1, f.clicks);
    try std.testing.expectEqual(@as(usize, 1), f.contexts);
    try std.testing.expectEqual(mode, f.up_id);

    // The same label and node can now refer to a different action.
    grid.draw(e.tree.root, 0);
    f.input.presented = true;
    try std.testing.expect(!f.input.feed(route, down ++ right_down, 22));
    f.binding += 1;
    try std.testing.expect(!f.input.feed(route, up ++ right_up, 23));
    try std.testing.expectEqual(click_count + 1, f.clicks);
    try std.testing.expectEqual(@as(usize, 1), f.contexts);
    try std.testing.expectEqual(@as(i64, 0), f.up_id);

    // With no explicit identity, an accessible label change on a reused
    // ancestor cancels both gestures, even if the driver has a lookup.
    f.binding = 0;
    for ([_]?*const fn (*const Engine, i64) u64{ Fixture.revision, null }, [_][]const u8{ "another action", "third action" }) |binding, label| {
        e.driver.terminal_binding = binding;
        grid.draw(e.tree.root, 0);
        f.input.presented = true;
        try std.testing.expect(!f.input.feed(route, down ++ right_down, 23));
        try e.tree.setBound(root, .label, label);
        f.input.invalidateFrame();
        try std.testing.expect(!f.input.feed(route, up ++ right_up, 23));
        try std.testing.expectEqual(click_count + 1, f.clicks);
        try std.testing.expectEqual(@as(usize, 1), f.contexts);
        try std.testing.expectEqual(@as(i64, 0), f.up_id);
    }

    // Stray releases cannot activate anything. A fresh gesture on the same
    // presented action works when its fallback label stays unchanged.
    grid.draw(e.tree.root, 0);
    f.input.presented = true;
    try std.testing.expect(!f.input.feed(route, up ++ right_up, 23));
    try std.testing.expectEqual(click_count + 1, f.clicks);
    try std.testing.expect(!f.input.feed(route, down ++ right_down ++ right_up ++ up, 23));
    try std.testing.expectEqual(click_count + 2, f.clicks);
    try std.testing.expectEqual(@as(usize, 2), f.contexts);
    try std.testing.expectEqual(mode, f.up_id);
    try std.testing.expectEqual(f.downs, f.ups);

    // A packet split across frames cannot arm a press.
    grid.draw(e.tree.root, 0);
    f.input.presented = true;
    const presses = f.downs;
    try std.testing.expect(!f.input.feed(route, down[0..5], 24));
    f.input.invalidateFrame();
    f.input.presented = true;
    try std.testing.expect(!f.input.feed(route, down[5..] ++ up, 25));
    try std.testing.expectEqual(presses, f.downs);

    // Disabling on up suppresses activation without delivering an extra up.
    f.mutation = .disable_on_up;
    try std.testing.expect(!f.input.feed(route, down ++ up ++ up, 26));
    try std.testing.expectEqual(click_count + 2, f.clicks);
    try std.testing.expectEqual(f.downs, f.ups);
    e.tree.get(mode).?.props.dis = false;

    // Removal in down invalidates the frame for all later packets in this read.
    f.mutation = .remove_on_down;
    grid.draw(e.tree.root, 0);
    f.input.presented = true;
    try std.testing.expect(!f.input.feed(route, down ++ up ++ down ++ up, 27));
    try std.testing.expectEqual(click_count + 2, f.clicks);
    try std.testing.expectEqual(presses + 2, f.downs);
    try std.testing.expectEqual(f.downs, f.ups);
    try std.testing.expectEqual(@as(i64, 0), f.up_id);

    // Hiding inside down settles a neutral up even without a physical release.
    f.mutation = .hide_on_down;
    grid.draw(e.tree.root, 0);
    f.input.presented = true;
    try std.testing.expect(!f.input.feed(route, down, 28));
    try std.testing.expectEqual(presses + 3, f.downs);
    try std.testing.expectEqual(f.downs, f.ups);
    try std.testing.expectEqual(@as(i64, 0), f.up_id);
}
