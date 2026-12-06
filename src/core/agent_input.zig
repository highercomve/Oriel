//! What the dev agent's input commands (`click`, `hover`, `type`, `press`)
//! share between a connection thread and the native renderer's UI thread
//! (docs/agent.md, "The native renderer"): the plan the page answers with,
//! the input handed to the engine, what it answers, the errors and the
//! reply the CLI gets. Pure: no GTK, no engine, so it is tested everywhere.
//!
//! Used only by agent.zig (development builds) and the code it starts, so a
//! production build never contains any of it.

const std = @import("std");

/// The methods that act through the engine's own input (a click is a
/// pointer press, release and click on the node there, typing goes to the
/// field's widget) instead of synthetic DOM events.
pub const methods = [_][]const u8{ "click", "hover", "type", "press" };

pub fn isInputMethod(method: []const u8) bool {
    for (methods) |m| if (std.mem.eql(u8, m, method)) return true;
    return false;
}

/// The page's answer to an input method (agent_runtime.js `native_*`): which
/// element the ref or selector found, as the engine knows it, and where.
pub const Plan = struct {
    /// The element's own node in the engine's tree (what the page's events
    /// are sent to).
    id: i64 = 0,
    /// The centre of its box, in the window's coordinates (CSS px), after
    /// the page scrolled it into view.
    x: f32 = 0,
    y: f32 = 0,
    /// `button "Save"`: the element as the outline names it.
    target: []const u8 = "",
};

pub fn parsePlan(arena: std.mem.Allocator, json: []const u8) !Plan {
    return std.json.parseFromSliceLeaky(Plan, arena, json, .{ .ignore_unknown_fields = true });
}

/// Modifier bits as the engine's key events carry them (the native
/// runtime's keyEvent).
pub const Mods = struct {
    pub const shift: u8 = 1;
    pub const control: u8 = 2;
    pub const alt: u8 = 4;
    pub const meta: u8 = 8;
};

pub const Key = struct {
    /// `Enter`, `Tab`, `a`, `ArrowLeft`: what a KeyboardEvent's `key` holds.
    name: []const u8,
    mods: u8 = 0,

    /// The text the key types, when it types: a single character without
    /// Control, Alt or Meta (Shift only changes the case the caller gave).
    pub fn text(k: Key) ?[]const u8 {
        if (k.name.len == 0 or k.mods & (Mods.control | Mods.alt | Mods.meta) != 0) return null;
        const len = std.unicode.utf8ByteSequenceLength(k.name[0]) catch return null;
        if (len != k.name.len) return null;
        _ = std.unicode.utf8Decode(k.name) catch return null;
        return k.name;
    }
};

pub const KeyError = error{ EmptyKey, UnknownModifier, KeyTooLong };

/// The longest key name (`ArrowRight`, `MediaPlayPause`): the engine's key
/// event carries it in a small buffer.
const max_key_name = 32;

/// `Enter`, `Control+a`, `Shift+Tab`, `Meta+k`, `Control+Shift+ArrowLeft`,
/// `Shift++`: modifiers joined by `+`, the key last. The same forms the web
/// view's `press` takes (agent_runtime.js), with `Space`, `Esc` and `Return`
/// for the keys a KeyboardEvent calls " ", "Escape" and "Enter".
pub fn parseKey(spec: []const u8) KeyError!Key {
    if (spec.len == 0) return error.EmptyKey;
    // Where the key starts: after the last separator, but a trailing "+" is
    // the plus key when a separator comes before it ("Shift++").
    const key_start: usize = if (spec.len == 1)
        0
    else if (spec[spec.len - 1] == '+')
        (if (spec[spec.len - 2] == '+') spec.len - 1 else return error.EmptyKey)
    else if (std.mem.lastIndexOfScalar(u8, spec, '+')) |i|
        i + 1
    else
        0;
    const name = alias(spec[key_start..]);
    if (name.len > max_key_name) return error.KeyTooLong;
    var mods: u8 = 0;
    if (key_start > 0) {
        var it = std.mem.splitScalar(u8, spec[0 .. key_start - 1], '+');
        while (it.next()) |part| mods |= try modifier(part);
    }
    return .{ .name = name, .mods = mods };
}

