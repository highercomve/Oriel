//! A single Oriel window backed by the process's terminal.
const std = @import("std");
const is_windows = @import("builtin").os.tag == .windows;
const App = @import("../../core/App.zig");
const app_log = @import("../../core/log.zig");
const internal = @import("../../core/internal.zig");
const ipc = @import("../../core/ipc.zig");
const security = @import("../../core/security.zig");
const native_commands = @import("../../core/native_commands.zig");
const heap = @import("../../core/heap.zig");
const engine = @import("../../native_ui/engine.zig");
const core = @import("../../native_ui/engine_core.zig");
const Engine = engine.Engine;
const screen = @import("screen.zig");
const input = @import("input.zig");
const log = app_log.presenterScoped(.terminal);

/// 0 once open, or the step that failed (`openError`) and the system's code.
extern fn oriel_tty_open(os_error: *c_int) c_int;
extern fn oriel_tty_close() void;
extern fn oriel_tty_restore() c_int;
extern fn oriel_tty_size(*[2]u16) c_int;
extern fn oriel_tty_read(*[64]u8, c_int) c_int;
extern fn oriel_tty_signal_status() c_int;
extern fn oriel_tty_wake() void;
extern fn oriel_tty_size_events() c_int;
extern fn oriel_tty_write([*]const u8, usize, c_int) Write;
extern fn oriel_tty_report_stderr([*]const u8, usize) c_int;

/// From `quit` on, the shell has to read the input before more is written.
const Write = enum(c_int) { failed, done, quit, input_closed, stage_full, stage_no_memory };

pub const Mutex = struct {
    value: std.Io.Mutex = .init,
    pub fn init() Mutex {
        return .{};
    }
    pub fn lock(m: *Mutex) void {
        std.Io.Threaded.mutexLock(&m.value);
    }
    pub fn unlock(m: *Mutex) void {
        std.Io.Threaded.mutexUnlock(&m.value);
    }
};

/// Tasks, worker replies, quits, signals and resizes wake an idle wait. Only a
/// terminal that doesn't report its resizes is asked for its size this often:
/// a resize shows within about three frames, for 0.02% of a core when idle.
const size_poll_ms = 50;
/// State that changed too late for this turn of the loop waits this long.
const retry_ms = 10;
const frame_ms = 1000.0 / 60.0;
/// A frame this slow to write was waiting for the terminal.
const stall_ms = 50;

const Timer = struct { id: u32, due: f64 };
const Surface = struct {
    /// Owns this surface, its engine and its timers.
    gpa: std.mem.Allocator = gpa,
    grid: screen.Screen,
    engine: *Engine = undefined,
    timers: std.ArrayList(Timer) = .empty,
    frame_due: ?f64 = null,
    /// The deadline of the display frame now running.
    frame_slot: ?f64 = null,
    /// When the animation's last frame started (null: none is running).
    frame_last: ?f64 = null,
    /// Input typed at an older frame may still be queued: set by a stalled
    /// frame or a read that changes the view, and kept through later frames
    /// until a read finds none.
    stale_input: bool = false,
    /// The last frame was cut short, so the next one waits until the input
    /// that was held up behind it has been read.
    catching_up: bool = false,
    visible: bool = true,
    dirty: bool = true,
    keys: input.Input = .{},
};
const gpa = std.heap.c_allocator;
var surface: ?*Surface = null;
var active_create: ?*const fn (App.WindowOptions) anyerror!WindowHandle = null;
var exit_status: std.atomic.Value(i16) = .init(-1);
/// Why the session must end with an error (main thread).
var fatal: ?anyerror = null;
/// The terminal dropped part of the frame being written (main thread).
var frame_dropped = false;
var size_events = true;
var file_only_logging: std.atomic.Value(bool) = .init(false);

pub const WindowHandle = struct {
    surface: *Surface,
    pub fn eql(a: WindowHandle, b: WindowHandle) bool {
        return a.surface == b.surface;
    }
};
pub const WindowSize = struct { width: c_int, height: c_int };

const TaskFn = *const fn (?*anyopaque) void;
const Task = struct { func: TaskFn, ctx: ?*anyopaque, cleanup: ?TaskFn };
var queue_lock: Mutex = .{};
var queue: std.ArrayList(Task) = .empty;
var accepting = false;
/// A drop was logged since the queue was last taken.
var drop_logged = false;
// Replies carry their own list node. An admitted command can post its result
// even when ordinary main-thread tasks have filled their queue.
var reply_head: ?*Reply = null;
var reply_tail: ?*Reply = null;

pub fn dispatchWithCleanup(func: TaskFn, ctx: ?*anyopaque, cleanup: ?TaskFn) void {
    enqueue(gpa, .{ .func = func, .ctx = ctx, .cleanup = cleanup }) catch |err| {
        reportDrop(err);
        if (cleanup) |drop| drop(ctx);
    };
}

const EnqueueError = error{ OutOfMemory, MainQueueFull, NotRunning };

/// On an error the caller still owns the task. `allocator` backs the queue
/// itself: always `gpa`, except in tests.
fn enqueue(allocator: std.mem.Allocator, task: Task) EnqueueError!void {
    {
        queue_lock.lock();
        defer queue_lock.unlock();
        if (!accepting) return error.NotRunning;
        if (queue.items.len >= 4096) return error.MainQueueFull;
        try queue.append(allocator, task);
        if (queue.items.len != 1) return;
    }
    oriel_tty_wake();
}

/// Logs the first task or script lost since the queue was last taken. One
/// that comes after the session ended isn't a loss.
fn reportDrop(err: EnqueueError) void {
    queue_lock.lock();
    const report = accepting and !drop_logged;
    if (report) drop_logged = true;
    queue_lock.unlock();
    if (report) log.warn("main-thread tasks dropped: {s}", .{@errorName(err)});
}

fn takeQueue(stop: bool) std.ArrayList(Task) {
    queue_lock.lock();
    defer queue_lock.unlock();
    if (stop) accepting = false;
    const tasks = queue;
    queue = .empty;
    drop_logged = false;
    return tasks;
}

fn runTasks() void {
    var tasks = takeQueue(false);
    defer tasks.deinit(gpa);
    for (tasks.items) |task| task.func(task.ctx);
    var current = takeReplies();
    while (current) |reply| {
        current = reply.next;
        reply.deliver();
    }
    // Callbacks may be refused again: those wait for the next turn.
    for (0..rejections.len) |_| rejections.pop().deliver();
}

fn stopTasks() void {
    var tasks = takeQueue(true);
    defer tasks.deinit(gpa);
    for (tasks.items) |task| if (task.cleanup) |drop| drop(task.ctx);
    var current = takeReplies();
    while (current) |reply| {
        current = reply.next;
        reply.drop();
    }
    rejections.len = 0;
}

fn takeReplies() ?*Reply {
    queue_lock.lock();
    defer queue_lock.unlock();
    const first = reply_head;
    reply_head = null;
    reply_tail = null;
    return first;
}

pub fn createWindow(opts: App.WindowOptions, _: *App.Window) !WindowHandle {
    const create = active_create orelse return error.AppNotRunning;
    if (surface != null) return error.TerminalHasOneWindow;
    return create(opts);
}

pub fn destroyWindow(handle: WindowHandle) void {
    const s = handle.surface;
    if (surface == s) surface = null;
    s.engine.destroy();
    s.timers.deinit(s.gpa);
    s.gpa.destroy(s);
}

pub fn closeWindow(handle: WindowHandle) void {
    if (internal.getWindowByHandle(handle)) |win| {
        if (win.options.hide_on_close) return hideWindow(handle);
    }
    quit(0);
}

pub const postCloseWindow = closeWindow;
pub const focusWindow = showWindow;
pub fn showWindow(handle: WindowHandle) void {
    handle.surface.visible = true;
    handle.surface.dirty = true;
}
pub fn hideWindow(handle: WindowHandle) void {
    handle.surface.visible = false;
    handle.surface.keys.hide();
    handle.surface.dirty = true;
}
pub fn toggleWindow(handle: WindowHandle) void {
    if (handle.surface.visible) hideWindow(handle) else showWindow(handle);
}

pub fn quit(code: u8) void {
    if (exit_status.cmpxchgStrong(-1, code, .acq_rel, .acquire) == null) oriel_tty_wake();
}

fn fail(err: anyerror) void {
    if (fatal == null) fatal = err;
    quit(1);
}

pub fn getWindowSize(handle: WindowHandle) WindowSize {
    return .{ .width = @intFromFloat(handle.surface.grid.width()), .height = @intFromFloat(handle.surface.grid.height()) };
}

pub fn setWindowSize(_: WindowHandle, _: c_int, _: c_int) void {}
pub fn setWindowTitle(_: WindowHandle, _: [:0]const u8) void {}
pub fn setWindowFullscreen(_: WindowHandle, _: bool) void {}
pub fn isWindowFullscreen(_: WindowHandle) bool {
    return false;
}
pub fn setWindowMaximized(_: WindowHandle, _: bool) void {}
pub const isWindowMaximized = isWindowFullscreen;
pub fn setWindowPlacement(_: WindowHandle, _: App.Placement) void {}
pub fn setWindowClickThrough(_: WindowHandle, _: bool) void {}
pub const setWindowAlwaysOnTop = setWindowClickThrough;
pub fn getWindowWorkArea(_: WindowHandle) ?App.Rect {
    return null;
}
pub fn startWindowDrag(_: WindowHandle) internal.DragMode {
    return .unsupported;
}
pub fn openExternal(_: [*:0]const u8) void {}

pub fn evalJs(handle: ?WindowHandle, script: [:0]const u8) void {
    if (handle) |h| if (internal.getWindowByHandle(h) == null) return;
    queueScript(null, script);
}

pub fn evalJsByLabel(label: [:0]const u8, script: [:0]const u8) void {
    queueScript(label, script);
}

fn queueScript(label: ?[]const u8, script: [:0]const u8) void {
    queueScriptIn(gpa, label, script) catch |err| reportDrop(err);
}

fn queueScriptIn(allocator: std.mem.Allocator, label: ?[]const u8, script: [:0]const u8) EnqueueError!void {
    const Job = struct {
        gpa: std.mem.Allocator,
        script: [:0]u8,
        fn run(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            defer drop(ctx);
            if (surface) |s| s.engine.evalScript(self.script);
        }
        fn drop(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const owner = self.gpa;
            owner.free(self.script);
            owner.destroy(self);
        }
    };
    // Only the main window can be created in the terminal.
    if (label) |l| if (!std.mem.eql(u8, l, "main")) return;
    const job = try allocator.create(Job);
    errdefer allocator.destroy(job);
    const copy = try allocator.dupeZ(u8, script);
    errdefer allocator.free(copy);
    job.* = .{ .gpa = allocator, .script = copy };
    try enqueue(allocator, .{ .func = Job.run, .ctx = job, .cleanup = Job.drop });
}

fn updateSize(s: *Surface) bool {
    var size: [2]u16 = undefined;
    if (oriel_tty_size(&size) == 0 or size[0] == 0 or size[1] == 0) return false;
    const cols = @min(size[0], screen.max_cols);
    const rows = @min(size[1], screen.max_rows);
    if (cols == s.grid.cols and rows == s.grid.rows) return false;
    s.grid.cols = cols;
    s.grid.rows = rows;
    return true;
}

