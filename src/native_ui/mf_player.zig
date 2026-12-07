//! A video player for the Win32 backend's <video> (win32.zig, media.zig):
//! Media Foundation's IMFMediaEngine, drawing into a child window of ours
//! (MF_MEDIA_ENGINE_PLAYBACK_HWND). It opens http(s) (MP4, and HLS where
//! the system's Media Foundation has its HLS source: Windows 10 and later)
//! and files.
//!
//! mfplat.dll and oleaut32.dll are loaded when the first video plays: a
//! Windows "N" edition without the Media Feature Pack has no mfplat.dll,
//! and the app must still start (its videos then fail with an error event).
//!
//! The engine's IMFMediaEngineNotify comes on a Media Foundation thread: it
//! only posts `wake_msg` to `wake_hwnd`, and the UI thread samples the
//! player (win32.zig, sampleVideos), as on the other backends.

const std = @import("std");

pub const c = @cImport({
    @cUndef("_FORTIFY_SOURCE");
    @cDefine("COBJMACROS", "1");
    @cDefine("WIN32_LEAN_AND_MEAN", "1");
    @cDefine("UNICODE", "1");
    @cInclude("windows.h");
    @cInclude("mfapi.h");
    @cInclude("mfmediaengine.h");
});

const log = std.log.scoped(.native_ui);

fn guid(d1: u32, d2: u16, d3: u16, d4: [8]u8) c.GUID {
    return .{ .Data1 = d1, .Data2 = d2, .Data3 = d3, .Data4 = d4 };
}
const CLSID_MFMediaEngineClassFactory = guid(0xb44392da, 0x499b, 0x446b, .{ 0xa4, 0xcb, 0x00, 0x5f, 0xea, 0xd0, 0xe6, 0xd5 });
const IID_IMFMediaEngineClassFactory = guid(0x4d645ace, 0x26aa, 0x4688, .{ 0x9b, 0xe1, 0xdf, 0x35, 0x16, 0x99, 0x0b, 0x93 });
const IID_IMFMediaEngineNotify = guid(0xfee7c112, 0xe776, 0x42b5, .{ 0x9b, 0xbf, 0x00, 0x48, 0x52, 0x4e, 0x2b, 0xd5 });
const IID_IMFMediaEngineEx = guid(0x83015ead, 0xb1e6, 0x40d0, .{ 0xa9, 0x8a, 0x37, 0x14, 0x5f, 0xfe, 0x1a, 0xd1 });
const IID_IUnknown = guid(0x00000000, 0x0000, 0x0000, .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 });
const MF_MEDIA_ENGINE_CALLBACK = guid(0xc60381b8, 0x83a4, 0x41f8, .{ 0xa3, 0xd0, 0xde, 0x05, 0x07, 0x68, 0x49, 0xa9 });
const MF_MEDIA_ENGINE_PLAYBACK_HWND = guid(0xd988879b, 0x67c9, 0x4d92, .{ 0xba, 0xa7, 0x6e, 0xad, 0xd4, 0x46, 0x03, 0x9d });

const mf_version: c.ULONG = (0x2 << 16) | 0x0070;
const E_NOINTERFACE: c.HRESULT = @bitCast(@as(u32, 0x80004002));

/// What `load` found.
const Api = struct {
    startup: *const fn (c.ULONG, c.DWORD) callconv(.winapi) c.HRESULT,
    create_attributes: *const fn (*?*c.IMFAttributes, c.UINT32) callconv(.winapi) c.HRESULT,
    sys_alloc_string: *const fn ([*:0]const u16) callconv(.winapi) ?[*:0]u16,
    sys_free_string: *const fn (?[*:0]u16) callconv(.winapi) void,
};
var api_state: enum { untried, ok, missing } = .untried;
var api: Api = undefined;
var factory: ?*c.IMFMediaEngineClassFactory = null;

fn proc(lib: c.HMODULE, name: [*:0]const u8) ?*const anyopaque {
    return @ptrCast(c.GetProcAddress(lib, name) orelse return null);
}

