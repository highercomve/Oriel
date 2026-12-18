//! Linux graphics telemetry, sampled on the same worker as CPU and memory.
//! DRM identifies cards without depending on connector names or render nodes.
const std = @import("std");
const tm = @import("telemetry.zig");
const nvml = @import("gpu_nvml.zig");
const Io = std.Io;
const drm_path = "/sys/class/drm";
const whitespace = " \t\r\n";
const pcie_every = 5;

const Device = struct {
    id: [32]u8 = @splat(0),
    name: [128]u8 = @splat(0),
    pcie: nvml.PcieRates = .{},
    source: union(enum) {
        nvidia: nvml.Handle,
        drm: struct {
            path: [64]u8 = @splat(0),
            hwmon: [96]u8 = @splat(0),
            amd: bool,
        },
    },
};

pub const Sampler = struct {
    nvidia: ?nvml.Nvml = null,
    devices: [tm.max_gpus]Device = undefined,
    count: usize = 0,
    pcie_tick: u8 = 0,

    pub fn init(io: Io) !Sampler {
        var result: Sampler = .{ .nvidia = nvml.Nvml.init() };
        errdefer result.deinit();
        if (result.nvidia) |n| result.discover_nvidia(n);
        if (try open_dir(io, Io.Dir.cwd(), drm_path)) |drm| {
            defer drm.close(io);
            try result.discover_drm(io, drm);
        }
        std.mem.sort(Device, result.devices[0..result.count], {}, struct {
            fn less(_: void, a: Device, b: Device) bool {
                return std.mem.lessThan(u8, std.mem.sliceTo(&a.id, 0), std.mem.sliceTo(&b.id, 0));
            }
        }.less);
        return result;
    }

    pub fn deinit(s: *Sampler) void {
        if (s.nvidia) |*n| n.deinit();
    }

    fn discover_nvidia(s: *Sampler, n: nvml.Nvml) void {
        for (0..@min(n.device_count(), tm.max_gpus)) |index| {
            const handle = n.device_handle(@intCast(index)) orelse continue;
            var d: Device = .{ .source = .{ .nvidia = handle } };
            if (n.pci_address(handle, &d.id) == null) _ = std.fmt.bufPrint(&d.id, "nvidia-{d}", .{index}) catch unreachable;
            if (n.device_name(handle, &d.name) == null or d.name[0] == 0) write_name(&d, "NVIDIA GPU");
            s.devices[s.count] = d;
            s.count += 1;
        }
    }

    fn discover_drm(s: *Sampler, io: Io, drm: Io.Dir) !void {
        var entries = drm.iterate();
        while (s.count < s.devices.len) {
            const entry = (try entries.next(io)) orelse break;
            if (card_index(entry.name) == null) continue;
            var path: [64]u8 = undefined;
            const device = std.fmt.bufPrint(&path, "{s}/device", .{entry.name}) catch unreachable;
            var link: [std.fs.max_path_bytes]u8 = undefined;
            const link_len = drm.readLink(io, device, &link) catch |err| switch (err) {
                error.FileNotFound, error.NotLink, error.AccessDenied, error.PermissionDenied => 0,
                else => return err,
            };
            const id = if (link_len > 0) std.fs.path.basename(link[0..link_len]) else entry.name;
            if (id.len >= 32 or s.contains(id)) continue;
            const vendor = (try attribute(u16, io, drm, device, "vendor", 0)) orelse continue;
            const model = try attribute(u16, io, drm, device, "device", 0);
            const amd = vendor == 0x1002;
            var d: Device = .{ .source = .{ .drm = .{ .amd = amd } } };
            @memcpy(d.id[0..id.len], id);
            @memcpy(d.source.drm.path[0..device.len], device);
            try find_hwmon(io, drm, device, &d.source.drm.hwmon);
            const brand: []const u8 = switch (vendor) {
                0x1002 => "AMD",
                0x10de => "NVIDIA",
                0x8086 => "Intel",
                else => "PCI",
            };
            var name: [128]u8 = undefined;
            if (model) |code| {
                if (try pci_name(io, vendor, code, &name)) |found| {
                    _ = std.fmt.bufPrint(&d.name, "{s} {s}", .{ brand, found[0..@min(found.len, 110)] }) catch unreachable;
                } else {
                    _ = std.fmt.bufPrint(&d.name, "{s} GPU ({x:0>4}:{x:0>4})", .{ brand, vendor, code }) catch unreachable;
                }
            } else write_name(&d, std.fmt.bufPrint(&name, "{s} GPU", .{brand}) catch unreachable);
            s.devices[s.count] = d;
            s.count += 1;
        }
    }

    fn contains(s: *const Sampler, id: []const u8) bool {
        for (s.devices[0..s.count]) |d| if (std.mem.eql(u8, std.mem.sliceTo(&d.id, 0), id)) return true;
        return false;
    }

    pub fn sample(s: *Sampler, io: Io, arena: std.mem.Allocator, procs: []const tm.ProcessRow, include_processes: bool) ![]tm.GpuSample {
        const rows = try arena.alloc(tm.GpuSample, s.count);
        const refresh_pcie = s.pcie_tick == 0;
        s.pcie_tick = (s.pcie_tick + 1) % pcie_every;
        for (s.devices[0..s.count], rows) |*d, *row| {
            row.* = .{
                .id = try arena.dupe(u8, std.mem.sliceTo(&d.id, 0)),
                .name = try arena.dupe(u8, std.mem.sliceTo(&d.name, 0)),
            };
            switch (d.source) {
                .nvidia => |handle| {
                    const api = s.nvidia.?;
                    api.sample(handle, row);
                    if (include_processes) try api.sample_processes(handle, arena, row);
                    if (refresh_pcie) d.pcie = api.pcie_rates(handle);
                    row.pcie_rx_bps = d.pcie.rx_bps;
                    row.pcie_tx_bps = d.pcie.tx_bps;
                    if (row.processes) |list| for (list) |*gpu_proc| {
                        for (procs) |proc| if (proc.pid == gpu_proc.pid) {
                            // Both strings are already owned by this sample's arena.
                            gpu_proc.name = proc.name;
                            gpu_proc.executable = proc.executable;
                            break;
                        };
                    };
                },
                .drm => |device| {
                    var path: [128]u8 = undefined;
                    var hwmon: [128]u8 = undefined;
                    const base = std.fmt.bufPrint(&path, "{s}/{s}", .{ drm_path, std.mem.sliceTo(&device.path, 0) }) catch unreachable;
                    const hw = if (device.hwmon[0] != 0) std.fmt.bufPrint(&hwmon, "{s}/{s}", .{ drm_path, std.mem.sliceTo(&device.hwmon, 0) }) catch unreachable else null;
                    try sample_drm(io, Io.Dir.cwd(), base, hw, device.amd, row);
                },
            }
        }
        return rows;
    }
};

