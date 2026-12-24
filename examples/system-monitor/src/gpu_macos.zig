//! macOS graphics telemetry, from the I/O Registry: each `IOAccelerator` (a
//! GPU's driver) publishes its load and memory, and has a child per client
//! with the GPU time that process has used. It needs no root.
//!
//! IOKit is loaded at run time: the app then builds without Apple's SDK.

const std = @import("std");
const tm = @import("telemetry.zig");

const Object = u32;
const Ref = *const anyopaque;
const utf8 = 0x08000100;
const sint64 = 4;
const search_parents = 1 | 2;

/// The functions used, by their own names.
const Api = struct {
    IOServiceMatching: *const fn ([*:0]const u8) callconv(.c) ?Ref,
    IOServiceGetMatchingServices: *const fn (Object, ?Ref, *Object) callconv(.c) c_int,
    IOIteratorNext: *const fn (Object) callconv(.c) Object,
    IOObjectRelease: *const fn (Object) callconv(.c) c_int,
    IORegistryEntryCreateCFProperty: *const fn (Object, Ref, ?Ref, u32) callconv(.c) ?Ref,
    IORegistryEntrySearchCFProperty: *const fn (Object, [*:0]const u8, Ref, ?Ref, u32) callconv(.c) ?Ref,
    IORegistryEntryGetChildIterator: *const fn (Object, [*:0]const u8, *Object) callconv(.c) c_int,
    CFStringCreateWithCString: *const fn (?Ref, [*:0]const u8, u32) callconv(.c) ?Ref,
    CFStringGetCString: *const fn (Ref, [*]u8, isize, u32) callconv(.c) u8,
    CFStringGetTypeID: *const fn () callconv(.c) usize,
    CFNumberGetValue: *const fn (Ref, isize, *i64) callconv(.c) u8,
    CFNumberGetTypeID: *const fn () callconv(.c) usize,
    CFDictionaryGetValue: *const fn (Ref, Ref) callconv(.c) ?Ref,
    CFDictionaryGetTypeID: *const fn () callconv(.c) usize,
    CFArrayGetCount: *const fn (Ref) callconv(.c) isize,
    CFArrayGetValueAtIndex: *const fn (Ref, isize) callconv(.c) ?Ref,
    CFArrayGetTypeID: *const fn () callconv(.c) usize,
    CFDataGetBytePtr: *const fn (Ref) callconv(.c) ?[*]const u8,
    CFDataGetLength: *const fn (Ref) callconv(.c) isize,
    CFDataGetTypeID: *const fn () callconv(.c) usize,
    CFGetTypeID: *const fn (Ref) callconv(.c) usize,
    CFRelease: *const fn (Ref) callconv(.c) void,

    /// Null if this macOS lacks any of them. IOKit brings in CoreFoundation.
    fn load() ?Api {
        const lib = std.c.dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", .{ .LAZY = true }) orelse return null;
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".fields) |f| {
            @field(api, f.name) = @ptrCast(@alignCast(std.c.dlsym(lib, f.name) orelse return null));
        }
        return api;
    }

    /// `entry`'s property. The caller releases it.
    fn property(api: *const Api, entry: Object, key: [*:0]const u8) ?Ref {
        const k = api.CFStringCreateWithCString(null, key, utf8) orelse return null;
        defer api.CFRelease(k);
        return api.IORegistryEntryCreateCFProperty(entry, k, null, 0);
    }

    fn numberOf(api: *const Api, value: Ref) ?u64 {
        if (api.CFGetTypeID(value) != api.CFNumberGetTypeID()) return null;
        var n: i64 = 0;
        if (api.CFNumberGetValue(value, sint64, &n) == 0) return null;
        return std.math.cast(u64, n);
    }

    fn number(api: *const Api, entry: Object, key: [*:0]const u8) ?u64 {
        const value = api.property(entry, key) orelse return null;
        defer api.CFRelease(value);
        return api.numberOf(value);
    }

    /// The first of `keys` in a dictionary: drivers name things differently.
    fn lookup(api: *const Api, dictionary: ?Ref, keys: []const [*:0]const u8) ?u64 {
        const d = dictionary orelse return null;
        for (keys) |key| {
            const k = api.CFStringCreateWithCString(null, key, utf8) orelse return null;
            defer api.CFRelease(k);
            if (api.CFDictionaryGetValue(d, k)) |v| if (api.numberOf(v)) |n| return n;
        }
        return null;
    }

    /// A string, or text in a data property as PCI devices have it.
    fn string(api: *const Api, value: Ref, buffer: []u8) ?[]const u8 {
        const kind = api.CFGetTypeID(value);
        if (kind == api.CFStringGetTypeID()) {
            if (api.CFStringGetCString(value, buffer.ptr, @intCast(buffer.len), utf8) == 0) return null;
            return std.mem.sliceTo(buffer, 0);
        }
        if (kind != api.CFDataGetTypeID()) return null;
        const bytes = (api.CFDataGetBytePtr(value) orelse return null)[0..@intCast(api.CFDataGetLength(value))];
        const n = @min(bytes.len, buffer.len);
        @memcpy(buffer[0..n], bytes[0..n]);
        return std.mem.sliceTo(buffer[0..n], 0);
    }
};

