//! Files the page may read without ever seeing a path: files dropped into a
//! native-renderer page (docs/design/drag-and-drop-design.md, section 3: one table
//! per engine, `Engine.drops`) and files other apps share (oriel.share).
//!
//! The capability is an open read-only descriptor, never a path: a backend
//! opens each file when it arrives (`addPath`, or `addFd` for a descriptor
//! the OS handed over) and the page gets a u32 handle for it. Reads go
//! through `read` (the native renderer's `host.fileRead(reqId, handle,
//! offset, length)`); nothing here opens a path the page names.
//!
//! Snapshot semantics, as browsers have them: every read checks the file's
//! size and mtime again, and a file that changed since it was added reads
//! as NotReadable.
//!
//! A drop may also keep a folder (`addDroppedPath`): an open directory
//! descriptor that reads no bytes and answers only `nativePath`, so a
//! trusted app can walk the folder in Zig. Nothing else opens one.
//!
//! Linux and Android (Linux syscalls), macOS and iOS (libc: Zig's std has
//! no portable fstat), Windows (kernel32: a file HANDLE). Elsewhere the
//! table exists, so the engine compiles, but nothing can be added.

const std = @import("std");
const builtin = @import("builtin");

const darwin = builtin.os.tag.isDarwin();
const windows = builtin.os.tag == .windows;
const supported = builtin.os.tag == .linux or darwin or windows;
const linux = std.os.linux;
const win = struct {
    const HANDLE = *anyopaque;
    const BOOL = c_int;
    const DWORD = u32;
    const FILETIME = extern struct { low: DWORD, high: DWORD };
    const BY_HANDLE_FILE_INFORMATION = extern struct {
        attributes: DWORD,
        created: FILETIME,
        accessed: FILETIME,
        written: FILETIME,
        volume_serial: DWORD,
        size_high: DWORD,
        size_low: DWORD,
        links: DWORD,
        index_high: DWORD,
        index_low: DWORD,
    };
    const OVERLAPPED = extern struct { internal: usize = 0, internal_high: usize = 0, offset: DWORD, offset_high: DWORD, event: ?HANDLE = null };
    const GENERIC_READ: DWORD = 0x80000000;
    const FILE_WRITE_ATTRIBUTES: DWORD = 0x100;
    const FILE_SHARE_ALL: DWORD = 0x1 | 0x2 | 0x4; // read, write, delete
    const OPEN_EXISTING: DWORD = 3;
    /// Folders open too (then refused as not regular, not as a failure).
    const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x02000000;
    const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x10;
    const FILE_ATTRIBUTE_DEVICE: DWORD = 0x40;
    const ERROR_HANDLE_EOF: DWORD = 38;
    const invalid: usize = std.math.maxInt(usize);
    /// FILETIME's epoch (1601) to the Unix one, in its 100 ns units.
    const epoch_delta: i128 = 116444736000000000;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, sa: ?*anyopaque, disposition: DWORD, flags: DWORD, template: ?HANDLE) callconv(.winapi) usize;
    extern "kernel32" fn GetFileInformationByHandle(h: HANDLE, info: *BY_HANDLE_FILE_INFORMATION) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, len: DWORD, read: *DWORD, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
    extern "kernel32" fn DuplicateHandle(src: HANDLE, h: HANDLE, dst: HANDLE, out: *HANDLE, access: DWORD, inherit: BOOL, options: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
    extern "kernel32" fn GetFinalPathNameByHandleW(h: HANDLE, buf: [*]u16, len: DWORD, flags: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn SetFileTime(h: HANDLE, created: ?*const FILETIME, accessed: ?*const FILETIME, written: ?*const FILETIME) callconv(.winapi) BOOL;
};

/// At most this many bytes per read (JS reads bigger blobs in chunks).
pub const max_read: u64 = 64 * 1024 * 1024;

pub const Error = error{
    /// No such handle (never given, or released).
    BadHandle,
    /// The file changed since it was added (size or mtime), or a read failed.
    NotReadable,
    /// A read longer than `max_read`.
    TooLarge,
    /// Not a regular file (a descriptor given to `addFd`).
    NotAFile,
    /// Opening the path failed.
    OpenFailed,
    /// Out of handles (4 billion live ones) or this OS has no table yet.
    Unsupported,
    OutOfMemory,
};

pub const Entry = struct {
    fd: Fd,
    size: u64,
    /// Modification time, ns since the epoch.
    mtime_ns: i128,
    /// A folder (`addDroppedPath` only): size 0, and nothing to read or to
    /// compare against a snapshot, since a folder's mtime moves with every
    /// file added to it. Its path is all it gives.
    dir: bool = false,

    /// lastModified for File: ms since the epoch.
    pub fn mtimeMs(e: Entry) i64 {
        return @intCast(@divFloor(e.mtime_ns, std.time.ns_per_ms));
    }
};

const Fd = if (windows) win.HANDLE else i32;

pub const FileHandles = struct {
    gpa: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    next: u32 = 1,
    mutex: std.Io.Mutex = .init,

    pub fn init(gpa: std.mem.Allocator) FileHandles {
        return .{ .gpa = gpa };
    }

    /// Closes every descriptor (the engine, or the app, goes).
    pub fn deinit(d: *FileHandles) void {
        std.Io.Threaded.mutexLock(@constCast(&d.mutex));
        defer std.Io.Threaded.mutexUnlock(@constCast(&d.mutex));
        var it = d.entries.valueIterator();
        while (it.next()) |e| closeFd(e.fd);
        d.entries.deinit(d.gpa);
        d.entries = .empty;
    }

    /// Keep `fd` (a descriptor the OS gave: Android's ParcelFileDescriptor
    /// for a drop) and return its handle. Takes ownership: the
    /// descriptor is closed on failure too. Regular files only.
    pub fn addFd(d: *FileHandles, fd: Fd) Error!u32 {
        if (!supported) return error.Unsupported;
        errdefer closeFd(fd);
        const st = try stat(fd);
        if (!st.regular) return error.NotAFile;
        return d.keep(fd, st);
    }

    /// Open a file read-only and keep it: its handle, or null when it isn't
    /// a regular file (a directory, a FIFO; folders go through
    /// `addDroppedPath`).
    pub fn addPath(d: *FileHandles, path: [:0]const u8) Error!?u32 {
        if (!supported) return error.Unsupported;
        const fd = openRead(path) orelse return error.OpenFailed;
        errdefer closeFd(fd);
        const st = try stat(fd);
        if (!st.regular) {
            closeFd(fd);
            return null;
        }
        return try d.keep(fd, st);
    }

    /// Open a dropped path read-only and keep it: its handle, or null when
    /// it is neither a regular file nor a folder (a FIFO, a device). A
    /// folder's `info(h).?.dir` is true. Only the drop backends call this,
    /// on a path the OS gave for a drag the user made.
    pub fn addDroppedPath(d: *FileHandles, path: [:0]const u8) Error!?u32 {
        if (!supported) return error.Unsupported;
        const fd = openRead(path) orelse return error.OpenFailed;
        errdefer closeFd(fd);
        const st = try stat(fd);
        if (!st.regular and !st.dir) {
            closeFd(fd);
            return null;
        }
        return try d.keep(fd, st);
    }

    fn keep(d: *FileHandles, fd: Fd, st: Stat) Error!u32 {
        std.Io.Threaded.mutexLock(@constCast(&d.mutex));
        defer std.Io.Threaded.mutexUnlock(@constCast(&d.mutex));
        try d.entries.ensureUnusedCapacity(d.gpa, 1);
        // Sequential, skipping 0 and handles still in use after a wrap.
        var tries: u32 = 0;
        while (d.next == 0 or d.entries.contains(d.next)) : (tries += 1) {
            if (tries == std.math.maxInt(u32)) return error.Unsupported;
            d.next +%= 1;
        }
        const handle = d.next;
        d.next +%= 1;
        d.entries.putAssumeCapacity(handle, .{ .fd = fd, .size = if (st.dir) 0 else st.size, .mtime_ns = st.mtime_ns, .dir = st.dir });
        return handle;
    }

    /// An owned duplicate, acquired while release cannot recycle the descriptor.
    pub fn duplicate(d: *FileHandles, handle: u32) Error!std.Io.File {
        const e = try d.dupEntry(handle);
        return .{ .handle = if (windows) @ptrCast(e.fd) else e.fd, .flags = .{ .nonblocking = false } };
    }

    /// The handle's entry with a duplicate descriptor (the caller closes
    /// it), taken under the lock, so release can't recycle the original
    /// meanwhile; the caller then works on it without holding the lock.
    fn dupEntry(d: *FileHandles, handle: u32) Error!Entry {
        std.Io.Threaded.mutexLock(&d.mutex);
        defer std.Io.Threaded.mutexUnlock(&d.mutex);
        var e = d.entries.get(handle) orelse return error.BadHandle;
        if (e.dir) return error.NotAFile;
        try check(e);
        if (windows) {
            const process = win.GetCurrentProcess();
            var copy: win.HANDLE = undefined;
            if (win.DuplicateHandle(process, e.fd, process, &copy, 0, 0, 2) == 0) return error.NotReadable;
            e.fd = copy;
            return e;
        }
        if (!supported) return error.Unsupported;
        const copy = std.c.dup(e.fd);
        if (copy < 0) return error.NotReadable;
        e.fd = copy;
        return e;
    }

    /// What the page is told about a handle (size, mtime); fd remains borrowed.
    pub fn info(d: *const FileHandles, handle: u32) ?Entry {
        std.Io.Threaded.mutexLock(@constCast(&d.mutex));
        defer std.Io.Threaded.mutexUnlock(@constCast(&d.mutex));
        return d.entries.get(handle);
    }

    /// Append up to `len` bytes from `offset` to `out` (fewer at the end of
    /// the file). NotReadable when the file changed since it was added.
    /// Reads a duplicate descriptor outside the lock: a read of up to
    /// `max_read` must not stall every other handle's calls.
    pub fn read(d: *FileHandles, handle: u32, offset: u64, len: u64, out: *std.ArrayList(u8)) Error!void {
        if (len > max_read) return error.TooLarge;
        const e = try d.dupEntry(handle);
        defer closeFd(e.fd);
        const want: usize = @intCast(if (offset >= e.size) 0 else @min(len, e.size - offset));
        try out.ensureUnusedCapacity(d.gpa, want);
        var done: usize = 0;
        while (done < want) {
            const dst = out.unusedCapacitySlice()[0 .. want - done];
            const n = try preadFd(e.fd, dst, offset + done);
            if (n == 0) return error.NotReadable; // shorter than its snapshot
            out.items.len += n;
            done += n;
        }
        // Changed while it was read: the bytes may be a mix.
        try check(e);
    }

    /// Close a handle's descriptor (its last File was collected, its share
    /// released). Unknown
    /// handles are ignored.
    pub fn release(d: *FileHandles, handle: u32) void {
        std.Io.Threaded.mutexLock(@constCast(&d.mutex));
        defer std.Io.Threaded.mutexUnlock(@constCast(&d.mutex));
        const kv = d.entries.fetchRemove(handle) orelse return;
        closeFd(kv.value.fd);
    }

    pub fn count(d: *const FileHandles) usize {
        std.Io.Threaded.mutexLock(@constCast(&d.mutex));
        defer std.Io.Threaded.mutexUnlock(@constCast(&d.mutex));
        return d.entries.count();
    }

    /// Where a kept file is now (it may have moved since it was added),
    /// for an OS API that takes only paths: Windows' share sheet
    /// (StorageFile.GetFileFromPathAsync). Never for the page. UTF-8, no
    /// `\\?\` prefix; the caller frees it. NotReadable when the file
    /// changed since it was added; Unsupported off Windows.
    pub fn currentPath(d: *const FileHandles, gpa: std.mem.Allocator, handle: u32) Error![]u8 {
        std.Io.Threaded.mutexLock(@constCast(&d.mutex));
        defer std.Io.Threaded.mutexUnlock(@constCast(&d.mutex));
        if (!windows) return error.Unsupported;
        const e = d.entries.get(handle) orelse return error.BadHandle;
        try check(e);
        var buf: [32768]u16 = undefined;
        const n = win.GetFinalPathNameByHandleW(e.fd, &buf, buf.len, 0);
        if (n == 0 or n >= buf.len) return error.NotReadable;
        var w: []const u16 = buf[0..n];
        const unc = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\UNC\\");
        const local = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
        if (std.mem.startsWith(u16, w, unc)) {
            // \\?\UNC\server\share -> \\server\share
            w = buf[unc.len - 2 .. n];
            buf[unc.len - 2] = '\\';
            buf[unc.len - 1] = '\\';
        } else if (std.mem.startsWith(u16, w, local)) {
            w = w[local.len..];
        }
        return std.unicode.utf16LeToUtf8Alloc(gpa, w) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotReadable,
        };
    }

    /// Where a kept file lives now, for a trusted app that forwards it
    /// (a transfer engine opens the path): Linux reads the kernel's magic
    /// link, macOS asks the descriptor with F_GETPATH, Windows reuses
    /// `currentPath`. A file the user deleted after dropping it answers
    /// NotReadable rather than a path that no longer opens. NotReadable
    /// when the file changed since it was added, too; the caller frees it.
    pub fn nativePath(d: *const FileHandles, gpa: std.mem.Allocator, handle: u32) Error![]u8 {
        if (windows) return d.currentPath(gpa, handle);
        std.Io.Threaded.mutexLock(@constCast(&d.mutex));
        defer std.Io.Threaded.mutexUnlock(@constCast(&d.mutex));
        const e = d.entries.get(handle) orelse return error.BadHandle;
        try check(e);
        if (darwin) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            // Darwin's F_GETPATH (0x32): the descriptor's own path, when the
            // file system still has it. A deleted file's descriptor has
            // none: NotReadable, like Linux's marker below.
            // It answers 0 (not a length) and a NUL-terminated path.
            const rc = std.c.fcntl(e.fd, 0x32, &buf);
            if (rc == -1) return error.NotReadable;
            const path = std.mem.sliceTo(&buf, 0);
            if (path.len == 0 or path.len == buf.len) return error.NotReadable;
            return gpa.dupe(u8, path) catch error.OutOfMemory;
        }
        // Linux: /proc/self/fd/N is a magic link to the file the descriptor
        // opened; reading it answers the original path, or the original
        // path with a marker once the file is gone.
        var link: [std.fs.max_path_bytes]u8 = undefined;
        var tmp: [24:0]u8 = undefined;
        const name = std.fmt.bufPrintZ(&tmp, "/proc/self/fd/{d}", .{e.fd}) catch return error.NotReadable;
        const n = std.c.readlink(name.ptr, &link, link.len);
        if (n <= 0 or n > link.len) return error.NotReadable;
        const w: []u8 = link[0..@intCast(n)];
        if (std.mem.endsWith(u8, w, " (deleted)")) {
            // The inode is still open, but its path no longer opens; a
            // transfer engine would fail on it later anyway.
            return error.NotReadable;
        }
        return gpa.dupe(u8, w) catch error.OutOfMemory;
    }
};