fn remove(n: *App.Window) void {
    internal.windows_mutex.lock();
    std.debug.assert(internal.windows_list.items.len == 1 and internal.windows_list.items[0] == n);
    _ = internal.windows_list.pop();
    internal.windows_mutex.unlock();
    destroyWindow(n.handle);
    heap.gpa.free(n.label);
    heap.gpa.free(n.options.title);
    if (n.options.url) |u| heap.gpa.free(u);
    heap.gpa.destroy(n);
}

const enter = "\x1b[?1049h\x1b[?25l\x1b[?7l\x1b[?1003h\x1b[?1006h";
const leave = "\x1b[?2026l\x1b[0m\x1b[?1006l\x1b[?1003l\x1b[?7h\x1b[?25h\x1b[?1049l";

export fn oriel_tty_exit_requested() c_int {
    return @intFromBool(exit_status.load(.acquire) >= 0);
}

/// The exit status that a signal or a quit already asks for.
fn exitRequested() ?u8 {
    const status = oriel_tty_signal_status();
    if (status != 0) return @intCast(status);
    const code = exit_status.load(.acquire);
    return if (code >= 0) @intCast(code) else null;
}

/// Sends all of `enter`, waiting for a slow terminal, or ends the session
/// before it has a window: returns its exit status, or why it can't start.
/// `leave` undoes whichever part was sent.
fn enterScreen(io: std.Io) !?u8 {
    const text = enter ++ "\x1b[2J";
    if (is_windows) {
        try std.Io.File.stdout().writeStreamingAll(io, text);
        return exitRequested();
    }
    return switch (oriel_tty_write(text, text.len, 0)) {
        .done => exitRequested(),
        .failed => exitRequested() orelse error.TerminalWriteFailed,
        .quit => 0,
        .input_closed => exitRequested() orelse error.TerminalInputClosed,
        .stage_full => error.TerminalNotResponding,
        .stage_no_memory => error.OutOfMemory,
    };
}

/// A bounded write for shutdown (unbounded on Windows).
fn writeRestoring(io: std.Io, bytes: []const u8, timeout_ms: c_int) !void {
    if (is_windows) return std.Io.File.stdout().writeStreamingAll(io, bytes);
    if (oriel_tty_write(bytes.ptr, bytes.len, timeout_ms) != .done) return error.TerminalWriteFailed;
}

fn writeLive(bytes: []const u8) std.Io.Writer.Error!void {
    switch (oriel_tty_write(bytes.ptr, bytes.len, 0)) {
        .failed => return error.WriteFailed,
        .done => {},
        .quit, .input_closed, .stage_full, .stage_no_memory => frame_dropped = true,
    }
}

fn drainTty(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    try writeLive(w.buffered());
    w.end = 0;
    var consumed: usize = 0;
    for (data[0 .. data.len - 1]) |bytes| {
        try writeLive(bytes);
        consumed += bytes.len;
    }
    const last = data[data.len - 1];
    if (last.len != 0) for (0..splat) |_| {
        try writeLive(last);
        consumed += last.len;
    };
    return consumed;
}

pub fn run(io: std.Io, comptime api: App.Api, comptime config: App.Config) u8 {
    return runTerminal(io, api, config) catch |err| {
        app_log.logFn(.err, .terminal, "terminal presenter: {s}", .{@errorName(err)});
        return 1;
    };
}

/// Called once the lifecycle and worker pool have fully shut down. Their
/// logging must not block terminal exit on a stalled output descriptor.
pub fn finishLogging() void {
    file_only_logging.store(false, .release);
}

pub fn logsToStderr() bool {
    return !file_only_logging.load(.acquire);
}

fn runTerminal(io: std.Io, comptime api: App.Api, comptime config: App.Config) !u8 {
    // Keep framework diagnostics off stderr through teardown, even if
    // opening the terminal fails before the alternate screen is entered.
    file_only_logging.store(true, .release);
    exit_status.store(-1, .release);
    fatal = null;
    windows_mouse = .{};
    var os_error: c_int = 0;
    const failed_step = oriel_tty_open(&os_error);
    if (failed_step != 0) {
        reportOpenFailure(io, openError(failed_step), os_error, oriel_tty_restore());
        return 1;
    }
    defer oriel_tty_close();
    size_events = oriel_tty_size_events() != 0;
    const result = session(io, api, config);
    const left = writeRestoring(io, leave, 1000);
    const screen_restored = if (left) |_| true else |_| false;
    var unrestored = oriel_tty_restore();
    // What failed gets one more try, whose outcome is the one reported.
    if (unrestored != 0) unrestored = oriel_tty_restore();
    left catch |err| app_log.logFn(.warn, .terminal, "terminal screen not restored: {s}", .{@errorName(err)});
    reportUnrestored(unrestored);
    // The log goes only to its file until exit, so tell the user here, back
    // on the ordinary screen. The bounded restoring write can't hang exit; a
    // terminal that didn't take `leave` isn't asked to take more.
    var line: [128]u8 = undefined;
    if (screen_restored) {
        if (unrestored != 0)
            writeRestoring(io, unrestoredText(&line, unrestored), 50) catch |failure| app_log.logFn(.warn, .terminal, "restore failure not shown: {s}", .{@errorName(failure)});
        if (result) |_| {} else |err| {
            const text = std.fmt.bufPrint(&line, "oriel: {s}\n", .{@errorName(err)}) catch "oriel: the app failed\n";
            writeRestoring(io, text, 50) catch |failure| app_log.logFn(.warn, .terminal, "fatal error not shown: {s}", .{@errorName(failure)});
        }
    }
    return sessionStatus(try result, screen_restored and unrestored == 0);
}

/// A quit that left the terminal changed isn't a success. A status that
/// already says why the session ended stays.
fn sessionStatus(code: u8, restored: bool) u8 {
    return if (code == 0 and !restored) 1 else code;
}

fn reportOpenFailure(io: std.Io, err: anyerror, os_error: c_int, unrestored: c_int) void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print("terminal presenter: {s}", .{@errorName(err)}) catch unreachable;
    if (os_error != 0) w.print(" (system error {d})", .{os_error}) catch unreachable;
    app_log.logFn(.err, .terminal, "{s}", .{w.buffered()});
    w.writeByte('\n') catch unreachable;
    if (unrestored != 0) {
        var modes: [128]u8 = undefined;
        const text = unrestoredText(&modes, unrestored);
        app_log.logFn(.warn, .terminal, "{s}", .{std.mem.trimEnd(u8, text, "\n")});
        w.writeAll(text) catch unreachable;
    }
    const message = w.buffered();
    if (!is_windows and oriel_tty_report_stderr(message.ptr, message.len) != 0) return;
    std.Io.File.stderr().writeStreamingAll(io, message) catch {};
}

/// The steps of `oriel_tty_open`, from 1.
fn openError(step: c_int) anyerror {
    const errors = [_]anyerror{
        error.InteractiveTerminalRequired,
        error.TerminalStillUnrestored,
        error.TerminalWakeUnavailable,
        error.TerminalScreenUnavailable,
        error.TerminalHandlerUnavailable,
        error.TerminalModeUnavailable,
    };
    return errors[@intCast(step - 1)];
}

/// The bits of `oriel_tty_restore`, from the lowest.
const unrestored_names = [_][]const u8{ "input mode", "output mode", "code page", "signal handlers" };

fn unrestoredText(buffer: *[128]u8, steps: c_int) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    // Every name together fits.
    w.writeAll("oriel: the terminal's previous settings were not restored:") catch unreachable;
    var separator: []const u8 = " ";
    for (unrestored_names, 0..) |name, bit| {
        if (steps >> @intCast(bit) & 1 == 0) continue;
        w.print("{s}{s}", .{ separator, name }) catch unreachable;
        separator = ", ";
    }
    w.writeByte('\n') catch unreachable;
    return w.buffered();
}

fn reportUnrestored(steps: c_int) void {
    if (steps == 0) return;
    var line: [128]u8 = undefined;
    app_log.logFn(.warn, .terminal, "{s}", .{std.mem.trimEnd(u8, unrestoredText(&line, steps), "\n")});
}

/// Windows console mouse records as the decoder's packets. Kept apart from
/// the console calls so that it is tested on every platform.
const WindowsMouse = struct {
    const left = 1; // FROM_LEFT_1ST_BUTTON_PRESSED
    const right = 2; // RIGHTMOST_BUTTON_PRESSED
    const moved = 1;
    const double_click = 2;
    const wheeled = 4;

    /// The buttons down in the last record.
    held: u32 = 0,
    /// The buttons whose press the decoder heard without a release.
    reported: u32 = 0,

    const Record = struct { buttons: u32, flags: u32 = 0, col: c_int, row: c_int, cols: c_int, rows: c_int };

    /// At most three packets of 19 bytes: a release of each button and a move.
    fn packets(m: *WindowsMouse, r: Record, bytes: *[64]u8) []const u8 {
        var w: std.Io.Writer = .fixed(bytes);
        const inside = r.col >= 1 and r.row >= 1 and r.col <= r.cols and r.row <= r.rows;
        if (r.flags == wheeled) {
            const up = @as(i32, @bitCast(r.buttons)) >> 16 > 0;
            if (inside) packet(&w, if (up) 64 else 65, r.col, r.row, 'M');
            return w.buffered();
        }
        if (r.flags != 0 and r.flags != moved and r.flags != double_click) return "";
        const buttons = r.buttons & (left | right);
        const pressed = if (r.flags == moved or !inside) 0 else buttons & ~m.held;
        const released = m.reported & ~buttons;
        for ([_]u32{ left, right }) |button| {
            const code: u8 = if (button == left) 0 else 2;
            if (released & button != 0) {
                if (inside and r.flags != moved)
                    packet(&w, code, r.col, r.row, 'm')
                else
                    // Outside, or found missing by a later move: end the
                    // gesture below every grid, where it activates nothing.
                    packet(&w, code, std.math.clamp(r.col, 1, @max(r.cols, 1)), screen.max_rows + 1, 'm');
            }
            if (pressed & button != 0) packet(&w, code, r.col, r.row, 'M');
        }
        m.held = buttons;
        m.reported = (m.reported & buttons) | pressed;
        if (r.flags == moved and inside) packet(&w, if (buttons & left != 0) 32 else 35, r.col, r.row, 'M');
        return w.buffered();
    }

    fn packet(w: *std.Io.Writer, code: u8, col: c_int, row: c_int, end: u8) void {
        w.print("\x1b[<{d};{d};{d}{c}", .{ code, col, row, end }) catch unreachable;
    }

    fn read(buttons: c_uint, flags: c_uint, col: c_int, row: c_int, cols: c_int, rows: c_int, bytes: *[64]u8) callconv(.c) c_int {
        return @intCast(windows_mouse.packets(.{ .buttons = buttons, .flags = flags, .col = col, .row = row, .cols = cols, .rows = rows }, bytes).len);
    }
};
var windows_mouse: WindowsMouse = .{};
comptime {
    if (is_windows) @export(&WindowsMouse.read, .{ .name = "oriel_tty_mouse" });
}