fn write_name(d: *Device, name: []const u8) void {
    const len = @min(name.len, d.name.len - 1);
    @memcpy(d.name[0..len], name[0..len]);
    d.name[len] = 0;
}

fn open_dir(io: Io, dir: Io.Dir, path: []const u8) !?Io.Dir {
    return dir.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied, error.PermissionDenied, error.NoDevice => null,
        else => return err,
    };
}

fn card_index(name: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, name, "card") or name.len == 4) return null;
    for (name[4..]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, name[4..], 10) catch null;
}

fn find_hwmon(io: Io, drm: Io.Dir, device: []const u8, out: *[96]u8) !void {
    var path: [96]u8 = undefined;
    const base = std.fmt.bufPrint(&path, "{s}/hwmon", .{device}) catch unreachable;
    const dir = (try open_dir(io, drm, base)) orelse return;
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "hwmon") or entry.name.len > 20) continue;
        _ = std.fmt.bufPrint(out, "{s}/{s}", .{ base, entry.name }) catch unreachable;
        return;
    }
}

fn sample_drm(io: Io, dir: Io.Dir, path: []const u8, hwmon: ?[]const u8, amd: bool, row: *tm.GpuSample) !void {
    if (amd) {
        if (try attribute(u32, io, dir, path, "gpu_busy_percent", 10)) |busy| {
            if (busy <= 100) row.utilization = busy;
        }
        row.vram = try memory_pool(io, dir, path, "mem_info_vram_total", "mem_info_vram_used");
        row.shared_memory = try memory_pool(io, dir, path, "mem_info_gtt_total", "mem_info_gtt_used");
        var buf: [1024]u8 = undefined;
        row.memory_mhz = active_clock(try read_attribute(io, dir, path, "pp_dpm_mclk", &buf));
    }
    if (hwmon) |hw| {
        if (try attribute(i64, io, dir, hw, "temp1_input", 10)) |v| row.temp_c = tm.round1(@as(f64, @floatFromInt(v)) / 1000);
        if (try attribute(u32, io, dir, hw, "power1_average", 10) orelse try attribute(u32, io, dir, hw, "power1_input", 10)) |v| row.power_w = @as(f64, @floatFromInt(v)) / 1e6;
        if (try attribute(u32, io, dir, hw, "power1_cap", 10)) |v| row.power_limit_w = @as(f64, @floatFromInt(v)) / 1e6;
        if (try attribute(u64, io, dir, hw, "freq1_input", 10)) |v| row.core_mhz = std.math.cast(u32, v / 1_000_000);
        row.fan_rpm = try attribute(u32, io, dir, hw, "fan1_input", 10);
    }
}

fn memory_pool(io: Io, dir: Io.Dir, path: []const u8, total_file: []const u8, used_file: []const u8) !?tm.GpuMemory {
    const total = (try attribute(u64, io, dir, path, total_file, 10)) orelse return null;
    const used = (try attribute(u64, io, dir, path, used_file, 10)) orelse return null;
    return if (total > 0) .{ .used_bytes = used, .total_bytes = total } else null;
}

fn active_clock(input: []const u8) ?u32 {
    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (!std.mem.endsWith(u8, std.mem.trimEnd(u8, line, whitespace), "*")) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
        const clock = std.mem.trimStart(u8, line[colon + 1 ..], whitespace);
        const unit = std.ascii.indexOfIgnoreCase(clock, "mhz") orelse return null;
        return std.fmt.parseInt(u32, std.mem.trimEnd(u8, clock[0..unit], whitespace), 10) catch null;
    }
    return null;
}

