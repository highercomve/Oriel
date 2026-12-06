//! JS -> Zig command dispatch.
//!
//! Commands are the `pub fn` declarations of a plain struct:
//!
//!     const Commands = struct {
//!         pub fn ping(gpa: Allocator) []const u8 { ... }
//!         pub fn greet(gpa: Allocator, args: struct { name: []const u8 }) ![]const u8 { ... }
//!         pub fn fetch(gpa: Allocator, io: std.Io, args: struct { url: []const u8 }) ![]const u8 { ... }
//!     };
//!
//! The frontend calls `oriel.invoke("greet", { name: "Ada" })`. Arguments are
//! parsed from JSON into the argument struct type and the result is
//! serialized back to JSON, all driven by `comptime` reflection.
//!
//! Commands can optionally run asynchronously off the main thread by listing them
//! in `pub const async_commands = .{ "cmd1", ... };`.
//! Quick sync commands may opt into the WebView callback with
//! `pub const inline_commands = .{ "cmd1", ... };`. They must not open windows
//! or dialogs, pump a nested event loop, or close/navigate their own window.
//! Note on cancellation: command cancellation is currently out of scope.

const std = @import("std");
const builtin = @import("builtin");
pub const ThreadPool = @import("ThreadPool.zig").ThreadPool;
const security = @import("security.zig");
const isolation = @import("isolation.zig");
const App = @import("App.zig");
const internal = @import("internal.zig");
const extensions = @import("extensions/runtime.zig");
const system_ai_bridge = @import("../modules/system_ai/bridge.zig");
pub const DispatchFn = *const fn (io: ?std.Io, arena: std.mem.Allocator, request: Request) anyerror![]u8;
pub const BuiltinDispatchFn = *const fn (arena: std.mem.Allocator, request: Request) anyerror![]u8;

pub var video_dispatch: ?BuiltinDispatchFn = null;
/// `oriel:agent:reply`: set by the dev agent (agent.zig), which only
/// development builds contain; null elsewhere, so the command is unknown.
pub var agent_dispatch: ?BuiltinDispatchFn = null;
pub var camera_dispatch: ?DispatchFn = null;
pub var dialog_dispatch: ?DispatchFn = null;

pub const Request = struct {
    cmd: []const u8,
    args: std.json.Value = .null,
    /// The bridge's IPC token (see `token`); bridges reject calls without it.
    token: ?[]const u8 = null,
    /// A call signed by the isolation frame (`isolation.check`).
    iso: ?isolation.Sealed = null,
};

// --- IPC token ------------------------------------------------------------------
//
// Only the top frame gets the bridge script, but on some webviews (WebKitGTK)
// the native message handler is reachable from every frame, and calls are
// judged by the top-level page's URL. A cross-origin frame the navigation
// policy admits could then call commands with the app's privileges.
//
// So every call carries tokens bound to the page's origin: HMAC-SHA256 of a
// per-process random key over each IPC scope that covers the page ("local"
// for the app's own origins; otherwise each capability origin pattern that
// matches it). The bridge script embeds every scope's token and keeps, in a
// closure, only those for `location.origin` (comma-separated); the native
// side requires, for the calling origin, the "local" token (app origins) or
// a valid token for EVERY matching capability. A frame never gets the
// script, and tokens a remote page captures (it could patch
// `JSON.stringify`) are worthless under any origin that another scope also
// covers, such as the app's own pages or a more privileged subdomain.

var token_key: [32]u8 = undefined;
var token_ready = false;
const token_len = 64; // hex of HMAC-SHA256

/// Make the key (once, before any window exists: internal.run). Without secure
/// randomness there is no key, and every call is refused.
pub fn initToken(io: std.Io) void {
    if (token_ready) return;
    io.randomSecure(&token_key) catch |err| {
        // Windows: Zig uses ProcessPrng (bcryptprimitives.dll), which Wine
        // lacks; RtlGenRandom is the documented CSPRNG behind it. Still no
        // weak fallback: without a secure source IPC stays disabled.
        if (builtin.os.tag == .windows and rtlGenRandom(&token_key)) {
            token_ready = true;
            seedIsolation();
            return;
        }
        std.log.scoped(.oriel).err("no secure random source ({s}): IPC is disabled", .{@errorName(err)});
        return;
    };
    token_ready = true;
    seedIsolation();
}

/// The isolation key generator's seed: derived from the secret token key
/// (a separate HMAC domain, so neither reveals the other).
fn seedIsolation() void {
    var seed: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&seed, "isolation-seed", &token_key);
    isolation.init(seed);
    std.crypto.secureZero(u8, &seed);
}

extern "advapi32" fn SystemFunction036(buffer: [*]u8, len: u32) callconv(.winapi) u8;

fn rtlGenRandom(buf: []u8) bool {
    if (builtin.os.tag != .windows) return false;
    return SystemFunction036(buf.ptr, @intCast(buf.len)) != 0;
}

/// The token of an IPC scope ("local" or a capability's origin pattern).
fn scopeToken(scope: []const u8) [token_len]u8 {
    var mac: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, scope, &token_key);
    return std.fmt.bytesToHex(mac, .lower);
}

/// Whether a call from `page_url` carries that page's tokens (constant-time
/// compares): "local" for the app's own origins (capability tokens are never
/// accepted there), otherwise one for every capability matching the origin.
/// False before `initToken` or for a page with no IPC scope.
pub fn tokenValid(got: ?[]const u8, sec: security.Security, local: security.Local, page_url: []const u8) bool {
    if (!token_ready) return false;
    const sent = got orelse return false;
    var buf: [512]u8 = undefined;
    const o = security.origin(&buf, page_url) orelse return false;
    if (local.contains(o)) return hasToken(sent, scopeToken("local"));
    var matched = false;
    for (sec.capabilities) |c| {
        if (!security.originMatches(c.origin, o)) continue;
        matched = true;
        if (!hasToken(sent, scopeToken(c.origin))) return false;
    }
    return matched;
}

/// Whether the comma-separated `sent` contains `want` (constant-time per entry).
fn hasToken(sent: []const u8, want: [token_len]u8) bool {
    var found = false;
    var it = std.mem.splitScalar(u8, sent, ',');
    while (it.next()) |t| {
        if (t.len != token_len) continue;
        found = std.crypto.timing_safe.eql([token_len]u8, t[0..token_len].*, want) or found;
    }
    return found;
}

/// JavaScript defining `const ipcToken` for a bridge script: "local"'s token
/// on the app's origins, else the tokens of every capability matching
/// `location.origin` (comma-separated), else "" (no IPC). Matching mirrors
/// `security.Local.contains` and `security.originMatches`. Caller frees.
pub fn tokenScript(gpa: std.mem.Allocator, sec: security.Security, local: security.Local) ![]u8 {
    if (!token_ready) return gpa.dupe(u8, "const ipcToken = \"\";\n");
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    const local_token = scopeToken("local");
    try w.writeAll("const ipcToken = ((o) => {\n  const local = [");
    try std.json.Stringify.value(security.app_origin, .{}, w);
    if (local.dev_origin) |d| {
        try w.writeAll(", ");
        try std.json.Stringify.value(d, .{}, w);
    }
    try w.print("];\n  if (local.includes(o)) return \"{s}\";\n  const caps = [", .{&local_token});
    for (sec.capabilities, 0..) |c, i| {
        var buf: [512]u8 = undefined;
        const pattern = security.origin(&buf, c.origin) orelse c.origin;
        const t = scopeToken(c.origin);
        if (i > 0) try w.writeAll(", ");
        try w.writeByte('[');
        try std.json.Stringify.value(pattern, .{}, w);
        try w.print(", \"{s}\"]", .{&t});
    }
    try w.writeAll(
        \\];
        \\  const lo = o.toLowerCase();
        \\  const mine = [];
        \\  for (const [p, t] of caps) {
        \\    const i = p.indexOf("://*.");
        \\    if (i < 0) {
        \\      if (p.toLowerCase() === lo) mine.push(t);
        \\      continue;
        \\    }
        \\    const scheme = p.slice(0, i + 3).toLowerCase();
        \\    const suffix = p.slice(i + 5).toLowerCase();
        \\    if (!lo.startsWith(scheme)) continue;
        \\    const host = lo.slice(scheme.length);
        \\    if (host === suffix || host.endsWith("." + suffix)) mine.push(t);
        \\  }
        \\  return mine.join(",");
        \\})(location.origin);
        \\
    );
    return out.toOwnedSlice();
}