fn session(io: std.Io, comptime api: App.Api, comptime config: App.Config) !u8 {
    if (try enterScreen(io)) |status| return status;

    queue_lock.lock();
    accepting = true;
    queue_lock.unlock();
    defer stopTasks();
    active_create = &Presenter(api, config).create;
    defer active_create = null;
    const win = try App.openWindow(config.window);
    defer remove(win);
    const s = win.handle.surface;
    s.engine.boot(true, false);
    if (!s.engine.booted) return error.ViewBootFailed;
    if (config.setup) |setup| try setup();

    var buffer: [8192]u8 = undefined;
    var windows_output = if (is_windows) std.Io.File.stdout().writerStreaming(io, &buffer) else {};
    var posix_output: if (is_windows) void else std.Io.Writer = if (is_windows) {} else .{ .vtable = &.{ .drain = drainTty }, .buffer = &buffer };
    const output = if (is_windows) &windows_output.interface else &posix_output;
    while (exit_status.load(.acquire) < 0) {
        if (updateSize(s)) {
            s.keys.invalidateClicks();
            s.engine.resize(s.grid.width(), s.grid.height(), true);
            s.dirty = true;
        }
        runTasks();
        fireTimers(s);
        s.keys.settleFocus(s.engine);
        if (s.dirty and !s.catching_up) {
            s.dirty = false;
            const started = core.nowMs();
            const focused = if (s.engine.focus.visible) s.engine.focus.id else 0;
            s.grid.draw(if (s.visible) s.engine.tree.root else null, focused);
            paintFrame(&s.grid, output) catch |err| {
                if (oriel_tty_signal_status() == 0 and exit_status.load(.acquire) >= 0) break;
                return exitRequested() orelse err;
            };
            framePresented(s, core.nowMs() - started);
        }
        var bytes: [64]u8 = undefined;
        const received = oriel_tty_read(&bytes, waitMs(s, core.nowMs()));
        if (received < -1) return @intCast(127 - received);
        if (received == -1) return error.TerminalInputClosed;
        if (feedInput(s, bytes[0..@intCast(received)], core.nowMs())) quit(0);
    }
    if (fatal) |err| return err;
    return @intCast(exit_status.load(.acquire));
}

/// Presses queued while the terminal was stalled were aimed at the older
/// frame. A quick frame after it doesn't make them current.
fn framePresented(s: *Surface, took: f64) void {
    if (took >= stall_ms) staleInput(s);
    if (frame_dropped) {
        // The terminal shows an unknown part of this frame: send it whole.
        frame_dropped = false;
        s.grid.previous_size = .{ 0, 0 };
        s.dirty = true;
        s.catching_up = true;
        staleInput(s);
    }
    s.keys.presented = s.visible and !s.stale_input;
}

fn staleInput(s: *Surface) void {
    s.stale_input = true;
    // Also for a mouse packet that has only partly arrived.
    s.keys.invalidateFrame();
}

/// Handles one read (empty: nothing was queued). True: the user quit.
fn feedInput(s: *Surface, bytes: []const u8, now: f64) bool {
    const route: input.Route = .{ .engine = s.engine, .grid = &s.grid, .visible = &s.visible };
    const quitting = s.keys.feed(route, bytes, now);
    if (bytes.len == 0) {
        inputDrained(s);
    } else if (s.dirty) {
        // The rest of the queue was typed before this read's changes show.
        staleInput(s);
    }
    return quitting;
}

/// A read found no queued input: a new press is aimed at the shown frame.
fn inputDrained(s: *Surface) void {
    if (!s.stale_input) return;
    s.stale_input = false;
    s.catching_up = false;
    s.keys.presented = s.visible and !s.dirty;
}

fn paintFrame(grid: *screen.Screen, output: *std.Io.Writer) !void {
    try grid.write(output);
    try output.flush();
}

fn fireTimers(s: *Surface) void {
    const now = core.nowMs();
    // Callbacks can append timers, so take an entry out before calling them.
    var index: usize = 0;
    var budget = s.timers.items.len;
    while (budget > 0 and index < s.timers.items.len) : (budget -= 1) {
        const t = s.timers.items[index];
        if (t.due <= now) {
            _ = s.timers.orderedRemove(index);
            s.engine.timerFired(t.id);
        } else index += 1;
    }
    const due = s.frame_due orelse return;
    const started = core.nowMs();
    if (due > started) return;
    const elapsed = if (s.frame_last) |last| started - last else frame_ms;
    s.frame_due = null;
    s.frame_slot = due;
    s.frame_last = started;
    s.engine.displayFrame(elapsed);
    s.frame_slot = null;
    // The animation ended: the idle time after it isn't a frame's.
    if (s.frame_due == null) s.frame_last = null;
}

/// How long input may block, in whole ms: until the next deadline, rounded up
/// so a wait doesn't end just before it. Negative: until input or a wake.
fn waitMs(s: *const Surface, now: f64) c_int {
    if (s.stale_input or rejections.len != 0) return 0;
    var left = std.math.inf(f64);
    if (!size_events) left = size_poll_ms;
    if (s.dirty or s.keys.focus_request != 0 or (s.keys.cancel_hold and s.keys.held != null)) left = retry_ms;
    for (s.timers.items) |t| left = @min(left, t.due - now);
    if (s.frame_due) |due| left = @min(left, due - now);
    if (s.keys.deadline()) |due| left = @min(left, due - now);
    if (left == std.math.inf(f64)) return -1;
    return @intFromFloat(@ceil(std.math.clamp(left, 0, std.math.maxInt(c_int))));
}

fn get(ctx: *anyopaque) *Surface {
    return @ptrCast(@alignCast(ctx));
}
fn dirty(ctx: *anyopaque) void {
    const s = get(ctx);
    // A new press must target the frame the user already sees. Existing
    // presses are checked against their view and binding or label on release.
    s.keys.invalidateFrame();
    s.dirty = true;
}
fn focusNode(ctx: *anyopaque, node: *engine.Node) void {
    get(ctx).keys.requestFocus(node.id);
}
fn removed(ctx: *anyopaque, node: *engine.Node) void {
    const s = get(ctx);
    s.keys.nodeRemoved(s.engine, node.id);
}
fn addTimer(ctx: *anyopaque, _: *Engine, id: u32, ms: u32) void {
    const s = get(ctx);
    s.timers.append(s.gpa, .{ .id = id, .due = core.nowMs() + @as(f64, @floatFromInt(@max(ms, 1))) }) catch |err| fail(err);
}
fn requestDisplay(ctx: *anyopaque) void {
    const s = get(ctx);
    if (s.frame_due != null) return;
    const now = core.nowMs();
    // Pace from the running frame's deadline, so its work and the wait's
    // rounding don't slow the animation. A late one doesn't pile up.
    s.frame_due = if (s.frame_slot) |slot| @max(slot + frame_ms, now) else now + frame_ms;
}

/// Commands admitted and not yet answered: waiting, running, or with a result
/// the main thread hasn't delivered. The worker pool bounds only the waiting.
const max_admitted = 1024;
var admitted: std.atomic.Value(usize) = .init(0);

/// Bytes held by answers waiting for the main thread: every block of their
/// arenas, as asked of the allocator (its own rounding isn't visible). An
/// answer that doesn't fit is replaced by `ReplyMemoryLimit`.
const max_retained = 64 << 20;
var retained: std.atomic.Value(usize) = .init(0);

fn retain(bytes: usize) bool {
    var held = retained.load(.monotonic);
    while (bytes <= max_retained - held)
        held = retained.cmpxchgWeak(held, held + bytes, .acq_rel, .monotonic) orelse return true;
    return false;
}

/// Everything `arena` holds: `queryCapacity` leaves out each block's header.
fn arenaBytes(arena: std.heap.ArenaAllocator) usize {
    var bytes = arena.queryCapacity();
    inline for (.{ arena.state.used_list, arena.state.free_list }) |first| {
        var next = first;
        while (next) |node| : (next = node.next) bytes += @sizeOf(@TypeOf(node.*));
    }
    return bytes;
}

/// A refused command. It is answered from the loop: the driver is still
/// inside its invoke (main thread).
const Rejection = struct {
    serial: u64,
    id: u32,
    err: error{ WorkerPoolBusy, OutOfMemory },

    fn deliver(r: Rejection) void {
        if (Engine.bySerial(r.serial)) |e| e.resolve(r.id, false, @errorName(r.err));
    }
};
/// Oldest first. Fixed, so a refusal for lack of memory can be stored too.
const Rejections = struct {
    items: [1024]Rejection = undefined,
    head: usize = 0,
    len: usize = 0,

    fn push(q: *Rejections, r: Rejection) error{TooManyRefusedCommands}!void {
        if (q.len == q.items.len) return error.TooManyRefusedCommands;
        q.items[(q.head + q.len) % q.items.len] = r;
        q.len += 1;
    }
    fn pop(q: *Rejections) Rejection {
        const r = q.items[q.head];
        q.head = (q.head + 1) % q.items.len;
        q.len -= 1;
        return r;
    }
};
var rejections: Rejections = .{};

const Reply = struct {
    gpa: std.mem.Allocator,
    next: ?*Reply = null,
    serial: u64,
    id: u32,
    /// Holds the answer, and counts for `held` bytes of `max_retained`.
    arena: std.heap.ArenaAllocator,
    held: usize = 0,
    result: ?[]const u8 = null,
    err: ?[]const u8 = null,

    /// Takes one of the `max_admitted` places until `drop`.
    fn admit(allocator: std.mem.Allocator, serial: u64, id: u32) error{ WorkerPoolBusy, OutOfMemory }!*Reply {
        if (admitted.fetchAdd(1, .acq_rel) >= max_admitted) {
            _ = admitted.fetchSub(1, .acq_rel);
            return error.WorkerPoolBusy;
        }
        errdefer _ = admitted.fetchSub(1, .acq_rel);
        const r = try allocator.create(Reply);
        r.* = .{ .gpa = allocator, .serial = serial, .id = id, .arena = .init(allocator) };
        return r;
    }
    /// Takes `arena`. A failure's text is copied: `ipc.fail` reuses its buffer.
    fn answer(r: *Reply, arena: std.heap.ArenaAllocator, result: anyerror![]const u8) void {
        var owned = arena;
        const text = result catch |err| {
            // Before `done` takes `owned` by value.
            const reason = owned.allocator().dupeZ(u8, ipc.errorText(err)) catch "OutOfMemory";
            r.done(owned, null, reason);
            return;
        };
        const copy = owned.allocator().dupeZ(u8, text) catch {
            r.done(owned, null, "OutOfMemory");
            return;
        };
        r.done(owned, copy, null);
    }
    /// Takes `arena`, on any thread, once.
    fn done(r: *Reply, arena: std.heap.ArenaAllocator, result: ?[:0]const u8, err: ?[:0]const u8) void {
        const bytes = arenaBytes(arena);
        if (retain(bytes)) {
            r.arena = arena;
            r.held = bytes;
            r.result = result;
            r.err = err;
        } else {
            arena.deinit();
            r.err = "ReplyMemoryLimit";
        }
        queue_lock.lock();
        if (!accepting) {
            queue_lock.unlock();
            r.drop();
            return;
        }
        const first = reply_head == null;
        if (reply_tail) |tail| tail.next = r else reply_head = r;
        reply_tail = r;
        queue_lock.unlock();
        // The main thread may already own `r`.
        if (first) oriel_tty_wake();
    }
    fn deliver(r: *Reply) void {
        defer r.drop();
        if (Engine.bySerial(r.serial)) |e| e.resolve(r.id, r.err == null, r.err orelse r.result orelse "null");
    }
    fn drop(r: *Reply) void {
        r.arena.deinit();
        _ = retained.fetchSub(r.held, .acq_rel);
        r.gpa.destroy(r);
        _ = admitted.fetchSub(1, .acq_rel);
    }
};

