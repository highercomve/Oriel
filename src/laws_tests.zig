//! The root of the tests behind LAWS.md (`zig build laws`): files that
//! compile without GTK, WebKit or the build's options.

test {
    _ = @import("modules/store/common.zig");
    _ = @import("modules/update_manifest.zig");
    _ = @import("modules/updater/install_pass.zig");
    _ = @import("updater_core.zig");
}