test tokenValid {
    const sec: security.Security = .{ .capabilities = &.{.{ .origin = "https://*.partner.example" }} };
    const local: security.Local = .{};
    // Before initToken nothing is valid.
    try std.testing.expect(!tokenValid(null, sec, local, "app://app/"));
    initToken(std.testing.io);
    const lt = scopeToken("local");
    const ct = scopeToken("https://*.partner.example");
    try std.testing.expect(tokenValid(&lt, sec, local, security.app_origin ++ "/index.html"));
    try std.testing.expect(tokenValid(&ct, sec, local, "https://a.partner.example/x"));
    // A remote page's token is worthless under the app's own origin, and back.
    try std.testing.expect(!tokenValid(&ct, sec, local, security.app_origin ++ "/index.html"));
    try std.testing.expect(!tokenValid(&lt, sec, local, "https://a.partner.example/x"));
    // No scope, wrong length, none.
    try std.testing.expect(!tokenValid(&lt, sec, local, "https://evil.example/"));

    // Overlapping scopes: a read-only wildcard's token is not enough where a
    // more privileged capability also matches; both tokens are.
    const overlap: security.Security = .{ .capabilities = &.{
        .{ .origin = "https://*.partner.example", .commands = &.{"read"} },
        .{ .origin = "https://admin.partner.example" },
    } };
    const at = scopeToken("https://admin.partner.example");
    try std.testing.expect(tokenValid(&ct, overlap, local, "https://evil.partner.example/"));
    try std.testing.expect(!tokenValid(&ct, overlap, local, "https://admin.partner.example/"));
    const both = ct ++ "," ++ at;
    try std.testing.expect(tokenValid(both, overlap, local, "https://admin.partner.example/"));
    // A capability that also covers the app's origin never stands in for "local".
    const over_local: security.Security = .{ .capabilities = &.{.{ .origin = security.app_origin }} };
    const app_cap = scopeToken(security.app_origin);
    try std.testing.expect(!tokenValid(&app_cap, over_local, local, security.app_origin ++ "/"));
    try std.testing.expect(tokenValid(&lt, over_local, local, security.app_origin ++ "/"));
    try std.testing.expect(!tokenValid("abc", sec, local, security.app_origin ++ "/"));
    try std.testing.expect(!tokenValid(null, sec, local, security.app_origin ++ "/"));

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const req = try parseRequest(arena.allocator(), "{\"cmd\":\"x\",\"token\":\"abc\"}");
    try std.testing.expectEqualStrings("abc", req.token.?);

    const js = try tokenScript(std.testing.allocator, sec, local);
    defer std.testing.allocator.free(js);
    try std.testing.expect(std.mem.indexOf(u8, js, &lt) != null);
    try std.testing.expect(std.mem.indexOf(u8, js, &ct) != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"https://*.partner.example\"") != null);
}

/// Check if `cmd` is configured to run asynchronously on the worker pool.
pub fn isAsync(comptime Commands: type, cmd: []const u8) bool {
    comptime checkInlineCommands(Commands);
    // The page's oriel.extensions.call blocks on native code: always a worker's.
    if (std.mem.eql(u8, cmd, extensions.page_command)) return true;
    // oriel.systemAi's calls block on the platform too (not its cancel).
    if (system_ai_bridge.isAsyncCommand(cmd)) return true;
    // oriel.camera.capturePhoto waits for the user.
    if (std.mem.eql(u8, cmd, "camera:capture")) return true;
    // A native page's <input type=file> waits for the user too.
    if (std.mem.eql(u8, cmd, "nui:pick_file")) return true;
    if (!@hasDecl(Commands, "async_commands")) return false;
    const list = @field(Commands, "async_commands");
    comptime checkAsyncCommands(Commands, list);
    inline for (list) |item| {
        if (std.mem.eql(u8, item, cmd)) return true;
    }
    return false;
}

/// Check if an app command opts into running inside the WebView callback.
pub fn isInline(comptime Commands: type, cmd: []const u8) bool {
    comptime checkInlineCommands(Commands);
    if (!@hasDecl(Commands, "inline_commands")) return false;
    inline for (Commands.inline_commands) |name| {
        if (std.mem.eql(u8, name, cmd)) return true;
    }
    return false;
}

// Compile-time validation is shared with isAsync so native dispatch validates
// inline_commands too, although its sync commands already execute inline.
fn checkInlineCommands(comptime Commands: type) void {
    if (!@hasDecl(Commands, "inline_commands")) return;
    for (Commands.inline_commands) |name| {
        if (!@hasDecl(Commands, name) or @typeInfo(@TypeOf(@field(Commands, name))) != .@"fn")
            @compileError("inline_commands lists \"" ++ name ++ "\", but Commands has no pub fn " ++ name);
        if (@hasDecl(Commands, "async_commands")) {
            for (Commands.async_commands) |async_name| {
                if (std.mem.eql(u8, name, async_name))
                    @compileError("command \"" ++ name ++ "\" is listed in both async_commands and inline_commands: a worker command cannot run inside the UI callback");
            }
        }
    }
}

/// Every name in `async_commands` must be a command: otherwise a renamed or
/// deleted command only shows up at runtime, as the page's UnknownCommand.
fn checkAsyncCommands(comptime Commands: type, comptime list: anytype) void {
    for (list) |name| {
        if (!@hasDecl(Commands, name) or @typeInfo(@TypeOf(@field(Commands, name))) != .@"fn")
            @compileError("async_commands lists \"" ++ name ++ "\", but Commands has no pub fn " ++ name);
    }
}

/// A command's error message for the page (see `fail`); per thread, because
/// a command and the conversion of its error run on the same thread.
threadlocal var fail_buf: [2048:0]u8 = undefined;
threadlocal var fail_len: ?usize = null;

/// Fail a command with a message for the page: the `invoke()` promise
/// rejects with this text instead of an error name.
///
///     return oriel.ipc.fail("Could not connect to {s}", .{url});
pub fn fail(comptime fmt: []const u8, args: anytype) error{CommandFailed} {
    const text = std.fmt.bufPrint(fail_buf[0 .. fail_buf.len - 1], fmt, args) catch blk: {
        // Too long: keep what fits, marked as cut.
        const cut = fail_buf.len - 4;
        @memcpy(fail_buf[cut..][0..3], "...");
        break :blk fail_buf[0 .. cut + 3];
    };
    fail_buf[text.len] = 0;
    fail_len = text.len;
    return error.CommandFailed;
}

/// What the page sees for a failed command: the `fail` message, or the error name.
pub fn errorText(err: anyerror) [:0]const u8 {
    if (err == error.CommandFailed) if (fail_len) |n| {
        std.debug.assert(n < fail_buf.len and fail_buf[n] == 0); // set by `fail`
        fail_len = null;
        return fail_buf[0..n :0];
    };
    return @errorName(err);
}

