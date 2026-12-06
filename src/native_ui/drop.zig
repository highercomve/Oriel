//! Files dropped into a native-renderer page (docs/design/drag-and-drop-design.md,
//! section 3): one table per engine (`Engine.drops`).
//!
//! The table is core/file_handles.zig, shared with oriel.share's received
//! files: read-only descriptors behind u32 handles, with snapshot checks.
//!
//! A dropped folder is an entry of the same table (`Entry.dir`): the page
//! sees a `File` flagged as a directory (and, through
//! `DataTransferItem.webkitGetAsEntry()`, a directory entry), and
//! `oriel.drop.path` answers its path. The desktop backends add dropped
//! paths with `DropFiles.addDroppedPath` and describe each with
//! `writeFileItem`.

const std = @import("std");
const builtin = @import("builtin");
const file_handles = @import("../core/file_handles.zig");

pub const DropFiles = file_handles.FileHandles;
pub const Entry = file_handles.Entry;
pub const Error = file_handles.Error;
pub const max_read = file_handles.max_read;

/// A drop's file item for the page, appended to `out`:
/// ["file", mime, name, size, lastModifiedMs, handle] and, for a folder, a
/// trailing 1 (its size is 0 and its type empty, as a browser's folder
/// File). `name` is the file's base name: the path never reaches the page.
/// Invalid UTF-8 in `mime` or `name` becomes U+FFFD.
pub fn writeFileItem(gpa: std.mem.Allocator, out: *std.ArrayList(u8), mime: []const u8, name: []const u8, info: Entry, handle: u32) !void {
    try out.appendSlice(gpa, "[\"file\",");
    try appendJsonString(gpa, out, if (info.dir) "" else mime);
    try out.append(gpa, ',');
    try appendJsonString(gpa, out, name);
    try out.print(gpa, ",{d},{d},{d}", .{ if (info.dir) 0 else info.size, info.mtimeMs(), handle });
    try out.appendSlice(gpa, if (info.dir) ",1]" else "]");
}

/// `s` as a JSON string, its invalid UTF-8 as U+FFFD.
fn appendJsonString(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(gpa);
    if (!std.unicode.utf8ValidateSlice(s)) {
        var i: usize = 0;
        while (i < s.len) {
            const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
            if (len > 0 and i + len <= s.len and !std.meta.isError(std.unicode.utf8Decode(s[i .. i + len]))) {
                try clean.appendSlice(gpa, s[i .. i + len]);
                i += len;
            } else {
                try clean.appendSlice(gpa, "\u{FFFD}");
                i += 1;
            }
        }
    }
    const quoted = try std.json.Stringify.valueAlloc(gpa, if (clean.items.len > 0) clean.items else s, .{});
    defer gpa.free(quoted);
    try out.appendSlice(gpa, quoted);
}

pub fn sendDragLeave(engine: anytype, session: u32) void {
    var buf: [32]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "[\"leave\",{d}]", .{session}) catch return;
    const e = switch (@typeInfo(@TypeOf(engine))) {
        .pointer => |p| switch (@typeInfo(p.child)) {
            .pointer => engine.*,
            else => engine,
        },
        else => engine,
    };
    _ = e.dragEvent(0, json);
}

