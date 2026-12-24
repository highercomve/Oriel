//! `app://` asset scheme through a `WKURLSchemeHandler`, on macOS and iOS.
//!
//! Serves the embedded frontend (`App.findAsset`, with the SPA fallback) with
//! the same response headers as the Linux and Windows backends:
//! Content-Type, `X-Content-Type-Options: nosniff` and the CSP. With
//! isolation on, the `isolation` host serves the isolation page instead
//! (`isolation.servePage`, a key minted for the requesting webview).

const std = @import("std");
const heap = @import("../../core/heap.zig");
const apple = @import("apple.zig");
const Object = apple.Object;
const security = @import("../../core/security.zig");
const App = @import("../../core/App.zig");
const internal = @import("../../core/internal.zig");
const isolation = @import("../../core/isolation.zig");
const csp_mod = @import("../../core/csp.zig");

pub const scheme_name = "app";

const media_enabled = @import("../../oriel.zig").options.media_server;
const media_scheme = if (media_enabled) @import("../../modules/media_scheme.zig") else struct {};

pub fn Scheme(comptime config: App.Config, comptime local: security.Local, comptime csp_z: ?[:0]const u8) type {
    return struct {
        /// The handler class (one shared instance serves every webview).
        pub fn handlerClass() apple.Class {
            return apple.defineClass("OrielSchemeHandler", &.{"WKURLSchemeHandler"}, .{
                .{ "webView:startURLSchemeTask:", startTask },
                .{ "webView:stopURLSchemeTask:", stopTask },
            });
        }

        /// Answers synchronously, so a task is always finished before WebKit
        /// could stop it (calling a stopped task raises an exception).
        fn startTask(_: apple.id, _: apple.c.SEL, view: apple.id, task_id: apple.id) callconv(.c) void {
            const task: Object = .{ .value = task_id };
            const url = task.msgSend(Object, "request", .{}).msgSend(Object, "URL", .{});
            if (comptime config.app.isolation != null) {
                const host = apple.utf8(url.msgSend(Object, "host", .{})) orelse "";
                if (std.ascii.eqlIgnoreCase(host, isolation.host)) return serveIsolation(task, url, if (view) |v| @intFromPtr(v) else 0);
            }
            if (comptime media_enabled) {
                // Still percent-encoded: media_scheme decodes (and checks) it itself.
                const comps = apple.class("NSURLComponents").msgSend(Object, "componentsWithURL:resolvingAgainstBaseURL:", .{ url, apple.boolean(false) });
                const raw = if (comps.value != null) apple.utf8(comps.msgSend(Object, "percentEncodedPath", .{})) orelse "" else "";
                if (std.mem.startsWith(u8, raw, "/media/")) return media_scheme.handle(task, url, raw["/media/".len..]);
            }
            // `path` is percent-decoded and excludes the query and fragment.
            const path = apple.utf8(url.msgSend(Object, "path", .{})) orelse "";
            if (internal.findAsset(config.app.assets, path, config.spa_fallback)) |asset| {
                // The page's own inline scripts (and styles) are allowed by hash.
                const gpa = heap.gpa;
                const page_csp: ?[:0]u8 = if (csp_z) |c| csp_mod.withHashes(gpa, c, asset.script_hashes, asset.style_hashes) catch null else null;
                defer if (page_csp) |p| gpa.free(p);
                respondWith(task, url, 200, asset.mime, asset.data, if (page_csp) |p| p else csp_z, null);
            } else {
                respond(task, url, 404, "text/plain", "Not Found", false);
            }
        }

        /// The isolation page, with a fresh key for this webview; nothing
        /// else on that host.
        fn serveIsolation(task: Object, url: Object, view: usize) void {
            const path = apple.utf8(url.msgSend(Object, "path", .{})) orelse "";
            if (!isolation.isPagePath(path)) return respondWith(task, url, 404, "text/plain", "Not Found", null, &.{});
            const gpa = heap.gpa;
            const page = (isolation.servePage(gpa, config.app.isolation, local, view) catch null) orelse return failTask(task);
            defer {
                std.crypto.secureZero(u8, page);
                gpa.free(page);
            }
            const csp = isolation.pageCsp(gpa, config.app.isolation, local) catch return failTask(task);
            defer gpa.free(csp);
            respondWith(task, url, 200, "text/html", page, csp, comptime isolation.pageHeaders(config.security));
        }

        /// Only media streams outlive `startTask`.
        fn stopTask(_: apple.id, _: apple.c.SEL, _: apple.id, task_id: apple.id) callconv(.c) void {
            if (comptime media_enabled) media_scheme.impl.stop(.{ .value = task_id });
        }

        fn respond(task: Object, url: Object, status: isize, mime: []const u8, body: []const u8, with_csp: bool) void {
            respondWith(task, url, status, mime, body, if (with_csp) csp_z else null, null);
        }

        /// `extra`: null for the app's own responses (with `security.headers`),
        /// else exactly these headers (the isolation page). A body that isn't
        /// embedded (`extra` != null) is copied.
        fn respondWith(task: Object, url: Object, status: isize, mime: []const u8, body: []const u8, csp: ?[]const u8, extra: ?[]const [2][]const u8) void {
            const headers = apple.new(apple.class("NSMutableDictionary"));
            defer headers.release();
            var len_buf: [24]u8 = undefined;
            const len = std.fmt.bufPrint(&len_buf, "{d}", .{body.len}) catch unreachable; // 24 digits fit any usize
            // A header that can't be set (out of memory) fails the load: an
            // asset must not go out without its CSP or nosniff.
            var ok = setHeader(headers, "Content-Type", mime);
            ok = ok and setHeader(headers, "Content-Length", len);
            ok = ok and setHeader(headers, "X-Content-Type-Options", "nosniff");
            if (extra) |list| {
                for (list) |h| ok = ok and setHeader(headers, h[0], h[1]);
            } else inline for (config.security.headers) |h| {
                if (comptime security.headerUsable(h)) ok = ok and setHeader(headers, h.name, h.value);
            }
            if (csp) |c| ok = ok and setHeader(headers, "Content-Security-Policy", c);
            if (!ok) {
                failTask(task); // every task gets an answer
                return;
            }

            const version = apple.nsString("HTTP/1.1") orelse {
                failTask(task); // every task gets an answer
                return;
            };
            defer version.release();
            const response = apple.class("NSHTTPURLResponse").msgSend(Object, "alloc", .{})
                .msgSend(Object, "initWithURL:statusCode:HTTPVersion:headerFields:", .{ url, status, version, headers });
            if (response.value == null) {
                failTask(task);
                return;
            }
            defer response.release();
            task.msgSend(void, "didReceiveResponse:", .{response});
            // Embedded assets live in the binary: no copy, never freed.
            const data = if (extra == null)
                apple.class("NSData").msgSend(Object, "dataWithBytesNoCopy:length:freeWhenDone:", .{
                    @constCast(body.ptr), @as(c_ulong, body.len), apple.boolean(false),
                })
            else
                apple.class("NSData").msgSend(Object, "dataWithBytes:length:", .{ body.ptr, @as(c_ulong, body.len) });
            task.msgSend(void, "didReceiveData:", .{data});
            task.msgSend(void, "didFinish", .{});
        }

        /// False when the strings couldn't be made (the header is missing).
        fn setHeader(headers: Object, name: []const u8, value: []const u8) bool {
            const key = apple.nsString(name) orelse return false;
            defer key.release();
            const val = apple.nsString(value) orelse return false;
            defer val.release();
            headers.msgSend(void, "setObject:forKey:", .{ val, key });
            return true;
        }

        /// Out of memory building the response: fail the load instead of
        /// leaving the task open.
        fn failTask(task: Object) void {
            const domain = apple.nsString("oriel-asset") orelse return;
            defer domain.release();
            const err = apple.class("NSError").msgSend(Object, "errorWithDomain:code:userInfo:", .{ domain, @as(isize, 500), apple.nil });
            task.msgSend(void, "didFailWithError:", .{err});
        }
    };
}

test {
    std.testing.refAllDecls(@This());
}