test fail {
    const Cmd = struct {
        fn run(ok: bool) !u32 {
            if (!ok) return fail("Could not connect to {s}", .{"http://localhost:11434"});
            return 1;
        }
    };
    const err = Cmd.run(false);
    try std.testing.expectError(error.CommandFailed, err);
    try std.testing.expectEqualStrings("Could not connect to http://localhost:11434", errorText(error.CommandFailed));
    // Used once; other errors keep their names.
    try std.testing.expectEqualStrings("CommandFailed", errorText(error.CommandFailed));
    try std.testing.expectEqualStrings("OutOfMemory", errorText(error.OutOfMemory));
}

/// Check if `cmd` is a framework built-in command.
pub fn isBuiltinCommand(cmd: []const u8) bool {
    return std.mem.eql(u8, cmd, "open_external") or std.mem.eql(u8, cmd, "deep_link:current") or std.mem.eql(u8, cmd, "share:read") or std.mem.eql(u8, cmd, "share:send") or std.mem.eql(u8, cmd, "share:capabilities") or
        std.mem.eql(u8, cmd, "bluetooth:capabilities") or std.mem.eql(u8, cmd, "bluetooth:advertise") or std.mem.eql(u8, cmd, "bluetooth:stop") or
        std.mem.eql(u8, cmd, "events:ready") or @import("../modules/video/page.zig").isCommand(cmd) or
        std.mem.eql(u8, cmd, "permissions:query") or std.mem.eql(u8, cmd, "permissions:request") or std.mem.eql(u8, cmd, "permissions:open_settings") or
        std.mem.eql(u8, cmd, "oriel:agent:reply");
}

/// `type/subtype` of letters, digits and `.+-*` (and `/` once): what an
/// intent or a GIO lookup takes.
fn validMimeType(t: []const u8) bool {
    if (t.len == 0 or t.len > 127) return false;
    var slashes: usize = 0;
    for (t) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '+', '-', '*' => {},
        '/' => slashes += 1,
        else => return false,
    };
    return slashes == 1 and t[0] != '/' and t[t.len - 1] != '/';
}

/// Dispatch a built-in framework command.
pub fn dispatchBuiltin(sec: security.Security, arena: std.mem.Allocator, request: Request) ![]u8 {
    fail_len = null; // see dispatchRequest
    if (std.mem.eql(u8, request.cmd, "oriel:agent:reply")) {
        if (agent_dispatch) |disp| return disp(arena, request);
        return error.UnknownCommand;
    }
    if (std.mem.eql(u8, request.cmd, "open_external")) {
        const OpenExternalArgs = struct {
            url: []const u8,
            /// A MIME type: open it in an app for that type.
            type: ?[]const u8 = null,
        };
        const args = try std.json.parseFromValueLeaky(OpenExternalArgs, arena, request.args, .{
            .ignore_unknown_fields = true,
        });
        try security.validateExternalUrl(sec, args.url);
        const url_z = try arena.dupeZ(u8, args.url);
        if (args.type) |t| {
            if (!validMimeType(t)) return error.InvalidArgs;
            App.openExternalAs(url_z, try arena.dupeZ(u8, t));
        } else App.openExternal(url_z);
        return arena.dupe(u8, "null");
    } else if (std.mem.eql(u8, request.cmd, "deep_link:current")) {
        const build_options = @import("build_options");
        if (build_options.deep_link) {
            const deep_link = @import("../modules/deep_link/delivery.zig");
            if (deep_link.current()) |curr| {
                return std.json.Stringify.valueAlloc(arena, curr, .{});
            }
        }
        return arena.dupe(u8, "null");
    } else if (std.mem.startsWith(u8, request.cmd, "permissions:")) {
        const permissions = @import("permissions.zig");
        const PermArgs = struct { name: []const u8 };
        const args = try std.json.parseFromValueLeaky(PermArgs, arena, request.args, .{ .ignore_unknown_fields = true });
        const kind = permissions.parseKind(args.name) orelse return error.UnknownPermission;
        const op = request.cmd["permissions:".len..];
        if (std.mem.eql(u8, op, "query")) return std.json.Stringify.valueAlloc(arena, @tagName(permissions.status(kind)), .{});
        if (std.mem.eql(u8, op, "request")) return std.json.Stringify.valueAlloc(arena, @tagName(permissions.request(kind)), .{});
        return std.json.Stringify.valueAlloc(arena, permissions.openSettings(kind), .{});
    } else if (std.mem.eql(u8, request.cmd, "events:ready")) {
        // The page listens for a queued event (pending_events.queued): what
        // came before is emitted now.
        const ReadyArgs = struct { event: []const u8 };
        const args = try std.json.parseFromValueLeaky(ReadyArgs, arena, request.args, .{ .ignore_unknown_fields = true });
        if (!@import("pending_events.zig").pageReady(args.event) and !extensions.pageReady(args.event)) return error.UnknownEvent;
        return arena.dupe(u8, "null");
    } else if (std.mem.eql(u8, request.cmd, "share:send")) {
        // The page's oriel.share.send: the sheet opens now, and its result
        // comes as the "share:sent" event.
        const build_options = @import("build_options");
        if (!build_options.share) return error.Unsupported;
        const share = @import("../modules/share.zig");
        const OutArg = struct { handle: ?u32 = null, name: ?[]const u8 = null, data: ?[]const u8 = null };
        const Args = struct {
            title: ?[]const u8 = null,
            text: ?[]const u8 = null,
            url: ?[]const u8 = null,
            files: []const OutArg = &.{},
            anchor: ?App.Rect = null,
        };
        const args = try std.json.parseFromValueLeaky(Args, arena, request.args, .{ .ignore_unknown_fields = true });
        const files = try arena.alloc(share.OutFile, args.files.len);
        var total: usize = 0;
        for (args.files, files) |f, *out| {
            if (f.handle) |h| {
                out.* = .{ .handle = h };
                continue;
            }
            const data = f.data orelse return error.InvalidArgs;
            const dec = std.base64.standard.Decoder;
            const len = dec.calcSizeForSlice(data) catch return error.InvalidArgs;
            total += len;
            // Bigger files should come from Zig paths or received handles.
            if (total > 16 << 20) return error.TooLarge;
            const bytes = try arena.alloc(u8, len);
            dec.decode(bytes, data) catch return error.InvalidArgs;
            out.* = .{ .bytes = .{ .name = f.name orelse "file", .bytes = bytes } };
        }
        try share.send(.{ .title = args.title, .text = args.text, .url = args.url, .files = files }, args.anchor, &struct {
            fn done(result: share.Result) void {
                internal.emit("share:sent", result);
            }
        }.done);
        return arena.dupe(u8, "null");
    } else if (std.mem.eql(u8, request.cmd, "share:capabilities")) {
        const build_options = @import("build_options");
        if (!build_options.share) return arena.dupe(u8, "{\"receive\":null,\"send\":{\"supported\":false}}");
        return std.json.Stringify.valueAlloc(arena, @import("../modules/share.zig").capabilities(), .{});
    } else if (std.mem.startsWith(u8, request.cmd, "bluetooth:")) {
        // The page's oriel.bluetooth (bluetooth/common.zig's JSON). Off, the
        // module isn't compiled: nothing can advertise.
        const build_options = @import("build_options");
        const bt_common = @import("../modules/bluetooth/common.zig");
        if (std.mem.eql(u8, request.cmd, "bluetooth:capabilities")) {
            const caps: bt_common.Capabilities = if (build_options.bluetooth) @import("../modules/bluetooth.zig").capabilities() else .{};
            return std.json.Stringify.valueAlloc(arena, bt_common.pageCapabilities(caps), .{});
        }
        if (!build_options.bluetooth) return error.Unsupported;
        const bluetooth = @import("../modules/bluetooth.zig");
        if (std.mem.eql(u8, request.cmd, "bluetooth:advertise")) {
            const handle = try bluetooth.advertise(try bt_common.pageAdvertisement(arena, request.args));
            return std.fmt.allocPrint(arena, "{{\"id\":{d}}}", .{handle});
        }
        const StopArgs = struct { id: bt_common.Handle };
        const args = std.json.parseFromValueLeaky(StopArgs, arena, request.args, .{ .ignore_unknown_fields = true }) catch return error.InvalidArgs;
        bluetooth.stop(args.id);
        return arena.dupe(u8, "null");
    } else if (@import("../modules/video/page.zig").isCommand(request.cmd)) {
        // The page's oriel.video: the player shows (or closes) now; its
        // end, errors and close come as "video:*" events. Off, the module
        // isn't compiled.
        if (video_dispatch) |disp| return disp(arena, request);
        return error.Unsupported;
    } else if (std.mem.eql(u8, request.cmd, "share:read")) {
        // A received file's bytes, base64, for the page's oriel.share.file
        // (it reads in chunks; the handle came in share:received).
        const build_options = @import("build_options");
        if (!build_options.share) return error.Unsupported;
        const Args = struct { handle: u32, offset: u64 = 0, length: u64 = 4 << 20 };
        const args = try std.json.parseFromValueLeaky(Args, arena, request.args, .{ .ignore_unknown_fields = true });
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(@import("heap.zig").gpa);
        const want = @min(args.length, 16 << 20);
        try @import("../modules/share/common.zig").read(args.handle, args.offset, want, &bytes);
        // `read` appends at most the length asked for.
        std.debug.assert(bytes.items.len <= want);
        const enc = std.base64.standard.Encoder;
        const out = try arena.alloc(u8, enc.calcSize(bytes.items.len));
        _ = enc.encode(out, bytes.items);
        return std.json.Stringify.valueAlloc(arena, out, .{});
    }
    return error.UnknownCommand;
}