const Stat = struct { regular: bool, dir: bool = false, size: u64, mtime_ns: i128 };

/// Open `path` read-only (null on failure). NONBLOCK: a FIFO dropped by
/// mistake doesn't hang the UI thread in open (it's then refused as not
/// regular; regular files ignore it).
fn openRead(path: [*:0]const u8) ?Fd {
    if (windows) {
        // Shared for reading, writing and deleting, as Chromium opens a
        // dropped file: the user's other programs keep working with it.
        const wide = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, std.mem.span(path)) catch return null;
        defer std.heap.page_allocator.free(wide);
        const h = win.CreateFileW(wide.ptr, win.GENERIC_READ, win.FILE_SHARE_ALL, null, win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS, null);
        if (h == 0 or h == win.invalid) return null;
        return @ptrFromInt(h);
    }
    if (darwin) {
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true });
        return if (fd < 0) null else fd;
    }
    if (!supported) return null;
    const rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

fn stat(fd: Fd) Error!Stat {
    if (!supported) return error.Unsupported;
    if (windows) {
        var info: win.BY_HANDLE_FILE_INFORMATION = undefined;
        if (win.GetFileInformationByHandle(fd, &info) == 0) return error.NotReadable;
        const ft = (@as(i128, info.written.high) << 32) | info.written.low;
        return .{
            .regular = info.attributes & (win.FILE_ATTRIBUTE_DIRECTORY | win.FILE_ATTRIBUTE_DEVICE) == 0,
            .dir = info.attributes & win.FILE_ATTRIBUTE_DIRECTORY != 0,
            .size = (@as(u64, info.size_high) << 32) | info.size_low,
            .mtime_ns = (ft - win.epoch_delta) * 100,
        };
    }
    if (darwin) {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0) return error.NotReadable;
        const m = st.mtime();
        return .{
            .regular = st.mode & std.c.S.IFMT == std.c.S.IFREG,
            .dir = st.mode & std.c.S.IFMT == std.c.S.IFDIR,
            .size = @intCast(@max(st.size, 0)),
            .mtime_ns = @as(i128, m.sec) * std.time.ns_per_s + m.nsec,
        };
    }
    var st: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true, .MTIME = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return error.NotReadable;
    return .{
        .regular = linux.S.ISREG(st.mode),
        .dir = linux.S.ISDIR(st.mode),
        .size = st.size,
        .mtime_ns = @as(i128, st.mtime.sec) * std.time.ns_per_s + st.mtime.nsec,
    };
}