fn Presenter(comptime api: App.Api, comptime config: App.Config) type {
    return struct {
        fn create(opts: App.WindowOptions) !WindowHandle {
            return createIn(gpa, opts);
        }

        fn createIn(allocator: std.mem.Allocator, opts: App.WindowOptions) !WindowHandle {
            if (!std.mem.eql(u8, opts.label, "main")) return error.TerminalHasOneWindow;
            const s = try allocator.create(Surface);
            errdefer allocator.destroy(s);
            s.gpa = allocator;
            // The render buffers live in this allocation, including in debug
            // builds with a small default thread stack.
            s.grid.cols = 80;
            s.grid.rows = 24;
            s.grid.previous_size = .{ 0, 0 };
            s.timers = .empty;
            s.frame_due = null;
            s.frame_slot = null;
            s.frame_last = null;
            s.stale_input = false;
            s.catching_up = false;
            s.visible = opts.visible;
            s.dirty = true;
            s.keys = .{};
            _ = updateSize(s);
            s.engine = try Engine.create(allocator, .{
                .ctx = s,
                .measure = screen.measure,
                .laid_out = dirty,
                .removed = removed,
                .add_timer = addTimer,
                .invoke = invoke,
                .try_invoke = tryInvoke,
                .focus = focusNode,
                .request_display_frame = requestDisplay,
            }, config.app.assets, "{\"controls\":[]}", opts.label, opts.url orelse config.start, s.grid.width(), s.grid.height());
            surface = s;
            return .{ .surface = s };
        }

        fn invoke(ctx: *anyopaque, e: *Engine, id: u32, cmd: []const u8, args: []const u8) void {
            tryInvoke(ctx, e, id, cmd, args) catch |err| fail(err);
        }

        fn tryInvoke(_: *anyopaque, e: *Engine, id: u32, cmd: []const u8, args: []const u8) !void {
            const r = Reply.admit(gpa, e.serial, id) catch |refused| {
                rejections.push(.{ .serial = e.serial, .id = id, .err = refused }) catch return refused;
                return;
            };
            call(e, r, cmd, args);
        }

        /// `r` is answered once: here, or by the worker that runs the command.
        fn call(e: *Engine, r: *Reply, cmd: []const u8, args_json: []const u8) void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            const result = route(e, r, arena.allocator(), cmd, args_json) catch |err| {
                r.answer(arena, err);
                return;
            };
            if (result) |text| r.answer(arena, text) else arena.deinit();
        }

        fn route(e: *Engine, r: *Reply, arena: std.mem.Allocator, cmd: []const u8, args_json: []const u8) !?[]const u8 {
            const win = App.getWindow("main") orelse return error.AppNotRunning;
            const local: security.Local = .{};
            const page = try security.resolveWindowUrl(arena, config.security, local, null, win.options.url, config.start);
            const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{});
            const pool = internal.getWorkerPool();
            defer if (pool != null) internal.releaseWorkerPool();
            if (native_commands.dispatch(api, config, local, e, arena, page, win.label, .{ .cmd = cmd, .args = args }, args_json, if (pool) |p| p.io else null)) |answer|
                return try answer;
            const worker = pool orelse return error.WorkerPoolNotRunning;
            const json = try std.json.Stringify.valueAlloc(arena, ipc.Request{ .cmd = cmd, .args = args }, .{});
            try ipc.dispatchAsync(api.commands, worker, gpa, json, worker.io, r, Reply.done);
            return null;
        }
    };
}

test "terminal replies bypass saturation of the ordinary dispatch queue" {
    const noop = struct {
        fn run(_: ?*anyopaque) void {}
    }.run;

    std.debug.assert(!accepting and queue.items.len == 0 and reply_head == null);
    try queue.ensureTotalCapacity(gpa, 4096);
    accepting = true;
    defer stopTasks();
    for (0..4096) |_| queue.appendAssumeCapacity(.{ .func = noop, .ctx = null, .cleanup = null });

    const reply = try Reply.admit(std.testing.allocator, 0, 1);
    const arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    reply.done(arena, "null", null);
    try std.testing.expect(reply_head == reply);
    try std.testing.expect(reply_tail == reply);
    try std.testing.expectEqual(@as(usize, 4096), queue.items.len);
}

/// A real engine on a small surface, with the app's side of its events.
const TestHost = struct {
    const zig_engine = @import("../../native_ui/engine_zig.zig");
    const testing = std.testing;

    surface: Surface,
    saved: ?zig_engine.Driver,
    clicks: usize = 0,
    changes: usize = 0,
    /// What each node id is bound to: a recycled row's changes.
    bindings: [8]u64 = @splat(0),
    /// "kind:id " for each focus, blur, key and context event.
    heard: std.Io.Writer,
    storage: [512]u8 = undefined,
    /// Runs once, inside the next event of its kind.
    on: ?struct { kind: []const u8, run: *const fn (*TestHost) void } = null,
    frames: [8]f64 = undefined,
    frame_count: usize = 0,

    fn create() !*TestHost {
        const f = try testing.allocator.create(TestHost);
        errdefer testing.allocator.destroy(f);
        f.* = .{ .surface = .{ .grid = .{ .cols = 10, .rows = 4 } }, .saved = zig_engine.configured_driver, .heard = undefined };
        f.heard = .fixed(&f.storage);
        errdefer zig_engine.configured_driver = f.saved;
        zig_engine.configured_driver = .{ .boot = boot, .event = event, .terminal_hold_keys = &.{ "ArrowLeft", "ArrowRight" }, .terminal_binding = binding };
        const s = &f.surface;
        s.engine = try Engine.create(testing.allocator, .{
            .ctx = s,
            .measure = screen.measure,
            .laid_out = dirty,
            .removed = removed,
            .add_timer = addTimer,
            .invoke = invoke,
            .focus = focusNode,
            .request_display_frame = requestDisplay,
        }, &.{}, "{\"controls\":[]}", "main", "test.oriel", s.grid.width(), s.grid.height());
        return f;
    }
    fn destroy(f: *TestHost) void {
        f.surface.engine.destroy();
        f.surface.timers.deinit(gpa);
        zig_engine.configured_driver = f.saved;
        testing.allocator.destroy(f);
    }
    fn boot(_: *Engine) !void {}
    fn binding(e: *const Engine, id: i64) u64 {
        const f: *TestHost = @fieldParentPtr("surface", get(e.backend.ctx));
        return f.bindings[@intCast(id)];
    }
    fn invoke(_: *anyopaque, _: *Engine, _: u32, _: []const u8, _: []const u8) void {}
    fn event(e: *Engine, id: i64, kind: []const u8, data: []const u8) bool {
        const f: *TestHost = @fieldParentPtr("surface", get(e.backend.ctx));
        if (std.mem.eql(u8, kind, "click") and id == 5) f.clicks += 1;
        if (std.mem.eql(u8, kind, "change")) f.changes += 1;
        for ([_][]const u8{ "focus", "blur", "key", "keyup", "contextmenu" }) |name| {
            if (std.mem.eql(u8, kind, name)) f.heard.print("{s}:{d} ", .{ kind, id }) catch unreachable;
        }
        // Pointer-up may itself change an unrelated visual.
        if (std.mem.eql(u8, kind, "pointer") and std.mem.startsWith(u8, data, "[\"up\"")) {
            if (id == 0) f.heard.print("up:0 ", .{}) catch unreachable;
            e.tree.paint_dirty = true;
        }
        if (f.on) |on| if (std.mem.eql(u8, kind, on.kind)) {
            f.on = null;
            on.run(f);
        };
        return false;
    }
    fn onFrame(ctx: *anyopaque, _: *Engine, elapsed: f64) bool {
        const f: *TestHost = @ptrCast(@alignCast(ctx));
        f.frames[f.frame_count] = elapsed;
        f.frame_count += 1;
        return f.frame_count < 3;
    }
    fn present(f: *TestHost) void {
        f.surface.grid.draw(f.surface.engine.tree.root, 0);
        f.surface.dirty = false;
        f.surface.keys.presented = true;
    }
    fn feed(f: *TestHost, bytes: []const u8, now: f64) !void {
        try testing.expect(!feedInput(&f.surface, bytes, now));
    }
    fn expectHeard(f: *TestHost, want: []const u8) !void {
        try testing.expectEqualStrings(want, std.mem.trimEnd(u8, f.heard.buffered(), " "));
        f.heard.end = 0;
    }
    fn hideAndShow(f: *TestHost) void {
        hideWindow(.{ .surface = &f.surface });
        showWindow(.{ .surface = &f.surface });
    }
    /// Two one-row fields and a button, a cell apart.
    fn fields(f: *TestHost) !void {
        const e = f.surface.engine;
        try e.tree.apply(
            \\[["c",1,"view"],["p",1,{}],
            \\["c",2,"input"],["p",2,{"pos":"absolute","ins":[0,null,null,0],"w":80,"h":16}],
            \\["c",3,"input"],["p",3,{"pos":"absolute","ins":[16,null,null,0],"w":80,"h":16}],
            \\["c",5,"view"],["p",5,{"pos":"absolute","ins":[32,null,null,0],"w":40,"h":16,"click":true,"al":"row"}],
            \\["c",6,"view"],["p",6,{"pos":"absolute","ins":[32,null,null,40],"w":40,"h":16,"click":true,"al":"other"}],
            \\["k",1,[2,3,5,6]],["r",1]]
        );
        for ([_]i64{ 5, 6 }) |id|
            try e.tree.setAxEntry(id, .{ .r = .button, .s = @import("../../native_ui/tree.zig").Ax.focusable });
        e.paintNow();
        f.present();
    }
};