/// Dispatch one JSON request (`{"cmd": ..., "args": ...}`) to `Commands` and
/// return the JSON-encoded result. `arena` owns everything allocated.
pub fn dispatch(comptime Commands: type, arena: std.mem.Allocator, request_json: []const u8, io: ?std.Io) ![]u8 {
    return dispatchRequest(Commands, arena, try parseRequest(arena, request_json), io);
}

/// The longest request JSON accepted (every platform's calls end up in
/// `parseRequest`): a page could otherwise make the app parse, and hold in
/// an arena, as much as it can send.
pub const max_request_len = 32 << 20;

pub fn parseRequest(arena: std.mem.Allocator, request_json: []const u8) !Request {
    if (request_json.len > max_request_len) return error.RequestTooLarge;
    return std.json.parseFromSliceLeaky(Request, arena, request_json, .{});
}

/// The `id` of a bridge message that can't be parsed (malformed, or over
/// `max_request_len`), so its `invoke()` is still rejected rather than left
/// pending. The bridges put it first (`{"id":N,...`): only the start is read.
pub fn requestIdLenient(msg: []const u8) ?u64 {
    const head = msg[0..@min(msg.len, 64)];
    const key = std.mem.indexOf(u8, head, "\"id\"") orelse return null;
    var i = key + 4;
    while (i < head.len and (head[i] == ' ' or head[i] == ':')) : (i += 1) {}
    var end = i;
    while (end < head.len and std.ascii.isDigit(head[end])) : (end += 1) {}
    return std.fmt.parseInt(u64, head[i..end], 10) catch null;
}

test requestIdLenient {
    try std.testing.expectEqual(@as(?u64, 42), requestIdLenient("{\"id\":42,\"token\":\"x\",\"cmd\":"));
    try std.testing.expectEqual(@as(?u64, 7), requestIdLenient("{\"id\" : 7, broken"));
    try std.testing.expectEqual(@as(?u64, null), requestIdLenient("{\"cmd\":\"x\"}"));
    try std.testing.expectEqual(@as(?u64, null), requestIdLenient("{\"id\":\"a\"}"));
}

/// Dispatch an already-parsed request (e.g. after a permission check).
pub fn dispatchRequest(comptime Commands: type, arena: std.mem.Allocator, request: Request, io: ?std.Io) ![]u8 {
    // A message an earlier command left behind (it failed with `fail` but
    // its error was never turned into text) must not label this one's.
    fail_len = null;
    if (std.mem.eql(u8, request.cmd, extensions.page_command)) return extensions.pageCall(arena, request.args);
    if (system_ai_bridge.isCommand(request.cmd)) {
        if (!@import("build_options").system_ai) return fail("oriel.systemAi isn't in this build (-Dsystem_ai, Android and iOS)", .{});
        return @import("../modules/system_ai.zig").pageCall(arena, request.cmd, request.args);
    }
    if (std.mem.eql(u8, request.cmd, "camera:capture")) {
        if (camera_dispatch) |disp| return disp(io, arena, request);
        return error.Unsupported;
    }
    if (std.mem.eql(u8, request.cmd, "nui:pick_file")) {
        if (dialog_dispatch) |disp| return disp(io, arena, request);
        return error.Unsupported;
    }
    inline for (@typeInfo(Commands).@"struct".decls) |decl| {
        const field = @field(Commands, decl.name);
        if (@typeInfo(@TypeOf(field)) == .@"fn" and std.mem.eql(u8, decl.name, request.cmd)) {
            const result = try call(field, arena, io, request.args);
            if (@TypeOf(result) == void) return arena.dupe(u8, "null");
            return std.json.Stringify.valueAlloc(arena, result, .{});
        }
    }
    return error.UnknownCommand;
}

fn call(comptime f: anytype, arena: std.mem.Allocator, io: ?std.Io, args: std.json.Value) !ReturnPayload(@TypeOf(f)) {
    const F = @TypeOf(f);
    const params = @typeInfo(F).@"fn".params;
    var call_args: std.meta.ArgsTuple(F) = undefined;
    inline for (params, 0..) |p, i| {
        const T = p.type orelse @compileError("command parameters must have concrete types");
        if (T == std.mem.Allocator) {
            call_args[i] = arena;
        } else if (T == std.Io) {
            call_args[i] = io orelse return error.IoNotProvided;
        } else {
            call_args[i] = try std.json.parseFromValueLeaky(T, arena, args, .{
                .ignore_unknown_fields = true,
            });
        }
    }
    const raw = @call(.auto, f, call_args);
    return switch (@typeInfo(@TypeOf(raw))) {
        .error_union => try raw,
        else => raw,
    };
}