/// The file is still what was added (a folder has no snapshot).
fn check(e: Entry) Error!void {
    if (e.dir) return;
    const st = try stat(e.fd);
    if (st.size != e.size or st.mtime_ns != e.mtime_ns) return error.NotReadable;
}

fn preadFd(fd: Fd, buf: []u8, offset: u64) Error!usize {
    if (!supported) return error.Unsupported;
    if (windows) {
        // At `offset` (OVERLAPPED's, on a synchronous handle): no shared
        // file position.
        var ov: win.OVERLAPPED = .{ .offset = @truncate(offset), .offset_high = @truncate(offset >> 32) };
        var got: win.DWORD = 0;
        const len: win.DWORD = @intCast(@min(buf.len, std.math.maxInt(win.DWORD)));
        if (win.ReadFile(fd, buf.ptr, len, &got, &ov) == 0) {
            if (win.GetLastError() == win.ERROR_HANDLE_EOF) return 0;
            return error.NotReadable;
        }
        return got;
    }
    if (darwin) while (true) {
        const rc = std.c.pread(fd, buf.ptr, buf.len, @intCast(offset));
        if (rc >= 0) return @intCast(rc);
        if (std.c.errno(rc) == .INTR) continue;
        return error.NotReadable;
    };
    while (true) {
        const rc = linux.pread(fd, buf.ptr, buf.len, @intCast(offset));
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return error.NotReadable,
        }
    }
}

