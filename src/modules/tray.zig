//! System tray icon module for Oriel.
//!
//! Linux backend: StatusNotifierItem + com.canonical.dbusmenu over GDBus.
//! Windows backend: Win32 Shell_NotifyIconW + TrackPopupMenu.
//! macOS backend: NSStatusItem + NSMenu.
//! Phones have no system tray: `oriel.tray.available` is false there.

/// Built for this target (docs/modules.md, "Availability").
pub const available = true;

const builtin = @import("builtin");
const target = @import("../core/target.zig");
const common = @import("tray/common.zig");
const host = @import("tray/host.zig");

pub const MenuItem = common.MenuItem;
pub const Icon = common.Icon;
pub const Options = common.Options;
pub const Menu = common.Menu;
pub const Tray = impl.Tray;
pub const check = impl.check;

/// Why asking the desktop about its tray host failed (`error.SessionBusUnavailable`,
/// `error.DBusCallFailed`: Linux only). "No host" is `false`, not an error.
pub const HostError = host.HostError;

/// Whether the desktop shows tray icons right now: on Linux a
/// StatusNotifierWatcher owns its bus name and reports a registered host;
/// on Windows and macOS always `true` (the notification area and the menu
/// bar are part of the shell). Main thread.
pub const hostAvailable: fn () HostError!bool = if (target.os == .linux) impl.hostAvailable else alwaysAvailable;

/// Follows `hostAvailable`: `HostWatch.create(gpa, callback)` asks once, then
/// calls `callback(available)` on the main thread whenever the answer
/// changes. `available()` is the last answer; `deinit()` stops it (not from
/// inside the callback). On Windows and macOS the answer never changes.
pub const HostWatch = if (target.os == .linux) impl.HostWatch else host.AlwaysPresentWatch;
/// The signature of `HostWatch`'s callback.
pub const HostCallback = host.Callback;

fn alwaysAvailable() HostError!bool {
    return true;
}

const impl = switch (target.os) {
    .linux => @import("tray/linux.zig"),
    .windows => @import("tray/windows.zig"),
    .macos => @import("tray/macos.zig"),
    // No system tray: never built there (src/core/module_table.zig).
    .android, .ios, .other => @compileError("tray is not available on " ++ target.name),
};

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(impl);
    std.testing.refAllDecls(host);
}