/// Asynchronously dispatch a command onto `pool`.
/// A dedicated `ArenaAllocator` is created for the command.
/// Once execution completes on the worker thread, `on_done` is called with the
/// `arena_state`, the null-terminated JSON result or error name.
pub fn dispatchAsync(
    comptime Commands: type,
    pool: *ThreadPool,
    gpa: std.mem.Allocator,
    request_json: []const u8,
    io: ?std.Io,
    context: anytype,
    comptime on_done: fn (@TypeOf(context), arena_state: std.heap.ArenaAllocator, result_json: ?[:0]const u8, err_name: ?[:0]const u8) void,
) !void {
    // Before copying it: parseRequest would refuse it anyway.
    if (request_json.len > max_request_len) return error.RequestTooLarge;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const req_copy = try arena.dupe(u8, request_json);
    const req = try parseRequest(arena, req_copy);

    const Job = struct {
        task: ThreadPool.Task,
        arena_state: std.heap.ArenaAllocator,
        request: Request,
        io: ?std.Io,
        callback_context: @TypeOf(context),

        fn run(task: *ThreadPool.Task) void {
            // Job came from create (its own alignment); the field's
            // pointer is only as aligned as the field (2 on 32-bit ARM).
            const self: *@This() = @alignCast(@fieldParentPtr("task", task));
            const alloc = self.arena_state.allocator();
            var res_z: ?[:0]const u8 = null;
            var err_z: ?[:0]const u8 = null;

            if (dispatchRequest(Commands, alloc, self.request, self.io)) |json| {
                res_z = alloc.dupeZ(u8, json) catch null;
                if (res_z == null) err_z = "OutOfMemory";
            } else |err| {
                err_z = alloc.dupeZ(u8, errorText(err)) catch "OutOfMemory";
            }

            on_done(self.callback_context, self.arena_state, res_z, err_z);
        }
    };

    const job = try arena.create(Job);
    job.* = .{
        .task = .{ .run_fn = &Job.run },
        .arena_state = arena_state,
        .request = req,
        .io = io,
        .callback_context = context,
    };
    // A full queue answers WorkerPoolBusy: the page may retry later.
    try pool.submit(&job.task);
}

fn commandArgsType(comptime F: type) ?type {
    const params = @typeInfo(F).@"fn".params;
    var found: ?type = null;
    for (params) |p| {
        const T = p.type orelse continue;
        if (T == std.mem.Allocator or T == std.Io) continue;
        if (found != null) @compileError("commands can have at most one arguments type");
        found = T;
    }
    return found;
}

/// A name usable unquoted as a TypeScript property: [A-Za-z_$][A-Za-z0-9_$]*.
fn isTsIdentifier(comptime name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, i| {
        const ok = std.ascii.isAlphabetic(c) or c == '_' or c == '$' or (i > 0 and std.ascii.isDigit(c));
        if (!ok) return false;
    }
    return true;
}

/// TypeScript module for the frontend: `Commands` and `Events` interfaces
/// derived from the Zig structs, plus typed `invoke()` and `listen()`.
pub fn typescript(comptime Commands: type, comptime Events: type) []const u8 {
    const build_options = @import("build_options");
    const deep_link_enabled = if (@hasDecl(build_options, "deep_link")) build_options.deep_link else false;
    return typescriptWithOptions(Commands, Events, deep_link_enabled);
}