fn closeFd(fd: Fd) void {
    if (windows) _ = win.CloseHandle(fd) else if (darwin) _ = std.c.close(fd) else if (supported) _ = linux.close(fd);
}

// ---------------------------------------------------------------------------

const testing = std.testing;

/// The absolute path of `name` in `tmp` (NUL-terminated, owned).
fn tmpPath(tmp: *testing.TmpDir, name: []const u8) ![:0]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buf);
    return std.fmt.allocPrintSentinel(testing.allocator, "{s}/{s}", .{ buf[0..len], name }, 0);
}

/// Set a file's access and modification times to `sec` (the tests).
fn setMtime(path: [*:0]const u8, sec: i64) !void {
    if (windows) {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(testing.allocator, std.mem.span(path));
        defer testing.allocator.free(wide);
        const h = win.CreateFileW(wide.ptr, win.FILE_WRITE_ATTRIBUTES, win.FILE_SHARE_ALL, null, win.OPEN_EXISTING, 0, null);
        try testing.expect(h != 0 and h != win.invalid);
        defer _ = win.CloseHandle(@ptrFromInt(h));
        const t: u64 = @intCast(@as(i128, sec) * 10_000_000 + win.epoch_delta);
        const ft: win.FILETIME = .{ .low = @truncate(t), .high = @truncate(t >> 32) };
        try testing.expect(win.SetFileTime(@ptrFromInt(h), null, &ft, &ft) != 0);
        return;
    }
    if (darwin) {
        const times = [2]std.c.timespec{ .{ .sec = sec, .nsec = 0 }, .{ .sec = sec, .nsec = 0 } };
        try testing.expectEqual(@as(c_int, 0), std.c.utimensat(std.c.AT.FDCWD, path, &times, 0));
        return;
    }
    // (isize: 32 bits on armv7 and x86 Android.)
    const times = [2]linux.timespec{ .{ .sec = @intCast(sec), .nsec = 0 }, .{ .sec = @intCast(sec), .nsec = 0 } };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.utimensat(linux.AT.FDCWD, path, &times, 0)));
}

