//! Platform abstraction layer for Oriel.
//!
//! Selects the OS-specific shell implementation at compile time.
//! Currently supported:
//!   - Linux: GTK4 + WebKitGTK 6.0 (`src/platform/linux/`)
//!   - Windows: Win32 + WebView2 (`src/platform/windows/`)
//!   - macOS: AppKit + WKWebView via the Objective-C runtime (`src/platform/macos/`)
//!   - Android: a Kotlin Activity + android.webkit.WebView over JNI (`src/platform/android/`)
//!   - iOS: UIKit + WKWebView via the Objective-C runtime (`src/platform/ios/`)
//!
//! Any platform backend must export the following declarations:
//!
//! Types:
//!   - `WindowHandle`: Platform-specific handle to a window and its webview. Must support `.eql(other)`.
//!   - `Mutex`: Mutex implementation providing `.init()`, `.lock()`, `.unlock()`.
//!
//! Window Operations:
//!   - `showWindow(handle: WindowHandle) void`: Present the window to the user.
//!   - `hideWindow(handle: WindowHandle) void`: Hide the window without closing it.
//!   - `toggleWindow(handle: WindowHandle) void`: Toggle visibility / focus state.
//!   - `closeWindow(handle: WindowHandle) void`: Request window closure.
//!   - `setWindowTitle(handle: WindowHandle, title: [:0]const u8) void`: Set window title.
//!   - `setWindowFullscreen(handle: WindowHandle, fullscreen: bool) void`: Set fullscreen state.
//!   - `isWindowFullscreen(handle: WindowHandle) bool`: Query fullscreen state.
//!   - `setWindowMaximized(handle: WindowHandle, maximized: bool) void`: Set maximized state.
//!   - `isWindowMaximized(handle: WindowHandle) bool`: Query maximized state.
//!   - `setWindowSize(handle: WindowHandle, width: c_int, height: c_int) void`: Set window default/current size.
//!   - `getWindowSize(handle: WindowHandle) struct { width: c_int, height: c_int }`: Query current window size.
//!   - `createWindow(options: anytype, win_inst: anytype) anyerror!WindowHandle`: Create a native window
//!     (honouring `visible`, `transparent`, `always_on_top`, `skip_taskbar`, `placement`, `hide_on_close`).
//!   - `windowHideOnCloseChanged(handle, enabled: bool) void`: optional; `hide_on_close` was changed at run time.
//!   - `setWindowPlacement(handle, placement: App.Placement) void`: Move to an anchor of the monitor's work area.
//!   - `setWindowClickThrough(handle, enabled: bool) void`: Let the mouse pass through the window.
//!   - `setWindowAlwaysOnTop(handle, enabled: bool) void`: Keep above other windows.
//!   - `getWindowWorkArea(handle) ?App.Rect`: The usable area of the window's monitor.
//!   - `startWindowDrag(handle) App.DragMode`: Move the window with the pointer while the primary button is down.
//!   - `dispatchWithCleanup(func, ctx, cleanup) void`: Queue `func(ctx)` on the UI thread (any thread).
//!   - `destroyWindow(handle: WindowHandle) void`: Destroy a native window and its associated platform resources.
//!
//! Lifecycle and Application Operations:
//!   - `run(io: std.Io, comptime api: anytype, comptime config: anytype) u8`: Run the platform event loop.
//!   - `quit(code: u8) void`: Safely exit the main application loop from any thread.
//!   - `openExternal(uri: [*:0]const u8) void`: Open a URI using the operating system's default handler.
//!   - `evalJs(handle: ?WindowHandle, script: [:0]const u8) void`: Evaluate JS in a window (or all if null).

const builtin = @import("builtin");
const std = @import("std");
const target = @import("../core/target.zig");

pub const impl = if (@import("build_options").tui) @import("terminal/shell.zig") else switch (target.os) {
    .linux => @import("linux/linux.zig"),
    .android => @import("android/android.zig"),
    .ios => @import("ios/ios.zig"),
    .windows => @import("windows/windows.zig"),
    .macos => @import("macos/macos.zig"),
    .other => @compileError("Unsupported operating system: " ++ target.name ++ ". Supported platforms are Linux, Android, Windows, macOS and iOS."),
};

/// Layout dimensions of a terminal cell, or null on a windowed presenter.
pub fn terminalCellSize() ?struct { width: f32, height: f32 } {
    if (comptime !@import("build_options").tui) return null;
    const screen = @import("terminal/screen.zig");
    return .{ .width = screen.cell_width, .height = screen.cell_height };
}

