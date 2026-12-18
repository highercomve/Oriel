//! Optional NVIDIA driver telemetry. Only the stable NVML C ABI is needed;
//! neither the CUDA SDK nor nvidia-smi is a build or runtime dependency.
const std = @import("std");
const tm = @import("telemetry.zig");

pub const Handle = *opaque {};
const Status = c_int;
const Shutdown = *const fn () callconv(.c) Status;
const Counter = *const fn (Handle, *c_uint) callconv(.c) Status;
const Selector = *const fn (Handle, c_uint, *c_uint) callconv(.c) Status;
const Util = extern struct { gpu: c_uint, memory: c_uint };
const Memory = extern struct { total: c_ulonglong, free: c_ulonglong, used: c_ulonglong };
const Pci = extern struct {
    legacy_id: [16]u8,
    domain: c_uint,
    bus: c_uint,
    device: c_uint,
    device_id: c_uint,
    subsystem_id: c_uint,
    bus_id: [32]u8,
};
const Process = extern struct {
    pid: c_uint,
    used: c_ulonglong,
    gpu_instance: c_uint,
    compute_instance: c_uint,
};
const Processes = *const fn (Handle, *c_uint, [*]Process) callconv(.c) Status;
const process_capacity = 256;
const displayed_processes = 8;

pub const PcieRates = struct { rx_bps: ?u64 = null, tx_bps: ?u64 = null };

pub const Nvml = struct {
    lib: std.DynLib,
    shutdown: Shutdown,
    count: *const fn (*c_uint) callconv(.c) Status,
    handle: *const fn (c_uint, *?Handle) callconv(.c) Status,
    pci: ?*const fn (Handle, *Pci) callconv(.c) Status,
    name: ?*const fn (Handle, [*]u8, c_uint) callconv(.c) Status,
    util: ?*const fn (Handle, *Util) callconv(.c) Status,
    memory: ?*const fn (Handle, *Memory) callconv(.c) Status,
    temp: ?Selector,
    clock: ?Selector,
    fan: ?Counter,
    power: ?Counter,
    power_limit: ?Counter,
    throughput: ?Selector,
    graphics: ?Processes,
    compute: ?Processes,

    pub fn init() ?Nvml {
        if (!@import("builtin").link_libc) return null;
        var lib = std.DynLib.open("libnvidia-ml.so.1") catch return null;
        var keep = false;
        defer if (!keep) lib.close();
        const start = lib.lookup(Shutdown, "nvmlInit_v2") orelse return null;
        const result: Nvml = .{
            .lib = lib,
            .shutdown = lib.lookup(Shutdown, "nvmlShutdown") orelse return null,
            .count = lib.lookup(@FieldType(Nvml, "count"), "nvmlDeviceGetCount_v2") orelse return null,
            .handle = lib.lookup(@FieldType(Nvml, "handle"), "nvmlDeviceGetHandleByIndex_v2") orelse return null,
            .pci = lib.lookup(*const fn (Handle, *Pci) callconv(.c) Status, "nvmlDeviceGetPciInfo_v3"),
            .name = lib.lookup(*const fn (Handle, [*]u8, c_uint) callconv(.c) Status, "nvmlDeviceGetName"),
            .util = lib.lookup(*const fn (Handle, *Util) callconv(.c) Status, "nvmlDeviceGetUtilizationRates"),
            .memory = lib.lookup(*const fn (Handle, *Memory) callconv(.c) Status, "nvmlDeviceGetMemoryInfo"),
            .temp = lib.lookup(Selector, "nvmlDeviceGetTemperature"),
            .clock = lib.lookup(Selector, "nvmlDeviceGetClockInfo"),
            .fan = lib.lookup(Counter, "nvmlDeviceGetFanSpeed"),
            .power = lib.lookup(Counter, "nvmlDeviceGetPowerUsage"),
            .power_limit = lib.lookup(Counter, "nvmlDeviceGetEnforcedPowerLimit"),
            .throughput = lib.lookup(Selector, "nvmlDeviceGetPcieThroughput"),
            .graphics = lib.lookup(Processes, "nvmlDeviceGetGraphicsRunningProcesses_v3"),
            .compute = lib.lookup(Processes, "nvmlDeviceGetComputeRunningProcesses_v3"),
        };
        if (start() != 0) return null;
        keep = true;
        return result;
    }

    pub fn deinit(n: *Nvml) void {
        _ = n.shutdown();
        n.lib.close();
    }

    pub fn device_count(n: Nvml) u32 {
        var count: c_uint = 0;
        return if (n.count(&count) == 0) count else 0;
    }

    pub fn device_handle(n: Nvml, index: u32) ?Handle {
        var handle: ?Handle = null;
        return if (n.handle(index, &handle) == 0) handle else null;
    }

    pub fn pci_address(n: Nvml, h: Handle, buffer: []u8) ?[]const u8 {
        var info: Pci = undefined;
        const query = n.pci orelse return null;
        if (query(h, &info) != 0) return null;
        // Match sysfs's lowercase address (four domain digits unless larger).
        return std.fmt.bufPrint(buffer, "{x:0>4}:{x:0>2}:{x:0>2}.0", .{ info.domain, info.bus, info.device }) catch unreachable;
    }

    pub fn device_name(n: Nvml, h: Handle, buffer: []u8) ?[]const u8 {
        const query = n.name orelse return null;
        @memset(buffer, 0);
        return if (query(h, buffer.ptr, @intCast(buffer.len)) == 0) std.mem.sliceTo(buffer, 0) else null;
    }

    pub fn sample(n: Nvml, h: Handle, result: *tm.GpuSample) void {
        var util: Util = undefined;
        if (n.util) |query| if (query(h, &util) == 0 and util.gpu <= 100) {
            result.utilization = util.gpu;
        };
        var memory: Memory = undefined;
        if (n.memory) |query| if (query(h, &memory) == 0 and memory.total > 0 and memory.used <= memory.total) {
            result.vram = .{ .total_bytes = memory.total, .used_bytes = memory.used };
        };
        if (selected(n.temp, h, 0)) |c| result.temp_c = @floatFromInt(c); // NVML_TEMPERATURE_GPU
        result.core_mhz = selected(n.clock, h, 0); // NVML_CLOCK_GRAPHICS
        result.memory_mhz = selected(n.clock, h, 2); // NVML_CLOCK_MEM
        result.fan_percent = counter(n.fan, h);
        if (counter(n.power, h)) |mw| result.power_w = @as(f64, @floatFromInt(mw)) / 1000;
        if (counter(n.power_limit, h)) |mw| result.power_limit_w = @as(f64, @floatFromInt(mw)) / 1000;
    }

    /// Each call measures a byte counter over a 20 ms window, so the sampler
    /// refreshes these separately from the cheap counters.
    pub fn pcie_rates(n: Nvml, h: Handle) PcieRates {
        return .{
            .tx_bps = if (selected(n.throughput, h, 0)) |kb| @as(u64, kb) * 1024 else null, // NVML_PCIE_UTIL_TX_BYTES
            .rx_bps = if (selected(n.throughput, h, 1)) |kb| @as(u64, kb) * 1024 else null, // NVML_PCIE_UTIL_RX_BYTES
        };
    }

    pub fn sample_processes(n: Nvml, h: Handle, arena: std.mem.Allocator, result: *tm.GpuSample) !void {
        var graphics: [process_capacity]Process = undefined;
        var compute: [process_capacity]Process = undefined;
        const g = query_processes(n.graphics, h, &graphics);
        const c = query_processes(n.compute, h, &compute);
        if (g == null and c == null) return;
        var rows: [2 * process_capacity]tm.GpuProcess = undefined;
        const len = merge_processes(g orelse &.{}, c orelse &.{}, &rows);
        result.processes = try arena.dupe(tm.GpuProcess, rows[0..@min(len, displayed_processes)]);
        result.process_count = len;
    }
};