fn alias(name: []const u8) []const u8 {
    const names = [_][2][]const u8{ .{ "space", " " }, .{ "esc", "Escape" }, .{ "return", "Enter" } };
    var buf: [8]u8 = undefined;
    if (name.len > buf.len) return name;
    const lower = std.ascii.lowerString(&buf, name);
    for (names) |n| if (std.mem.eql(u8, lower, n[0])) return n[1];
    return name;
}

fn modifier(part: []const u8) KeyError!u8 {
    var buf: [8]u8 = undefined;
    if (part.len == 0 or part.len > buf.len) return error.UnknownModifier;
    const lower = std.ascii.lowerString(&buf, part);
    if (std.mem.eql(u8, lower, "control") or std.mem.eql(u8, lower, "ctrl")) return Mods.control;
    if (std.mem.eql(u8, lower, "shift")) return Mods.shift;
    if (std.mem.eql(u8, lower, "alt")) return Mods.alt;
    if (std.mem.eql(u8, lower, "meta") or std.mem.eql(u8, lower, "cmd")) return Mods.meta;
    return error.UnknownModifier;
}

/// The data of the engine's key events, as the window's own handlers send
/// them (gtk.zig keyDown, keyUp): `[key, modifiers, repeat]` for a keydown
/// (never a repeat here), `[key, modifiers]` for a keyup. The caller frees it.
pub fn keyJson(gpa: std.mem.Allocator, name: []const u8, mods: u8, down: bool) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeByte('[') catch return error.OutOfMemory;
    std.json.Stringify.value(name, .{}, w) catch return error.OutOfMemory;
    w.print(",{d}{s}]", .{ mods, if (down) ",false" else "" }) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// What the UI thread does (src/native_ui/gtk.zig `agentInput`). Strings are
/// borrowed for the call.
pub const Input = union(enum) {
    /// A press and release at a point, `count` times (the native renderer
    /// never fires `dblclick`: a double click is two clicks). `target` is
    /// the node the page meant, to tell whether something covers it.
    click: struct { x: f32, y: f32, count: u8 = 1, target: i64 = 0 },
    hover: struct { x: f32, y: f32 },
    /// Text typed into the field that is node `id`, a key at a time.
    text: struct { id: i64, text: []const u8 },
    /// One key (and its modifiers) for the page and the focused field.
    key: struct { id: i64, name: []const u8, mods: u8 },
};

/// What the UI thread answers (as JSON through the agent's slots).
pub const Outcome = struct {
    /// What a click really hit, when it wasn't the target: `text "Cookie
    /// banner"`.
    covered: ?[]const u8 = null,
    /// The field's text after typing.
    value: ?[]const u8 = null,
    /// The page took the key (its keydown prevented the default).
    prevented: bool = false,
};

pub fn parseOutcome(arena: std.mem.Allocator, json: []const u8) !Outcome {
    return std.json.parseFromSliceLeaky(Outcome, arena, json, .{ .ignore_unknown_fields = true });
}

/// Why an input couldn't be done: the agent's error text for each.
pub const Failure = error{
    /// The window has no page yet (it hasn't started, or is closing).
    NoPage,
    /// The native renderer's window isn't there any more.
    NoWindow,
    /// Text that isn't UTF-8.
    BadText,
    ReadOnly,
    Disabled,
    /// A select or a date: the platform's own popup.
    NeedsFill,
    /// The page's coordinates were not numbers.
    BadPoint,
};

pub fn message(err: Failure) []const u8 {
    return switch (err) {
        error.NoPage => "the window's page isn't running (yet)",
        error.NoWindow => "the window is gone",
        error.BadText => "the text isn't valid UTF-8",
        error.ReadOnly => "the field is read-only",
        error.Disabled => "the target is disabled",
        error.NeedsFill => "a select and a date field open a popup of the system's: set them with fill",
        error.BadPoint => "the element has no position in the window",
    };
}

/// The reply for `method`, from the plan the page made and what the engine
/// did: the same objects the web view's methods answer (docs/agent.md).
pub fn reply(arena: std.mem.Allocator, method: []const u8, key_spec: []const u8, plan: Plan, outcome: Outcome) ![]const u8 {
    if (std.mem.eql(u8, method, "click"))
        return std.json.Stringify.valueAlloc(arena, .{ .clicked = plan.target, .covered = outcome.covered }, .{});
    if (std.mem.eql(u8, method, "hover"))
        return std.json.Stringify.valueAlloc(arena, .{ .hovered = plan.target }, .{});
    if (std.mem.eql(u8, method, "type"))
        return std.json.Stringify.valueAlloc(arena, .{ .typed = plan.target, .value = outcome.value }, .{});
    return std.json.Stringify.valueAlloc(arena, .{ .pressed = key_spec, .on = plan.target, .defaultPrevented = outcome.prevented }, .{});
}