pub fn typescriptWithOptions(comptime Commands: type, comptime Events: type, comptime deep_link_enabled: bool) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var commands: []const u8 = "";
        for (@typeInfo(Commands).@"struct".decls) |decl| {
            const field = @field(Commands, decl.name);
            const F = @TypeOf(field);
            if (@typeInfo(F) != .@"fn") continue;
            const maybe_args = commandArgsType(F);
            const args = if (maybe_args) |A| tsType(A) else "null";
            commands = commands ++ "  " ++ decl.name ++ ": { args: " ++ args ++ "; result: " ++ tsType(ReturnPayload(F)) ++ " };\n";
        }
        var events: []const u8 = "";
        var has_deep_link = false;
        for (@typeInfo(Events).@"struct".fields) |f| {
            if (std.mem.eql(u8, f.name, "deep-link")) has_deep_link = true;
            const needs_quote = !isTsIdentifier(f.name);
            if (needs_quote) {
                events = events ++ "  \"" ++ f.name ++ "\": " ++ tsType(f.type) ++ ";\n";
            } else {
                events = events ++ "  " ++ f.name ++ ": " ++ tsType(f.type) ++ ";\n";
            }
        }
        if (deep_link_enabled and !has_deep_link) {
            events = events ++ "  \"deep-link\": { url: string };\n";
        }
        var has_permission_changed = false;
        for (@typeInfo(Events).@"struct".fields) |f| {
            if (std.mem.eql(u8, f.name, "permission-changed")) has_permission_changed = true;
        }
        if (!has_permission_changed) {
            events = events ++ "  \"permission-changed\": { name: PermissionName; status: PermissionStatus };\n";
        }
        if (!@hasField(Events, "lifecycle")) events = events ++ "  lifecycle: LifecycleEvent;\n";
        if (!@hasField(Events, "bluetooth:advertise")) events = events ++ "  \"bluetooth:advertise\": BluetoothAdvertiseEvent;\n";
        if (!@hasField(Events, "window:created")) events = events ++ "  \"window:created\": { label: string };\n";
        if (!@hasField(Events, "window:closed")) events = events ++ "  \"window:closed\": { label: string };\n";
        var permission_names: []const u8 = "";
        for (std.enums.values(@import("permissions/common.zig").Kind), 0..) |k, i| {
            permission_names = permission_names ++ (if (i == 0) "" else " | ") ++ "\"" ++ @tagName(k) ++ "\"";
        }
        return
        \\// Generated by oriel from the Zig API. Do not edit.
        \\
        \\export interface Commands {
        \\
        ++ commands ++
            \\}
            \\
            \\export interface Events {
            \\
        ++ events ++
            \\}
            \\
            \\type Args<K extends keyof Commands> = Commands[K]["args"];
            \\
            \\export interface WindowOptions {
            \\  label: string;
            \\  url?: string;
            \\  title?: string;
            \\  width?: number;
            \\  height?: number;
            \\  minWidth?: number;
            \\  minHeight?: number;
            \\  maxWidth?: number;
            \\  maxHeight?: number;
            \\  resizable?: boolean;
            \\  decorations?: boolean;
            \\  fullscreen?: boolean;
            \\  maximized?: boolean;
            \\}
            \\
            \\export interface WindowHandle {
            \\  readonly label: string;
            \\  close(): Promise<void>;
            \\  show(): Promise<void>;
            \\  hide(): Promise<void>;
            \\  focus(): Promise<void>;
            \\  setTitle(title: string): Promise<void>;
            \\  setSize(width: number, height: number): Promise<void>;
            \\  maximize(maximized?: boolean): Promise<void>;
            \\  fullscreen(fullscreen?: boolean): Promise<void>;
            \\  /** Move the window with the pointer: call on a `mousedown` (primary button). */
            \\  startDragging(): Promise<void>;
            \\  emit(event: string, payload?: unknown): Promise<void>;
            \\}
            \\
            \\export type PermissionName =
        ++ " " ++ permission_names ++ ";\n" ++
            \\export type PermissionStatus = "granted" | "denied" | "prompt" | "unknown";
            \\
            \\export interface PermissionsApi {
            \\  /** Current status; never prompts. Undeclared permissions are "denied". */
            \\  query(name: PermissionName): Promise<PermissionStatus>;
            \\  /** Ask the user if the OS allows it; resolves with the outcome. */
            \\  request(name: PermissionName): Promise<PermissionStatus>;
            \\  /** Open the OS settings page for the permission; false when there is none. */
            \\  openSettings(name: PermissionName): Promise<boolean>;
            \\}
            \\
            \\/** The OS and CPU the app was built for (fixed per build). */
            \\export interface Platform {
            \\  os: "linux" | "macos" | "windows" | "android" | "ios";
            \\  /** Zig's architecture name: "x86_64", "aarch64", ... */
            \\  arch: string;
            \\}
            \\
            \\/** Oriel's modules as this build resolved them for its target (fixed per
            \\ *  build): `features.tray` is false where there is no tray. */
            \\
        ++ @import("features.zig").typescript ++
            \\
            \\export interface DeepLinkApi {
            \\  current(): Promise<string | null>;
            \\}
            \\
            \\/** The app's lifecycle (oriel.lifecycle); `level` is set for memory_pressure. */
            \\export interface LifecycleEvent {
            \\  type: "background" | "foreground" | "memory_pressure" | "suspend" | "resume" | "terminating";
            \\  level: "moderate" | "critical" | null;
            \\}
            \\
            \\/** An app extension's event (`extension:<name>`): `data` is parsed when it is JSON. */
            \\export interface ExtensionEvent {
            \\  name: string;
            \\  data: unknown;
            \\}
            \\
            \\export interface ExtensionsApi {
            \\  /** A method Zig exposed (oriel.extensions.expose); others fail with "not exposed". */
            \\  call<T = unknown>(name: string, method: string, payload?: unknown): Promise<T>;
            \\  /** Events the extension's native code emits. Returns an unsubscribe function. */
            \\  on(name: string, callback: (event: ExtensionEvent) => void): () => void;
            \\}
            \\
        ++ system_ai_bridge.typescript ++
            \\export interface LifecycleApi {
            \\  /** Events from before the page listened come first. Returns an unsubscribe function. */
            \\  on(callback: (event: LifecycleEvent) => void): () => void;
            \\}
            \\
            \\export interface CapturePhotoOptions {
            \\  /** "camera" takes a new photo (phones), "library" picks one. Default "library". */
            \\  source?: "camera" | "library";
            \\  /** The longest side in pixels (1..8192), default 1600. */
            \\  maxSide?: number;
            \\  format?: "jpeg" | "png";
            \\  /** JPEG quality, 1..100, default 85. */
            \\  quality?: number;
            \\}
            \\
            \\export interface CapturedPhoto {
            \\  dataUrl: string;
            \\  /** 0 when the desktop returned a file it couldn't decode (HEIC) as it was. */
            \\  width: number;
            \\  height: number;
            \\  mime: string;
            \\}
            \\
            \\export interface CameraApi {
            \\  /** Rejects with "Cancelled", "Unsupported", "PermissionDenied" or "TooLarge". Needs `features.camera`. */
            \\  capturePhoto(options?: CapturePhotoOptions): Promise<CapturedPhoto>;
            \\}
            \\
            \\export interface DropApi {
            \\  /** Where a dropped file or folder lives now (native renderer: its File's or entry's `handle`); null when it's gone or changed, or has no handle (a WebView's). */
            \\  path(file: File | FileSystemEntry | number): Promise<string | null>;
            \\}
            \\
            \\export interface BluetoothCapabilities {
            \\  advertise: boolean;
            \\  serviceData: boolean;
            \\  localName: boolean;
            \\  connectable: boolean;
            \\  /** False on Apple, where a non-connectable advertisement is best-effort. */
            \\  nonConnectable: boolean;
            \\  extended: boolean;
            \\  maxBytes: number;
            \\  scan: boolean;
            \\  scanServiceData: boolean;
            \\  powered: boolean;
            \\}
            \\
            \\export interface BluetoothAdvertisement {
            \\  serviceUuids16?: number[];
            \\  serviceData?: { uuid16: number; data: Uint8Array | number[] } | null;
            \\  /** Include the device's name. */
            \\  localName?: boolean;
            \\  connectable?: boolean;
            \\  mode?: "low_latency" | "balanced" | "low_power";
            \\  txPower?: "high" | "medium" | "low" | "ultra_low";
            \\}
            \\
            \\export interface BluetoothAdvertiseEvent {
            \\  id: number;
            \\  state: "started" | "failed" | "stopped";
            \\  error: "Unsupported" | "PermissionDenied" | "AdapterOff" | "TooLarge" | "Failed" | null;
            \\}
            \\
            \\export interface BluetoothApi {
            \\  capabilities(): Promise<BluetoothCapabilities>;
            \\  /** Rejects with "Unsupported", "PermissionDenied", "AdapterOff", "TooLarge" or "Failed". Needs `features.bluetooth`. */
            \\  advertise(ad: BluetoothAdvertisement): Promise<{ id: number }>;
            \\  stop(id: number | { id: number }): Promise<void>;
            \\}
            \\
            \\export interface VideoPlayOptions {
            \\  /** http(s):// (the media server's URLs) or file://; on Android also content:// and the app's media URLs (https://app.localhost/media/...). */
            \\  url: string;
            \\  /** Shown at the top of the player (not when embedded: the page has it). */
            \\  title?: string;
            \\  /** Embedded over this rectangle of the page (CSS pixels from the viewport's top left), with a fullscreen button; omitted, it covers the window. */
            \\  rect?: VideoRect;
            \\}
            \\
            \\export interface VideoRect {
            \\  x: number;
            \\  y: number;
            \\  width: number;
            \\  height: number;
            \\}
            \\
            \\/** The payload of "video:closed", "video:ended", "video:audio-unsupported", "video:error" (with `message`) and "video:fullscreen" (with `fullscreen`). */
            \\export interface VideoEvent {
            \\  url: string;
            \\  message?: string;
            \\  fullscreen?: boolean;
            \\}
            \\
            \\export interface VideoApi {
            \\  /** `features.video`: Linux and Android, not with the native renderer. */
            \\  readonly available: boolean;
            \\  /** Shows the native player over this window; resolves once it shows. Rejects with "Unsupported", "InvalidUrl", "NoWindow" or "Failed". */
            \\  play(options: VideoPlayOptions): Promise<void>;
            \\  /** Moves an embedded player to this rectangle (the page's layout changed). */
            \\  setRect(rect: VideoRect): Promise<void>;
            \\  /** Covers the screen, or goes back to the page's rectangle ("video:fullscreen"). */
            \\  setFullscreen(on: boolean): Promise<void>;
            \\  /** Hides the player while the page shows a menu or dialog over it (native views draw above the page), or shows it again; it keeps playing. */
            \\  setVisible(on: boolean): Promise<void>;
            \\  /** Closes the player, if one shows ("video:closed"). */
            \\  close(): Promise<void>;
            \\}
            \\
            \\export interface WindowApi {
            \\  open(options: WindowOptions): Promise<WindowHandle>;
            \\  current(): WindowHandle;
            \\  get(label: string): Promise<WindowHandle | null>;
            \\  all(): Promise<WindowHandle[]>;
            \\  emitTo(label: string, event: string, payload?: unknown): Promise<void>;
            \\}
            \\
            \\declare global {
            \\  interface Window {
            \\    oriel: {
            \\      platform: Platform;
            \\      features: Features;
            \\      invoke(cmd: string, args: unknown): Promise<unknown>;
            \\      listen(event: string, callback: (payload: unknown) => void): () => void;
            \\      window: WindowApi;
            \\      deepLink: DeepLinkApi;
            \\      lifecycle: LifecycleApi;
            \\      extensions: ExtensionsApi;
            \\      systemAi: SystemAiApi;
            \\      camera: CameraApi;
            \\      bluetooth: BluetoothApi;
            \\      video: VideoApi;
            \\      permissions: PermissionsApi;
            \\      drop: DropApi;
            \\      openExternal(url: string, options?: { type?: string }): Promise<void>;
            \\    };
            \\  }
            \\  const oriel: Window["oriel"];
            \\}
            \\
            \\/** Call a Zig command. Rejects with the Zig error name on failure. */
            \\export function invoke<K extends keyof Commands>(
            \\  cmd: K,
            \\  ...args: Args<K> extends null ? [] : [Args<K>]
            \\): Promise<Commands[K]["result"]> {
            \\  return window.oriel.invoke(cmd, args[0] ?? null) as Promise<Commands[K]["result"]>;
            \\}
            \\
            \\/** Subscribe to an event emitted from Zig. Returns an unsubscribe function. */
            \\export function listen<K extends keyof Events>(event: K, callback: (payload: Events[K]) => void): () => void {
            \\  return window.oriel.listen(event, callback as (payload: unknown) => void);
            \\}
            \\
            \\/** Built-in window management API. */
            \\// Not exported as `window`: that would shadow the global inside this module.
            \\export const orielWindow: WindowApi = (globalThis as any).oriel?.window;
            \\/** Built-in deep link API. */
            \\export const deepLink: DeepLinkApi = (globalThis as any).oriel?.deepLink;
            \\/** Built-in lifecycle API: background, memory pressure, sleep, terminating. */
            \\export const lifecycle: LifecycleApi = (globalThis as any).oriel?.lifecycle;
            \\/** The app's extensions, as far as Zig exposes them (oriel.extensions.expose). */
            \\export const extensions: ExtensionsApi = (globalThis as any).oriel?.extensions;
            \\/** The device's own model (oriel.system_ai): check features.systemAi, then status(). */
            \\export const systemAi: SystemAiApi = (globalThis as any).oriel?.systemAi;
            \\/** Photos from the camera or the library (oriel.camera; `features.camera`). */
            \\export const camera: CameraApi = (globalThis as any).oriel?.camera;
            \\/** Bluetooth LE advertising (oriel.bluetooth; `features.bluetooth`). */
            \\export const bluetooth: BluetoothApi = (globalThis as any).oriel?.bluetooth;
            \\/** The native video player (oriel.video; `features.video`). */
            \\export const video: VideoApi = (globalThis as any).oriel?.video;
            \\/** Built-in OS permissions API. */
            \\export const permissions: PermissionsApi = (globalThis as any).oriel?.permissions;
            \\/** Dropped files' and folders' paths (oriel.drop.path; native renderer). */
            \\export const drop: DropApi = (globalThis as any).oriel?.drop;
            \\/** The OS and CPU the app was built for: `platform.os === "android"`. */
            \\export const platform: Platform = (globalThis as any).oriel?.platform;
            \\/** What this build has: `if (features.tray) ...` (camelCase module names). */
            \\export const features: Features = (globalThis as any).oriel?.features;
            \\/** Global Oriel API object. */
            \\export const oriel: Window["oriel"] = (globalThis as any).oriel;
            \\/** Open a URL in the system's default browser, or with `type` (a MIME type) in an app for that type. */
            \\export function openExternal(url: string, options?: { type?: string }): Promise<void> {
            \\  return window.oriel.openExternal(url, options);
            \\}
            \\
        ;
    }
}

