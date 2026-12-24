//! Windows GPU telemetry. DXGI identifies adapters, and PDH supplies
//! system-wide counters keyed by the same adapter LUID.
const std = @import("std");
const tm = @import("telemetry.zig");

const Handle = ?*anyopaque;
const Luid = extern struct { low: u32, high: u32 };
const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const factory_iid: Guid = .{ .a = 0x770aae78, .b = 0xf26f, .c = 0x4dba, .d = .{ 0xa8, 0x29, 0x25, 0x3c, 0x83, 0xd1, 0xb3, 0x87 } };
const unused_method = *const anyopaque;

const Factory = extern struct {
    vtable: *const extern struct {
        query_interface: unused_method,
        add_ref: unused_method,
        release: *const fn (*Factory) callconv(.winapi) u32,
        inherited: [9]unused_method,
        enum_adapters: *const fn (*Factory, u32, *?*Adapter) callconv(.winapi) i32,
    },
};

const Adapter = extern struct {
    vtable: *const extern struct {
        query_interface: unused_method,
        add_ref: unused_method,
        release: *const fn (*Adapter) callconv(.winapi) u32,
        inherited: [7]unused_method,
        get_desc: *const fn (*Adapter, *Description) callconv(.winapi) i32,
    },
};

const Description = extern struct {
    name: [128]u16,
    vendor_id: u32,
    device_id: u32,
    subsystem_id: u32,
    revision: u32,
    dedicated_video: usize,
    dedicated_system: usize,
    shared: usize,
    luid: Luid,
    flags: u32,
};

const CounterItem = extern struct {
    name: [*:0]const u16,
    status: u32,
    value: extern union { percent: f64, bytes: i64 },
};

extern "dxgi" fn CreateDXGIFactory1(*const Guid, *?*Factory) callconv(.winapi) i32;
extern "pdh" fn PdhOpenQueryW(?[*:0]const u16, usize, *Handle) callconv(.winapi) u32;
extern "pdh" fn PdhCloseQuery(Handle) callconv(.winapi) u32;
extern "pdh" fn PdhAddEnglishCounterW(Handle, [*:0]const u16, usize, *Handle) callconv(.winapi) u32;
extern "pdh" fn PdhCollectQueryData(Handle) callconv(.winapi) u32;
extern "pdh" fn PdhGetFormattedCounterArrayW(Handle, u32, *u32, *u32, ?[*]CounterItem) callconv(.winapi) u32;

