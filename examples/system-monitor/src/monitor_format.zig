//! The original web frontend formatters, shared by the Zig views/graphs.
const std = @import("std");
const builtin = @import("builtin");
const tm = @import("telemetry.zig");
pub fn bytes(buffer: []u8, amount: f64) ![]const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB" };
    var value = if (std.math.isFinite(amount)) @max(0, amount) else 0;
    var unit: usize = 0;
    while (value >= 1024 and unit < units.len - 1) : (unit += 1) value /= 1024;
    return if (value >= 10 or unit == 0) std.fmt.bufPrint(buffer, "{d:.0} {s}", .{ @round(value), units[unit] }) else std.fmt.bufPrint(buffer, "{d:.1} {s}", .{ value, units[unit] });
}
pub fn rate(buffer: []u8, value: f64) ![]const u8 {
    var scratch: [40]u8 = undefined;
    return std.fmt.bufPrint(buffer, "{s}/s", .{try bytes(&scratch, value)});
}
pub fn gpu_memory(buffer: []u8, pool: tm.GpuMemory) ![]const u8 {
    var used: [40]u8 = undefined;
    var total: [40]u8 = undefined;
    return std.fmt.bufPrint(buffer, "{s} / {s}", .{ try bytes(&used, @floatFromInt(pool.used_bytes)), try bytes(&total, @floatFromInt(pool.total_bytes)) });
}

fn separator(w: *std.Io.Writer) !void {
    if (w.end != 0) try w.writeAll(" · ");
}

pub fn gpu_metrics(buffer: []u8, gpu: tm.GpuSample) ![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    if (gpu.temp_c) |v| try w.print("{d:.0}°C", .{v});
    if (gpu.core_mhz) |v| {
        try separator(&w);
        try w.print("Core {d} MHz", .{v});
    }
    if (gpu.memory_mhz) |v| {
        try separator(&w);
        try w.print("Memory {d} MHz", .{v});
    }
    if (gpu.power_w) |v| {
        try separator(&w);
        try w.print("{d:.0} W", .{v});
        if (gpu.power_limit_w) |limit| try w.print(" / {d:.0} W", .{limit});
    }
    if (gpu.fan_percent) |v| {
        try separator(&w);
        try w.print("Fan {d}%", .{v});
    } else if (gpu.fan_rpm) |v| {
        try separator(&w);
        try w.print("Fan {d} RPM", .{v});
    }
    if (gpu.shared_memory) |v| {
        var memory: [84]u8 = undefined;
        try separator(&w);
        try w.print("Shared {s}", .{try gpu_memory(&memory, v)});
    }
    const link = .{ .{ "RX", gpu.pcie_rx_bps }, .{ "TX", gpu.pcie_tx_bps } };
    inline for (link) |field| if (field[1]) |v| {
        var b: [40]u8 = undefined;
        try separator(&w);
        try w.print("PCIe {s} {s}", .{ field[0], try rate(&b, @floatFromInt(v)) });
    };
    return w.buffered();
}

pub fn gpu_processes(buffer: []u8, gpu: tm.GpuSample) ![]const u8 {
    const procs = gpu.processes orelse return "";
    if (procs.len == 0) return "No active GPU processes";
    var w: std.Io.Writer = .fixed(buffer);
    try w.print("GPU processes · {d} of {d} by VRAM", .{ procs.len, gpu.process_count });
    for (procs) |proc| {
        var amount: [40]u8 = undefined;
        const vram = if (proc.memory_bytes) |v| try bytes(&amount, @floatFromInt(v)) else "—";
        const kind = switch (proc.kind) {
            .both => "G+C",
            .graphics => "G",
            .compute => "C",
        };
        try w.print("\n{d: >8}  {s: >3}  {s: >9}  {s}", .{ proc.pid, kind, vram, proc.name[0..@min(proc.name.len, 128)] });
    }
    return w.buffered();
}

pub fn uptime(buffer: []u8, seconds: u64) ![]const u8 {
    if (seconds >= 86400) return std.fmt.bufPrint(buffer, "{d}d {d}h {d}m", .{ seconds / 86400, seconds / 3600 % 24, seconds / 60 % 60 });
    if (seconds >= 3600) return std.fmt.bufPrint(buffer, "{d}h {d}m", .{ seconds / 3600, seconds / 60 % 60 });
    return std.fmt.bufPrint(buffer, "{d}m", .{seconds / 60});
}
extern "c" fn localtime_r(*const std.c.time_t, *anyopaque) ?*anyopaque;
extern "c" fn _localtime64_s(*anyopaque, *const i64) c_int;
extern "c" fn strftime([*]u8, usize, [*:0]const u8, *const anyopaque) usize;
pub fn clock(buffer: []u8, seconds: i64, pattern: [:0]const u8) []const u8 {
    var local: [16]i64 = undefined;
    if (builtin.os.tag == .windows) {
        if (_localtime64_s(&local, &seconds) != 0) return "--";
    } else {
        const time: std.c.time_t = @intCast(seconds);
        if (localtime_r(&time, &local) == null) return "--";
    }
    const len = strftime(buffer.ptr, buffer.len, pattern.ptr, &local);
    return if (len > 0) buffer[0..len] else "--";
}
test "formatting matches the original frontend units and precision" {
    var b: [40]u8 = undefined;
    try std.testing.expectEqualStrings("1.5 KB", try bytes(&b, 1536));
    try std.testing.expectEqualStrings("12 GB", try bytes(&b, 12 * 1073741824));
    try std.testing.expectEqualStrings("0 B/s", try rate(&b, 0));
    try std.testing.expectEqualStrings("3d 2h 1m", try uptime(&b, 3 * 86400 + 2 * 3600 + 60));
}