test "FileHandles: add, read, release" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "hello, drop" });
    const path = try tmpPath(&tmp, "a.txt");
    defer testing.allocator.free(path);

    var d: FileHandles = .init(testing.allocator);
    defer d.deinit();
    const h = (try d.addPath(path)).?;
    try testing.expect(h != 0);
    try testing.expectEqual(@as(u64, 11), d.info(h).?.size);
    try testing.expect(d.info(h).?.mtimeMs() > 0);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try d.read(h, 0, 5, &out);
    try testing.expectEqualStrings("hello", out.items);
    out.clearRetainingCapacity();
    // Past the end: what there is; beyond it, nothing.
    try d.read(h, 7, 100, &out);
    try testing.expectEqualStrings("drop", out.items);
    out.clearRetainingCapacity();
    try d.read(h, 50, 10, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expectError(error.TooLarge, d.read(h, 0, max_read + 1, &out));

    // A second file gets its own handle; a released one reads no more.
    const h2 = (try d.addPath(path)).?;
    try testing.expect(h2 != h);
    d.release(h);
    try testing.expectError(error.BadHandle, d.read(h, 0, 1, &out));
    d.release(h); // twice: ignored
    try testing.expectEqual(@as(usize, 1), d.count());

    // addFd takes a descriptor the OS gave.
    const h3 = try d.addFd(openRead(path).?);
    try d.read(h3, 0, 5, &out);
    try testing.expectEqualStrings("hello", out.items);
}