const fmt_double = 0x200;
const fmt_large = 0x400;
const more_data = 0x800007d2;
const W = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Sampler = struct {
    query: Handle = null,
    engines: Handle = null,
    dedicated: Handle = null,
    shared: Handle = null,
    adapters: [tm.max_gpus]Description = undefined,
    count: usize = 0,

    pub fn init() Sampler {
        var s: Sampler = .{};
        s.enumerate();
        if (s.count == 0 or PdhOpenQueryW(null, 0, &s.query) != 0) return s;
        s.engines = addCounter(s.query, W("\\GPU Engine(*)\\Utilization Percentage"));
        s.dedicated = addCounter(s.query, W("\\GPU Adapter Memory(*)\\Dedicated Usage"));
        s.shared = addCounter(s.query, W("\\GPU Adapter Memory(*)\\Shared Usage"));
        return s;
    }

    pub fn deinit(s: *Sampler) void {
        if (s.query != null) _ = PdhCloseQuery(s.query);
    }

    fn enumerate(s: *Sampler) void {
        var result: ?*Factory = null;
        if (CreateDXGIFactory1(&factory_iid, &result) < 0) return;
        const factory = result orelse return;
        defer _ = factory.vtable.release(factory);
        var index: u32 = 0;
        while (s.count < s.adapters.len) : (index += 1) {
            var adapter_result: ?*Adapter = null;
            if (factory.vtable.enum_adapters(factory, index, &adapter_result) < 0) break;
            const adapter = adapter_result orelse break;
            defer _ = adapter.vtable.release(adapter);
            var desc: Description = undefined;
            if (adapter.vtable.get_desc(adapter, &desc) < 0 or desc.flags & 2 != 0) continue;
            s.adapters[s.count] = desc;
            s.count += 1;
        }
    }

    pub fn sample(s: *Sampler, arena: std.mem.Allocator, processes: []const tm.ProcessRow, include_processes: bool) ![]tm.GpuSample {
        const rows = try arena.alloc(tm.GpuSample, s.count);
        for (rows, s.adapters[0..s.count]) |*row, *desc| {
            row.* = .{
                .id = try std.fmt.allocPrint(arena, "luid:{x:0>8}:{x:0>8}", .{ desc.luid.high, desc.luid.low }),
                .name = std.unicode.utf16LeToUtf8Alloc(arena, std.mem.sliceTo(&desc.name, 0)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => "Graphics adapter",
                },
            };
        }
        if (s.query == null or PdhCollectQueryData(s.query) != 0) return rows;
        try s.readMemory(arena, rows, s.dedicated, false);
        try s.readMemory(arena, rows, s.shared, true);
        if (try readCounter(arena, s.engines, fmt_double)) |items| {
            try s.readEngines(arena, rows, items, processes, include_processes);
        }
        return rows;
    }

    fn adapterIndex(s: *const Sampler, luid: Luid) ?usize {
        for (s.adapters[0..s.count], 0..) |*desc, i| {
            if (desc.luid.low == luid.low and desc.luid.high == luid.high) return i;
        }
        return null;
    }

    fn readMemory(s: *const Sampler, arena: std.mem.Allocator, rows: []tm.GpuSample, counter: Handle, shared: bool) !void {
        const items = (try readCounter(arena, counter, fmt_large)) orelse return;
        for (items) |item| {
            if (item.status > 1 or item.value.bytes < 0) continue;
            var buf: [256]u8 = undefined;
            const name = instanceName(item.name, &buf) orelse continue;
            var parts = std.mem.splitScalar(u8, name, '_');
            const index = s.adapterIndex(parseLuid(&parts) orelse continue) orelse continue;
            const desc = &s.adapters[index];
            const total = if (shared) desc.shared else desc.dedicated_video;
            if (total == 0) continue;
            const pool = if (shared) &rows[index].shared_memory else &rows[index].vram;
            const previous = if (pool.*) |memory| memory.used_bytes else 0;
            pool.* = .{ .used_bytes = previous +| @as(u64, @intCast(item.value.bytes)), .total_bytes = total };
        }
    }

    fn readEngines(s: *const Sampler, arena: std.mem.Allocator, rows: []tm.GpuSample, items: []const CounterItem, processes: []const tm.ProcessRow, include_processes: bool) !void {
        // Sum process shares on each engine. Report the busiest engine per
        // adapter, since different engines can run at the same time.
        const EngineKey = struct { adapter: usize, physical: u32, engine: u32 };
        var engines: std.AutoHashMapUnmanaged(EngineKey, f64) = .empty;
        const ProcessKey = struct { adapter: usize, pid: u32 };
        var usage: std.AutoHashMapUnmanaged(ProcessKey, f64) = .empty;
        for (items) |item| {
            const percent = item.value.percent;
            if (item.status > 1 or !std.math.isFinite(percent) or percent < 0) continue;
            var buf: [256]u8 = undefined;
            const name = instanceName(item.name, &buf) orelse continue;
            const engine = parseEngine(name) orelse continue;
            const index = s.adapterIndex(engine.luid) orelse continue;
            const value = try engines.getOrPutValue(arena, .{ .adapter = index, .physical = engine.physical, .engine = engine.engine }, 0);
            value.value_ptr.* += @min(percent, 100);
            if (include_processes and percent > 0 and engine.pid != 0) {
                const process = try usage.getOrPutValue(arena, .{ .adapter = index, .pid = engine.pid }, 0);
                process.value_ptr.* = @max(process.value_ptr.*, @min(percent, 100));
            }
        }
        var engine_it = engines.iterator();
        while (engine_it.next()) |entry| {
            const row = &rows[entry.key_ptr.adapter];
            const percent: u32 = @intFromFloat(@round(@min(entry.value_ptr.*, 100)));
            row.utilization = @max(row.utilization orelse 0, percent);
        }
        if (!include_processes) return;

        for (rows, 0..) |*row, index| {
            if (row.utilization == null) continue;
            var list: std.ArrayList(tm.GpuProcess) = .empty;
            for (processes) |proc| {
                if (list.items.len == tm.max_gpu_processes_per_device) break;
                const percent = usage.get(.{ .adapter = index, .pid = proc.pid }) orelse continue;
                try list.append(arena, .{
                    .pid = proc.pid,
                    .name = proc.name,
                    .command = proc.command,
                    .executable = proc.executable,
                    .memory_bytes = null,
                    .gpu_percent = percent,
                    .kind = .unknown,
                });
            }
            row.processes = list.items;
            row.process_count = list.items.len;
        }
    }
};