test "terminal input activates painted controls and keeps presses bound across repaints" {
    const f = try TestHost.create();
    defer f.destroy();
    const s = &f.surface;
    const e = s.engine;
    try e.tree.apply(
        \\[["c",1,"view"],["p",1,{"scroll":true}],
        \\["c",2,"view"],["p",2,{"pos":"absolute","ins":[16,null,null,8],"w":4,"h":7,"ctl":"checkbox","click":true,"al":"first"}],
        \\["c",3,"view"],["p",3,{"pos":"absolute","ins":[64,null,null,8],"w":4,"h":7,"ctl":"checkbox","click":true}],
        \\["c",4,"view"],["p",4,{"pos":"absolute","ins":[96,null,null,0],"w":8,"h":24}],
        \\["c",5,"view"],["p",5,{"pos":"absolute","ins":[16,null,null,24],"w":40,"h":22,"click":true}],
        \\["c",6,"text"],["p",6,{"runs":[{"t":"B"}]}],["k",5,[6]],
        \\["k",1,[2,3,4,5]],["r",1]]
    );
    try e.tree.setAxEntry(5, .{ .r = .button, .s = @import("../../native_ui/tree.zig").Ax.focusable });
    e.paintNow();
    f.present();
    const route: input.Route = .{ .engine = e, .grid = &s.grid, .visible = &s.visible };
    const down = "\x1b[<0;2;2M";
    const up = "\x1b[<0;2;2m";
    try std.testing.expectEqual(@as(i64, 2), s.grid.targetAt(1, 1));
    try std.testing.expect(!s.keys.feed(route, down, 1));
    e.tree.paint_dirty = true;
    e.paintNow();
    f.present();
    try std.testing.expect(!s.keys.feed(route, up, 2));
    try std.testing.expectEqual(@as(usize, 1), f.changes);
    try std.testing.expect(e.tree.get(2).?.props.on);

    f.present();
    try std.testing.expect(!s.keys.feed(route, "\x1b[<0;6;2M\x1b[<0;6;2m", 3));
    try std.testing.expectEqual(@as(usize, 1), f.clicks);

    f.present();
    try std.testing.expect(!s.keys.feed(route, down, 4));
    try e.tree.apply(
        \\[["p",2,{"pos":"absolute","ins":[16,null,null,8],"w":4,"h":7,"ctl":"checkbox","click":true,"on":true,"al":"recycled"}]]
    );
    f.bindings[2] += 1;
    e.paintNow();
    f.present();
    try std.testing.expect(!s.keys.feed(route, up, 5));
    try std.testing.expectEqual(@as(usize, 1), f.changes);

    f.present();
    try std.testing.expect(!s.keys.feed(route, "\x1b[<65;2;2M" ++ down ++ up, 6));
    try std.testing.expectEqual(@as(usize, 1), f.changes);
    f.present();
    try std.testing.expectEqual(@as(i64, 3), s.grid.targetAt(1, 1));
    try std.testing.expect(!s.keys.feed(route, down ++ up, 7));
    try std.testing.expectEqual(@as(usize, 2), f.changes);

    try e.tree.apply(
        \\[["p",3,{"pos":"absolute","ins":[64,null,null,8],"w":4,"h":7,"ctl":"checkbox","click":true,"on":true,"dis":true}]]
    );
    e.paintNow();
    f.present();
    try std.testing.expectEqual(@as(i64, 3), s.grid.targetAt(1, 1));
    try std.testing.expect(!s.keys.feed(route, down ++ up, 8));
    try std.testing.expectEqual(@as(usize, 2), f.changes);
}

test "terminal fields hear focus and blur from clicks, Tab and the app" {
    const f = try TestHost.create();
    defer f.destroy();
    try f.fields();
    const e = f.surface.engine;
    try f.feed("\x1b[<0;2;1M\x1b[<0;2;1m", 1);
    try f.expectHeard("focus:2");
    f.present();
    try f.feed("a\"", 2);
    try std.testing.expectEqualStrings("a\"", screen.fieldValue(e.tree.get(2).?));
    try f.feed("\t", 3);
    try f.expectHeard("key:2 keyup:3 blur:2 focus:3");

    // The app focuses a button, from inside its own event.
    f.on = .{ .kind = "key", .run = struct {
        fn run(h: *TestHost) void {
            const engine_ = h.surface.engine;
            engine_.backend.focus(engine_.backend.ctx, engine_.tree.get(5).?);
        }
    }.run };
    try f.feed("\x1b[A", 4);
    try std.testing.expectEqual(@as(i64, 5), e.focus.id);
    try std.testing.expect(e.focus.visible);
    try f.expectHeard("key:3 keyup:3 blur:3");

    // A press elsewhere leaves the field, and a blur callback can take over.
    focusNode(&f.surface, e.tree.get(2).?);
    try f.feed("", 5);
    try f.expectHeard("focus:2");
    f.on = .{ .kind = "blur", .run = struct {
        fn run(h: *TestHost) void {
            focusNode(&h.surface, h.surface.engine.tree.get(3).?);
        }
    }.run };
    f.present();
    try f.feed("\x1b[<0;2;4M", 6);
    try f.expectHeard("blur:2 focus:3");

    // Its replacement doesn't inherit a removed field's focus.
    try e.tree.apply("[[\"k\",1,[2,5,6]],[\"d\",3]]");
    e.paintNow();
    try std.testing.expect(e.tree.get(3) == null);
    try std.testing.expectEqual(@as(i64, 0), e.focus.id);
    try std.testing.expectEqual(@as(i64, 0), f.surface.keys.field);
}

test "terminal clicks follow the pointer within one control only" {
    const f = try TestHost.create();
    defer f.destroy();
    try f.fields();
    const e = f.surface.engine;
    try f.feed("\x1b[<0;1;3M\x1b[<32;4;3M\x1b[<0;4;3m", 1);
    try std.testing.expectEqual(@as(usize, 1), f.clicks);
    f.present();
    try f.feed("\x1b[<0;6;3M\x1b[<0;5;3m", 2);
    try std.testing.expectEqual(@as(usize, 1), f.clicks);
    f.present();
    try f.feed("\x1b[<2;1;3M\x1b[<2;3;3m", 3);
    try f.expectHeard("contextmenu:5");

    // The row is recycled while either button is down.
    f.present();
    try f.feed("\x1b[<0;1;3M\x1b[<2;1;3M", 4);
    try e.tree.apply("[[\"p\",5,{\"pos\":\"absolute\",\"ins\":[32,null,null,0],\"w\":40,\"h\":16,\"click\":true,\"al\":\"recycled\"}]]");
    f.bindings[5] += 1;
    e.paintNow();
    try f.feed("\x1b[<0;2;3m\x1b[<2;2;3m", 5);
    try std.testing.expectEqual(@as(usize, 1), f.clicks);
    // The app still hears that its pointer went up, on no control.
    try f.expectHeard("up:0");
}

test "hiding the terminal window releases a held key once" {
    const f = try TestHost.create();
    defer f.destroy();
    try f.fields();
    try f.feed("\x1b[C", 1);
    try f.expectHeard("key:0");
    // Hidden and shown again between reads.
    f.hideAndShow();
    try f.feed("", 2);
    try f.feed("", 500);
    try f.expectHeard("keyup:0");
    // And within the key's own callback.
    f.on = .{ .kind = "key", .run = TestHost.hideAndShow };
    try f.feed("\x1b[C", 501);
    try f.feed("", 900);
    try f.expectHeard("key:0 keyup:0");
    // An old hide doesn't cut a later hold short.
    f.hideAndShow();
    try f.feed("\x1b[C", 1000);
    try f.feed("", 1050);
    try f.expectHeard("key:0");
    try f.feed("", 1100);
    try f.expectHeard("keyup:0");
}

test "terminal frames keep their cadence and pass real elapsed time" {
    const f = try TestHost.create();
    defer f.destroy();
    defer core.test_now = null;
    const s = &f.surface;
    core.test_now = 1000;
    s.dirty = false;
    try std.testing.expectEqual(@as(c_int, -1), waitMs(s, 1000));
    try s.engine.addFrameHook(.{ .ctx = f, .func = TestHost.onFrame });
    try std.testing.expectEqual(@as(c_int, 2), waitMs(s, 1015));
    core.test_now = 1017;
    fireTimers(s);
    // The next deadline follows the last one, not the late start.
    try std.testing.expectApproxEqAbs(1000 + 2 * frame_ms, s.frame_due.?, 0.001);
    core.test_now = 1100;
    fireTimers(s);
    try std.testing.expectEqual(@as(f64, 1100), s.frame_due.?);
    try std.testing.expectEqual(@as(c_int, 0), waitMs(s, 1100));
    core.test_now = 1101;
    fireTimers(s);
    try std.testing.expectEqual(@as(usize, 3), f.frame_count);
    try std.testing.expectApproxEqAbs(frame_ms, f.frames[0], 0.001);
    try std.testing.expectEqual(@as(f64, 83), f.frames[1]);
    try std.testing.expectEqual(@as(f64, 1), f.frames[2]);
    // Idle again: nothing pending, and the next animation starts afresh.
    try std.testing.expect(s.frame_due == null and s.frame_last == null);
    s.dirty = false;
    try std.testing.expectEqual(@as(c_int, -1), waitMs(s, 1101));
    // A timer beyond what one wait can express, and the other reasons to wake.
    addTimer(s, s.engine, 1, std.math.maxInt(u32));
    try std.testing.expectEqual(@as(c_int, std.math.maxInt(c_int)), waitMs(s, 1101));
    size_events = false;
    defer size_events = true;
    try std.testing.expectEqual(@as(c_int, size_poll_ms), waitMs(s, 1101));
    s.dirty = true;
    try std.testing.expectEqual(@as(c_int, retry_ms), waitMs(s, 1101));
}

test "a quick frame doesn't arm presses queued behind a stalled one" {
    const f = try TestHost.create();
    defer f.destroy();
    try f.fields();
    const s = &f.surface;
    const click = "\x1b[<0;1;3M\x1b[<0;1;3m";
    framePresented(s, stall_ms);
    try std.testing.expectEqual(@as(c_int, 0), waitMs(s, 0));
    // The first queued chunk makes the app repaint, quickly.
    try f.feed("\x1b[A", 1);
    s.dirty = false;
    framePresented(s, 1);
    try f.feed(click, 2);
    try std.testing.expectEqual(@as(usize, 0), f.clicks);
    s.dirty = false;
    framePresented(s, 1);
    try std.testing.expect(!s.keys.presented);

    try f.feed("", 3);
    inputDrained(s);
    try std.testing.expect(s.keys.presented and !s.stale_input);
    try f.feed(click, 4);
    try std.testing.expectEqual(@as(usize, 1), f.clicks);

    // A frame cut short is sent again in full before it takes presses.
    s.grid.previous_size = .{ s.grid.cols, s.grid.rows };
    s.dirty = false;
    frame_dropped = true;
    framePresented(s, 1);
    try std.testing.expect(s.dirty and s.catching_up and !frame_dropped and !s.keys.presented);
    try std.testing.expectEqual([2]usize{ 0, 0 }, s.grid.previous_size);
    try f.feed("\x1b[A", 5);
    try std.testing.expect(s.catching_up);
    try std.testing.expectEqual(@as(c_int, 0), waitMs(s, 5));
    inputDrained(s);
    try std.testing.expect(!s.keys.presented and !s.catching_up);
}