test "FileHandles: a bad handle" {
    var d: FileHandles = .init(testing.allocator);
    defer d.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectError(error.BadHandle, d.read(0, 0, 1, &out));
    try testing.expectError(error.BadHandle, d.read(12345, 0, 1, &out));
    try testing.expect(d.info(7) == null);
    d.release(7);
}

test "FileHandles: a file changed since the drop is not readable" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.bin", .data = "0123456789" });
    const path = try tmpPath(&tmp, "b.bin");
    defer testing.allocator.free(path);

    var d: FileHandles = .init(testing.allocator);
    defer d.deinit();
    const h = (try d.addPath(path)).?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try d.read(h, 0, 4, &out);

    // Same size, another mtime.
    try setMtime(path, 1_000_000);
    try testing.expectError(error.NotReadable, d.read(h, 0, 4, &out));

    // A size change too.
    const h2 = (try d.addPath(path)).?;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.bin", .data = "0123" });
    try testing.expectError(error.NotReadable, d.read(h2, 0, 4, &out));
}

test "FileHandles: a directory is not a file" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "dir");
    const path = try tmpPath(&tmp, "dir");
    defer testing.allocator.free(path);

    var d: FileHandles = .init(testing.allocator);
    defer d.deinit();
    try testing.expect(try d.addPath(path) == null);
    try testing.expectEqual(@as(usize, 0), d.count());
    try testing.expectError(error.NotAFile, d.addFd(openRead(path).?));
    // A path that isn't there.
    try testing.expectError(error.OpenFailed, d.addPath("/nonexistent/oriel-drop-test"));
}