/// Media Foundation started and its engine's factory made, once (UI thread).
fn load() bool {
    switch (api_state) {
        .ok => return true,
        .missing => return false,
        .untried => {},
    }
    api_state = .missing;
    const mfplat = c.LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("mfplat.dll")) orelse {
        log.warn("video: no mfplat.dll (a Windows N edition without the Media Feature Pack?)", .{});
        return false;
    };
    const oleaut = c.LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("oleaut32.dll")) orelse return false;
    api = .{
        .startup = @ptrCast(@alignCast(proc(mfplat, "MFStartup") orelse return false)),
        .create_attributes = @ptrCast(@alignCast(proc(mfplat, "MFCreateAttributes") orelse return false)),
        .sys_alloc_string = @ptrCast(@alignCast(proc(oleaut, "SysAllocString") orelse return false)),
        .sys_free_string = @ptrCast(@alignCast(proc(oleaut, "SysFreeString") orelse return false)),
    };
    const hr = api.startup(mf_version, 0); // MFSTARTUP_FULL
    if (hr < 0) {
        log.warn("video: MFStartup failed: 0x{x:0>8}", .{@as(u32, @bitCast(hr))});
        return false;
    }
    var f: ?*anyopaque = null;
    const cr = c.CoCreateInstance(&CLSID_MFMediaEngineClassFactory, null, c.CLSCTX_INPROC_SERVER, &IID_IMFMediaEngineClassFactory, &f);
    if (cr < 0 or f == null) {
        log.warn("video: no IMFMediaEngineClassFactory: 0x{x:0>8}", .{@as(u32, @bitCast(cr))});
        return false;
    }
    factory = @ptrCast(@alignCast(f));
    api_state = .ok;
    return true;
}

/// IMFMediaEngineNotify: posts `msg` to `hwnd` on every event (any thread).
const Notify = extern struct {
    vtbl: *const Vtbl,
    refs: u32,
    hwnd: c.HWND,
    msg: c.UINT,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*Notify, *const c.GUID, *?*anyopaque) callconv(.winapi) c.HRESULT,
        AddRef: *const fn (*Notify) callconv(.winapi) c.ULONG,
        Release: *const fn (*Notify) callconv(.winapi) c.ULONG,
        EventNotify: *const fn (*Notify, c.DWORD, c.DWORD_PTR, c.DWORD) callconv(.winapi) c.HRESULT,
    };
    const vtbl_impl: Vtbl = .{ .QueryInterface = queryInterface, .AddRef = addRef, .Release = release, .EventNotify = eventNotify };

    fn create(hwnd: c.HWND, msg: c.UINT) ?*Notify {
        const n = std.heap.c_allocator.create(Notify) catch return null;
        n.* = .{ .vtbl = &vtbl_impl, .refs = 1, .hwnd = hwnd, .msg = msg };
        return n;
    }

    fn eq(a: *const c.GUID, b: *const c.GUID) bool {
        return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
    }

    fn queryInterface(n: *Notify, riid: *const c.GUID, out: *?*anyopaque) callconv(.winapi) c.HRESULT {
        if (eq(riid, &IID_IUnknown) or eq(riid, &IID_IMFMediaEngineNotify)) {
            _ = addRef(n);
            out.* = n;
            return 0;
        }
        out.* = null;
        return E_NOINTERFACE;
    }

    fn addRef(n: *Notify) callconv(.winapi) c.ULONG {
        return @atomicRmw(u32, &n.refs, .Add, 1, .monotonic) + 1;
    }

    fn release(n: *Notify) callconv(.winapi) c.ULONG {
        const left = @atomicRmw(u32, &n.refs, .Sub, 1, .acq_rel) - 1;
        if (left == 0) std.heap.c_allocator.destroy(n);
        return left;
    }

    fn eventNotify(n: *Notify, event: c.DWORD, p1: c.DWORD_PTR, p2: c.DWORD) callconv(.winapi) c.HRESULT {
        if (trace()) log.info("video: media engine event {d} ({d}, 0x{x})", .{ event, p1, p2 });
        const hwnd = @atomicLoad(c.HWND, &n.hwnd, .acquire);
        if (hwnd != null) _ = c.PostMessageW(hwnd, n.msg, 0, 0);
        return 0;
    }
};

/// ORIEL_NUI_MEDIA set: the engine's events and states in the log.
pub fn trace() bool {
    return std.c.getenv("ORIEL_NUI_MEDIA") != null;
}