test "parseKey: the forms press takes" {
    const k = try parseKey("Enter");
    try std.testing.expectEqualStrings("Enter", k.name);
    try std.testing.expectEqual(@as(u8, 0), k.mods);

    const sel = try parseKey("Control+a");
    try std.testing.expectEqualStrings("a", sel.name);
    try std.testing.expectEqual(Mods.control, sel.mods);

    const back = try parseKey("Shift+Tab");
    try std.testing.expectEqualStrings("Tab", back.name);
    try std.testing.expectEqual(Mods.shift, back.mods);

    const many = try parseKey("ctrl+SHIFT+Alt+Meta+ArrowLeft");
    try std.testing.expectEqualStrings("ArrowLeft", many.name);
    try std.testing.expectEqual(Mods.control | Mods.shift | Mods.alt | Mods.meta, many.mods);
    try std.testing.expectEqual(Mods.meta, (try parseKey("cmd+k")).mods);
}

test "parseKey: the plus key, and what isn't a key" {
    const plus = try parseKey("+");
    try std.testing.expectEqualStrings("+", plus.name);
    try std.testing.expectEqual(@as(u8, 0), plus.mods);
    const chord = try parseKey("Shift++");
    try std.testing.expectEqualStrings("+", chord.name);
    try std.testing.expectEqual(Mods.shift, chord.mods);

    try std.testing.expectError(error.EmptyKey, parseKey(""));
    try std.testing.expectError(error.EmptyKey, parseKey("Control+"));
    try std.testing.expectError(error.UnknownModifier, parseKey("Hyper+a"));
    try std.testing.expectError(error.UnknownModifier, parseKey("+Shift+a"));
}

test "parseKey: the names a person would write" {
    try std.testing.expectEqualStrings(" ", (try parseKey("Space")).name);
    try std.testing.expectEqualStrings(" ", (try parseKey("Control+space")).name);
    try std.testing.expectEqualStrings("Escape", (try parseKey("esc")).name);
    try std.testing.expectEqualStrings("Enter", (try parseKey("Return")).name);
    try std.testing.expectEqualStrings("Escape", (try parseKey("Escape")).name);
    // An alias is the whole name: these are names of their own.
    try std.testing.expectEqualStrings("Spacebar", (try parseKey("Spacebar")).name);
    try std.testing.expectError(error.KeyTooLong, parseKey("Shift+ThisIsNotAKeyNameThatAnyKeyboardHas"));
}

test "Key.text: single characters type, chords and named keys don't" {
    try std.testing.expectEqualStrings("a", (try parseKey("a")).text().?);
    try std.testing.expectEqualStrings("A", (try parseKey("Shift+A")).text().?);
    try std.testing.expectEqualStrings("é", (try parseKey("é")).text().?);
    try std.testing.expectEqualStrings(" ", (try parseKey("Space")).text().?);
    try std.testing.expect((try parseKey("Control+Space")).text() == null);
    try std.testing.expect((try parseKey("Control+a")).text() == null);
    try std.testing.expect((try parseKey("Meta+k")).text() == null);
    try std.testing.expect((try parseKey("Enter")).text() == null);
    try std.testing.expect((try parseKey("ArrowLeft")).text() == null);
    // Two characters are a name, not text.
    try std.testing.expect((Key{ .name = "ab" }).text() == null);
    // A truncated sequence is not a character.
    try std.testing.expect((Key{ .name = "\xc3" }).text() == null);
}

test "keyJson: the engine's key event data, keys escaped" {
    const gpa = std.testing.allocator;
    const down = try keyJson(gpa, "a", Mods.control | Mods.shift, true);
    defer gpa.free(down);
    try std.testing.expectEqualStrings("[\"a\",3,false]", down);
    const up = try keyJson(gpa, "ArrowLeft", 0, false);
    defer gpa.free(up);
    try std.testing.expectEqualStrings("[\"ArrowLeft\",0]", up);
    const odd = try keyJson(gpa, "\"\\é", 0, true);
    defer gpa.free(odd);
    try std.testing.expectEqualStrings("[\"\\\"\\\\é\",0,false]", odd);
}

