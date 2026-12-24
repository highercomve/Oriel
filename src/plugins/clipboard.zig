//! System clipboard: text and PNG images.
//!
//! Linux backend: GdkClipboard on the main thread + Wayland ext-data-control on workers.
//! Windows backend: Win32 OpenClipboard/CF_UNICODETEXT/CF_DIB/PNG via main thread.
//! macOS and iOS backend: NSPasteboard (text, PNG/TIFF) / UIPasteboard via main thread.

/// Built for this target (docs/modules.md, "Availability").
pub const available = true;

const builtin = @import("builtin");
const target = @import("../core/target.zig");
const std = @import("std");

const common = @import("clipboard/common.zig");

pub const TextCallback = impl.TextCallback;
pub const ImageCallback = impl.ImageCallback;

pub const readTextAsync = impl.readTextAsync;
pub const readImageAsync = impl.readImageAsync;
pub const readText = impl.readText;
pub const readImage = impl.readImage;
pub const writeText = impl.writeText;
pub const writeImage = impl.writeImage;
pub const check = impl.check;

/// Notices the next change of the clipboard, by any app, also when the new
/// content equals the old: did a synthetic Ctrl+C copy something?
///
///     var watch: oriel.clipboard.Watch = undefined;
///     try watch.init(gpa); // before the copy
///     defer watch.deinit();
///     try oriel.input.copy();
///     const copied = try watch.changed(400);
///
/// Use it on one worker thread, and don't move it after `init`.
/// `error.Unsupported`: this desktop doesn't tell apps in the background
/// (Wayland without ext-data-control, Android).
pub const Watch = impl.Watch;

const impl = switch (target.os) {
    .linux => @import("clipboard/linux.zig"),
    .windows => @import("clipboard/windows.zig"),
    .macos, .ios => @import("clipboard/apple.zig"),
    .android => @import("clipboard/android.zig"),
    .other => @compileError("clipboard is not supported on " ++ target.name),
};

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(impl);
    _ = common;
}