fn counter(func: ?Counter, h: Handle) ?u32 {
    var value: c_uint = undefined;
    return if ((func orelse return null)(h, &value) == 0) value else null;
}

fn selected(func: ?Selector, h: Handle, selector: c_uint) ?u32 {
    var value: c_uint = undefined;
    return if ((func orelse return null)(h, selector, &value) == 0) value else null;
}

fn query_processes(func: ?Processes, h: Handle, buffer: *[process_capacity]Process) ?[]const Process {
    var count: c_uint = buffer.len;
    if ((func orelse return null)(h, &count, buffer) != 0 or count > buffer.len) return null;
    return buffer[0..count];
}

fn merge_processes(graphics: []const Process, compute: []const Process, out: *[2 * process_capacity]tm.GpuProcess) usize {
    var len: usize = 0;
    for ([_][]const Process{ graphics, compute }, 0..) |source, kind| {
        for (source) |process| {
            const used = if (process.used == std.math.maxInt(c_ulonglong)) null else process.used;
            for (out[0..len]) |*row| {
                if (row.pid != process.pid) continue;
                if (kind == 1 and row.kind == .graphics) row.kind = .both;
                // A process that has both context types can be in both lists.
                // Don't sum memory: it would count the same allocation twice.
                if (used) |bytes| row.memory_bytes = @max(row.memory_bytes orelse 0, bytes);
                break;
            } else {
                out[len] = .{ .pid = process.pid, .memory_bytes = used, .kind = if (kind == 0) .graphics else .compute };
                len += 1;
            }
        }
    }
    std.mem.sort(tm.GpuProcess, out[0..len], {}, struct {
        fn less(_: void, a: tm.GpuProcess, b: tm.GpuProcess) bool {
            if (a.memory_bytes != b.memory_bytes) {
                if (a.memory_bytes == null) return false;
                if (b.memory_bytes == null) return true;
                return a.memory_bytes.? > b.memory_bytes.?;
            }
            return a.pid < b.pid;
        }
    }.less);
    return len;
}

test "NVML process lists merge graphics and compute without double counting" {
    const g: Process = .{ .pid = 1, .used = 500, .gpu_instance = 0, .compute_instance = 0 };
    var c = g;
    c.used = 700;
    var unavailable = g;
    unavailable.pid = 2;
    unavailable.used = std.math.maxInt(c_ulonglong);
    var out: [2 * process_capacity]tm.GpuProcess = undefined;
    try std.testing.expectEqual(@as(usize, 2), merge_processes(&.{ g, unavailable }, &.{c}, &out));
    try std.testing.expectEqual(.both, out[0].kind);
    try std.testing.expectEqual(@as(?u64, 700), out[0].memory_bytes);
    try std.testing.expectEqual(@as(?u64, null), out[1].memory_bytes);
}