fn read_attribute(io: Io, dir: Io.Dir, base: []const u8, key: []const u8, buf: []u8) ![]const u8 {
    var path_buf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ base, key }) catch unreachable;
    const value = dir.readFile(io, path, buf) catch |err| switch (err) {
        // A sysfs attribute can exist but return EIO when its sensor is off.
        error.FileNotFound, error.NotDir, error.AccessDenied, error.PermissionDenied, error.NoDevice, error.InputOutput => return "",
        else => return err,
    };
    return std.mem.trim(u8, value, whitespace);
}

fn attribute(comptime T: type, io: Io, dir: Io.Dir, base: []const u8, key: []const u8, radix: u8) !?T {
    var buf: [64]u8 = undefined;
    return std.fmt.parseInt(T, try read_attribute(io, dir, base, key, &buf), radix) catch null;
}

/// Optional distro PCI database, read once during discovery, not per sample.
fn pci_name(io: Io, vendor: u16, device: u16, out: []u8) !?[]const u8 {
    const paths = [_][]const u8{ "/usr/share/hwdata/pci.ids", "/usr/share/misc/pci.ids", "/usr/share/pci.ids" };
    for (paths) |path| {
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied, error.PermissionDenied => continue,
            else => return err,
        };
        defer file.close(io);
        var buf: [2048]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        return scan_pci_names(&reader.interface, vendor, device, out) catch |err| switch (err) {
            error.ReadFailed => return reader.err orelse err,
            error.StreamTooLong => null, // Optional name database; fall back to the PCI IDs.
        };
    }
    return null;
}

fn scan_pci_names(reader: *Io.Reader, vendor: u16, device: u16, out: []u8) !?[]const u8 {
    var matches_vendor = false;
    while (try reader.takeDelimiter('\n')) |line| {
        if (line.len < 6 or line[0] == '#') continue;
        if (line[0] != '\t') {
            if (matches_vendor) break;
            matches_vendor = (std.fmt.parseInt(u16, line[0..4], 16) catch continue) == vendor;
        } else if (matches_vendor and line[1] != '\t') {
            const code = std.fmt.parseInt(u16, line[1..5], 16) catch continue;
            if (code != device) continue;
            const name = std.mem.trim(u8, line[5..], whitespace);
            const len = @min(name.len, out.len);
            @memcpy(out[0..len], name[0..len]);
            return out[0..len];
        }
    }
    return null;
}

test "only primary DRM nodes; clock and PCI model parsing" {
    try std.testing.expectEqual(@as(?u32, 18), card_index("card18"));
    for ([_][]const u8{ "card1-DP-1", "renderD128", "card", "card+1" }) |name| try std.testing.expectEqual(@as(?u32, null), card_index(name));
    try std.testing.expectEqual(@as(?u32, 3000), active_clock("0: 200Mhz\n1: 3000Mhz *\n"));
    try std.testing.expectEqual(@as(?u32, null), active_clock("0: 200Mhz\n"));
    var reader = Io.Reader.fixed("1002  AMD\n\t1000  Other GPU\n\t\t164e 0000  Subsystem\n\t164e  Raphael [Radeon 610M]\n");
    var name: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Raphael [Radeon 610M]", (try scan_pci_names(&reader, 0x1002, 0x164e, &name)).?);
}

test "DRM keeps zero distinct from unavailable and separates VRAM from shared memory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    for ([_][2][]const u8{
        .{ "gpu_busy_percent", "0\n" },    .{ "mem_info_vram_total", "1024" }, .{ "mem_info_vram_used", "256" },
        .{ "mem_info_gtt_total", "4096" }, .{ "mem_info_gtt_used", "512" },    .{ "temp1_input", "51500" },
    }) |entry| try tmp.dir.writeFile(io, .{ .sub_path = entry[0], .data = entry[1] });
    var row: tm.GpuSample = .{ .id = "test", .name = "test GPU" };
    try sample_drm(io, tmp.dir, ".", ".", true, &row);
    try std.testing.expectEqual(@as(?u32, 0), row.utilization);
    try std.testing.expectEqual(@as(?u32, null), row.fan_rpm);
    try std.testing.expectEqual(@as(?f64, 51.5), row.temp_c);
    try std.testing.expectEqual(@as(f64, 25), row.vram.?.percent());
    try std.testing.expectEqual(@as(u64, 512), row.shared_memory.?.used_bytes);
}

fn sample_allocations(gpa: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s: Sampler = .{ .count = 1 };
    s.devices[0] = .{ .source = .{ .drm = .{ .amd = false } } };
    s.devices[0].id[0] = '0';
    write_name(&s.devices[0], "GPU test fixture");
    const rows = try s.sample(std.testing.io, arena.allocator(), &.{}, false);
    try std.testing.expectEqualStrings("GPU test fixture", rows[0].name);
}

test "GPU sample arena handles allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sample_allocations, .{});
}