test "a read that changes the view disarms presses queued behind it" {
    const f = try TestHost.create();
    defer f.destroy();
    try f.fields();
    const s = &f.surface;
    const click = "\x1b[<0;1;3M\x1b[<0;1;3m";
    f.on = .{ .kind = "key", .run = struct {
        fn run(h: *TestHost) void {
            dirty(&h.surface);
        }
    }.run };
    // The read ends inside a press that began on the frame being replaced.
    try f.feed("\x1b[A\x1b[<0;1", 1);
    try std.testing.expect(s.stale_input and !s.keys.presented);
    s.dirty = false;
    framePresented(s, 1);
    try std.testing.expectEqual(@as(c_int, 0), waitMs(s, 1));
    try f.feed(";3M\x1b[<0;1;3m" ++ click, 2);
    try std.testing.expectEqual(@as(usize, 0), f.clicks);
    // An empty read shows that nothing older is left.
    s.dirty = false;
    framePresented(s, 1);
    try f.feed("", 3);
    try std.testing.expect(s.keys.presented and !s.stale_input);
    try f.feed(click, 4);
    try std.testing.expectEqual(@as(usize, 1), f.clicks);

    // Half a press from before a stalled frame isn't aimed at the new one.
    f.present();
    s.stale_input = false;
    try f.feed("\x1b[<0;1", 5);
    framePresented(s, stall_ms);
    s.stale_input = false;
    s.keys.presented = true;
    try f.feed(";3M\x1b[<0;1;3m", 6);
    try std.testing.expectEqual(@as(usize, 1), f.clicks);
}

test "commands are bounded until their answer is delivered or dropped" {
    const Commands = struct {
        pub fn unused(_: std.mem.Allocator) u32 {
            return 0;
        }
    };
    const presenter = Presenter(.{ .commands = Commands }, .{ .app = .{ .id = "test" } });
    const Seen = struct {
        var busy: usize = 0;
        var other: usize = 0;
        fn resolved(_: *Engine, id: u32, ok: bool, json: []const u8) !void {
            try std.testing.expect(!ok);
            const is_busy = std.mem.eql(u8, json, "WorkerPoolBusy");
            try std.testing.expectEqual(id >= max_admitted, is_busy);
            if (is_busy) busy += 1 else other += 1;
        }
    };
    const f = try TestHost.create();
    defer f.destroy();
    const e = f.surface.engine;
    e.driver.resolved = Seen.resolved;
    Seen.busy = 0;
    Seen.other = 0;
    std.debug.assert(!accepting and admitted.load(.acquire) == 0);
    accepting = true;
    defer stopTasks();
    std.debug.assert(rejections.len == 0 and retained.load(.acquire) == 0);
    // No window is registered, so each admitted command answers with an error.
    for (0..max_admitted + 2) |id| presenter.invoke(e.backend.ctx, e, @intCast(id), "unused", "{}");
    try std.testing.expectEqual(@as(usize, max_admitted), admitted.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), Seen.busy + Seen.other);
    try std.testing.expectEqual(@as(c_int, 0), waitMs(&f.surface, 0));
    runTasks();
    try std.testing.expectEqual(@as(usize, max_admitted), Seen.other);
    try std.testing.expectEqual(@as(usize, 2), Seen.busy);
    try std.testing.expectEqual(@as(usize, 0), admitted.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), retained.load(.acquire));

    // Shutdown releases an answer nobody read, then one that arrives late.
    presenter.invoke(e.backend.ctx, e, 0, "unused", "{}");
    const late = try Reply.admit(std.testing.allocator, e.serial, 1);
    stopTasks();
    try std.testing.expectEqual(@as(usize, 1), admitted.load(.acquire));
    late.done(.init(std.testing.allocator), null, "Late");
    try std.testing.expectEqual(@as(usize, 0), admitted.load(.acquire));
    try std.testing.expectEqual(@as(usize, max_admitted), Seen.other);
}

test "a command refused for lack of memory gives its place back" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            defer std.testing.expectEqual(@as(usize, 0), admitted.load(.acquire)) catch @panic("admission leaked");
            const r = try Reply.admit(allocator, 0, 1);
            r.drop();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "a script that can't be queued frees its copy and is reported" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator, label: ?[]const u8) !void {
            std.debug.assert(!accepting and queue.capacity == 0);
            accepting = true;
            defer {
                var tasks = takeQueue(true);
                for (tasks.items) |task| task.cleanup.?(task.ctx);
                tasks.deinit(allocator);
            }
            errdefer std.testing.expectEqual(@as(usize, 0), queue.items.len) catch @panic("failed script queued");
            try queueScriptIn(allocator, label, "window.oriel?.__emit(\"a\", 1);");
            try std.testing.expectEqual(@as(usize, 1), queue.items.len);
        }
        fn noop(_: ?*anyopaque) void {}
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{@as(?[]const u8, null)});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{@as(?[]const u8, "main")});

    // Closed: freed, and not reported as a loss. Another window's: ignored.
    try std.testing.expectError(error.NotRunning, queueScriptIn(std.testing.allocator, null, "a"));
    reportDrop(error.NotRunning);
    try std.testing.expect(!drop_logged);
    try queueScriptIn(std.testing.failing_allocator, "other", "a");

    // A full queue and a lack of memory are reported alike, once per turn.
    accepting = true;
    defer stopTasks();
    try queue.ensureTotalCapacity(gpa, 4096);
    for (0..4096) |_| queue.appendAssumeCapacity(.{ .func = Case.noop, .ctx = null, .cleanup = null });
    try std.testing.expectError(error.MainQueueFull, queueScriptIn(std.testing.allocator, null, "a"));
    evalJs(null, "a");
    try std.testing.expect(drop_logged);
    runTasks();
    try std.testing.expect(!drop_logged);
}

test "a surface that can't be created leaves nothing behind" {
    const zig_engine = TestHost.zig_engine;
    const saved = zig_engine.configured_driver;
    defer zig_engine.configured_driver = saved;
    zig_engine.configured_driver = .{ .boot = TestHost.boot };
    const presenter = Presenter(.{ .commands = struct {} }, .{ .app = .{ .id = "test" } });
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            std.debug.assert(surface == null);
            errdefer std.testing.expect(surface == null) catch @panic("failed surface published");
            const handle = try presenter.createIn(allocator, .{});
            defer {
                destroyWindow(handle);
                std.testing.expect(surface == null) catch @panic("destroyed surface published");
            }
            const s = handle.surface;
            try std.testing.expect(surface == s and Engine.bySerial(s.engine.serial) == s.engine);
            try s.timers.append(s.gpa, .{ .id = 1, .due = 0 });
            // The engine reads its platform JSON as "no native controls" when
            // memory runs out, which is what this presenter asks for.
            try std.testing.expect(!s.engine.tree.controls.check and !s.engine.tree.controls.button);
            const failing: *std.testing.FailingAllocator = @ptrCast(@alignCast(allocator.ptr));
            if (failing.has_induced_failure) return error.OutOfMemory;
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "an answer is settled once whichever allocation fails" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator, result: anyerror![]const u8) !void {
            std.debug.assert(!accepting and reply_head == null);
            accepting = true;
            defer {
                stopTasks();
                std.testing.expectEqual(@as(usize, 0), admitted.load(.acquire)) catch @panic("admission leaked");
                std.testing.expectEqual(@as(usize, 0), retained.load(.acquire)) catch @panic("budget leaked");
            }
            const r = try Reply.admit(allocator, 0, 1);
            var arena: std.heap.ArenaAllocator = .init(allocator);
            _ = arena.allocator().alloc(u8, 5000) catch |err| {
                r.answer(arena, err);
                return expectOutOfMemory(r);
            };
            r.answer(arena, result);
            try std.testing.expect(reply_head == r and r.next == null);
            try std.testing.expectEqual(r.held, retained.load(.acquire));
            if (r.err) |text| if (std.mem.eql(u8, text, "OutOfMemory")) return expectOutOfMemory(r);
            if (result) |want| {
                try std.testing.expectEqualStrings(want, r.result.?);
            } else |err| try std.testing.expectEqualStrings(@errorName(err), r.err.?);
        }
        fn expectOutOfMemory(r: *Reply) !void {
            try std.testing.expect(reply_head == r and r.result == null);
            try std.testing.expectEqualStrings("OutOfMemory", r.err.?);
            return error.OutOfMemory;
        }
    };
    const long: [20_000]u8 = @splat('1');
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{@as(anyerror![]const u8, &long)});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{@as(anyerror![]const u8, error.Refused)});

    // Each failure keeps its own text until it is delivered.
    accepting = true;
    defer stopTasks();
    const first = try Reply.admit(std.testing.allocator, 0, 1);
    first.answer(.init(std.testing.allocator), ipc.fail("first", .{}));
    const second = try Reply.admit(std.testing.allocator, 0, 2);
    second.answer(.init(std.testing.allocator), ipc.fail("other", .{}));
    try std.testing.expectEqualStrings("first", first.err.?);
    try std.testing.expectEqualStrings("other", second.err.?);
}

test "undelivered answers are bounded by the bytes of their arenas" {
    const testing = std.testing;
    std.debug.assert(!accepting and retained.load(.acquire) == 0);
    accepting = true;
    defer stopTasks();

    // What is counted is exactly what the arena's allocator handed out.
    var counting: testing.FailingAllocator = .init(testing.allocator, .{});
    var arena: std.heap.ArenaAllocator = .init(counting.allocator());
    for ([_]usize{ 1, 100, 5000, 70_000 }) |len| _ = arena.allocator().alloc(u8, len) catch |err| {
        arena.deinit();
        return err;
    };
    const bytes = counting.allocated_bytes - counting.freed_bytes;
    const r = Reply.admit(testing.allocator, 0, 1) catch |err| {
        arena.deinit();
        return err;
    };
    r.done(arena, "1", null);
    try testing.expectEqual(bytes, r.held);
    try testing.expectEqual(bytes, retained.load(.acquire));
    runTasks();
    try testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
    try testing.expectEqual(@as(usize, 0), retained.load(.acquire));

    // Real commands on workers, with room for one more answer but not two.
    const Commands = struct {
        pub fn big(allocator: std.mem.Allocator) ![]const u8 {
            const text = try allocator.alloc(u8, 100_000);
            @memset(text, 'x');
            return text;
        }
    };
    const Seen = struct {
        var full: usize = 0;
        var limited: usize = 0;
        var size: usize = 0;
        fn resolved(_: *Engine, _: u32, ok: bool, json: []const u8) !void {
            if (ok) {
                try testing.expectEqual(@as(usize, 100_002), json.len);
                full += 1;
            } else {
                try testing.expectEqualStrings("ReplyMemoryLimit", json);
                limited += 1;
            }
        }
    };
    const f = try TestHost.create();
    defer f.destroy();
    const e = f.surface.engine;
    e.driver.resolved = Seen.resolved;
    Seen.full = 0;
    Seen.limited = 0;
    const pool = try ipc.ThreadPool.init(testing.allocator, testing.io, 2);
    var live = true;
    defer if (live) pool.deinit();
    // Learn one answer's size, then leave room for one and a half.
    for ([_]usize{ 1, 4 }) |count| {
        const others = if (count == 1) 0 else max_retained - Seen.size * 3 / 2;
        try testing.expect(retain(others));
        defer _ = retained.fetchSub(others, .acq_rel);
        for (0..count) |id| {
            const reply = try Reply.admit(testing.allocator, e.serial, @intCast(id));
            ipc.dispatchAsync(Commands, pool, testing.allocator, "{\"cmd\":\"big\"}", testing.io, reply, Reply.done) catch |err| {
                reply.drop();
                return err;
            };
        }
        if (count == 4) {
            pool.deinit(); // waits for them
            live = false;
        } else while (retained.load(.acquire) == others) std.Thread.yield() catch {};
        try testing.expect(retained.load(.acquire) <= max_retained);
        if (count == 1) Seen.size = retained.load(.acquire);
        while (admitted.load(.acquire) != 0) runTasks();
        try testing.expectEqual(others, retained.load(.acquire));
    }
    try testing.expectEqual(@as(usize, 2), Seen.full);
    try testing.expectEqual(@as(usize, 3), Seen.limited);
}

