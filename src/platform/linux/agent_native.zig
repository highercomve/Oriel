//! The dev agent's hands in a native-renderer window (-Dnative_ui, Linux;
//! src/core/agent.zig): clicks, hovers, keys and typed text as the engine's
//! own input (src/native_ui/gtk.zig `agentInput`), and `eval` of an
//! expression in the page. The engine, the tree and the GTK widgets belong
//! to the main thread, so each call is posted there and answers through the
//! agent's slots (`agent.complete`) when it ran. Development builds only.

const std = @import("std");
const heap = @import("../../core/heap.zig");
const internal = @import("../../core/internal.zig");
const platform = @import("../platform.zig");
const agent = @import("../../core/agent.zig");
const input = @import("../../core/agent_input.zig");
const native_gtk = @import("../../native_ui/gtk.zig");
const Engine = @import("../../native_ui/engine.zig").Engine;

pub const supported = true;

/// What to do on the main thread; every slice is owned by the task.
const Work = union(enum) {
    input: input.Input,
    /// A script that answers the slot itself once it ran (`eval`).
    script: [:0]u8,
};

const Task = struct {
    id: u32,
    label: [:0]u8,
    work: Work,
    /// The string `work.input`'s text or key borrows from.
    text: ?[]u8 = null,

    fn destroy(t: *Task) void {
        heap.gpa.free(t.label);
        switch (t.work) {
            .script => |s| heap.gpa.free(s),
            .input => {},
        }
        if (t.text) |x| heap.gpa.free(x);
        heap.gpa.destroy(t);
    }
};

/// Do `in` in window `label`; the answer goes to `agent.complete(id, ...)`
/// (an `input.Outcome` as JSON). Any thread.
pub fn run(id: u32, label: []const u8, in: input.Input) !void {
    const label_z = try heap.gpa.dupeZ(u8, label);
    errdefer heap.gpa.free(label_z);
    const owned: ?[]u8 = switch (in) {
        .text => |t| try heap.gpa.dupe(u8, t.text),
        .key => |k| try heap.gpa.dupe(u8, k.name),
        else => null,
    };
    errdefer if (owned) |o| heap.gpa.free(o);
    var work: Work = .{ .input = in };
    if (owned) |o| switch (work.input) {
        .text => |*t| t.text = o,
        .key => |*k| k.name = o,
        else => {},
    };
    try post(.{ .id = id, .label = label_z, .work = work, .text = owned });
}

/// Run `script` in window `label`'s page. It answers the slot `id` itself;
/// when it doesn't compile or throws before it can, the slot is answered
/// with that. `script` must end with `true`. Any thread.
pub fn evalChecked(id: u32, label: []const u8, script: []const u8) !void {
    const label_z = try heap.gpa.dupeZ(u8, label);
    errdefer heap.gpa.free(label_z);
    const script_z = try heap.gpa.dupeZ(u8, script);
    errdefer heap.gpa.free(script_z);
    try post(.{ .id = id, .label = label_z, .work = .{ .script = script_z } });
}

fn post(task: Task) !void {
    const t = try heap.gpa.create(Task);
    t.* = task;
    platform.dispatchWithCleanup(&start, t, &drop);
}

fn drop(p: ?*anyopaque) void {
    const t: *Task = @ptrCast(@alignCast(p.?));
    agent.complete(t.id, false, "\"the app is shutting down\"");
    t.destroy();
}

/// The native engine of window `label` (main thread).
fn engineOf(label: []const u8) ?*anyopaque {
    internal.ensureWindowsMutex();
    internal.windows_mutex.lock();
    defer internal.windows_mutex.unlock();
    for (internal.windows_list.items) |w| if (std.mem.eql(u8, w.label, label)) return w.handle.native;
    return null;
}

fn start(p: ?*anyopaque) void {
    const t: *Task = @ptrCast(@alignCast(p.?));
    defer t.destroy();
    // The page may close windows from inside a call: the engine is looked
    // up now and not kept.
    const engine = engineOf(t.label) orelse return fail(t, input.message(error.NoWindow));
    switch (t.work) {
        .input => |in| doInput(t, engine, in),
        .script => |script| {
            // Compiled .oriel views (-Dzig_ui): no page, no JavaScript.
            if (comptime !@hasDecl(Engine, "evalChecked"))
                return fail(t, "this app draws compiled .oriel views: it has no page to run JavaScript in");
            const e: *Engine = @ptrCast(@alignCast(engine));
            if (!e.booted) return fail(t, input.message(error.NoPage));
            if (!e.evalChecked(script)) fail(t, "the expression didn't run: it doesn't compile or threw before it started (the error is in `oriel agent logs --app-log`)");
        },
    }
}

fn doInput(t: *Task, engine: *anyopaque, in: input.Input) void {
    var arena_state = std.heap.ArenaAllocator.init(heap.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const outcome = native_gtk.agentInput(arena, engine, in) catch |err| return switch (err) {
        error.OutOfMemory => fail(t, "out of memory"),
        else => |failure| fail(t, input.message(failure)),
    };
    const json = std.json.Stringify.valueAlloc(arena, outcome, .{}) catch return fail(t, "out of memory");
    agent.complete(t.id, true, json);
}

/// Answer the slot with an error: `text` is a plain sentence.
fn fail(t: *const Task, text: []const u8) void {
    var buf: [512]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "{f}", .{std.json.fmt(text, .{})}) catch "\"failed\"";
    agent.complete(t.id, false, json);
}