test "FileHandles: a dropped folder is kept for its path, never read" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "dir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dir/inside.txt", .data = "x" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain.txt", .data = "abc" });
    const dir_path = try tmpPath(&tmp, "dir");
    defer testing.allocator.free(dir_path);
    const file_path = try tmpPath(&tmp, "plain.txt");
    defer testing.allocator.free(file_path);

    var d: FileHandles = .init(testing.allocator);
    defer d.deinit();
    const h = (try d.addDroppedPath(dir_path)).?;
    const info = d.info(h).?;
    try testing.expect(info.dir);
    try testing.expectEqual(@as(u64, 0), info.size);

    // A file through the same door is still a file.
    const hf = (try d.addDroppedPath(file_path)).?;
    try testing.expect(!d.info(hf).?.dir);
    try testing.expectEqual(@as(u64, 3), d.info(hf).?.size);

    // No bytes, no duplicate: a folder isn't something to read.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectError(error.NotAFile, d.read(h, 0, 1, &out));
    try testing.expectError(error.NotAFile, d.duplicate(h));
    try testing.expectEqual(@as(usize, 0), out.items.len);

    // The folder's path, as for a file.
    const got = try d.nativePath(testing.allocator, h);
    defer testing.allocator.free(got);
    try testing.expect(std.mem.endsWith(u8, got, std.fs.path.sep_str ++ "dir"));
    if (!windows) try testing.expectEqualStrings(dir_path, got);

    // Files added to the folder (its mtime moves) don't make it "changed".
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dir/later.txt", .data = "y" });
    const again = try d.nativePath(testing.allocator, h);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(got, again);

    // The path is also what answers for an unknown or released handle: none.
    d.release(h);
    try testing.expectError(error.BadHandle, d.nativePath(testing.allocator, h));

    // Not there: the open fails, nothing is kept.
    const before = d.count();
    try testing.expectError(error.OpenFailed, d.addDroppedPath("/nonexistent/oriel-drop-test"));
    try testing.expectEqual(before, d.count());
}

test "FileHandles: a folder deleted after the drop has no path (Linux)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "gone");
    const path = try tmpPath(&tmp, "gone");
    defer testing.allocator.free(path);
    var d: FileHandles = .init(testing.allocator);
    defer d.deinit();
    const h = (try d.addDroppedPath(path)).?;
    try tmp.dir.deleteDir(testing.io, "gone");
    try testing.expectError(error.NotReadable, d.nativePath(testing.allocator, h));
}

test "FileHandles: a dropped FIFO is neither a file nor a folder (Linux)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(&tmp, "pipe");
    defer testing.allocator.free(path);
    // S_IFIFO | 0600
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknod(path, 0o010600, 0)));
    var d: FileHandles = .init(testing.allocator);
    defer d.deinit();
    try testing.expect(try d.addDroppedPath(path) == null);
    try testing.expectEqual(@as(usize, 0), d.count());
}

test "FileHandles: path follows a kept file (Windows)" {
    if (!windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.txt", .data = "share me" });
    const path = try tmpPath(&tmp, "c.txt");
    defer testing.allocator.free(path);

    var d: FileHandles = .init(testing.allocator);
    defer d.deinit();
    const h = (try d.addPath(path)).?;
    const got = try d.currentPath(testing.allocator, h);
    defer testing.allocator.free(got);
    try testing.expect(!std.mem.startsWith(u8, got, "\\\\?\\"));
    try testing.expect(std.mem.endsWith(u8, got, "\\c.txt"));
    try testing.expectError(error.BadHandle, d.currentPath(testing.allocator, h + 1));

    // Renamed while kept: the new name.
    try tmp.dir.rename("c.txt", tmp.dir, "d.txt", testing.io);
    const moved = try d.currentPath(testing.allocator, h);
    defer testing.allocator.free(moved);
    try testing.expect(std.mem.endsWith(u8, moved, "\\d.txt"));
}

test "FileHandles serialize concurrent insertion, reads and release" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "concurrent.txt", .data = "stable bytes" });
    const path = try tmpPath(&tmp, "concurrent.txt");
    defer testing.allocator.free(path);
    var table: FileHandles = .init(testing.allocator);
    defer table.deinit();
    const Worker = struct {
        fn run(d: *FileHandles, name: [:0]const u8, failed: *std.atomic.Value(bool)) void {
            for (0..128) |_| {
                const h = (d.addPath(name) catch {
                    failed.store(true, .release);
                    return;
                }) orelse return;
                defer d.release(h);
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(testing.allocator);
                d.read(h, 0, 12, &out) catch {
                    failed.store(true, .release);
                    return;
                };
                if (!std.mem.eql(u8, out.items, "stable bytes")) failed.store(true, .release);
                const copy = d.duplicate(h) catch {
                    failed.store(true, .release);
                    return;
                };
                copy.close(testing.io);
            }
        }
    };
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &table, path, &failed });
        spawned += 1;
    }
    for (threads) |thread| thread.join();
    spawned = 0;
    try testing.expect(!failed.load(.acquire));
    try testing.expectEqual(@as(usize, 0), table.count());
}