test "refusals are answered outside the driver, in order, from fixed storage" {
    const presenter = Presenter(.{ .commands = struct {} }, .{ .app = .{ .id = "test" } });
    const ui = @import("../../native_ui/ui.zig");
    const Seen = struct {
        var next: u32 = 0;
        var inside = false;
        var refill = true;
        fn resolved(e: *Engine, id: u32, ok: bool, json: []const u8) !void {
            std.debug.assert(!inside);
            inside = true;
            defer inside = false;
            try std.testing.expect(!ok and id == next);
            try std.testing.expectEqualStrings("WorkerPoolBusy", json);
            next += 1;
            // Retried at once, and refused again.
            if (refill) try ui.invoke(e, id + @as(u32, rejections.items.len), "unused", .{});
        }
    };
    const f = try TestHost.create();
    defer f.destroy();
    const e = f.surface.engine;
    e.backend.try_invoke = presenter.tryInvoke;
    e.driver.resolved = Seen.resolved;
    Seen.next = 0;
    Seen.refill = true;
    std.debug.assert(admitted.load(.acquire) == 0 and rejections.len == 0 and fatal == null);
    admitted.store(max_admitted, .release);
    defer admitted.store(0, .release);
    accepting = true;
    defer stopTasks();
    const saved_status = exit_status.swap(-1, .acq_rel);
    defer {
        fatal = null;
        exit_status.store(saved_status, .release);
    }
    const room = rejections.items.len;
    for (0..room) |id| try ui.invoke(e, @intCast(id), "unused", .{});
    for (1..3) |turn| {
        runTasks();
        try std.testing.expectEqual(turn * room, Seen.next);
        try std.testing.expectEqual(room, rejections.len);
        try std.testing.expect(fatal == null);
    }
    // One more can't be answered later, so refuse it without admitting its ID.
    try std.testing.expectError(error.WorkerPoolBusy, ui.invoke(e, 0, "unused", .{}));
    try std.testing.expect(fatal == null);
    try std.testing.expectEqual(@as(i16, -1), exit_status.load(.acquire));
    Seen.refill = false;
    runTasks();
    try std.testing.expectEqual(3 * room, Seen.next);
    stopTasks();
    try std.testing.expectEqual(@as(usize, 0), rejections.len);
}

/// Runs the console code in a child process on its own pseudoterminal.
const TestTty = struct {
    extern "c" fn posix_openpt(c_int) c_int;
    extern "c" fn grantpt(c_int) c_int;
    extern "c" fn unlockpt(c_int) c_int;
    extern "c" fn ptsname(c_int) ?[*:0]const u8;
    extern "c" fn alarm(c_uint) c_uint;
    const c = std.c;

    pid: c.pid_t,
    master: c_int,

    /// `body` must not allocate or lock: only this thread exists in the child.
    fn start(body: *const fn () u8) !TestTty {
        const master = posix_openpt(@bitCast(c.O{ .ACCMODE = .RDWR, .NOCTTY = true }));
        if (master < 0) return error.SkipZigTest;
        errdefer _ = c.close(master);
        if (grantpt(master) != 0 or unlockpt(master) != 0) return error.SkipZigTest;
        const name = ptsname(master) orelse return error.SkipZigTest;
        const pid = c.fork();
        if (pid < 0) return error.SkipZigTest;
        if (pid == 0) {
            _ = alarm(10);
            _ = c.setsid();
            // The first terminal a session opens becomes its own on Linux;
            // without one the size is polled and these checks still hold.
            const slave = c.open(name, c.O{ .ACCMODE = .RDWR });
            if (slave < 0 or c.dup2(slave, 0) < 0 or c.dup2(slave, 1) < 0) c._exit(100);
            _ = c.close(master);
            var os_error: c_int = 0;
            if (oriel_tty_open(&os_error) != 0) c._exit(101);
            c._exit(body());
        }
        return .{ .pid = pid, .master = master };
    }
    /// Wait until the child has written `byte`.
    fn expect(t: TestTty, byte: u8) !void {
        var got: [1]u8 = undefined;
        while (true) {
            if (c.read(t.master, &got, 1) != 1) return error.ChildEnded;
            if (got[0] == byte) return;
        }
    }
    fn finish(t: TestTty) !u8 {
        defer _ = c.close(t.master);
        var status: c_int = 0;
        while (c.waitpid(t.pid, &status, 0) < 0) {}
        const bits: u32 = @bitCast(status);
        if (bits & 0x7f != 0) return error.ChildKilled;
        return @truncate(bits >> 8);
    }
    fn read() c_int {
        var bytes: [64]u8 = undefined;
        return oriel_tty_read(&bytes, -1);
    }
    fn say(text: []const u8) void {
        _ = oriel_tty_write(text.ptr, text.len, 0);
    }
    /// Fills the terminal until it takes no more. Reads no input.
    fn block() void {
        const big: [1 << 12]u8 = @splat('x');
        while (oriel_tty_write(&big, big.len, 50) == .done) {}
        // A large write may stall while the PTY can still accept a short sequence.
        while (oriel_tty_write("x", 1, 50) == .done) {}
    }
    /// The terminal as it was before `start`.
    fn end() void {
        _ = oriel_tty_restore();
        oriel_tty_close();
    }
    fn send(t: TestTty, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len != 0) {
            var fds = [_]c.pollfd{.{ .fd = t.master, .events = c.POLL.OUT, .revents = 0 }};
            if (c.poll(&fds, 1, 5000) != 1) return error.InputNotRead;
            const sent = c.write(t.master, rest.ptr, @min(rest.len, 512));
            if (sent <= 0) return error.InputNotRead;
            rest = rest[@intCast(sent)..];
        }
    }
};

test "a session starts only once the terminal took the whole enter sequence" {
    if (is_windows) return error.SkipZigTest;
    const Body = struct {
        fn start(closed: bool) anyerror!?u8 {
            exit_status.store(-1, .release);
            TestTty.say("a");
            TestTty.block();
            if (closed) {
                const none = std.c.open("/dev/null", std.c.O{ .ACCMODE = .RDONLY });
                if (none < 0 or std.c.dup2(none, 0) < 0) return error.Setup;
            }
            return enterScreen(std.testing.io);
        }
        fn status() u8 {
            return (start(false) catch return 200) orelse 201;
        }
        fn eof() u8 {
            return if (start(true)) |_| 200 else |err| if (err == error.TerminalInputClosed) 0 else 201;
        }
        fn full() u8 {
            const begun = start(false);
            const before = core.nowMs();
            writeRestoring(std.testing.io, leave, 1000) catch {};
            if (core.nowMs() - before > 2000) return 202; // cleanup is bounded
            return if (begun) |_| 200 else |err| if (err == error.TerminalNotResponding) 0 else 201;
        }
        fn withoutMemory() u8 {
            const none: std.c.rlimit = .{ .cur = 0, .max = 0 };
            if (std.c.setrlimit(.AS, &none) != 0) return 202;
            return if (start(false)) |_| 200 else |err| if (err == error.OutOfMemory) 0 else 201;
        }
        fn resumed() u8 {
            // Not cut, and what was typed meanwhile is still there.
            if ((start(false) catch return 200) != null) return 201;
            var bytes: [64]u8 = undefined;
            return if (oriel_tty_read(&bytes, -1) == 1 and bytes[0] == 'k') 0 else 202;
        }
        fn quitting() u8 {
            exit_status.store(7, .release);
            return (enterScreen(std.testing.io) catch return 200) orelse 201;
        }
    };
    const long = try std.testing.allocator.alloc(u8, (1 << 20) + 10_000);
    defer std.testing.allocator.free(long);
    @memset(long, ' ');
    const Case = struct { body: *const fn () u8, input: []const u8 = "", signal: bool = false, want: u8 = 0 };
    for ([_]Case{
        .{ .body = Body.status, .input = "k\x03" },
        .{ .body = Body.status, .signal = true, .want = 128 + 15 },
        .{ .body = Body.eof },
        .{ .body = Body.full, .input = long },
    }) |case| {
        const t = try TestTty.start(case.body);
        const ready = t.expect('a');
        // The child ends once its stage is full, so a long input may not fit.
        if (ready) |_| t.send(case.input) catch {} else |_| {}
        if (case.signal) _ = std.c.kill(t.pid, .TERM);
        try std.testing.expectEqual(case.want, try t.finish());
        try ready;
    }
    if (@import("builtin").os.tag == .linux) {
        const t = try TestTty.start(Body.withoutMemory);
        const ready = t.expect('a');
        if (ready) |_| t.send(long[0..16_384]) catch {} else |_| {}
        try std.testing.expectEqual(@as(u8, 0), try t.finish());
        try ready;
    }

    const quitting = try TestTty.start(Body.quitting);
    try std.testing.expectEqual(@as(u8, 7), try quitting.finish());

    const t = try TestTty.start(Body.resumed);
    var matched: usize = 0;
    const seen = seen: {
        t.expect('a') catch |err| break :seen err;
        t.send("k") catch |err| break :seen err;
        // Longer than `block` takes, so `enter` is waiting by now.
        std.Io.sleep(std.testing.io, .fromMilliseconds(400), .awake) catch {};
        const text = enter ++ "\x1b[2J";
        while (matched < text.len) {
            t.expect(text[matched]) catch |err| break :seen err;
            matched += 1;
        }
    };
    try std.testing.expectEqual(@as(u8, 0), try t.finish());
    try seen;
}

test "a terminal that can't be set up says which step failed" {
    if (is_windows) return error.SkipZigTest;
    const t = try TestTty.start(struct {
        fn fails(want: anyerror, code: ?std.c.E) bool {
            var os_error: c_int = 0;
            const step = oriel_tty_open(&os_error);
            if (step == 0 or openError(step) != want) return false;
            return if (code) |e| os_error == @intFromEnum(e) else os_error != 0;
        }
        fn body() u8 {
            TestTty.end();
            const other = std.c.open("/dev/null", std.c.O{ .ACCMODE = .RDWR });
            const tty = std.c.dup(0);
            if (other < 0 or tty < 0) return 1;
            // Either end not being a terminal.
            for ([_]c_int{ 0, 1 }) |fd| {
                if (std.c.dup2(other, fd) < 0) return 2;
                if (!fails(error.InteractiveTerminalRequired, null)) return 3;
                if (std.c.dup2(tty, fd) < 0) return 4;
            }
            // No descriptor is left for the screen.
            var files: std.c.rlimit = undefined;
            if (std.c.getrlimit(.NOFILE, &files) != 0) return 5;
            const none: std.c.rlimit = .{ .cur = 0, .max = files.max };
            if (std.c.setrlimit(.NOFILE, &none) != 0) return 6;
            if (!fails(error.TerminalScreenUnavailable, .MFILE)) return 7;
            if (std.c.setrlimit(.NOFILE, &files) != 0) return 8;
            // Nothing is left behind, so the next try works.
            var os_error: c_int = 0;
            if (oriel_tty_restore() != 0 or oriel_tty_open(&os_error) != 0) return 9;
            TestTty.end();
            return 0;
        }
    }.body);
    try std.testing.expectEqual(@as(u8, 0), try t.finish());
}