const Usage = struct { pid: u32, ns: u64 };

pub const Sampler = struct {
    api: ?Api = null,
    /// GPU time per process at the previous sample, for its share since.
    previous: [tm.max_gpus][tm.max_gpu_processes_per_device]Usage = undefined,
    counts: [tm.max_gpus]usize = @splat(0),

    pub fn init() Sampler {
        return .{ .api = Api.load() };
    }

    /// `processes` gives names and command lines; `total_memory` is what an
    /// integrated GPU shares with the CPU; `dt_ns` the time since the last
    /// sample, 0 if there was none with processes.
    pub fn sample(s: *Sampler, arena: std.mem.Allocator, processes: []const tm.ProcessRow, include_processes: bool, total_memory: u64, dt_ns: u64) ![]tm.GpuSample {
        const api = &(s.api orelse return &.{});
        var iterator: Object = 0;
        // The matching dictionary is IOKit's to release.
        if (api.IOServiceGetMatchingServices(0, api.IOServiceMatching("IOAccelerator"), &iterator) != 0) return &.{};
        defer _ = api.IOObjectRelease(iterator);
        var gpus: std.ArrayList(tm.GpuSample) = .empty;
        while (gpus.items.len < tm.max_gpus) {
            const entry = api.IOIteratorNext(iterator);
            if (entry == 0) break;
            defer _ = api.IOObjectRelease(entry);
            const index = gpus.items.len;
            var gpu = try describe(api, arena, entry, index, total_memory);
            if (include_processes) {
                gpu.processes = try s.clients(api, arena, entry, index, processes, dt_ns);
                gpu.process_count = gpu.processes.?.len;
            }
            try gpus.append(arena, gpu);
        }
        if (!include_processes) s.counts = @splat(0);
        return gpus.items;
    }

    fn describe(api: *const Api, arena: std.mem.Allocator, entry: Object, index: usize, total_memory: u64) !tm.GpuSample {
        const statistics = api.property(entry, "PerformanceStatistics");
        defer if (statistics) |x| api.CFRelease(x);
        const stats: ?Ref = if (statistics) |x| (if (api.CFGetTypeID(x) == api.CFDictionaryGetTypeID()) x else null) else null;

        const cores = api.number(entry, "gpu-core-count");
        var gpu: tm.GpuSample = .{
            .id = if (cores) |n| try std.fmt.allocPrint(arena, "{d} cores", .{n}) else try std.fmt.allocPrint(arena, "GPU {d}", .{index}),
            .name = try name(api, arena, entry),
            .utilization = percent(api.lookup(stats, &.{ "Device Utilization %", "GPU Activity(%)" })),
            // What the drivers of Intel Macs' AMD cards add.
            .temp_c = if (api.lookup(stats, &.{"Temperature(C)"})) |v| @floatFromInt(v) else null,
            .power_w = if (api.lookup(stats, &.{"Total Power(W)"})) |v| @floatFromInt(v) else null,
            .core_mhz = std.math.cast(u32, api.lookup(stats, &.{"Core Clock(MHz)"}) orelse 0),
            .memory_mhz = std.math.cast(u32, api.lookup(stats, &.{"Memory Clock(MHz)"}) orelse 0),
            .fan_percent = percent(api.lookup(stats, &.{"Fan Speed(%)"})),
        };
        if (gpu.core_mhz == 0) gpu.core_mhz = null;
        if (gpu.memory_mhz == 0) gpu.memory_mhz = null;
        const vram = (api.number(entry, "VRAM,totalMB") orelse 0) * 1024 * 1024;
        if (vram > 0) {
            if (api.lookup(stats, &.{"vramUsedBytes"})) |used| gpu.vram = .{ .used_bytes = used, .total_bytes = vram };
        } else if (api.lookup(stats, &.{"In use system memory"})) |used| {
            gpu.shared_memory = .{ .used_bytes = used, .total_bytes = total_memory };
        }
        return gpu;
    }

    fn percent(value: ?u64) ?u32 {
        return @intCast(@min(value orelse return null, 100));
    }

    /// Apple's GPUs carry their name; a PCI card's is on the device above.
    fn name(api: *const Api, arena: std.mem.Allocator, entry: Object) ![]const u8 {
        const key = api.CFStringCreateWithCString(null, "model", utf8) orelse return "GPU";
        defer api.CFRelease(key);
        const value = api.IORegistryEntryCreateCFProperty(entry, key, null, 0) orelse
            api.IORegistryEntrySearchCFProperty(entry, "IOService", key, null, search_parents) orelse return "GPU";
        defer api.CFRelease(value);
        var buffer: [128]u8 = undefined;
        const text = api.string(value, &buffer) orelse return "GPU";
        return if (text.len > 0) arena.dupe(u8, text) else "GPU";
    }

    /// The processes that have used this GPU, each with its share of the
    /// time since the last sample.
    fn clients(s: *Sampler, api: *const Api, arena: std.mem.Allocator, entry: Object, index: usize, processes: []const tm.ProcessRow, dt_ns: u64) ![]tm.GpuProcess {
        var now: [tm.max_gpu_processes_per_device]Usage = undefined;
        var count: usize = 0;
        var iterator: Object = 0;
        if (api.IORegistryEntryGetChildIterator(entry, "IOService", &iterator) == 0) {
            defer _ = api.IOObjectRelease(iterator);
            while (true) {
                const child = api.IOIteratorNext(iterator);
                if (child == 0) break;
                defer _ = api.IOObjectRelease(child);
                const used = usage(api, child) orelse continue;
                // A process can have several clients.
                for (now[0..count]) |*u| {
                    if (u.pid != used.pid) continue;
                    u.ns += used.ns;
                    break;
                } else if (count < now.len) {
                    now[count] = used;
                    count += 1;
                }
            }
        }

        const before = s.previous[index][0..s.counts[index]];
        const list = try arena.alloc(tm.GpuProcess, count);
        for (list, now[0..count]) |*p, u| {
            p.* = .{ .pid = u.pid, .memory_bytes = null, .kind = .unknown };
            for (before) |old| if (old.pid == u.pid) {
                p.gpu_percent = share(u.ns -| old.ns, dt_ns);
            };
            for (processes) |row| if (row.pid == u.pid) {
                p.name = row.name;
                p.command = row.command;
                p.executable = row.executable;
            };
        }
        @memcpy(s.previous[index][0..count], now[0..count]);
        s.counts[index] = count;
        return list;
    }

    fn share(ns: u64, dt_ns: u64) ?f64 {
        if (dt_ns == 0) return null;
        return @min(100, @as(f64, @floatFromInt(ns)) * 100 / @as(f64, @floatFromInt(dt_ns)));
    }

    /// A client's process and the GPU time it has used. Null for one that
    /// only opened the device.
    fn usage(api: *const Api, client: Object) ?Usage {
        const work = api.property(client, "AppUsage") orelse return null;
        defer api.CFRelease(work);
        if (api.CFGetTypeID(work) != api.CFArrayGetTypeID()) return null;
        const queues = api.CFArrayGetCount(work);
        if (queues == 0) return null;
        var ns: u64 = 0;
        for (0..@intCast(queues)) |i| {
            const queue = api.CFArrayGetValueAtIndex(work, @intCast(i)) orelse continue;
            if (api.CFGetTypeID(queue) != api.CFDictionaryGetTypeID()) continue;
            ns += api.lookup(queue, &.{"accumulatedGPUTime"}) orelse 0;
        }
        const creator = api.property(client, "IOUserClientCreator") orelse return null;
        defer api.CFRelease(creator);
        var buffer: [128]u8 = undefined;
        return .{ .pid = creatorPid(api.string(creator, &buffer) orelse return null) orelse return null, .ns = ns };
    }
};

/// "pid 156, WindowServer"
fn creatorPid(text: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, text, "pid ")) return null;
    const end = std.mem.indexOfScalar(u8, text, ',') orelse text.len;
    return std.fmt.parseInt(u32, text[4..end], 10) catch null;
}

test creatorPid {
    try std.testing.expectEqual(156, creatorPid("pid 156, WindowServer"));
    try std.testing.expectEqual(7, creatorPid("pid 7"));
    try std.testing.expectEqual(null, creatorPid("WindowServer"));
    try std.testing.expectEqual(null, creatorPid("pid x, y"));
}

test "a process's share of the time between two samples" {
    try std.testing.expectEqual(null, Sampler.share(5, 0));
    try std.testing.expectEqual(25, Sampler.share(250, 1000).?);
    try std.testing.expectEqual(100, Sampler.share(5000, 1000).?);
}