fn keyJsonAllocates(gpa: std.mem.Allocator) !void {
    gpa.free(try keyJson(gpa, "Shift+Tab is not a name but any text goes", 15, true));
}

test "keyJson fails cleanly when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, keyJsonAllocates, .{});
}

test "the input methods" {
    for ([_][]const u8{ "click", "hover", "type", "press" }) |m| try std.testing.expect(isInputMethod(m));
    for ([_][]const u8{ "fill", "snapshot", "scroll", "", "Click" }) |m| try std.testing.expect(!isInputMethod(m));
}

test "parsePlan: the page's answer, with defaults for what it leaves out" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const plan = try parsePlan(arena_state.allocator(), "{\"id\":1073741830,\"x\":120.5,\"y\":64,\"target\":\"button \\\"Save\\\"\",\"extra\":true}");
    try std.testing.expectEqual(@as(i64, 1073741830), plan.id);
    try std.testing.expectEqual(@as(f32, 120.5), plan.x);
    try std.testing.expectEqual(@as(f32, 64), plan.y);
    try std.testing.expectEqualStrings("button \"Save\"", plan.target);
    const bare = try parsePlan(arena_state.allocator(), "{}");
    try std.testing.expectEqualStrings("", bare.target);
    // A page that answers something else is an error, not a plan.
    try std.testing.expectError(error.UnexpectedToken, parsePlan(arena_state.allocator(), "\"nope\""));
}

test "parseOutcome: what the UI thread answers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const o = try parseOutcome(arena_state.allocator(), "{\"covered\":\"text \\\"Cookies\\\"\",\"prevented\":true}");
    try std.testing.expectEqualStrings("text \"Cookies\"", o.covered.?);
    try std.testing.expect(o.value == null);
    try std.testing.expect(o.prevented);
}

test "message: every failure has a sentence" {
    inline for (@typeInfo(Failure).error_set.?) |e| {
        const text = message(@field(Failure, e.name));
        try std.testing.expect(text.len > 10);
    }
}

fn replyFor(arena: std.mem.Allocator, method: []const u8) ![]const u8 {
    const plan: Plan = .{ .id = 7, .x = 1, .y = 2, .target = "textbox \"Title\"" };
    const outcome: Outcome = .{ .covered = "text \"Cookies\"", .value = "Gro\"ceries", .prevented = true };
    return reply(arena, method, "Control+a", plan, outcome);
}

test "reply: the objects the web view's methods answer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("{\"clicked\":\"textbox \\\"Title\\\"\",\"covered\":\"text \\\"Cookies\\\"\"}", try replyFor(a, "click"));
    try std.testing.expectEqualStrings("{\"hovered\":\"textbox \\\"Title\\\"\"}", try replyFor(a, "hover"));
    try std.testing.expectEqualStrings("{\"typed\":\"textbox \\\"Title\\\"\",\"value\":\"Gro\\\"ceries\"}", try replyFor(a, "type"));
    try std.testing.expectEqualStrings("{\"pressed\":\"Control+a\",\"on\":\"textbox \\\"Title\\\"\",\"defaultPrevented\":true}", try replyFor(a, "press"));
    // Nothing covering it: null, as the web view says.
    const plain = try reply(a, "click", "", .{ .target = "button \"Save\"" }, .{});
    try std.testing.expectEqualStrings("{\"clicked\":\"button \\\"Save\\\"\",\"covered\":null}", plain);
}

fn replyAllocates(allocator: std.mem.Allocator, method: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try replyFor(arena_state.allocator(), method);
}

test "reply and parsing fail cleanly when memory runs out" {
    for (methods) |m| try std.testing.checkAllAllocationFailures(std.testing.allocator, replyAllocates, .{m});
    const Parse = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            _ = try parsePlan(arena_state.allocator(), "{\"id\":9,\"x\":1,\"y\":2,\"target\":\"link \\\"Docs\\\"\"}");
            _ = try parseOutcome(arena_state.allocator(), "{\"value\":\"x\"}");
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Parse.run, .{});
}