test "an idle terminal read ends for wakes, resizes, signals and input" {
    if (is_windows) return error.SkipZigTest;
    const t = try TestTty.start(struct {
        fn body() u8 {
            // Before the wait, more often than the pipe can hold.
            for (0..100_000) |_| oriel_tty_wake();
            if (TestTty.read() != 0) return 1;
            var bytes: [64]u8 = undefined;
            const before = core.nowMs();
            if (oriel_tty_read(&bytes, 40) != 0 or core.nowMs() - before < 30) return 2; // all drained
            TestTty.say("a");
            if (TestTty.read() != 0) return 3; // SIGWINCH
            TestTty.say("b");
            if (TestTty.read() != 1) return 4; // a key
            TestTty.say("c");
            var last = TestTty.read(); // SIGTERM: at once, or after its wake
            if (last == 0) last = TestTty.read();
            if (last != -@as(c_int, @intFromEnum(std.c.SIG.TERM)) - 1) return 5;
            TestTty.end();
            oriel_tty_wake(); // a worker that outlives the session
            return 0;
        }
    }.body);
    errdefer _ = t.finish() catch 0;
    try t.expect('a');
    std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch {};
    _ = std.c.kill(t.pid, .WINCH);
    try t.expect('b');
    try std.testing.expectEqual(@as(isize, 1), std.c.write(t.master, "x", 1));
    try t.expect('c');
    _ = std.c.kill(t.pid, .TERM);
    try std.testing.expectEqual(@as(u8, 0), try t.finish());
}

test "input that ends behind a stalled frame is reported, not polled" {
    if (is_windows) return error.SkipZigTest;
    const Body = struct {
        fn stalled(fd: c_int) u8 {
            if (fd < 0 or std.c.dup2(fd, 0) < 0) return 1;
            // Nobody reads the master, so this can't all be written.
            const big: [1 << 16]u8 = @splat('x');
            var result: Write = .done;
            for (0..64) |_| {
                result = oriel_tty_write(&big, big.len, 0);
                if (result != .done) break;
            }
            if (result != .input_closed) return 2;
            if (oriel_tty_write(&big, 1, 0) != .input_closed) return 3; // still yielding
            return if (TestTty.read() == -1) 0 else 4;
        }
        fn end() u8 {
            return stalled(std.c.open("/dev/null", std.c.O{ .ACCMODE = .RDONLY }));
        }
        fn hangup() u8 {
            var fds: [2]c_int = undefined;
            if (std.c.pipe(&fds) != 0) return 5;
            _ = std.c.close(fds[1]);
            return stalled(fds[0]);
        }
    };
    for ([_]*const fn () u8{ Body.end, Body.hangup }) |body| {
        const t = try TestTty.start(body);
        try std.testing.expectEqual(@as(u8, 0), try t.finish());
    }
}

test "input staged behind a stalled frame is bounded, yielded and read in order" {
    if (is_windows) return error.SkipZigTest;
    const Body = struct {
        const limit = 1 << 20;
        const total = limit + 10_000;
        var taken: usize = 0;

        /// A quit after all the rest, which holds no control byte and has no
        /// period that divides the ring's size.
        fn at(index: usize) u8 {
            return if (index == total) 3 else ' ' + @as(u8, @intCast(index % 89));
        }
        fn stall() Write {
            // Nobody reads the master, so this can't all be written.
            const big: [1 << 16]u8 = @splat('x');
            for (0..64) |_| {
                const result = oriel_tty_write(&big, big.len, 0);
                if (result != .done) return result;
            }
            return .done;
        }
        fn take(count: usize) bool {
            var bytes: [64]u8 = undefined;
            const end = taken + count;
            while (taken < end) {
                const got = oriel_tty_read(&bytes, -1);
                if (got == 0) continue;
                if (got < 0) return false;
                for (bytes[0..@intCast(got)]) |byte| {
                    if (byte != at(taken)) return false;
                    taken += 1;
                }
            }
            return true;
        }
        fn checkStaging(expected: Write) u8 {
            TestTty.say("a"); // until its mode is set the terminal drops a long line
            if (stall() != expected) return 1;
            // Staging again starts inside the ring and wraps around its end.
            if (!take(3000)) return 2;
            if (stall() != expected) return 3;
            if (!take(total - 2000 - taken)) return 4;
            // The next write waits for input again, and finds the quit.
            if (stall() != .quit) return 5;
            if (!take(total + 1 - taken) or taken != total + 1) return 6;
            TestTty.end();
            return 0;
        }
        fn full() u8 {
            return checkStaging(.stage_full);
        }
        fn withoutMemory() u8 {
            // Neither the heap nor a mapping can grow, so staging stops early.
            const none: std.c.rlimit = .{ .cur = 0, .max = 0 };
            if (std.c.setrlimit(.AS, &none) != 0) return 7;
            return checkStaging(.stage_no_memory);
        }
    };
    const input_bytes = try std.testing.allocator.alloc(u8, Body.total + 1);
    defer std.testing.allocator.free(input_bytes);
    for (input_bytes, 0..) |*byte, index| byte.* = Body.at(index);
    const bodies = [_]*const fn () u8{ Body.full, Body.withoutMemory };
    for (bodies[0..if (@import("builtin").os.tag == .linux) 2 else 1]) |body| {
        const t = try TestTty.start(body);
        const sent = if (t.expect('a')) |_| t.send(input_bytes) else |err| err;
        try std.testing.expectEqual(@as(u8, 0), try t.finish());
        try sent;
    }
}

test "a terminal mode that can't be restored is reported and tried again" {
    var line: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "oriel: the terminal's previous settings were not restored: input mode, code page\n",
        unrestoredText(&line, 1 | 4),
    );
    _ = unrestoredText(&line, 15);
    for ([_][3]u8{ .{ 0, 0, 0 }, .{ 0, 1, 1 }, .{ 3, 1, 3 }, .{ 143, 1, 143 } }) |case|
        try std.testing.expectEqual(case[2], sessionStatus(case[0], case[1] == 0));
    if (is_windows) return error.SkipZigTest;
    const t = try TestTty.start(struct {
        fn echoes() bool {
            var mode: std.c.termios = undefined;
            return std.c.tcgetattr(1, &mode) == 0 and mode.lflag.ECHO;
        }
        fn body() u8 {
            if (echoes()) return 1;
            const other = std.c.open("/dev/null", std.c.O{ .ACCMODE = .RDONLY });
            if (other < 0 or std.c.dup2(other, 0) < 0) return 2;
            if (oriel_tty_restore() != 1 or echoes()) return 3;
            // The report can still be written, and nothing is saved over the
            // state that is due back.
            if (oriel_tty_write("a", 1, 50) != .done) return 4;
            var os_error: c_int = 0;
            if (openError(oriel_tty_open(&os_error)) != error.TerminalStillUnrestored) return 5;
            if (std.c.dup2(1, 0) < 0) return 6;
            TestTty.end();
            if (!echoes() or oriel_tty_restore() != 0) return 7;
            // Restored once: a mode set since then is not ours to change.
            var mode: std.c.termios = undefined;
            if (std.c.tcgetattr(0, &mode) != 0) return 8;
            mode.lflag.ECHO = false;
            if (std.c.tcsetattr(0, .NOW, &mode) != 0) return 9;
            TestTty.end();
            return if (echoes()) 10 else 0;
        }
    }.body);
    try t.expect('a');
    try std.testing.expectEqual(@as(u8, 0), try t.finish());
}

test "a Windows button release is reported wherever the pointer is" {
    const Case = struct {
        m: WindowsMouse = .{},
        fn expect(c: *@This(), want: []const u8, buttons: u32, flags: u32, col: c_int, row: c_int) !void {
            var bytes: [64]u8 = undefined;
            const got = c.m.packets(.{ .buttons = buttons, .flags = flags, .col = col, .row = row, .cols = 10, .rows = 4 }, &bytes);
            try std.testing.expectEqualStrings(want, got);
        }
    };
    const outside = std.fmt.comptimePrint("{d}", .{screen.max_rows + 1});
    var c: Case = .{};
    try c.expect("\x1b[<0;2;3M", 1, 0, 2, 3);
    try c.expect("\x1b[<32;4;3M", 1, 1, 4, 3);
    try c.expect("", 1, 1, 0, 3);
    try c.expect("\x1b[<0;1;" ++ outside ++ "m", 0, 0, -5, 3);
    try c.expect("", 0, 0, -5, 3);
    // Both buttons in one record, and a double click.
    try c.expect("\x1b[<0;2;3M\x1b[<2;2;3M", 3, 2, 2, 3);
    try c.expect("\x1b[<0;2;3m\x1b[<2;2;3m", 0, 0, 2, 3);
    // A press outside stays unknown to the decoder, also as others change.
    try c.expect("", 1, 0, 11, 3);
    try c.expect("\x1b[<2;2;3M", 3, 0, 2, 3);
    try c.expect("\x1b[<2;2;3m", 1, 0, 2, 3);
    try c.expect("", 0, 0, 2, 3);
    // A release that never came is found by the next move.
    try c.expect("\x1b[<0;2;3M", 1, 0, 2, 3);
    try c.expect("\x1b[<0;2;" ++ outside ++ "m\x1b[<35;2;3M", 0, 1, 2, 3);
    try c.expect("\x1b[<64;2;3M", 120 << 16, 4, 2, 3);
    try c.expect("\x1b[<65;2;3M", @bitCast(@as(i32, -120 << 16)), 4, 2, 3);
    try c.expect("", 0, 8, 2, 3);
    // The longest packets fit.
    var bytes: [64]u8 = undefined;
    c.m = .{ .held = 3, .reported = 3 };
    _ = c.m.packets(.{ .buttons = 0, .flags = 1, .col = 32767, .row = 32767, .cols = 32767, .rows = 32767 }, &bytes);

    // The decoder ends the gesture without a click and accepts the next one.
    const f = try TestHost.create();
    defer f.destroy();
    try f.fields();
    c.m = .{};
    for ([_][3]c_int{ .{ 1, 1, 3 }, .{ 0, 0, 9 }, .{ 1, 1, 3 }, .{ 0, 1, 3 } }, 0..) |step, turn| {
        f.present();
        const sent = c.m.packets(.{ .buttons = @intCast(step[0]), .col = step[1], .row = step[2], .cols = 10, .rows = 4 }, &bytes);
        try f.feed(sent, @floatFromInt(turn));
        try std.testing.expectEqual(@as(usize, if (turn == 3) 1 else 0), f.clicks);
    }
}
