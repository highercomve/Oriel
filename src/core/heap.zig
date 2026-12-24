//! The allocator Oriel's own code uses for its internal state (window
//! registry, IPC and task queues, JNI strings), and what an app should use
//! too, as `oriel.gpa`: the process then has one Zig heap.
//!
//! Desktop and iOS: zigward. It finds double frees, frees with a wrong
//! pointer or length, writes past the end and most writes after free, and
//! panics with the address of the call that noticed. `-Dchecked_heap=false`:
//! `smp_allocator`.
//!
//! Android: bionic's malloc (`c_allocator`), the process heap that the app's
//! `gpa` (`std.process.Init`), ART, WebView and the NDK already use. It
//! checks frees as well, and returns freed pages when Android trims memory; a
//! second heap would keep its own. `-Dchecked_heap` picks zigward there too.

const std = @import("std");
const target = @import("target.zig");
const options = @import("build_options");
const checked = options.checked_heap;
const Ward = if (checked) @import("zigward").Ward(.{}) else void;

pub const gpa: std.mem.Allocator = if (checked)
    Ward.allocator
else if (target.is_android) std.heap.c_allocator else std.heap.smp_allocator;

/// For the native renderer's tree and text on Linux. malloc gives freed
/// memory back to the system (Surface trims after big removals), and so does
/// zigward; `smp_allocator` keeps every page it ever had.
pub const tree: std.mem.Allocator = if (checked) gpa else std.heap.c_allocator;

/// Run after cleanup, with all threads that use the heap stopped or idle.
pub fn checkLeaks() error{HeapLeak}!void {
    if (comptime !options.heap_leak_check) return;
    const stats = Ward.stats();
    if (stats.live == 0 and stats.huge == 0) return;
    std.debug.print("Zigward leak check: {d} live small/medium/sampled allocations, {d} huge allocations ({d} bytes)\n", .{
        stats.live, stats.huge, stats.huge_bytes,
    });
    return error.HeapLeak;
}
