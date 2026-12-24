//! WebView2 resource request handling for `https://app.localhost/*`.
//!
//! Serves embedded frontend assets through `SHCreateMemStream` and
//! `CreateWebResourceResponse`, adding proper MIME type and Content-Security-Policy headers.
//! With isolation on, `https://isolation.localhost/` serves the isolation page
//! (`isolation.servePage`, a key minted for the requesting webview).
//!
//! COM handler lifetime note: scheme.zig implements no COM event/completion handlers directly.
//! Resource requests are handled by ResourceHandler in window.zig, which forwards to Scheme.handleRequest.

const std = @import("std");
const heap = @import("../../core/heap.zig");
const win32 = @import("win32.zig");
const webview2 = @import("webview2.zig");
const security = @import("../../core/security.zig");
const App = @import("../../core/App.zig");
const internal = @import("../../core/internal.zig");
const isolation = @import("../../core/isolation.zig");
const csp_mod = @import("../../core/csp.zig");

pub const host_origin = "https://app.localhost";
pub const filter_pattern = "https://app.localhost/*";
pub const isolation_filter_pattern = isolation.origin ++ "/*";

pub fn Scheme(comptime config: App.Config, comptime local: security.Local, comptime csp_z: ?[:0]const u8) type {
    return struct {
        pub fn handleRequest(
            env: *webview2.ICoreWebView2Environment,
            sender: ?*webview2.ICoreWebView2,
            args: *webview2.ICoreWebView2WebResourceRequestedEventArgs,
        ) void {
            // Every request for these hosts gets an answer: one left without
            // a response goes to the real network.
            if (!serve(env, sender, args)) respondError(env, args);
        }

        /// Whether a response was set.
        fn serve(
            env: *webview2.ICoreWebView2Environment,
            sender: ?*webview2.ICoreWebView2,
            args: *webview2.ICoreWebView2WebResourceRequestedEventArgs,
        ) bool {
            var req_opt: ?*webview2.ICoreWebView2WebResourceRequest = null;
            if (args.lpVtbl.get_Request(args, &req_opt) < 0) return false;
            const req = req_opt orelse return false;
            defer _ = req.lpVtbl.Release(req);

            var uri_w: ?win32.LPWSTR = null;
            if (req.lpVtbl.get_Uri(req, @ptrCast(&uri_w)) < 0 or uri_w == null) return false;
            defer win32.CoTaskMemFree(uri_w);

            const uri_len = std.mem.indexOfScalar(u16, std.mem.span(uri_w.?), 0) orelse std.mem.span(uri_w.?).len;
            const gpa = heap.gpa;

            const uri = std.unicode.utf16LeToUtf8Alloc(gpa, uri_w.?[0..uri_len]) catch return false;
            defer gpa.free(uri);

            if (comptime config.app.isolation != null) {
                const iso_prefix = isolation.origin ++ "/";
                if (std.ascii.startsWithIgnoreCase(uri, iso_prefix)) {
                    const rest = uri[iso_prefix.len..];
                    const iso_path = if (std.mem.indexOfAny(u8, rest, "?#")) |idx| rest[0..idx] else rest;
                    return serveIsolation(env, args, iso_path, if (sender) |v| @intFromPtr(v) else 0);
                }
            }

            // Strip origin "https://app.localhost/" to get relative asset path
            const prefix = "https://app.localhost/";
            const path = if (std.mem.startsWith(u8, uri, prefix)) uri[prefix.len..] else uri;
            // Strip query string and fragment if any
            const clean_path = if (std.mem.indexOfAny(u8, path, "?#")) |idx| path[0..idx] else path;

            // Route /media/... requests to media_scheme
            if (comptime @import("../../oriel.zig").options.media_server) {
                if (std.mem.startsWith(u8, clean_path, "media/")) {
                    const media_scheme = @import("../../modules/media_scheme.zig");
                    if (media_scheme.handle(env, args, req, clean_path["media/".len..])) {
                        return true;
                    }
                }
            }

            const asset = internal.findAsset(config.app.assets, clean_path, config.spa_fallback);

            if (asset) |a| {
                const stream = win32.SHCreateMemStream(a.data.ptr, @intCast(a.data.len)) orelse return false;
                defer stream.release();

                // Format HTTP response headers (matching Linux: Content-Type, nosniff, CSP)
                // The app's extra headers (security.headers), as text lines.
                const extra = comptime security.comptimeHeaderLines(config.security.headers);
                // The page's own inline scripts (and styles) are allowed by hash.
                const page_csp: ?[:0]u8 = if (csp_z) |c| csp_mod.withHashes(gpa, c, a.script_hashes, a.style_hashes) catch null else null;
                defer if (page_csp) |p| gpa.free(p);
                const hdr_str = if (page_csp orelse csp_z) |csp|
                    std.fmt.allocPrint(gpa, "Content-Type: {s}\r\nX-Content-Type-Options: nosniff\r\nContent-Security-Policy: {s}\r\n{s}", .{ a.mime, csp, extra }) catch return false
                else
                    std.fmt.allocPrint(gpa, "Content-Type: {s}\r\nX-Content-Type-Options: nosniff\r\n{s}", .{ a.mime, extra }) catch return false;
                defer gpa.free(hdr_str);

                const hdr_w = std.unicode.utf8ToUtf16LeAllocZ(gpa, hdr_str) catch return false;
                defer gpa.free(hdr_w);

                const ok_w = std.unicode.utf8ToUtf16LeStringLiteral("OK");

                return putResponse(env, args, stream, 200, ok_w, hdr_w.ptr);
            } else {
                const not_found_w = std.unicode.utf8ToUtf16LeStringLiteral("Not Found");
                const err_hdr_w = std.unicode.utf8ToUtf16LeStringLiteral("Content-Type: text/plain\r\n");

                return putResponse(env, args, null, 404, not_found_w, err_hdr_w);
            }
        }

        /// Create a response and set it on the request; false if either fails.
        fn putResponse(
            env: *webview2.ICoreWebView2Environment,
            args: *webview2.ICoreWebView2WebResourceRequestedEventArgs,
            stream: ?*win32.IStream,
            status: c_int,
            reason: win32.LPCWSTR,
            headers: win32.LPCWSTR,
        ) bool {
            var resp_opt: ?*webview2.ICoreWebView2WebResourceResponse = null;
            if (env.createWebResourceResponse(stream, status, reason, headers, &resp_opt) < 0) return false;
            const resp = resp_opt orelse return false;
            defer resp.release();
            return args.lpVtbl.put_Response(args, resp) >= 0;
        }

        /// A request the handler couldn't answer (out of memory, a failed
        /// COM call): a 500 rather than nothing.
        fn respondError(
            env: *webview2.ICoreWebView2Environment,
            args: *webview2.ICoreWebView2WebResourceRequestedEventArgs,
        ) void {
            const reason_w = std.unicode.utf8ToUtf16LeStringLiteral("Internal Server Error");
            const hdr_w = std.unicode.utf8ToUtf16LeStringLiteral("Content-Type: text/plain\r\nX-Content-Type-Options: nosniff\r\n");
            _ = putResponse(env, args, null, 500, reason_w, hdr_w);
        }

        /// The isolation page, with a fresh key for this webview; nothing
        /// else on that host (404).
        fn serveIsolation(
            env: *webview2.ICoreWebView2Environment,
            args: *webview2.ICoreWebView2WebResourceRequestedEventArgs,
            path: []const u8,
            view: usize,
        ) bool {
            const gpa = heap.gpa;
            const page: ?[]u8 = if (path.len == 0 or std.mem.eql(u8, path, "index.html"))
                isolation.servePage(gpa, config.app.isolation, local, view) catch null
            else
                null;
            defer if (page) |p| {
                std.crypto.secureZero(u8, p);
                gpa.free(p);
            };
            const hdr: ?[]u8 = if (page != null) blk: {
                const csp = isolation.pageCsp(gpa, config.app.isolation, local) catch break :blk null;
                defer gpa.free(csp);
                break :blk std.fmt.allocPrint(gpa, "Content-Type: text/html\r\nContent-Security-Policy: {s}\r\n{s}", .{ csp, comptime isolation.pageHeaderLines(config.security) }) catch null;
            } else null;
            defer if (hdr) |h| gpa.free(h);
            if (page == null or hdr == null) {
                const not_found_w = std.unicode.utf8ToUtf16LeStringLiteral("Not Found");
                const err_hdr_w = std.unicode.utf8ToUtf16LeStringLiteral("Content-Type: text/plain\r\n");
                return putResponse(env, args, null, 404, not_found_w, err_hdr_w);
            }
            // SHCreateMemStream copies the page.
            const stream = win32.SHCreateMemStream(page.?.ptr, @intCast(page.?.len)) orelse return false;
            defer stream.release();
            const hdr_w = std.unicode.utf8ToUtf16LeAllocZ(gpa, hdr.?) catch return false;
            defer gpa.free(hdr_w);
            const ok_w = std.unicode.utf8ToUtf16LeStringLiteral("OK");
            return putResponse(env, args, stream, 200, ok_w, hdr_w.ptr);
        }
    };
}

test {
    std.testing.refAllDecls(@This());
}