pub const Player = struct {
    engine: *c.IMFMediaEngine,
    ex: ?*c.IMFMediaEngineEx,
    notify: *Notify,
    loop: bool = false,
    message_buf: [128]u8 = undefined,
    message_len: usize = 0,

    pub const Error = error{ NoMediaFoundation, CreateFailed, OutOfMemory };

    /// A player for `url` drawing into `video` (a child window of ours),
    /// waking `wake_hwnd` with `wake_msg` when something happens.
    /// (The windows come as this file's HWND type, cast from win32.zig's
    /// pointer to pointer: a window handle needn't be aligned as Zig
    /// expects a pointer to be, so never through *anyopaque and back.)
    pub fn open(gpa: std.mem.Allocator, url: []const u8, video: c.HWND, wake_hwnd: c.HWND, wake_msg: c.UINT) Error!*Player {
        if (!load()) return error.NoMediaFoundation;
        const f = factory orelse return error.NoMediaFoundation;
        const wide = std.unicode.utf8ToUtf16LeAllocZ(gpa, url) catch return error.OutOfMemory;
        defer gpa.free(wide);
        const notify = Notify.create(wake_hwnd, wake_msg) orelse return error.OutOfMemory;
        defer _ = Notify.release(notify); // the engine holds its own
        var attrs: ?*c.IMFAttributes = null;
        if (api.create_attributes(&attrs, 2) < 0) return error.CreateFailed;
        const a = attrs orelse return error.CreateFailed;
        defer _ = a.lpVtbl.*.Release.?(a);
        _ = a.lpVtbl.*.SetUnknown.?(a, &MF_MEDIA_ENGINE_CALLBACK, @ptrCast(notify));
        _ = a.lpVtbl.*.SetUINT64.?(a, &MF_MEDIA_ENGINE_PLAYBACK_HWND, @intFromPtr(video));
        var engine: ?*c.IMFMediaEngine = null;
        const hr = f.lpVtbl.*.CreateInstance.?(f, 0, a, &engine);
        if (hr < 0 or engine == null) {
            log.warn("video: IMFMediaEngineClassFactory.CreateInstance failed: 0x{x:0>8}", .{@as(u32, @bitCast(hr))});
            return error.CreateFailed;
        }
        const e = engine.?;
        errdefer {
            _ = e.lpVtbl.*.Shutdown.?(e);
            _ = e.lpVtbl.*.Release.?(e);
        }
        var ex: ?*anyopaque = null;
        if (e.lpVtbl.*.QueryInterface.?(e, &IID_IMFMediaEngineEx, &ex) < 0) ex = null;
        const p = gpa.create(Player) catch {
            if (ex) |x| _ = @as(*c.IMFMediaEngineEx, @ptrCast(@alignCast(x))).lpVtbl.*.Release.?(@ptrCast(@alignCast(x)));
            return error.OutOfMemory;
        };
        _ = Notify.addRef(notify);
        p.* = .{ .engine = e, .ex = @ptrCast(@alignCast(ex)), .notify = notify };
        _ = e.lpVtbl.*.SetPreload.?(e, c.MF_MEDIA_ENGINE_PRELOAD_AUTOMATIC);
        const bstr = api.sys_alloc_string(wide.ptr);
        defer api.sys_free_string(bstr);
        const sr = e.lpVtbl.*.SetSource.?(e, bstr);
        if (trace()) log.info("video: SetSource -> 0x{x:0>8}", .{@as(u32, @bitCast(sr))});
        if (sr < 0) p.fail("SetSource failed", sr);
        return p;
    }

    pub fn close(p: *Player, gpa: std.mem.Allocator) void {
        // No more wake-ups for a window that may go next.
        @atomicStore(c.HWND, &p.notify.hwnd, null, .release);
        _ = p.engine.lpVtbl.*.Shutdown.?(p.engine);
        if (p.ex) |x| _ = x.lpVtbl.*.Release.?(x);
        _ = p.engine.lpVtbl.*.Release.?(p.engine);
        _ = Notify.release(p.notify);
        gpa.destroy(p);
    }

    fn fail(p: *Player, what: []const u8, hr: c.HRESULT) void {
        const msg = std.fmt.bufPrint(&p.message_buf, "{s}: 0x{x:0>8}", .{ what, @as(u32, @bitCast(hr)) }) catch p.message_buf[0..0];
        p.message_len = msg.len;
    }

    pub fn play(p: *Player) void {
        _ = p.engine.lpVtbl.*.Play.?(p.engine);
    }

    pub fn pause(p: *Player) void {
        _ = p.engine.lpVtbl.*.Pause.?(p.engine);
    }

    pub fn seekTo(p: *Player, t: f64) void {
        _ = p.engine.lpVtbl.*.SetCurrentTime.?(p.engine, std.math.clamp(t, 0, 1e7));
    }

    pub fn setRate(p: *Player, rate: f64) void {
        _ = p.engine.lpVtbl.*.SetPlaybackRate.?(p.engine, rate);
        _ = p.engine.lpVtbl.*.SetDefaultPlaybackRate.?(p.engine, rate);
    }

    pub fn setMuted(p: *Player, muted: bool) void {
        _ = p.engine.lpVtbl.*.SetMuted.?(p.engine, @intFromBool(muted));
    }

    pub fn setVolume(p: *Player, volume: f64) void {
        _ = p.engine.lpVtbl.*.SetVolume.?(p.engine, std.math.clamp(volume, 0, 1));
    }

    pub fn setLoop(p: *Player, loop: bool) void {
        p.loop = loop;
        _ = p.engine.lpVtbl.*.SetLoop.?(p.engine, @intFromBool(loop));
    }

    pub fn position(p: *Player) f64 {
        return p.engine.lpVtbl.*.GetCurrentTime.?(p.engine);
    }

    /// HAVE_METADATA or more: duration and size known.
    pub fn ready(p: *Player) bool {
        const state = p.engine.lpVtbl.*.GetReadyState.?(p.engine);
        if (trace()) log.info("video: ready state {d}, network state {d}", .{ state, p.engine.lpVtbl.*.GetNetworkState.?(p.engine) });
        return state >= 1;
    }

    /// Seconds: NaN unknown, inf live.
    pub fn duration(p: *Player) f64 {
        return p.engine.lpVtbl.*.GetDuration.?(p.engine);
    }

    pub fn seeking(p: *Player) bool {
        return p.engine.lpVtbl.*.IsSeeking.?(p.engine) != 0;
    }

    pub fn ended(p: *Player) bool {
        return p.engine.lpVtbl.*.IsEnded.?(p.engine) != 0;
    }

    pub fn videoSize(p: *Player) [2]u32 {
        var w: c.DWORD = 0;
        var h: c.DWORD = 0;
        if (p.engine.lpVtbl.*.GetNativeVideoSize.?(p.engine, &w, &h) < 0) return .{ 0, 0 };
        return .{ w, h };
    }

    /// The engine's error: the HTML code (MF_MEDIA_ENGINE_ERR is the same
    /// list) and a message, or null.
    pub fn failure(p: *Player) ?struct { code: u8, message: []const u8 } {
        if (p.message_len > 0) return .{ .code = 4, .message = p.message_buf[0..p.message_len] };
        var err: ?*c.IMFMediaError = null;
        if (p.engine.lpVtbl.*.GetError.?(p.engine, &err) < 0) return null;
        const e = err orelse return null;
        defer _ = e.lpVtbl.*.Release.?(e);
        const code = e.lpVtbl.*.GetErrorCode.?(e);
        if (code == 0) return null;
        const hr = e.lpVtbl.*.GetExtendedErrorCode.?(e);
        const what = switch (code) {
            1 => "aborted",
            2 => "network error",
            3 => "decode error",
            else => "source not supported",
        };
        const msg = std.fmt.bufPrint(&p.message_buf, "Media Foundation: {s} (0x{x:0>8})", .{ what, @as(u32, @bitCast(hr)) }) catch p.message_buf[0..0];
        return .{ .code = @intCast(@min(code, 4)), .message = msg };
    }

    /// The picture in its window (`w`×`h` physical pixels) for CSS object-fit:
    /// contain (letterboxed: the engine's own), fill, cover.
    pub fn place(p: *Player, w: c_int, h: c_int, fit: Fit) void {
        const x = p.ex orelse return;
        const size = p.videoSize();
        var dst: c.RECT = .{ .left = 0, .top = 0, .right = w, .bottom = h };
        if (fit != .fill and size[0] > 0 and size[1] > 0 and w > 0 and h > 0) {
            const sw: f64 = @floatFromInt(size[0]);
            const sh: f64 = @floatFromInt(size[1]);
            const bw: f64 = @floatFromInt(w);
            const bh: f64 = @floatFromInt(h);
            const scale = if (fit == .cover) @max(bw / sw, bh / sh) else @min(bw / sw, bh / sh);
            const dw: c_int = @intFromFloat(@round(sw * scale));
            const dh: c_int = @intFromFloat(@round(sh * scale));
            dst = .{ .left = @divTrunc(w - dw, 2), .top = @divTrunc(h - dh, 2), .right = @divTrunc(w - dw, 2) + dw, .bottom = @divTrunc(h - dh, 2) + dh };
        }
        var border: c.MFARGB = .{ .rgbBlue = 0, .rgbGreen = 0, .rgbRed = 0, .rgbAlpha = 255 };
        _ = x.lpVtbl.*.UpdateVideoStream.?(x, null, &dst, &border);
    }
};

pub const Fit = enum { contain, fill, cover };