// Comptime check that the selected implementation exports all required declarations.
comptime {
    const required_decls = [_][]const u8{
        "WindowHandle",
        "WindowSize",
        "Mutex",
        "showWindow",
        "hideWindow",
        "toggleWindow",
        "closeWindow",
        "setWindowTitle",
        "setWindowFullscreen",
        "isWindowFullscreen",
        "setWindowMaximized",
        "isWindowMaximized",
        "setWindowSize",
        "getWindowSize",
        "focusWindow",
        "postCloseWindow",
        "createWindow",
        "destroyWindow",
        "run",
        "quit",
        "openExternal",
        "evalJs",
        "evalJsByLabel",
        "setWindowPlacement",
        "setWindowClickThrough",
        "setWindowAlwaysOnTop",
        "getWindowWorkArea",
        "startWindowDrag",
        "dispatchWithCleanup",
    };
    for (required_decls) |decl_name| {
        if (!@hasDecl(impl, decl_name)) {
            @compileError("Platform implementation for " ++ target.name ++ " is missing required declaration: " ++ decl_name);
        }
    }
}

// Re-export interface declarations from the selected implementation
pub const WindowHandle = impl.WindowHandle;
pub const WindowSize = impl.WindowSize;
pub const Mutex = impl.Mutex;
pub const showWindow = impl.showWindow;
pub const hideWindow = impl.hideWindow;
pub const toggleWindow = impl.toggleWindow;
pub const closeWindow = impl.closeWindow;
pub const postCloseWindow = impl.postCloseWindow;
pub const focusWindow = impl.focusWindow;
pub const setWindowTitle = impl.setWindowTitle;
pub const setWindowFullscreen = impl.setWindowFullscreen;
pub const isWindowFullscreen = impl.isWindowFullscreen;
pub const setWindowMaximized = impl.setWindowMaximized;
pub const isWindowMaximized = impl.isWindowMaximized;
pub const setWindowSize = impl.setWindowSize;
pub const getWindowSize = impl.getWindowSize;
pub const setWindowPlacement = impl.setWindowPlacement;
pub const setWindowClickThrough = impl.setWindowClickThrough;
pub const setWindowAlwaysOnTop = impl.setWindowAlwaysOnTop;
pub const getWindowWorkArea = impl.getWindowWorkArea;
pub const startWindowDrag = impl.startWindowDrag;
pub const dispatchWithCleanup = impl.dispatchWithCleanup;
/// Optional: run what the last worker jobs queued for the UI thread after
/// the event loop returned (`drainMainQueue() void`).
pub const drainMainQueue = if (@hasDecl(impl, "drainMainQueue")) impl.drainMainQueue else struct {
    fn noop() void {}
}.noop;
/// Optional: a window's `hide_on_close` changed at run time
/// (`windowHideOnCloseChanged(handle, enabled) void`), for backends that
/// must keep the app alive while a window may hide (Linux). Closing reads
/// `Window.options.hide_on_close` on every platform.
pub const windowHideOnCloseChanged = if (@hasDecl(impl, "windowHideOnCloseChanged")) impl.windowHideOnCloseChanged else struct {
    fn noop(_: WindowHandle, _: bool) void {}
}.noop;
pub const createWindow = impl.createWindow;
pub const destroyWindow = impl.destroyWindow;
pub const run = impl.run;
pub const quit = impl.quit;
pub const openExternal = impl.openExternal;
/// Optional: open a URI in an app for a MIME type
/// (`openExternalAs(uri, mime) void`); null where the platform can't.
pub const openExternalAs: ?*const fn (uri: [*:0]const u8, mime: [*:0]const u8) void = if (@hasDecl(impl, "openExternalAs")) impl.openExternalAs else null;
/// Optional: open a file or folder on this device in another app
/// (`openPath(path, mime) void`); null where the platform has none
/// (App.openPath hands a file:// URI to openExternal there).
pub const openPath: ?*const fn (path: [*:0]const u8, mime: [*:0]const u8) void = if (@hasDecl(impl, "openPath")) impl.openPath else null;
pub const evalJs = impl.evalJs;
pub const evalJsByLabel = impl.evalJsByLabel;
/// Optional: deliver an event to the page(s) in order with IPC replies
/// (`emitEvent(handle: ?WindowHandle, label: ?[]const u8, name_json, payload_json)`).
/// Without it, App emits through evalJs.
pub const has_emit_event = @hasDecl(impl, "emitEvent");
pub const emitEvent = if (has_emit_event) impl.emitEvent else void;
/// Optional: the page's theme-color for the window's caption
/// (`setWindowThemeColor(handle: WindowHandle, color: ?[4]u8)`).
pub const has_window_theme_color = @hasDecl(impl, "setWindowThemeColor");
pub const setWindowThemeColor = if (has_window_theme_color) impl.setWindowThemeColor else void;

// Platform-specific declarations (e.g. for Linux backward compatibility)
pub const GtkApp = if (@hasDecl(impl, "GtkApp")) impl.GtkApp else void;
pub const GtkWindow = if (@hasDecl(impl, "GtkWindow")) impl.GtkWindow else void;
pub const ShellMod = if (@hasDecl(impl, "ShellMod")) impl.ShellMod else void;

test {
    std.testing.refAllDecls(@This());
}