fn addCounter(query: Handle, path: [*:0]const u16) Handle {
    var counter: Handle = null;
    return if (PdhAddEnglishCounterW(query, path, 0, &counter) == 0) counter else null;
}

fn readCounter(arena: std.mem.Allocator, counter: Handle, format: u32) !?[]const CounterItem {
    if (counter == null) return null;
    var size: u32 = 0;
    var count: u32 = 0;
    if (PdhGetFormattedCounterArrayW(counter, format, &size, &count, null) != more_data or size == 0) return null;
    const bytes = try arena.alignedAlloc(u8, .of(CounterItem), size);
    const items: [*]CounterItem = @ptrCast(bytes.ptr);
    if (PdhGetFormattedCounterArrayW(counter, format, &size, &count, items) != 0) return null;
    if (count > bytes.len / @sizeOf(CounterItem)) return null;
    return items[0..count];
}

fn instanceName(name: [*:0]const u16, buf: []u8) ?[]const u8 {
    for (buf, 0..) |*byte, i| {
        const unit = name[i];
        if (unit == 0) return buf[0..i];
        if (unit > 127) return null;
        byte.* = @intCast(unit);
    }
    return null;
}

const Parts = std.mem.SplitIterator(u8, .scalar);

fn parseLuid(parts: *Parts) ?Luid {
    if (!std.mem.eql(u8, parts.next() orelse return null, "luid")) return null;
    return .{
        .high = std.fmt.parseInt(u32, parts.next() orelse return null, 0) catch return null,
        .low = std.fmt.parseInt(u32, parts.next() orelse return null, 0) catch return null,
    };
}

const Engine = struct { pid: u32, luid: Luid, physical: u32, engine: u32 };

fn parseEngine(name: []const u8) ?Engine {
    var parts = std.mem.splitScalar(u8, name, '_');
    if (!std.mem.eql(u8, parts.next() orelse return null, "pid")) return null;
    const pid = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    const luid = parseLuid(&parts) orelse return null;
    if (!std.mem.eql(u8, parts.next() orelse return null, "phys")) return null;
    const physical = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    if (!std.mem.eql(u8, parts.next() orelse return null, "eng")) return null;
    const engine = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    return .{ .pid = pid, .luid = luid, .physical = physical, .engine = engine };
}

test "GPU counter instance fields identify process, adapter, and engine" {
    const engine = parseEngine("pid_123_luid_0x00000001_0x0000abcd_phys_2_eng_3_engtype_3D#1").?;
    try std.testing.expectEqual(Engine{ .pid = 123, .luid = .{ .high = 1, .low = 0xabcd }, .physical = 2, .engine = 3 }, engine);
    try std.testing.expect(parseEngine("pid_123_luid_broken") == null);
}

test "GPU utilization sums shares on one engine and compares parallel engines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var sampler: Sampler = .{ .count = 1 };
    sampler.adapters[0].luid = .{ .high = 0, .low = 1 };
    var rows = [_]tm.GpuSample{.{ .id = "gpu", .name = "GPU" }};
    const counters = [_]CounterItem{
        .{ .name = W("pid_1_luid_0x0_0x1_phys_0_eng_0_engtype_3D"), .status = 0, .value = .{ .percent = 30 } },
        .{ .name = W("pid_2_luid_0x0_0x1_phys_0_eng_0_engtype_3D"), .status = 1, .value = .{ .percent = 20 } },
        .{ .name = W("pid_1_luid_0x0_0x1_phys_0_eng_1_engtype_Copy"), .status = 0, .value = .{ .percent = 40 } },
        .{ .name = W("pid_1_luid_0x0_0x2_phys_0_eng_0_engtype_3D"), .status = 0, .value = .{ .percent = 99 } },
    };
    const proc: tm.ProcessRow = .{
        .pid = 1,
        .name = "app",
        .command = "",
        .user = "",
        .state = "",
        .threads = 1,
        .cpu_percent = 0,
        .mem_rss_bytes = 0,
    };
    try sampler.readEngines(arena.allocator(), &rows, &counters, &.{proc}, false);
    try std.testing.expectEqual(@as(?u32, 50), rows[0].utilization);
    try std.testing.expectEqual(@as(?[]tm.GpuProcess, null), rows[0].processes);
    try sampler.readEngines(arena.allocator(), &rows, &counters, &.{proc}, true);
    try std.testing.expectEqual(@as(usize, 1), rows[0].process_count);
    try std.testing.expectEqual(@as(?f64, 40), rows[0].processes.?[0].gpu_percent);
}