fn tsType(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .bool => "boolean",
        .int, .float, .comptime_int, .comptime_float => "number",
        .void, .null => "null",
        .optional => |o| tsType(o.child) ++ " | null",
        .pointer => |p| switch (p.size) {
            .slice => if (p.child == u8) "string" else "(" ++ tsType(p.child) ++ ")[]",
            .one => switch (@typeInfo(p.child)) {
                .array => |a| if (a.child == u8) "string" else "(" ++ tsType(a.child) ++ ")[]",
                else => tsType(p.child),
            },
            else => "unknown",
        },
        .array => |a| if (a.child == u8) "string" else "(" ++ tsType(a.child) ++ ")[]",
        .@"enum" => |e| blk: {
            var out: []const u8 = "";
            for (e.fields, 0..) |f, i| out = out ++ (if (i == 0) "" else " | ") ++ "\"" ++ f.name ++ "\"";
            break :blk out;
        },
        .@"struct" => |s| blk: {
            var out: []const u8 = "{ ";
            for (s.fields) |f| {
                const optional = f.default_value_ptr != null;
                out = out ++ f.name ++ (if (optional) "?" else "") ++ ": " ++ tsType(f.type) ++ "; ";
            }
            break :blk out ++ "}";
        },
        else => "unknown",
    };
}

fn ReturnPayload(comptime F: type) type {
    const R = @typeInfo(F).@"fn".return_type.?;
    return switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        else => R,
    };
}

