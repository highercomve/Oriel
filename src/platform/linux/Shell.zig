//! Linux application shell and main loop.
//!
//! Manages the `GtkApplication` lifecycle, signal handling (SIGTERM, SIGINT),
//! main-thread event loop dispatch, and application menubar integration.

const std = @import("std");
const glib = @import("glib");
const gio = @import("gio");
const gobject = @import("gobject");
const gtk = @import("gtk");
const App = @import("../../core/App.zig");
const internal = @import("../../core/internal.zig");
const security = @import("../../core/security.zig");
const isolation = @import("../../core/isolation.zig");
const lifecycle = @import("../../core/lifecycle/backend.zig");
const dev_server = @import("dev_server.zig");
const window = @import("window.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
const WindowHandle = window.WindowHandle;

const log = std.log.scoped(.oriel);

var exit_code: u8 = 0;

/// WebKitGTK on NVIDIA's driver (proprietary or open kernel modules): the
/// DMABUF renderer's GBM buffers fail to allocate on some setups, leaving a
/// blank window or Wayland protocol error 71 (WebKit bug 261874). Shared
/// memory buffers avoid GBM and keep GPU rendering
/// (`WEBKIT_DMABUF_RENDERER_FORCE_SHM=1`). Disabling the DMABUF renderer
/// instead (`WEBKIT_DISABLE_DMABUF_RENDERER=1`, Oriel's choice before
/// 0.20) turns GPU compositing off: a 1080p `<video>` showed almost no
/// frames, at more CPU. Neither is set when the user or the app set one of
/// them.
///
/// With the video module, GTK's GL renderer too (`GSK_RENDERER=gl`, unless
/// the user chose one): drawing GtkVideo's frames, the default Vulkan
/// renderer runs out of device memory on NVIDIA (VK_ERROR_OUT_OF_DEVICE_MEMORY)
/// and the process dies in the driver, on a 12 GB card with 10 GB free
/// (GTK 4.24, driver 615); the GL renderer plays them.
fn nvidiaWorkaround() void {
    const nvidia = access("/proc/driver/nvidia", 0) == 0 or access("/sys/module/nvidia", 0) == 0;
    if (forceShm(nvidia, std.c.getenv("WEBKIT_DISABLE_DMABUF_RENDERER") != null, std.c.getenv("WEBKIT_DMABUF_RENDERER_FORCE_SHM") != null)) {
        _ = setenv("WEBKIT_DMABUF_RENDERER_FORCE_SHM", "1", 0);
    }
    if (nvidia and build_opts.video) _ = setenv("GSK_RENDERER", "gl", 0);
}

/// Whether to set `WEBKIT_DMABUF_RENDERER_FORCE_SHM=1` (`nvidiaWorkaround`).
fn forceShm(nvidia: bool, disable_set: bool, force_shm_set: bool) bool {
    return nvidia and !disable_set and !force_shm_set;
}

test forceShm {
    try std.testing.expect(forceShm(true, false, false));
    try std.testing.expect(!forceShm(false, false, false));
    // The user's or the app's own choice stays.
    try std.testing.expect(!forceShm(true, true, false));
    try std.testing.expect(!forceShm(true, false, true));
}

pub const Mutex = struct {
    inner: glib.Mutex = undefined,
    initialized: bool = false,

    pub fn init() Mutex {
        var m = Mutex{};
        m.inner.init();
        m.initialized = true;
        return m;
    }

    pub fn lock(self: *Mutex) void {
        self.inner.lock();
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock();
    }
};

pub var active_create_window_fn: ?*const fn (options: App.WindowOptions, win_inst: *App.Window) anyerror!WindowHandle = null;

pub fn createWindow(options: App.WindowOptions, win_inst: *App.Window) !WindowHandle {
    if (active_create_window_fn) |f| return f(options, win_inst) else return error.AppNotRunning;
}

/// Run `func(ctx)` on the GTK main thread (from any thread; always queued).
/// `cleanup(ctx)` runs instead if the task can't be queued.
pub fn dispatchWithCleanup(
    func: *const fn (ctx: ?*anyopaque) void,
    ctx: ?*anyopaque,
    cleanup: ?*const fn (ctx: ?*anyopaque) void,
) void {
    const Task = struct {
        func: *const fn (ctx: ?*anyopaque) void,
        ctx: ?*anyopaque,
        fn run(data: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            defer std.heap.smp_allocator.destroy(self);
            self.func(self.ctx);
            return 0; // G_SOURCE_REMOVE
        }
    };
    const task = std.heap.smp_allocator.create(Task) catch {
        if (cleanup) |c| c(ctx);
        return;
    };
    task.* = .{ .func = func, .ctx = ctx };
    if (glib.idleAdd(&Task.run, task) == 0) {
        std.heap.smp_allocator.destroy(task);
        if (cleanup) |c| c(ctx);
    }
}

/// After the main loop returned and the worker pool drained: run the idle
/// tasks those last jobs queued (IPC replies, runOnMain), which would
/// otherwise never run and leak. Bounded, in case a source keeps re-arming.
pub fn drainMainQueue() void {
    const ctx = glib.MainContext.default();
    var i: usize = 0;
    while (i < 1024 and ctx.iteration(0) != 0) : (i += 1) {}
}

pub fn quit(code: u8) void {
    exit_code = code;
    if (glib.MainContext.default().isOwner() != 0) {
        quitNow();
    } else {
        _ = glib.idleAdd(&quitIdle, null);
    }
}

fn quitNow() void {
    lifecycle.dispatch(.terminating);
    if (internal.gtk_app) |app| gio.Application.quit(app.as(gio.Application));
}

/// oriel.lifecycle: memory pressure from GMemoryMonitor (PSI, or the
/// low-memory-monitor daemon / the portal; GLib picks), and sleep / wake
/// from logind's PrepareForSleep on the system bus. Both call back on the
/// main context. Once per process: a GMemoryMonitor is a singleton.
const LifecycleWatch = struct {
    var installed = false;

    fn install() void {
        if (installed) return;
        installed = true;
        const monitor = gio.MemoryMonitor.dupDefault(); // kept for the process
        _ = gio.MemoryMonitor.signals.low_memory_warning.connect(monitor, ?*anyopaque, &onLowMemory, null, .{});
        // Async: no system bus (containers) just means no sleep events.
        gio.busGet(.system, null, &onSystemBus, null);
    }

    fn onLowMemory(_: *gio.MemoryMonitor, level: gio.MemoryMonitorWarningLevel, _: ?*anyopaque) callconv(.c) void {
        if (lifecycle.fromGioMemoryWarning(@intFromEnum(level))) |event| lifecycle.dispatch(event);
    }

    fn onSystemBus(_: ?*gobject.Object, res: *gio.AsyncResult, _: ?*anyopaque) callconv(.c) void {
        var err: ?*glib.Error = null;
        const conn = gio.busGetFinish(res, &err) orelse {
            if (err) |e| {
                log.debug("no system bus, no sleep events: {s}", .{e.f_message orelse "unknown error"});
                e.free();
            }
            return;
        };
        // Kept (with its subscription) for the process.
        _ = conn.signalSubscribe("org.freedesktop.login1", "org.freedesktop.login1.Manager", "PrepareForSleep", "/org/freedesktop/login1", null, .{}, &onPrepareForSleep, null, null);
    }

    fn onPrepareForSleep(_: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, params: *glib.Variant, _: ?*anyopaque) callconv(.c) void {
        const start = params.getChildValue(0);
        defer start.unref();
        lifecycle.dispatch(if (start.getBoolean() != 0) .suspend_ else .resume_);
    }
};

fn quitIdle(_: ?*anyopaque) callconv(.c) c_int {
    quitNow();
    return 0; // one-shot
}

// From glib-unix.h (no GIR bindings).
extern fn g_unix_signal_add(signum: c_int, handler: *const fn (?*anyopaque) callconv(.c) c_int, user_data: ?*anyopaque) c_uint;

fn onQuitSignal(_: ?*anyopaque) callconv(.c) c_int {
    quit(0);
    return 0; // remove the source; a second signal gets the default action
}

var app_held = false;

/// Keep the GtkApplication running while no window is visible (a tray app).
/// Once per process: the hold is never released, so closing the last
/// window still quits through `App.quit`.
pub fn holdApp() void {
    if (app_held) return;
    if (internal.gtk_app) |app| {
        gio.Application.hold(app.as(gio.Application));
        app_held = true;
    }
}

/// A window's `hide_on_close` was switched on at run time: hold the app, as
/// `Config.window.hide_on_close` does at start, since the window may now be
/// hidden with nothing else showing.
pub fn windowHideOnCloseChanged(_: window.WindowHandle, enabled: bool) void {
    if (enabled) holdApp();
}

const build_opts = @import("build_options");
const deep_link = if (build_opts.deep_link) @import("../../modules/deep_link/delivery.zig") else struct {};

pub fn Shell(comptime api: App.Api, comptime config: App.Config) type {
    const dev_url: ?[]const u8 = if (config.app.dev) |d| d.url else null;
    const local: security.Local = comptime .{ .dev_origin = if (dev_url) |u| blk: {
        var buf: [512]u8 = undefined;
        const o = security.origin(&buf, u) orelse @compileError("invalid dev URL: " ++ u);
        const copy = o[0..o.len].*;
        break :blk &copy;
    } else null };
    const bridge_patterns = comptime blk: {
        const list = security.bridgePatterns(config.security, dev_url);
        var a: [list.len:null]?[*:0]const u8 = undefined;
        for (list, 0..) |p, i| a[i] = p.ptr;
        break :blk a;
    };
    // strict_styles and isolation adjust the app's CSP (security.effectiveCsp).
    const csp_z: ?[:0]const u8 = if (comptime security.effectiveCsp(config.security, config.app.isolation)) |c| (c ++ "\x00")[0..c.len :0] else null;

    const Creator = window.WindowCreator(api, config, local, bridge_patterns, csp_z);

    return struct {
        /// GApplication hands the running instance the command line of later
        /// launches (deep links, `on_second_instance`).
        const uses_command_line = build_opts.deep_link or config.on_second_instance != null;

        pub fn run(io: std.Io) u8 {
            _ = io;
            // Before GTK: may restart the app with gtk4-layer-shell preloaded.
            @import("overlay.zig").preloadLayerShell();
            // -Dnative_ui draws each page with Cairo itself: GTK's GPU
            // renderer (Vulkan or GL) would only composite it, and starting
            // one cost ~120 ms before the first frame and ~60 MB (render
            // bench). Cairo, unless the user chose one (GSK_RENDERER).
            if (comptime build_opts.native_ui) _ = setenv("GSK_RENDERER", "cairo", 0);
            nvidiaWorkaround();
            const id = if (config.app.dev != null) config.app.id ++ ".Dev" else config.app.id;
            const app_flags = if (uses_command_line)
                gio.ApplicationFlags{ .handles_command_line = true }
            else
                gio.ApplicationFlags{};
            const app = gtk.Application.new(id, app_flags);
            defer app.unref();
            internal.gtk_app = app;
            defer internal.gtk_app = null;

            const id_z = (config.app.id ++ "\x00")[0..config.app.id.len :0];
            gtk.Window.setDefaultIconName(id_z);

            const dev_server_proc = if (config.app.dev) |dev| dev_server.startDevServer(dev) else null;
            defer if (dev_server_proc) |p| dev_server.stopDevServer(p);

            _ = g_unix_signal_add(@intFromEnum(std.posix.SIG.TERM), &onQuitSignal, null);
            _ = g_unix_signal_add(@intFromEnum(std.posix.SIG.INT), &onQuitSignal, null);
            LifecycleWatch.install();

            // Under dev_runner (`zig build dev`), exit when dev_runner dies, even by
            // SIGKILL: it can't clean up then. dev_runner exports its pid, so a parent
            // that already died before prctl (we were reparented) is detected too.
            if (glib.getenv("ORIEL_DEV_RUNNER_PID")) |runner_pid| {
                const linux = std.os.linux;
                const rc = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(std.posix.SIG.TERM), 0, 0, 0);
                if (linux.errno(rc) != .SUCCESS) log.err("prctl(PR_SET_PDEATHSIG): {s}", .{@tagName(linux.errno(rc))});
                const expected = std.fmt.parseInt(linux.pid_t, std.mem.span(runner_pid), 10) catch 0;
                if (linux.getppid() != expected) {
                    log.err("dev_runner (pid {s}) is gone; exiting", .{runner_pid});
                    return 1;
                }
            }

            active_create_window_fn = &Creator.createWindow;
            defer active_create_window_fn = null;

            const gpa = std.heap.smp_allocator;
            var argv_ptrs: std.ArrayList(?[*:0]u8) = .empty;
            defer {
                for (argv_ptrs.items) |p| if (p) |ptr| gpa.free(std.mem.span(ptr));
                argv_ptrs.deinit(gpa);
            }
            if (internal.process_args.len > 0) {
                for (internal.process_args) |arg| {
                    const arg_z = gpa.dupeZ(u8, arg) catch break;
                    argv_ptrs.append(gpa, arg_z.ptr) catch {
                        gpa.free(arg_z);
                        break;
                    };
                }
            } else {
                if (gpa.dupeZ(u8, config.app.id)) |ez| {
                    argv_ptrs.append(gpa, ez.ptr) catch gpa.free(ez);
                } else |_| {}
            }

            if (uses_command_line) {
                _ = gio.Application.signals.command_line.connect(app, ?*anyopaque, &onCommandLine, null, .{});
            } else {
                _ = gio.Application.signals.activate.connect(app, ?*anyopaque, &activate, null, .{});
            }
            var has_null = false;
            if (argv_ptrs.items.len > 0) {
                if (argv_ptrs.append(gpa, null)) |_| {
                    has_null = true;
                } else |_| {}
            }
            const argc: usize = if (has_null) argv_ptrs.items.len - 1 else argv_ptrs.items.len;
            const status = if (argc > 0)
                gio.Application.run(app.as(gio.Application), @intCast(argc), @ptrCast(argv_ptrs.items.ptr))
            else
                gio.Application.run(app.as(gio.Application), 0, null);
            // Windows open or hidden at quit got no close request.
            window.destroyRemainingWindows();
            return if (status != 0) @truncate(@as(u32, @bitCast(status))) else exit_code;
        }

        fn onCommandLine(app: *gtk.Application, cmdline: *gio.ApplicationCommandLine, _: ?*anyopaque) callconv(.c) c_int {
            var argc: c_int = 0;
            const argv = gio.ApplicationCommandLine.getArguments(cmdline, &argc);
            defer glib.strfreev(@ptrCast(argv));
            const n: usize = @intCast(@max(argc, 0));

            var maybe_url: ?[]const u8 = null;
            // argc can be 0 (an empty CommandLine call over D-Bus).
            if (build_opts.deep_link and n > 1) {
                for (1..n) |idx| {
                    const arg_slice = std.mem.span(argv[idx]);
                    if (deep_link.validate(arg_slice, config.app.url_schemes)) |_| {
                        maybe_url = arg_slice;
                        break;
                    } else |_| {}
                }
            }

            if (internal.main_window) |w| {
                // A later launch: the running instance handles it.
                if (config.on_second_instance) |handler| {
                    forwardArgs(handler, argv, n);
                } else {
                    w.present();
                }
                if (build_opts.deep_link) if (maybe_url) |url| deep_link.deliver(url);
                return 0;
            }

            if (build_opts.deep_link) if (maybe_url) |url| deep_link.setColdStartUrl(url);

            activate(app, null);

            if (build_opts.deep_link) if (maybe_url) |url| deep_link.deliver(url);

            return 0;
        }

        /// Call `handler` with the launch's arguments (without argv[0]).
        fn forwardArgs(handler: *const fn ([]const []const u8) void, argv: [*][*:0]u8, n: usize) void {
            const gpa = std.heap.smp_allocator;
            const args = gpa.alloc([]const u8, n -| 1) catch return;
            defer gpa.free(args);
            for (args, 1..) |*a, idx| a.* = std.mem.span(argv[idx]);
            handler(args);
        }

        fn activate(app: *gtk.Application, _: ?*anyopaque) callconv(.c) void {
            _ = app;
            if (internal.main_window) |w| {
                // Second launch of a single-instance app: bring the window back.
                w.present();
                return;
            }

            const main_win = App.openWindow(config.window) catch |err| {
                log.err("failed to open main window: {s}", .{@errorName(err)});
                return;
            };

            internal.main_window = main_win.handle.gtk_window;

            if (config.window.hide_on_close or !config.window.visible) {
                holdApp();
            }

            if (config.setup) |setup| setup() catch |err| log.err("setup failed: {s}", .{@errorName(err)});
        }
    };
}