pub const DragKinds = struct {
    files: bool = false,
    plain: bool = false,
    uri_list: bool = false,
    html: bool = false,

    /// The strings the page sees: none with files, as in Chrome.
    pub fn strings(self: DragKinds) [3]?[]const u8 {
        if (self.files) return .{ null, null, null };
        return .{
            if (self.plain) "text/plain" else null,
            if (self.uri_list) "text/uri-list" else null,
            if (self.html) "text/html" else null,
        };
    }

    /// enter's items: [[kind, type], ...].
    pub fn writeItems(self: DragKinds, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try out.append(gpa, '[');
        var first = true;
        if (self.files) {
            try out.appendSlice(gpa, "[\"file\",\"\"]");
            first = false;
        }
        for (self.strings()) |mime| if (mime) |m| {
            if (!first) try out.append(gpa, ',');
            first = false;
            try out.print(gpa, "[\"string\",\"{s}\"]", .{m});
        };
        try out.append(gpa, ']');
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

test "writeFileItem: a file, a folder, escapes and invalid names" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const file: Entry = .{ .fd = undefined, .size = 20, .mtime_ns = 1_700_000_000_123 * std.time.ns_per_ms };
    try writeFileItem(gpa, &out, "text/plain", "a \"b\".txt", file, 7);
    try testing.expectEqualStrings("[\"file\",\"text/plain\",\"a \\\"b\\\".txt\",20,1700000000123,7]", out.items);

    // A folder: no type, no size, and the trailing flag.
    out.clearRetainingCapacity();
    const dir: Entry = .{ .fd = undefined, .size = 4096, .mtime_ns = 5 * std.time.ns_per_ms, .dir = true };
    try writeFileItem(gpa, &out, "application/zip", "My Folder.zip", dir, 9);
    try testing.expectEqualStrings("[\"file\",\"\",\"My Folder.zip\",0,5,9,1]", out.items);

    // Names the file system allows but JSON can't carry.
    out.clearRetainingCapacity();
    try writeFileItem(gpa, &out, "", "caf\xe9\n", file, 1);
    try testing.expectEqualStrings("[\"file\",\"\",\"caf\u{FFFD}\\n\",20,1700000000123,1]", out.items);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 6), parsed.value.array.items.len);
}

test "writeFileItem: allocation failures leave nothing behind" {
    const Case = struct {
        fn run(gpa: std.mem.Allocator, name: []const u8, dir: bool) !void {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            try writeFileItem(gpa, &out, "text/plain", name, .{ .fd = undefined, .size = 3, .mtime_ns = 0, .dir = dir }, 2);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{ "ok.txt", false });
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{ "bad\xff.txt", true });
}

test "a mixed drop: files and folders become items, other things are skipped" {
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin() and builtin.os.tag != .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "clip.mp4", .data = "12345" });
    try tmp.dir.createDirPath(testing.io, "Footage");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Footage/a.mov", .data = "x" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var table: DropFiles = .init(gpa);
    defer table.deinit();
    var items: std.ArrayList(u8) = .empty;
    defer items.deinit(gpa);
    // What each backend does with the paths the system lists.
    const names = [_][]const u8{ "clip.mp4", "Footage", "missing" };
    var kept: usize = 0;
    for (names) |name| {
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}" ++ std.fs.path.sep_str ++ "{s}", .{ root, name }, 0);
        defer gpa.free(path);
        const handle = (table.addDroppedPath(path) catch |err| switch (err) {
            error.OpenFailed => continue, // not there
            else => return err,
        }) orelse continue;
        if (kept > 0) try items.append(gpa, ',');
        try writeFileItem(gpa, &items, "", name, table.info(handle).?, handle);
        kept += 1;
    }
    try testing.expectEqual(@as(usize, 2), kept);
    try testing.expectEqual(@as(usize, 2), table.count());

    const list = try std.fmt.allocPrint(gpa, "[{s}]", .{items.items});
    defer gpa.free(list);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, list, .{});
    defer parsed.deinit();
    const file_item = parsed.value.array.items[0].array.items;
    const dir_item = parsed.value.array.items[1].array.items;
    try testing.expectEqualStrings("clip.mp4", file_item[2].string);
    try testing.expectEqual(@as(i64, 5), file_item[3].integer);
    try testing.expectEqual(@as(usize, 6), file_item.len);
    try testing.expectEqualStrings("Footage", dir_item[2].string);
    try testing.expectEqual(@as(i64, 0), dir_item[3].integer);
    try testing.expectEqual(@as(i64, 1), dir_item[6].integer);

    // The folder's handle answers a path and no bytes; the file's both.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const file_handle: u32 = @intCast(file_item[5].integer);
    const dir_handle: u32 = @intCast(dir_item[5].integer);
    try table.read(file_handle, 0, 5, &out);
    try testing.expectEqualStrings("12345", out.items);
    try testing.expectError(error.NotAFile, table.read(dir_handle, 0, 1, &out));
    const dir_path = try table.nativePath(gpa, dir_handle);
    defer gpa.free(dir_path);
    try testing.expect(std.mem.endsWith(u8, dir_path, std.fs.path.sep_str ++ "Footage"));
}