test "dispatch with and without args" {
    const Commands = struct {
        pub fn ping(_: std.mem.Allocator) []const u8 {
            return "pong";
        }
        pub fn add(_: std.mem.Allocator, args: struct { a: i32, b: i32 }) !i32 {
            return args.a + args.b;
        }
        const not_a_command = 42;
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("\"pong\"", try dispatch(Commands, arena, "{\"cmd\":\"ping\"}", null));
    try std.testing.expectEqualStrings("5", try dispatch(Commands, arena, "{\"cmd\":\"add\",\"args\":{\"a\":2,\"b\":3}}", null));
    try std.testing.expectError(error.UnknownCommand, dispatch(Commands, arena, "{\"cmd\":\"nope\"}", null));
}

test "dispatch with std.Io" {
    const Commands = struct {
        pub fn with_io(_: std.mem.Allocator, io: std.Io, args: struct { msg: []const u8 }) ![]const u8 {
            _ = io;
            return args.msg;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const io = std.testing.io;
    const res = try dispatch(Commands, arena, "{\"cmd\":\"with_io\",\"args\":{\"msg\":\"hello\"}}", io);
    try std.testing.expectEqualStrings("\"hello\"", res);
}

test "async dispatch runs off-thread and replies once" {
    const io = std.testing.io;
    const pool = try ThreadPool.init(std.testing.allocator, io, 2);
    defer pool.deinit();

    const main_thread_id = std.Thread.getCurrentId();

    const Commands = struct {
        pub const async_commands = .{ "get_worker_id", "slow_add" };

        pub fn get_worker_id(_: std.mem.Allocator) u64 {
            return std.Thread.getCurrentId();
        }

        pub fn slow_add(_: std.mem.Allocator, _: std.Io, args: struct { a: i32, b: i32 }) !i32 {
            return args.a + args.b;
        }
    };

    try std.testing.expect(isAsync(Commands, "get_worker_id"));
    try std.testing.expect(isAsync(Commands, "slow_add"));
    try std.testing.expect(!isAsync(Commands, "sync_cmd"));

    const TestCallback = struct {
        caller_thread_id: u64,
        worker_thread_id: u64 = 0,
        result_json: ?[]u8 = null,
        err_name: ?[:0]const u8 = null,
        call_count: usize = 0,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        done: bool = false,

        fn onDone(self: *@This(), arena_state: std.heap.ArenaAllocator, res: ?[:0]const u8, err: ?[:0]const u8) void {
            var a = arena_state;
            defer a.deinit();
            self.mutex.lockUncancelable(std.testing.io);
            defer self.mutex.unlock(std.testing.io);
            self.call_count += 1;
            if (res) |r| {
                self.result_json = std.testing.allocator.dupe(u8, r) catch null;
            }
            self.err_name = err;
            self.done = true;
            self.cond.signal(std.testing.io);
        }
    };

    var cb = TestCallback{ .caller_thread_id = main_thread_id };
    try dispatchAsync(Commands, pool, std.testing.allocator, "{\"cmd\":\"get_worker_id\"}", io, &cb, TestCallback.onDone);

    cb.mutex.lockUncancelable(io);
    while (!cb.done) cb.cond.waitUncancelable(io, &cb.mutex);
    cb.mutex.unlock(io);

    try std.testing.expectEqual(@as(usize, 1), cb.call_count);
    const worker_id = try std.fmt.parseInt(u64, cb.result_json.?, 10);
    try std.testing.expect(worker_id != main_thread_id);
    std.testing.allocator.free(cb.result_json.?);
}

test "typescript generation" {
    const Commands = struct {
        pub fn ping(_: std.mem.Allocator) []const u8 {
            return "pong";
        }
        pub fn add(_: std.mem.Allocator, _: struct { a: i32, label: ?[]const u8 = null }) !struct { sum: i64, tags: []const []const u8 } {
            return undefined;
        }
        pub fn slow_task(_: std.mem.Allocator, _: std.Io) !void {}
    };
    const Events = struct { note_added: struct { id: i64 }, quit: void, @"app://ready": struct {}, @"2fa": bool };
    const ts = comptime typescript(Commands, Events);
    // Names that aren't identifiers are quoted.
    try std.testing.expect(std.mem.indexOf(u8, ts, "  \"app://ready\": { };\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  \"2fa\": boolean;\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  ping: { args: null; result: string };\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  add: { args: { a: number; label?: string | null; }; result: { sum: number; tags: (string)[]; } };\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  slow_task: { args: null; result: null };\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  note_added: { id: number; };\n  quit: null;\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export interface WindowOptions") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export interface WindowHandle") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export interface WindowApi") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "window: WindowApi;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export const orielWindow: WindowApi") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export const window") == null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "openExternal(url: string, options?: { type?: string }): Promise<void>;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export function openExternal(url: string, options?: { type?: string }): Promise<void>") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "      platform: Platform;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export const platform: Platform") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "      features: Features;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export interface Features {\n  tray: boolean;\n") != null);
}

test "builtin open_external dispatch and validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const HookHelper = struct {
        var last_uri: ?[]const u8 = null;
        fn hook(uri: [*:0]const u8) void {
            last_uri = std.mem.span(uri);
        }
    };
    App.open_external_hook = &HookHelper.hook;
    defer {
        App.open_external_hook = null;
    }

    const sec: security.Security = .{};

    // Valid url
    const req_ok = try parseRequest(alloc, "{\"cmd\":\"open_external\",\"args\":{\"url\":\"https://example.com/test\"}}");
    const res = try dispatchBuiltin(sec, alloc, req_ok);
    try std.testing.expectEqualStrings("null", res);
    try std.testing.expectEqualStrings("https://example.com/test", HookHelper.last_uri.?);

    // Disallowed scheme: file
    const req_file = try parseRequest(alloc, "{\"cmd\":\"open_external\",\"args\":{\"url\":\"file:///etc/passwd\"}}");
    try std.testing.expectError(error.DisallowedScheme, dispatchBuiltin(sec, alloc, req_file));

    // Disallowed scheme: javascript
    const req_js = try parseRequest(alloc, "{\"cmd\":\"open_external\",\"args\":{\"url\":\"javascript:alert(1)\"}}");
    try std.testing.expectError(error.DisallowedScheme, dispatchBuiltin(sec, alloc, req_js));

    // Disallowed scheme: data
    const req_data = try parseRequest(alloc, "{\"cmd\":\"open_external\",\"args\":{\"url\":\"data:text/html,test\"}}");
    try std.testing.expectError(error.DisallowedScheme, dispatchBuiltin(sec, alloc, req_data));

    // Unknown builtin command
    const req_unknown = try parseRequest(alloc, "{\"cmd\":\"something_else\",\"args\":null}");
    try std.testing.expectError(error.UnknownCommand, dispatchBuiltin(sec, alloc, req_unknown));

    try std.testing.expect(isBuiltinCommand("open_external"));
    try std.testing.expect(!isBuiltinCommand("greet"));
    try std.testing.expect(isBuiltinCommand("video:play") and isBuiltinCommand("video:close"));
}

test "dispatchBuiltin: oriel.video without a running app" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const sec: security.Security = .{};
    const bad = try parseRequest(alloc, "{\"cmd\":\"video:play\",\"args\":{\"url\":\"javascript:alert(1)\"}}");
    const file = try parseRequest(alloc, "{\"cmd\":\"video:play\",\"args\":{\"url\":\"file:///tmp/a.mts\",\"title\":\"A\",\"label\":\"main\"}}");
    const no_args = try parseRequest(alloc, "{\"cmd\":\"video:play\",\"args\":{}}");
    const close = try parseRequest(alloc, "{\"cmd\":\"video:close\",\"args\":{}}");
    if (!@import("build_options").video) {
        try std.testing.expectError(error.Unsupported, dispatchBuiltin(sec, alloc, file));
        return;
    }
    const prev_dispatch = video_dispatch;
    defer video_dispatch = prev_dispatch;
    video_dispatch = &struct {
        fn call(a: std.mem.Allocator, req: Request) anyerror![]u8 {
            return @import("../modules/video/page.zig").call(@import("../modules/video.zig"), a, req.cmd, req.args);
        }
    }.call;
    try std.testing.expectError(error.InvalidUrl, dispatchBuiltin(sec, alloc, bad));
    try std.testing.expectError(error.InvalidArgs, dispatchBuiltin(sec, alloc, no_args));
    try std.testing.expectError(error.AppNotRunning, dispatchBuiltin(sec, alloc, file));
    try std.testing.expectEqualStrings("null", try dispatchBuiltin(sec, alloc, close));
}

test "typescript generation with deep_link" {
    const Commands = struct {
        pub fn greet(_: std.mem.Allocator, _: struct { name: []const u8 }) ![]const u8 {
            return "hello";
        }
    };
    const Events = struct { notes_changed: []const u8 };

    const ts = comptime typescriptWithOptions(Commands, Events, true);
    try std.testing.expect(std.mem.indexOf(u8, ts, "\"deep-link\": { url: string };") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export interface DeepLinkApi") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "current(): Promise<string | null>;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "deepLink: DeepLinkApi;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export const deepLink: DeepLinkApi") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export const oriel: Window[\"oriel\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  lifecycle: LifecycleEvent;\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "lifecycle: LifecycleApi;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "extensions: ExtensionsApi;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "camera: CameraApi;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "video: VideoApi;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "export const video: VideoApi") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "bluetooth: BluetoothApi;") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  \"window:created\": { label: string };\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  \"window:closed\": { label: string };\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  startDragging(): Promise<void>;\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts, "  minWidth?: number;\n") != null);

    const ts_disabled = comptime typescriptWithOptions(Commands, Events, false);
    try std.testing.expect(std.mem.indexOf(u8, ts_disabled, "\"deep-link\": { url: string };") == null);
}

test "async error text survives reuse and destruction of its worker thread" {
    const io = std.testing.io;
    const pool = try ThreadPool.init(std.testing.allocator, io, 1);
    const Commands = struct {
        pub fn fail_with(args: struct { message: []const u8 }) !void {
            return fail("{s}", .{args.message});
        }
    };
    const Reply = struct {
        arena: ?std.heap.ArenaAllocator = null,
        text: ?[:0]const u8 = null,
        fn done(self: *@This(), arena: std.heap.ArenaAllocator, _: ?[:0]const u8, err: ?[:0]const u8) void {
            self.arena = arena;
            self.text = err;
        }
    };
    var first: Reply = .{};
    var second: Reply = .{};
    defer if (first.arena) |*a| a.deinit();
    defer if (second.arena) |*a| a.deinit();
    dispatchAsync(Commands, pool, std.testing.allocator, "{\"cmd\":\"fail_with\",\"args\":{\"message\":\"first failure\"}}", io, &first, Reply.done) catch |err| {
        pool.deinit();
        return err;
    };
    dispatchAsync(Commands, pool, std.testing.allocator, "{\"cmd\":\"fail_with\",\"args\":{\"message\":\"second failure\"}}", io, &second, Reply.done) catch |err| {
        pool.deinit();
        return err;
    };
    pool.deinit(); // joins the worker, like a delayed UI callback after shutdown
    try std.testing.expectEqualStrings("first failure", first.text.?);
    try std.testing.expectEqualStrings("second failure", second.text.?);
}
