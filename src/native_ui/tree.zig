//! The native renderer's node tree (docs/native-renderer.md): the operations
//! from the JS side (src/native_ui/js/src/render.js), one Yoga node per
//! native node, the CSS properties mapped onto Yoga, and the frames, scroll
//! offsets and clips the backends draw and hit-test with.

const std = @import("std");
const SlabPool = @import("slab_pool.zig").SlabPool;
pub const yg = @cImport({
    @cUndef("_FORTIFY_SOURCE");
    @cInclude("yoga/Yoga.h");
});

const log = @import("../core/log.zig").presenterScoped(.native_ui);
const prof = @import("prof.zig");

/// button and check: native push buttons and checkboxes/radios, sent only to a
/// backend that lists them in its platform JSON's `controls`
/// (docs/design/native-controls-a11y-design.md).
/// How deep the walks over a view's nodes go (focus, scrolling, names,
/// tooltips: focus.zig, ui.zig, the backends): deeper nodes are left out,
/// with a warning (`warnTooDeep`).
pub const max_walk_depth = 256;

var warned_too_deep = false;
/// A walk reached `max_walk_depth`: said once per process.
pub fn warnTooDeep(what: []const u8) void {
    if (warned_too_deep) return;
    warned_too_deep = true;
    log.warn("{s}: the view is nested deeper than {d} nodes; deeper ones are left out", .{ what, max_walk_depth });
}

pub const Kind = enum { view, text, input, textarea, select, icon, image, canvas, button, check, video };
pub const BorderStyle = enum { dashed, dotted };
/// CSS outline (render.js outlinePart): `w` wide, `o` out from the border
/// box, solid unless `s`; drawn around the box (its corners rounded by
/// radius + o + w), over it and its children, taking no room.
/// A focus ring may add a halo (h: a 1px ring outside it, Chromium's) and
/// a least radius for its outer corners (r).
pub const Outline = struct { w: f32, o: f32 = 0, c: Color = .{ 0, 0, 0, 1 }, s: ?BorderStyle = null, h: ?Color = null, r: f32 = 0 };

pub const Color = [4]f32; // r, g, b 0-255; a 0-1

/// An element's accessibility entry (a11y.js, the "a" op; docs/native-
/// controls-a11y-design.md 2.2): its role, name, description, state bits,
/// heading level, value text and range, live region, aria-hidden. Kept in
/// `Tree.ax` by the element's id (a node's, or a link run's `k`), apart
/// from the node: nothing about layout.
pub const AxRole = enum { button, link, checkbox, radio, @"switch", textbox, searchbox, combobox, listbox, option, slider, progressbar, heading, img, list, listitem, separator, dialog, alertdialog, alert, status, navigation, main, banner, contentinfo, region, form, table, row, cell, columnheader, tab, tablist, tabpanel, menu, menuitem, menubar, toolbar, tooltip, tree, treeitem, group, generic, text };
pub const Ax = struct {
    r: AxRole = .generic,
    n: ?[]const u8 = null,
    d: ?[]const u8 = null,
    s: u32 = 0,
    l: u8 = 0,
    v: ?[]const u8 = null,
    rv: ?[3]f64 = null,
    live: u8 = 0,
    h: bool = false,
    /// Its strings' memory.
    arena: std.heap.ArenaAllocator,

    pub const disabled: u32 = 1;
    pub const checked: u32 = 2;
    pub const mixed: u32 = 4;
    pub const expanded: u32 = 8;
    pub const collapsed: u32 = 16;
    pub const selected: u32 = 32;
    pub const pressed: u32 = 64;
    pub const required: u32 = 128;
    pub const invalid: u32 = 256;
    pub const readonly: u32 = 512;
    pub const focusable: u32 = 1024;
    pub const multiline: u32 = 2048;
};

pub const Run = struct {
    t: []const u8,
    c: Color = .{ 0, 0, 0, 1 },
    sz: f32 = 16,
    w: f32 = 400,
    i: bool = false,
    mono: bool = false,
    u: bool = false,
    bg: ?Color = null,
    /// The CSS font-family list (render.js familyOf); null: sans-serif.
    ff: ?[]const u8 = null,
    /// Its own CSS line-height in px (render.js; a unitless one times its
    /// size), for the line box of the line it's on; null: the text's.
    lh: ?f32 = null,
    /// A focus ring around this run's line fragments (an inline link with
    /// :focus-visible: it has no box of its own).
    ol: ?Outline = null,
    /// The inline box this run is in (a padded <code> amid the text): its
    /// decoration over each line fragment (docs "Inline boxes").
    ib: ?InlineBox = null,
    /// The clickable element this run is part of (a link amid the text,
    /// render.js inlineRuns): its node id. A backend shows the hand over the
    /// run and sends its clicks ("click", "pointer"…) to that id.
    k: ?u32 = null,
};

/// An inline box's decoration, the same on each of its runs (render.js
/// inlineBox). `k` tells one box from a like one beside it. [top, right,
/// bottom, left] px.
pub const InlineBox = struct {
    k: u32 = 0,
    p: [4]f32 = .{ 0, 0, 0, 0 },
    m: [4]f32 = .{ 0, 0, 0, 0 },
    bw: ?[4]f32 = null,
    bc: Color = .{ 0, 0, 0, 1 },
    br: ?[4]f32 = null,
    bg: ?Color = null,

    /// The room it takes in the line before its first character and after
    /// its last: margin, border and padding on that side.
    pub fn start(b: InlineBox) f32 {
        return b.m[3] + (if (b.bw) |w| w[3] else 0) + b.p[3];
    }
    pub fn end(b: InlineBox) f32 {
        return b.m[1] + (if (b.bw) |w| w[1] else 0) + b.p[1];
    }
};

// A text-only update owns its new string separately from the unchanged
// box/font props arena. Replaced in place, never accumulated per frame.
const TextOverride = struct { run: Run, text: []u8 };
const LeafStyle = struct { arena: std.heap.ArenaAllocator, props: Props, yn: yg.YGNodeRef };

/// A linear gradient (`angle`), or a radial one: `radial` is cx, cy, rx,
/// ry, each px (a number) or a percentage of the box ("50%"). With `ext`
/// (a CSS size keyword) the radii come from the box instead, a circle's
/// with `circle` (radialIn).
pub const Gradient = struct {
    angle: f32 = 180,
    radial: ?[4]Dim = null,
    /// A RadialExtent's name (a string: one this build doesn't know is
    /// the default, farthest-corner, not a failed props parse).
    ext: ?[]const u8 = null,
    circle: bool = false,
    stops: []const [5]f32 = &.{},
    /// repeating-linear-gradient / repeating-radial-gradient.
    rep: bool = false,
    /// Each stop's position unit when they aren't all fractions (render.js
    /// stopsOf): '%' a fraction of the line, 'p' px, 'a' none given.
    su: ?[]const u8 = null,
    /// A "c" stop's px part (calc(100% - 20px): its fraction in the stop's
    /// position, -20 here), one per stop.
    sp: ?[]const f32 = null,

    pub const Stop = [5]f32;
    /// Stops past this many are dropped (resolve's scratch is sized by it).
    pub const max_stops = 256;

    /// Stops ready to draw over a gradient line (a linear gradient's, or a
    /// radial one's ray: its x radius) `line` px long, at most buf.len.
    /// Not repeating: positions 0..1 along the line. Repeating: one
    /// period's, 0..1 within it, phased so a period starts at the line's
    /// start (0); `period` is its length as a fraction of the line, for a
    /// brush that wraps (Direct2D's and Cairo's extend modes) or expand().
    pub const Resolved = struct { stops: []const Stop, period: ?f32 = null };

    pub fn resolve(g: Gradient, line: f32, buf: []Stop) Resolved {
        const n = @min(g.stops.len, buf.len, max_stops);
        if (n == 0) return .{ .stops = buf[0..0] };
        @memcpy(buf[0..n], g.stops[0..n]);
        const s = buf[0..n];
        if (g.su) |units| {
            var auto: [max_stops]bool = undefined;
            const m = n;
            for (s[0..m], 0..) |*st, i| {
                const u: u8 = if (i < units.len) units[i] else '%';
                auto[i] = u == 'a';
                if (u == 'p') st[4] = if (line > 0) st[4] / line else 0;
                if (u == 'c') if (g.sp) |sp| if (i < sp.len and line > 0) {
                    st[4] += sp[i] / line;
                };
            }
            if (auto[0]) {
                s[0][4] = 0;
                auto[0] = false;
            }
            if (m > 1 and auto[m - 1]) {
                s[m - 1][4] = 1;
                auto[m - 1] = false;
            }
            // Missing positions: evenly between the given ones.
            var i: usize = 1;
            while (i < m) : (i += 1) {
                if (!auto[i]) continue;
                var j = i;
                while (j < m and auto[j]) j += 1;
                const a = s[i - 1][4];
                const b = if (j < m) s[j][4] else a;
                const steps: f32 = @floatFromInt(j - i + 1);
                for (i..j) |k| s[k][4] = a + (b - a) * @as(f32, @floatFromInt(k - i + 1)) / steps;
                i = j;
            }
        }
        // Never back: a position less than one before it is that one.
        for (1..n) |i| s[i][4] = @max(s[i][4], s[i - 1][4]);
        if (!g.rep) return .{ .stops = s };
        const first = s[0][4];
        const per = s[n - 1][4] - first;
        if (!(per > 1e-6)) {
            // No period: the last color everywhere (as browsers draw it).
            for (s) |*st| st.* = s[n - 1];
            return .{ .stops = s };
        }
        for (s) |*st| st[4] = (st[4] - first) / per;
        // Phased so a period starts at 0: shift by first's place in one.
        const shift = 1 - (first / per - @floor(first / per));
        if (shift > 1e-6 and shift < 1 - 1e-6 and n + 2 <= buf.len) {
            // The line's 0 is `shift` into a period: the color there starts it.
            const at = shift;
            var wrap: Stop = s[n - 1];
            for (1..n) |i| if (s[i][4] >= at) {
                const a = s[i - 1];
                const b = s[i];
                const t = if (b[4] > a[4]) (at - a[4]) / (b[4] - a[4]) else 0;
                for (0..4) |c| wrap[c] = a[c] + (b[c] - a[c]) * t;
                break;
            };
            var tmp: [max_stops + 2]Stop = undefined;
            var k: usize = 0;
            tmp[k] = wrap;
            tmp[k][4] = 0;
            k += 1;
            for (s) |st| if (st[4] >= at) {
                tmp[k] = st;
                tmp[k][4] = st[4] - at;
                k += 1;
            };
            for (s) |st| if (st[4] < at) {
                tmp[k] = st;
                tmp[k][4] = st[4] + (1 - at);
                k += 1;
            };
            tmp[k] = wrap;
            tmp[k][4] = 1;
            k += 1;
            const out = buf[0..@min(k, buf.len)];
            @memcpy(out, tmp[0..out.len]);
            return .{ .stops = out, .period = per };
        }
        return .{ .stops = s, .period = per };
    }

    /// A repeating gradient's period laid end to end over 0..`extent`
    /// periods' worth of line, as explicit stops (0..1 over the extent):
    /// for a backend whose gradients can't wrap (CoreGraphics). At most
    /// out.len stops; past that the last color holds.
    pub fn expand(r: Resolved, extent: f32, out: []Stop) []const Stop {
        const per = r.period orelse {
            const m = @min(r.stops.len, out.len);
            @memcpy(out[0..m], r.stops[0..m]);
            return out[0..m];
        };
        const total = extent / per; // periods
        var k: usize = 0;
        var copy: f32 = 0;
        while (copy < total and k + r.stops.len <= out.len) : (copy += 1) {
            for (r.stops) |st| {
                out[k] = st;
                out[k][4] = @min(1, (copy + st[4]) / total);
                k += 1;
            }
        }
        return out[0..k];
    }

    pub const RadialExtent = enum { @"closest-side", @"farthest-side", @"closest-corner", @"farthest-corner" };

    /// A radial gradient's center and radii in a `w` x `h` box: cx, cy
    /// (from the box's origin), rx, ry (each at least 0.01).
    pub fn radialIn(g: Gradient, w: f32, h: f32) ?[4]f32 {
        const r = g.radial orelse return null;
        const cx = r[0].len(w);
        const cy = r[1].len(h);
        var rx = r[2].len(w);
        var ry = r[3].len(h);
        if (g.ext) |name| {
            const ext = std.meta.stringToEnum(RadialExtent, name) orelse .@"farthest-corner";
            // The distances to the nearer and farther side, each axis.
            const near_x = @min(@abs(cx), @abs(w - cx));
            const near_y = @min(@abs(cy), @abs(h - cy));
            const far_x = @max(@abs(cx), @abs(w - cx));
            const far_y = @max(@abs(cy), @abs(h - cy));
            if (g.circle) {
                rx = switch (ext) {
                    .@"closest-side" => @min(near_x, near_y),
                    .@"farthest-side" => @max(far_x, far_y),
                    .@"closest-corner" => std.math.hypot(near_x, near_y),
                    .@"farthest-corner" => std.math.hypot(far_x, far_y),
                };
                ry = rx;
            } else {
                // An ellipse through a corner keeps the sides' aspect
                // ratio: those radii times sqrt(2).
                const k: f32 = switch (ext) {
                    .@"closest-side", .@"farthest-side" => 1,
                    else => std.math.sqrt2,
                };
                const near = ext == .@"closest-side" or ext == .@"closest-corner";
                rx = k * (if (near) near_x else far_x);
                ry = k * (if (near) near_y else far_y);
            }
        } else if (g.circle) ry = rx;
        return .{ cx, cy, @max(0.01, rx), @max(0.01, ry) };
    }
};
pub const Background = struct { color: ?Color = null, gradient: ?Gradient = null };
pub const Shadow = struct { x: f32 = 0, y: f32 = 0, blur: f32 = 0, spread: f32 = 0, color: Color = .{ 0, 0, 0, 0.3 } };
pub const Shape = struct {
    d: []const u8,
    fill: ?Color = null,
    stroke: ?Color = null,
    sw: f32 = 1,
    cap: []const u8 = "butt",
    join: []const u8 = "miter",
    evenodd: bool = false,
};
pub const Icon = struct { vb: [4]f32 = .{ 0, 0, 24, 24 }, shapes: []const Shape = &.{} };

/// One <canvas> 2d-context drawing op (src/native_ui/js/src/canvas.js):
/// the recorded program, replayed into the backend's draw pass each paint.
/// A paint is a color or a gradient id (`grads` in the canvas painter).
pub const CanvasPaint = union(enum) {
    color: Color,
    grad: u16,
};

pub const CanvasFont = struct { italic: bool = false, weight: f32 = 400, size: f32 = 10, family: []const u8 = "" };

pub const CanvasCmd = union(enum) {
    save,
    restore,
    begin_path,
    close_path,
    fill: bool, // evenodd
    stroke,
    clip: bool, // evenodd
    translate: [2]f32,
    scale: [2]f32,
    rotate: f32,
    move_to: [2]f32,
    line_to: [2]f32,
    rect: [4]f32,
    arc: struct { x: f32, y: f32, r: f32, a0: f32, a1: f32, ccw: bool },
    bezier_to: [6]f32,
    fill_rect: [4]f32,
    stroke_rect: [4]f32,
    clear_rect: [4]f32,
    fill_text: struct { t: []const u8, x: f32, y: f32 },
    stroke_text: struct { t: []const u8, x: f32, y: f32 },
    fill_style: CanvasPaint,
    stroke_style: CanvasPaint,
    line_width: f32,
    line_cap: u2, // butt, round, square
    line_join: u2, // miter, round, bevel
    global_alpha: f32,
    font: CanvasFont,
    text_align: u2, // left, center, right
    text_baseline: u3, // alphabetic, top, hanging, middle, bottom
    linear_gradient: struct { id: u16, x0: f32, y0: f32, x1: f32, y1: f32 },
    radial_gradient: struct { id: u16, x0: f32, y0: f32, r0: f32, x1: f32, y1: f32, r1: f32 },
    color_stop: struct { id: u16, off: f32, c: Color },
};

/// A canvas node's drawing program, parsed from its props' `cv` (kept on
/// the node, not in Props: it isn't one property, it's the whole program).
pub fn parseCanvasCmds(a: std.mem.Allocator, v: std.json.Value) ![]CanvasCmd {
    if (v != .array) return error.BadCmds;
    const items = v.array.items;
    var out: std.ArrayList(CanvasCmd) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, items.len);
    for (items) |item| {
        if (item != .array or item.array.items.len == 0 or item.array.items[0] != .string) continue;
        const op = item.array.items;
        const tag = op[0].string;
        const x: f32 = numAt(op, 1);
        const y: f32 = numAt(op, 2);
        var c: ?CanvasCmd = null;
        if (std.mem.eql(u8, tag, "sv")) {
            c = .save;
        } else if (std.mem.eql(u8, tag, "rs")) {
            c = .restore;
        } else if (std.mem.eql(u8, tag, "bp")) {
            c = .begin_path;
        } else if (std.mem.eql(u8, tag, "cp")) {
            c = .close_path;
        } else if (std.mem.eql(u8, tag, "st")) {
            c = .stroke;
        } else if (std.mem.eql(u8, tag, "fl")) {
            c = .{ .fill = numAt(op, 1) != 0 };
        } else if (std.mem.eql(u8, tag, "cl")) {
            c = .{ .clip = numAt(op, 1) != 0 };
        } else if (std.mem.eql(u8, tag, "tl")) {
            c = .{ .translate = .{ x, y } };
        } else if (std.mem.eql(u8, tag, "ts")) {
            c = .{ .scale = .{ x, y } };
        } else if (std.mem.eql(u8, tag, "tr")) {
            c = .{ .rotate = x };
        } else if (std.mem.eql(u8, tag, "mv")) {
            c = .{ .move_to = .{ x, y } };
        } else if (std.mem.eql(u8, tag, "ln")) {
            c = .{ .line_to = .{ x, y } };
        } else if (std.mem.eql(u8, tag, "rc")) {
            c = .{ .rect = .{ x, y, numAt(op, 3), numAt(op, 4) } };
        } else if (std.mem.eql(u8, tag, "ar")) {
            c = .{ .arc = .{ .x = x, .y = y, .r = numAt(op, 3), .a0 = numAt(op, 4), .a1 = numAt(op, 5), .ccw = numAt(op, 6) != 0 } };
        } else if (std.mem.eql(u8, tag, "bz")) {
            c = .{ .bezier_to = .{ x, y, numAt(op, 3), numAt(op, 4), numAt(op, 5), numAt(op, 6) } };
        } else if (std.mem.eql(u8, tag, "fr")) {
            c = .{ .fill_rect = .{ x, y, numAt(op, 3), numAt(op, 4) } };
        } else if (std.mem.eql(u8, tag, "sr")) {
            c = .{ .stroke_rect = .{ x, y, numAt(op, 3), numAt(op, 4) } };
        } else if (std.mem.eql(u8, tag, "cr")) {
            c = .{ .clear_rect = .{ x, y, numAt(op, 3), numAt(op, 4) } };
        } else if (std.mem.eql(u8, tag, "tx") or std.mem.eql(u8, tag, "sx")) {
            if (op.len < 2 or op[1] != .string or op[1].string.len == 0) continue;
            const t = try a.dupe(u8, op[1].string);
            c = if (std.mem.eql(u8, tag, "tx"))
                .{ .fill_text = .{ .t = t, .x = numAt(op, 2), .y = numAt(op, 3) } }
            else
                .{ .stroke_text = .{ .t = t, .x = numAt(op, 2), .y = numAt(op, 3) } };
        } else if (std.mem.eql(u8, tag, "sf") or std.mem.eql(u8, tag, "ss")) {
            if (op.len < 2) continue;
            const paint = paintAt(op[1]) orelse continue;
            c = if (std.mem.eql(u8, tag, "sf")) CanvasCmd{ .fill_style = paint } else CanvasCmd{ .stroke_style = paint };
        } else if (std.mem.eql(u8, tag, "lw")) {
            c = .{ .line_width = x };
        } else if (std.mem.eql(u8, tag, "ga")) {
            c = .{ .global_alpha = x };
        } else if (std.mem.eql(u8, tag, "lc")) {
            c = .{ .line_cap = @intCast(wordAt(op, &.{ "butt", "round", "square" }, 2) orelse continue) };
        } else if (std.mem.eql(u8, tag, "lj")) {
            c = .{ .line_join = @intCast(wordAt(op, &.{ "miter", "round", "bevel" }, 2) orelse continue) };
        } else if (std.mem.eql(u8, tag, "ta")) {
            const i = wordAt(op, &.{ "left", "center", "right", "start", "end" }, 2) orelse continue;
            c = .{ .text_align = @intCast(if (i == 3) 0 else if (i == 4) 2 else i) };
        } else if (std.mem.eql(u8, tag, "tb")) {
            const i = wordAt(op, &.{ "alphabetic", "top", "hanging", "middle", "bottom", "ideographic" }, 4) orelse continue;
            c = .{ .text_baseline = @intCast(@min(4, i)) };
        } else if (std.mem.eql(u8, tag, "fo") and op.len > 4 and op[4] == .string) {
            c = .{ .font = .{ .italic = numAt(op, 1) != 0, .weight = numAt(op, 2), .size = numAt(op, 3), .family = try a.dupe(u8, op[4].string) } };
        } else if (std.mem.eql(u8, tag, "gl") and op.len > 5) {
            // ["gl",id,x0,y0,x1,y1]: the points after the id.
            c = .{ .linear_gradient = .{ .id = gradId(op[1]), .x0 = numAt(op, 2), .y0 = numAt(op, 3), .x1 = numAt(op, 4), .y1 = numAt(op, 5) } };
        } else if (std.mem.eql(u8, tag, "gr") and op.len > 7) {
            // ["gr",id,x0,y0,r0,x1,y1,r1]
            c = .{ .radial_gradient = .{ .id = gradId(op[1]), .x0 = numAt(op, 2), .y0 = numAt(op, 3), .r0 = numAt(op, 4), .x1 = numAt(op, 5), .y1 = numAt(op, 6), .r1 = numAt(op, 7) } };
        } else if (std.mem.eql(u8, tag, "gs") and op.len > 6) {
            c = .{ .color_stop = .{ .id = gradId(op[1]), .off = numAt(op, 2), .c = .{ numAt(op, 3), numAt(op, 4), numAt(op, 5), numAt(op, 6) } } };
        }
        // A call with an argument that isn't finite (or overflows f32) is
        // ignored, as a browser's canvas does.
        const finite = for (op[1..]) |arg| switch (arg) {
            .float => |fv| if (!std.math.isFinite(@as(f32, @floatCast(fv)))) break false,
            .integer => |iv| if (!std.math.isFinite(@as(f32, @floatFromInt(iv)))) break false,
            else => {},
        } else true;
        if (!finite) continue;
        if (c) |cc| out.appendAssumeCapacity(cc);
    }
    return out.items;
}

/// Arguments per op code of a program as numbers (decodeCanvas; canvas.js's
/// CANVAS_ARGS, index = code).
const canvas_args = [_]u8{ 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 1, 2, 2, 4, 6, 6, 4, 4, 4, 3, 3, 5, 5, 1, 1, 1, 1, 1, 1, 4, 5, 7, 6 };

/// A canvas program as numbers (host.canvas: canvas.js encodeProgram):
/// each op its code and its fixed arguments, strings by index into
/// `strs`, paints as kind (0 color, 1 gradient) and four numbers. The same
/// commands as parseCanvasCmds makes from the JSON form; an op with an
/// argument that isn't finite is ignored, a malformed tail ends it.
pub fn decodeCanvas(a: std.mem.Allocator, nums: []const f64, strs: []const []const u8) ![]CanvasCmd {
    var out: std.ArrayList(CanvasCmd) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < nums.len) {
        const code_f = nums[i];
        if (!(code_f >= 1 and code_f < canvas_args.len)) break;
        const code: usize = @intFromFloat(code_f);
        const argc = canvas_args[code];
        if (i + 1 + argc > nums.len) break;
        const v = nums[i + 1 ..][0..argc];
        i += 1 + argc;
        const finite = for (v) |x| {
            if (!std.math.isFinite(@as(f32, @floatCast(x)))) break false;
        } else true;
        if (!finite) continue;
        const f = struct {
            fn at(args: []const f64, k: usize) f32 {
                return @floatCast(args[k]);
            }
        }.at;
        const str = struct {
            fn at(alloc: std.mem.Allocator, list: []const []const u8, x: f64) !?[]const u8 {
                if (!(x >= 0 and x < @as(f64, @floatFromInt(list.len)))) return null;
                return try alloc.dupe(u8, list[@intFromFloat(x)]);
            }
        }.at;
        const paint = struct {
            fn at(args: []const f64) ?CanvasPaint {
                if (args[0] == 1) return .{ .grad = @intCast(@max(0, @min(sat(i64, args[1]), std.math.maxInt(u16)))) };
                if (args[0] == 0) return .{ .color = .{ @floatCast(args[1]), @floatCast(args[2]), @floatCast(args[3]), @floatCast(args[4]) } };
                return null;
            }
        }.at;
        const word = struct {
            fn at(x: f64, max: u8) ?u8 {
                return if (x >= 0 and x <= @as(f64, @floatFromInt(max))) @intFromFloat(x) else null;
            }
        }.at;
        const c: ?CanvasCmd = switch (code) {
            1 => .save,
            2 => .restore,
            3 => .begin_path,
            4 => .close_path,
            5 => .stroke,
            6 => .{ .fill = v[0] != 0 },
            7 => .{ .clip = v[0] != 0 },
            8 => .{ .translate = .{ f(v, 0), f(v, 1) } },
            9 => .{ .scale = .{ f(v, 0), f(v, 1) } },
            10 => .{ .rotate = f(v, 0) },
            11 => .{ .move_to = .{ f(v, 0), f(v, 1) } },
            12 => .{ .line_to = .{ f(v, 0), f(v, 1) } },
            13 => .{ .rect = .{ f(v, 0), f(v, 1), f(v, 2), f(v, 3) } },
            14 => .{ .arc = .{ .x = f(v, 0), .y = f(v, 1), .r = f(v, 2), .a0 = f(v, 3), .a1 = f(v, 4), .ccw = v[5] != 0 } },
            15 => .{ .bezier_to = .{ f(v, 0), f(v, 1), f(v, 2), f(v, 3), f(v, 4), f(v, 5) } },
            16 => .{ .fill_rect = .{ f(v, 0), f(v, 1), f(v, 2), f(v, 3) } },
            17 => .{ .stroke_rect = .{ f(v, 0), f(v, 1), f(v, 2), f(v, 3) } },
            18 => .{ .clear_rect = .{ f(v, 0), f(v, 1), f(v, 2), f(v, 3) } },
            19, 20 => blk: {
                const t = (try str(a, strs, v[0])) orelse break :blk null;
                if (t.len == 0) break :blk null;
                break :blk if (code == 19) .{ .fill_text = .{ .t = t, .x = f(v, 1), .y = f(v, 2) } } else .{ .stroke_text = .{ .t = t, .x = f(v, 1), .y = f(v, 2) } };
            },
            21, 22 => blk: {
                const p = paint(v) orelse break :blk null;
                break :blk if (code == 21) CanvasCmd{ .fill_style = p } else CanvasCmd{ .stroke_style = p };
            },
            23 => .{ .line_width = f(v, 0) },
            24 => .{ .global_alpha = f(v, 0) },
            25 => if (word(v[0], 2)) |w| CanvasCmd{ .line_cap = @intCast(w) } else null,
            26 => if (word(v[0], 2)) |w| CanvasCmd{ .line_join = @intCast(w) } else null,
            27 => if (word(v[0], 2)) |w| CanvasCmd{ .text_align = @intCast(w) } else null,
            28 => if (word(v[0], 4)) |w| CanvasCmd{ .text_baseline = @intCast(w) } else null,
            29 => .{ .font = .{ .italic = v[0] != 0, .weight = f(v, 1), .size = f(v, 2), .family = (try str(a, strs, v[3])) orelse "" } },
            30 => .{ .linear_gradient = .{ .id = gradOf(v[0]), .x0 = f(v, 1), .y0 = f(v, 2), .x1 = f(v, 3), .y1 = f(v, 4) } },
            31 => .{ .radial_gradient = .{ .id = gradOf(v[0]), .x0 = f(v, 1), .y0 = f(v, 2), .r0 = f(v, 3), .x1 = f(v, 4), .y1 = f(v, 5), .r1 = f(v, 6) } },
            32 => .{ .color_stop = .{ .id = gradOf(v[0]), .off = f(v, 1), .c = .{ f(v, 2), f(v, 3), f(v, 4), f(v, 5) } } },
            else => null,
        };
        if (c) |cc| try out.append(a, cc);
    }
    return out.items;
}

fn gradOf(x: f64) u16 {
    return @intCast(@max(0, @min(sat(i64, x), std.math.maxInt(u16))));
}

/// lineCap, lineJoin, textAlign, textBaseline: the recorder sends the word
/// ("round"); a number (its index) is taken too, up to `max`. Null: neither.
fn wordAt(op: []const std.json.Value, words: []const []const u8, max: usize) ?usize {
    if (op.len < 2) return null;
    return switch (op[1]) {
        .string => |w| for (words, 0..) |word, i| {
            if (std.mem.eql(u8, w, word)) break i;
        } else null,
        .integer => |i| if (i >= 0 and i <= max) @intCast(i) else null,
        .float => |f| if (f >= 0 and f <= @as(f64, @floatFromInt(max))) @intFromFloat(f) else null,
        else => null,
    };
}

fn numAt(op: []const std.json.Value, i: usize) f32 {
    if (i >= op.len) return 0;
    return switch (op[i]) {
        .integer => |x| @floatFromInt(x),
        .float => |x| @floatCast(x),
        else => 0,
    };
}

/// `x` as an integer of type T, saturated to its range (NaN: 0). Values
/// from the page (a font size, a gradient id) can be anything;
/// @intFromFloat would panic on one out of range.
pub fn sat(comptime T: type, x: anytype) T {
    const f: f64 = switch (@typeInfo(@TypeOf(x))) {
        .float, .comptime_float => @floatCast(x),
        else => @floatFromInt(x),
    };
    if (std.math.isNan(f)) return 0;
    const lo: f64 = @floatFromInt(std.math.minInt(T));
    const hi: f64 = @floatFromInt(std.math.maxInt(T));
    if (f <= lo) return std.math.minInt(T);
    if (f >= hi) return std.math.maxInt(T);
    return @intFromFloat(f);
}

test "sat clamps page values" {
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), sat(i32, 3e12));
    try std.testing.expectEqual(@as(i32, std.math.minInt(i32)), sat(i32, -1e30));
    try std.testing.expectEqual(@as(i32, 0), sat(i32, std.math.nan(f64)));
    try std.testing.expectEqual(@as(i64, 7), sat(i64, 7.9));
}

/// A paint: [r,g,b,a] (or [r,g,b]) — or ["g", id] for a gradient.
fn paintAt(v: std.json.Value) ?CanvasPaint {
    if (v != .array) return null;
    const a = v.array.items;
    if (a.len == 2 and a[0] == .string and std.mem.eql(u8, a[0].string, "g")) {
        const id = switch (a[1]) {
            .integer => |x| x,
            .float => |x| sat(i64, x),
            else => return null,
        };
        if (id < 0 or id > std.math.maxInt(u16)) return null;
        return .{ .grad = @intCast(id) };
    }
    const rgb: Color = .{ numAt(a, 0), numAt(a, 1), numAt(a, 2), if (a.len > 3) numAt(a, 3) else 1 };
    return .{ .color = rgb };
}

fn gradId(v: std.json.Value) u16 {
    const x = switch (v) {
        .integer => |i| i,
        .float => |f| sat(i64, f),
        else => 0,
    };
    return @intCast(@max(0, @min(x, std.math.maxInt(u16))));
}

/// A length: a number (px), "50%", "auto", or none (null or any other
/// string). 8 bytes, parsed straight from the props JSON (a std.json.Value
/// was 48, and Props held fourteen of them by value).
pub const Dim = union(enum) {
    px: f32,
    pct: f32,
    /// calc(P% ± Npx): a percentage of the container plus px. Yoga can't
    /// take it: resolved against the container's laid-out size
    /// (Tree.resolveCalcs). Half floats keep a Dim 8 bytes (a percentage
    /// to 0.05, an offset to a quarter px below 512).
    calc: Calc,
    auto,
    none,

    pub const Calc = struct { pct: f16, px: f16 };

    /// px as is, a percentage of `total`, 0 otherwise.
    pub fn len(d: Dim, total: f32) f32 {
        return switch (d) {
            .px => |x| x,
            .pct => |x| x / 100 * total,
            .calc => |k| @as(f32, k.pct) / 100 * total + @as(f32, k.px),
            else => 0,
        };
    }

    pub fn fromValue(v: std.json.Value) Dim {
        return switch (v) {
            .integer => |i| .{ .px = @floatFromInt(i) },
            .float => |x| .{ .px = @floatCast(x) },
            .number_string => |s| .{ .px = std.fmt.parseFloat(f32, s) catch return .none },
            .string => |s| fromString(s),
            else => .none,
        };
    }

    pub fn fromString(s: []const u8) Dim {
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.endsWith(u8, s, "%")) return .{ .pct = std.fmt.parseFloat(f32, s[0 .. s.len - 1]) catch return .none };
        // "50%-8px", "33.3%+1.5px" (render.js pctString).
        if (std.mem.endsWith(u8, s, "px")) if (std.mem.indexOfScalar(u8, s, '%')) |at| {
            const pct = std.fmt.parseFloat(f32, s[0..at]) catch return .none;
            const px = std.fmt.parseFloat(f32, s[at + 1 .. s.len - 2]) catch return .none;
            if (!std.math.isFinite(pct) or !std.math.isFinite(px)) return .none;
            return .{ .calc = .{ .pct = @floatCast(pct), .px = @floatCast(std.math.clamp(px, -60000, 60000)) } };
        };
        return .none;
    }

    fn isCalc(d: ?Dim) bool {
        return if (d) |x| x == .calc else false;
    }

    /// Typed templates use the same wire representation as the native bridge.
    pub fn jsonStringify(d: Dim, writer: anytype) !void {
        var buf: [96]u8 = undefined;
        switch (d) {
            .px => |x| try writer.write(x),
            .pct => |x| try writer.write(std.fmt.bufPrint(&buf, "{d}%", .{x}) catch unreachable),
            .calc => |c| try writer.write(std.fmt.bufPrint(&buf, "{d}%{s}{d}px", .{ c.pct, if (c.px >= 0) "+" else "", c.px }) catch unreachable),
            .auto => try writer.write("auto"),
            .none => try writer.write("none"),
        }
    }

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Dim {
        return fromValue(try std.json.innerParse(std.json.Value, a, source, options));
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, source: std.json.Value, _: std.json.ParseOptions) !Dim {
        return fromValue(source);
    }
};

/// A corner's border radius (render.js `br`): one length, or [x, y] when
/// its two axes differ (border-radius: 50% on a 120x80 box, `a / b`). An x
/// percentage is of the box's width, a y one of its height (radiusXY).
pub const Corner = struct {
    x: Dim,
    y: Dim,

    pub fn fromValue(v: std.json.Value) Corner {
        if (v == .array and v.array.items.len == 2) return .{ .x = Dim.fromValue(v.array.items[0]), .y = Dim.fromValue(v.array.items[1]) };
        const d = Dim.fromValue(v);
        return .{ .x = d, .y = d };
    }

    pub fn jsonStringify(c: Corner, writer: anytype) !void {
        try writer.write(.{ c.x, c.y });
    }

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Corner {
        return fromValue(try std.json.innerParse(std.json.Value, a, source, options));
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, source: std.json.Value, _: std.json.ParseOptions) !Corner {
        return fromValue(source);
    }
};

/// Corner radii per axis (top-left, top-right, bottom-right, bottom-left):
/// a corner is an ellipse x by y; square when either is 0.
pub const Radii = struct {
    x: [4]f32 = .{ 0, 0, 0, 0 },
    y: [4]f32 = .{ 0, 0, 0, 0 },

    pub fn circle(r: [4]f32) Radii {
        return .{ .x = r, .y = r };
    }

    /// No rounded corner.
    pub fn square(r: Radii) bool {
        for (r.x, r.y) |a, b| if (a > 0 and b > 0) return false;
        return true;
    }

    /// The same ellipse at every corner.
    pub fn uniform(r: Radii) bool {
        return r.x[0] == r.x[1] and r.x[1] == r.x[2] and r.x[2] == r.x[3] and
            r.y[0] == r.y[1] and r.y[1] == r.y[2] and r.y[2] == r.y[3];
    }

    /// Each rounded corner grown by `d` on both axes (a square one stays
    /// square): an outline's or a shadow's corners.
    pub fn grown(r: Radii, d: f32) Radii {
        var out: Radii = .{};
        for (0..4) |i| if (r.x[i] > 0 and r.y[i] > 0) {
            out.x[i] = @max(0, r.x[i] + d);
            out.y[i] = @max(0, r.y[i] + d);
        };
        return out;
    }

    /// Scaled down together until adjacent corners fit a w x h box (CSS's
    /// overlap rule, each axis against its own sides).
    pub fn fitted(r: Radii, w: f32, h: f32) Radii {
        const f = @min(@min(fit(w, r.x[0] + r.x[1]), fit(w, r.x[3] + r.x[2])), @min(fit(h, r.y[0] + r.y[3]), fit(h, r.y[1] + r.y[2])));
        if (f >= 1) return r;
        var out = r;
        for (&out.x) |*v| v.* *= f;
        for (&out.y) |*v| v.* *= f;
        return out;
    }

    fn fit(len: f32, sum: f32) f32 {
        return if (sum > 0) @max(0, len) / sum else 1;
    }
};

pub const Props = struct {
    root: bool = false,
    // Layout
    fd: ?[]const u8 = null,
    fw: ?[]const u8 = null,
    jc: ?[]const u8 = null,
    ai: ?[]const u8 = null,
    as: ?[]const u8 = null,
    ac: ?[]const u8 = null,
    fg: ?f32 = null,
    fs: ?f32 = null,
    fb: ?Dim = null,
    w: ?Dim = null,
    h: ?Dim = null,
    minw: ?Dim = null,
    minh: ?Dim = null,
    maxw: ?Dim = null,
    maxh: ?Dim = null,
    m: ?[4]Dim = null,
    pad: ?[4]Dim = null,
    bw: ?[4]f32 = null,
    bc: ?[4]Color = null,
    /// border-style when not solid (every side's: the first side drawn
    /// dashed or dotted).
    bs: ?BorderStyle = null,
    rg: ?f32 = null,
    cg: ?f32 = null,
    pos: ?[]const u8 = null,
    ins: ?[4]?Dim = null,
    rel: ?[4]?f32 = null,
    scroll: bool = false,
    /// overflow-x: auto/scroll: scrolls sideways.
    scrollx: bool = false,
    /// A scroller's scrollbar (render.js): always (overflow-y: scroll,
    /// scrollbar-gutter: stable), its scrollbar-width ("thin", "none"),
    /// dark (its color-scheme), its scrollbar-color [thumb, track].
    sbs: bool = false,
    sbw: ?[]const u8 = null,
    dk: bool = false,
    sbc: ?[2]Color = null,
    /// A table (its border-spacing), a table row, a table cell (its colspan):
    /// sizeTables lays the cells out in columns.
    table: ?f32 = null,
    trow: bool = false,
    tcell: ?f32 = null,
    /// position: sticky, its insets (top, right, bottom, left; null: auto).
    sticky: ?[4]?f32 = null,
    clip: bool = false,
    ar: ?f32 = null,
    tx: ?f32 = null,
    /// Drawn scaled and rotated (degrees) around the frame's center.
    sc: ?f32 = null,
    rot: ?f32 = null,
    ty: ?f32 = null,
    // Drawing
    bg: ?Background = null,
    br: ?[4]Corner = null,
    op: ?f32 = null,
    sh: ?Shadow = null,
    ol: ?Outline = null,
    vis: ?bool = null,
    click: bool = false,
    /// CSS pointer-events, inherited for hit testing; an explicit auto restores a child.
    pe: ?[]const u8 = null,
    z: ?i32 = null,
    // Text
    col: ?Color = null,
    fz: ?f32 = null,
    fwt: ?f32 = null,
    it: bool = false,
    mono: bool = false,
    /// The CSS font-family list for the text (null: sans-serif).
    ff: ?[]const u8 = null,
    lh: ?f32 = null,
    ta: ?[]const u8 = null,
    nowrap: bool = false,
    /// In a width: max-content box: its lines are as long as its content,
    /// past the width it's offered (measureFn doesn't hold it to that).
    mc: bool = false,
    /// In a width: fit-content box: when its lines have to wrap, it takes
    /// the whole width it's offered.
    fc: bool = false,
    ls: ?f32 = null,
    runs: ?[]const Run = null,
    // Fields
    val: ?[]const u8 = null,
    ph: ?[]const u8 = null,
    /// The placeholder's color (::placeholder).
    phc: ?Color = null,
    dis: bool = false,
    pw: bool = false,
    /// box-sizing: content-box (CSS's default) for a box with a size and
    /// padding or a border: its sizes don't include them (Yoga's default
    /// is border-box). render.js sends it only then.
    cb: bool = false,
    /// A textarea's cols, a text input's size (20 when absent): its natural
    /// width, in characters.
    cols: ?f32 = null,
    /// A textarea's rows (2 when absent): its natural height, in lines.
    rows: ?f32 = null,
    options: ?[]const [2][]const u8 = null,
    /// <input type=range>: min, max, step (0: any).
    range: ?[3]f64 = null,
    // Icons
    icon: ?Icon = null,
    // Images (<img>): a data: URI or an app asset path, and CSS object-fit.
    src: ?[]const u8 = null,
    fit: ?[]const u8 = null,
    // <canvas>: the drawing's coordinate space (the bitmap's px size).
    cw: ?f32 = null,
    ch: ?f32 = null,
    /// A field that takes no edits but can be selected (readonly).
    ro: bool = false,
    /// A text field's keyboard and typing aids (render.js keyboardProps):
    /// its input type (itype: email, url, tel, number, search; null: text), its
    /// inputmode (none, text, decimal, numeric, tel, search, email, url:
    /// the keyboard, over the type), the Enter key's label (enter, done,
    /// go, next, previous, search, send), autocapitalize (none, sentences,
    /// words, characters), autocorrect and spellcheck.
    itype: ?[]const u8 = null,
    /// A <select> with appearance: none: no native arrow (the page draws one).
    na: bool = false,
    im: ?[]const u8 = null,
    ek: ?[]const u8 = null,
    cap: ?[]const u8 = null,
    cor: bool = true,
    spellcheck: bool = true,
    /// A form control's accessible name (aria-labelledby, aria-label, its
    /// <label>'s text, title: render.js accessibleName), for the native
    /// control's accessibility label.
    al: ?[]const u8 = null,
    // A default checkbox/radio (<input> without appearance: none).
    ctl: ?[]const u8 = null,
    /// Its baseline this far above its bottom border edge (WebKit's macOS
    /// checkbox and radio: 2px), where the default for a box isn't.
    blb: ?f32 = null,
    on: bool = false,
    /// A checkbox's indeterminate state (.indeterminate): drawn mixed.
    mix: bool = false,
    acc: ?Color = null,
    /// A tooltip shown when the pointer rests on the node (or a node in it).
    tip: ?[]const u8 = null,
    /// An explicit tabindex (.oriel `focusable="true"`: 0): Tab visits the
    /// node on every platform (interaction.zig).
    ti: ?i32 = null,
    /// display: none: no box, no room taken (.oriel `display="none"`; the
    /// native renderer leaves such elements out of the tree instead).
    none: bool = false,
};

/// Bounds for the typed UI API, independent of the JSON/DOM renderer.
pub const max_ui_string_bytes = 32 * 1024;
/// Binary pictures live outside the bounded property buffers.
pub const max_ui_image_bytes = 16 * 1024 * 1024;
pub const max_ui_slice_elements = 256;
pub const max_ui_props_bytes = 64 * 1024;
pub const default_ui_props_bytes = 4096;
const max_ui_values = 4096;
const max_ui_wire_bytes = 512 * 1024;

const UiBudget = struct {
    bytes: usize = 0,
    values: usize = 0,

    fn add(b: *UiBudget, bytes: usize) !void {
        if (b.values == max_ui_values or bytes > max_ui_props_bytes - b.bytes) return error.UiPropsTooLarge;
        b.values += 1;
        b.bytes += bytes;
    }
};

/// Acyclic type traversal; reject dynamic sizes before any allocation/walk.
fn validateUiValue(comptime T: type, value: T, budget: *UiBudget) error{UiPropsTooLarge}!void {
    try budget.add(0);
    switch (@typeInfo(T)) {
        .optional => |o| if (value) |v| try validateUiValue(o.child, v, budget),
        .pointer => |ptr| {
            if (ptr.size != .slice) @compileError("UI properties require slice pointers");
            const limit = if (ptr.child == u8) max_ui_string_bytes else max_ui_slice_elements;
            if (value.len > limit) return error.UiPropsTooLarge;
            const bytes = std.math.mul(usize, value.len, @sizeOf(ptr.child)) catch return error.UiPropsTooLarge;
            try budget.add(bytes + @alignOf(ptr.child) - 1);
            if (ptr.child != u8) for (value) |v| try validateUiValue(ptr.child, v, budget);
        },
        .array => |arr| for (value) |v| try validateUiValue(arr.child, v, budget),
        .@"struct" => |st| inline for (st.fields) |f| try validateUiValue(f.type, @field(value, f.name), budget),
        .@"union" => switch (value) {
            inline else => |v| try validateUiValue(@TypeOf(v), v, budget),
        },
        else => {},
    }
}

/// True when every slice in the proposed value already belongs to the
/// current value. Scalar patches can retain its storage without copying.
fn borrowsUiValue(comptime T: type, value: T, current: ?T) bool {
    switch (@typeInfo(T)) {
        .optional => |o| return if (value) |v| borrowsUiValue(o.child, v, if (current) |c| c else null) else true,
        .pointer => |ptr| {
            if (ptr.size != .slice) @compileError("UI properties require slice pointers");
            if (value.len == 0) return true;
            const c = current orelse return false;
            return value.ptr == c.ptr and value.len == c.len;
        },
        .array => |arr| {
            for (value, 0..) |v, i| if (!borrowsUiValue(arr.child, v, if (current) |c| c[i] else null)) return false;
            return true;
        },
        .@"struct" => |st| {
            inline for (st.fields) |f| if (!borrowsUiValue(f.type, @field(value, f.name), if (current) |c| @field(c, f.name) else null)) return false;
            return true;
        },
        .@"union" => return switch (value) {
            inline else => |v, tag| borrowsUiValue(@TypeOf(v), v, if (current) |c| if (std.meta.activeTag(c) == tag) @field(c, @tagName(tag)) else null else null),
        },
        else => return true,
    }
}

const UiPropsStorage = struct {
    bytes: []align(@alignOf(Props)) u8,
    capacity: usize,
    active: u1 = 0,

    fn scratch(s: *const UiPropsStorage) []u8 {
        std.debug.assert(s.capacity > 0 and s.capacity <= max_ui_props_bytes);
        std.debug.assert(s.bytes.len == s.capacity * 2);
        const offset = @as(usize, s.active ^ 1) * s.capacity;
        return s.bytes[offset..][0..s.capacity];
    }
};

/// These walks are expanded from the finite Props type at compile time.
/// Every slice is copied, including nested runs, options and gradients.
fn cloneUiValue(comptime T: type, a: std.mem.Allocator, value: T) std.mem.Allocator.Error!T {
    switch (@typeInfo(T)) {
        .optional => |o| return if (value) |v| try cloneUiValue(o.child, a, v) else null,
        .pointer => |p| {
            if (p.size != .slice) @compileError("UI props must contain only slice pointers");
            if (p.child == u8) return a.dupe(u8, value);
            const out = try a.alloc(p.child, value.len);
            for (value, out) |v, *dst| dst.* = try cloneUiValue(p.child, a, v);
            return out;
        },
        .array => |arr| {
            var out: T = undefined;
            for (value, 0..) |v, i| out[i] = try cloneUiValue(arr.child, a, v);
            return out;
        },
        .@"struct" => |st| {
            var out: T = undefined;
            inline for (st.fields) |f| @field(out, f.name) = try cloneUiValue(f.type, a, @field(value, f.name));
            return out;
        },
        .@"union" => return switch (value) {
            inline else => |v, tag| @unionInit(T, @tagName(tag), try cloneUiValue(@TypeOf(v), a, v)),
        },
        else => return value,
    }
}

/// Legacy mirroring backends receive the same JSON value shape, directly
/// from typed props, without formatting or parsing JSON text.
fn uiWireValue(comptime T: type, a: std.mem.Allocator, value: T) std.mem.Allocator.Error!std.json.Value {
    if (T == Dim) {
        return switch (value) {
            .px => |v| .{ .float = v },
            .pct => |v| .{ .string = try std.fmt.allocPrint(a, "{d}%", .{v}) },
            .calc => |v| .{ .string = try std.fmt.allocPrint(a, "{d}%{s}{d}px", .{ v.pct, if (v.px >= 0) "+" else "", v.px }) },
            .auto => .{ .string = "auto" },
            .none => .{ .string = "none" },
        };
    }
    if (T == Corner) return uiWireValue([2]Dim, a, .{ value.x, value.y });
    switch (@typeInfo(T)) {
        .optional => |o| return if (value) |v| try uiWireValue(o.child, a, v) else .null,
        .bool => return .{ .bool = value },
        .int => return .{ .integer = @intCast(value) },
        .float => return .{ .float = value },
        .@"enum" => return .{ .string = @tagName(value) },
        .pointer => |p| {
            if (p.size != .slice) @compileError("UI props must contain only slice pointers");
            if (p.child == u8) return .{ .string = value };
            var out = std.json.Array.init(a);
            try out.ensureTotalCapacity(value.len);
            for (value) |v| out.appendAssumeCapacity(try uiWireValue(p.child, a, v));
            return .{ .array = out };
        },
        .array => |arr| {
            var out = std.json.Array.init(a);
            try out.ensureTotalCapacity(arr.len);
            for (value) |v| out.appendAssumeCapacity(try uiWireValue(arr.child, a, v));
            return .{ .array = out };
        },
        .@"struct" => |st| {
            var out: std.json.ObjectMap = .empty;
            inline for (st.fields) |f| {
                const v = @field(value, f.name);
                if (comptime @typeInfo(f.type) == .optional) {
                    if (v != null) try out.put(a, f.name, try uiWireValue(f.type, a, v));
                } else try out.put(a, f.name, try uiWireValue(f.type, a, v));
            }
            return .{ .object = out };
        },
        else => @compileError("Unsupported UI wire type: " ++ @typeName(T)),
    }
}

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn contains(r: Rect, px: f32, py: f32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }
};

/// <input type=range> (`props.range`: min, max, step): what a slider shows
/// and sends, as Android's SeekBar does it (AppKit, UIKit and Win32 use it).
pub const Range = struct {
    min: f64,
    max: f64,
    /// The step; "any" (0) is a thousandth of the span.
    step: f64,

    pub fn of(n: *const Node) Range {
        const r = n.props.range orelse [3]f64{ 0, 100, 1 };
        const lo = if (std.math.isFinite(r[0])) r[0] else 0;
        const hi = if (std.math.isFinite(r[1]) and r[1] >= lo) r[1] else lo;
        const any = (hi - lo) / 1000;
        const step = if (std.math.isFinite(r[2]) and r[2] > 0) r[2] else any;
        return .{ .min = lo, .max = hi, .step = if (step > 0) step else 1 };
    }

    /// `x` on the nearest step, inside min…max.
    pub fn snap(r: Range, x: f64) f64 {
        if (!std.math.isFinite(x)) return r.min;
        const v = std.math.clamp(x, r.min, r.max);
        const steps = @round((v - r.min) / r.step);
        // More steps than an f64 counts exactly (or than it holds: the span
        // overflowed): every value there is as near a step as f64 can tell.
        if (!(steps <= max_exact)) return v;
        return std.math.clamp(r.min + steps * r.step, r.min, r.max);
    }

    /// The integers an f64 holds exactly: 0…2^53.
    const max_exact: f64 = 9007199254740992;

    /// A native slider's positions 0…last (Win32's trackbar holds 0…`cap`):
    /// one per step, or, when the steps don't fit in `cap`, `cap` positions
    /// spread evenly over min…max (a coarser step, still snapped to the
    /// real one) so that 0 is min and the last is max.
    pub fn track(r: Range, cap: u32) Track {
        const steps = (r.max - r.min) / r.step; // +inf if the span overflows
        if (!(steps >= 0)) return .{ .last = 0, .exact = true };
        const rounded = @round(steps);
        if (rounded <= @as(f64, @floatFromInt(cap))) return .{ .last = @intFromFloat(rounded), .exact = true };
        return .{ .last = cap, .exact = false };
    }

    pub const Track = struct {
        /// The last position (the trackbar's maximum).
        last: u32,
        /// One position per step (else coarser: `last` spans min…max).
        exact: bool,
    };

    /// The value at a slider position (see `track`), on a step.
    pub fn trackValue(r: Range, cap: u32, pos: i64) f64 {
        const t = r.track(cap);
        const p: f64 = @floatFromInt(std.math.clamp(pos, 0, @as(i64, t.last)));
        if (t.exact) return r.snap(r.min + p * r.step);
        if (p >= @as(f64, @floatFromInt(t.last))) return r.snap(r.max);
        // min…max at p/last, without forming max - min (it can overflow).
        const f = p / @as(f64, @floatFromInt(t.last));
        return r.snap(r.min * (1 - f) + r.max * f);
    }

    /// A value's slider position (see `track`): its step's, or the nearest
    /// coarse position.
    pub fn trackPos(r: Range, cap: u32, x: f64) u32 {
        const t = r.track(cap);
        const v = r.snap(x);
        const last: f64 = @floatFromInt(t.last);
        const p = if (t.exact)
            @round((v - r.min) / r.step)
        else
            // Halved, so neither difference overflows.
            @round((v / 2 - r.min / 2) / (r.max / 2 - r.min / 2) * last);
        if (!(p >= 0)) return 0;
        return @intFromFloat(@min(p, last));
    }

    /// The page's text for a value ("3", "0.25"), the input's value attribute.
    pub fn text(r: Range, buf: []u8, x: f64) []const u8 {
        const v = r.snap(x);
        if (v == @floor(v) and @abs(v) < 1e15) return std.fmt.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(v))}) catch "0";
        // As JavaScript prints it: an exponent from 1e21 on (all digits
        // wouldn't fit a slider's buffer).
        if (@abs(v) >= 1e21) return std.fmt.bufPrint(buf, "{e}", .{v}) catch "0";
        const s = std.fmt.bufPrint(buf, "{d:.6}", .{v}) catch return "0";
        var end = s.len;
        while (end > 0 and s[end - 1] == '0') end -= 1;
        if (end > 0 and s[end - 1] == '.') end -= 1;
        return s[0..end];
    }

    /// A page value ("0.2") as a number, min when it isn't one.
    pub fn parse(r: Range, v: []const u8) f64 {
        return r.snap(std.fmt.parseFloat(f64, std.mem.trim(u8, v, " ")) catch r.min);
    }
};

test "Range snaps and prints like Android" {
    var n: Node = undefined;
    n.props = .{ .range = .{ 0, 1, 0.05 } };
    const r = Range.of(&n);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0.25", r.text(&buf, 0.26));
    try std.testing.expectEqualStrings("1", r.text(&buf, 7));
    try std.testing.expectEqualStrings("0", r.text(&buf, -3));
    try std.testing.expectEqual(@as(f64, 0.2), r.parse("0.2"));
    try std.testing.expectEqual(@as(f64, 0), r.parse("x"));
    n.props = .{};
    const d = Range.of(&n);
    try std.testing.expectEqualStrings("50", d.text(&buf, 49.6));
    n.props = .{ .range = .{ 5, 1, 0 } }; // max below min: pinned at min
    try std.testing.expectEqualStrings("5", Range.of(&n).text(&buf, 3));
}

test "Range.track: one position per step, else min…max over the cap" {
    const cap: u32 = std.math.maxInt(i32); // Win32's trackbar
    var n: Node = undefined;
    var buf: [48]u8 = undefined;

    // A normal range: exact steps, the last one under max.
    n.props = .{ .range = .{ -3, 7, 0.7 } };
    const r = Range.of(&n);
    try std.testing.expectEqual(Range.Track{ .last = 14, .exact = true }, r.track(cap));
    try std.testing.expectEqual(@as(f64, -3), r.trackValue(cap, 0));
    try std.testing.expectApproxEqAbs(@as(f64, 6.8), r.trackValue(cap, 14), 1e-12);
    try std.testing.expectEqualStrings("6.8", r.text(&buf, r.trackValue(cap, 14)));
    try std.testing.expectEqual(@as(u32, 14), r.trackPos(cap, 7));
    try std.testing.expectEqual(@as(u32, 5), r.trackPos(cap, 0.6));
    try std.testing.expectEqual(@as(u32, 0), r.trackPos(cap, -100));

    // step=any: a thousandth of the span, as before.
    n.props = .{ .range = .{ 0, 50, 0 } };
    const any = Range.of(&n);
    try std.testing.expectEqual(Range.Track{ .last = 1000, .exact = true }, any.track(cap));
    try std.testing.expectEqual(@as(f64, 25), any.trackValue(cap, 500));
    try std.testing.expectEqual(@as(u32, 500), any.trackPos(cap, 25));

    // More steps than positions: 0 is min, the last is max, values between
    // on the real step.
    n.props = .{ .range = .{ -1e9, 1e9, 0.001 } };
    const big = Range.of(&n);
    try std.testing.expectEqual(Range.Track{ .last = cap, .exact = false }, big.track(cap));
    try std.testing.expectEqual(@as(f64, -1e9), big.trackValue(cap, 0));
    try std.testing.expectEqual(@as(f64, 1e9), big.trackValue(cap, cap));
    try std.testing.expectEqual(@as(f64, 1e9), big.trackValue(cap, std.math.maxInt(i64)));
    try std.testing.expectEqual(cap, big.trackPos(cap, 1e9));
    try std.testing.expectEqual(@as(u32, 0), big.trackPos(cap, -1e9));
    const mid = big.trackValue(cap, cap / 2);
    try std.testing.expect(@abs(mid) < 1);
    // On a 0.001 step (as near as f64 gets at 1e9 from min).
    try std.testing.expectApproxEqAbs(@round(mid * 1000) / 1000, mid, 1e-6);
    // A position's value maps back to that position.
    try std.testing.expectEqual(@as(u32, 123456789), big.trackPos(cap, big.trackValue(cap, 123456789)));

    // A tiny step on a vast span: the values move with the thumb.
    n.props = .{ .range = .{ 0, 1e308, 1e-300 } };
    const vast = Range.of(&n);
    try std.testing.expectEqual(Range.Track{ .last = cap, .exact = false }, vast.track(cap));
    try std.testing.expectEqual(@as(f64, 0), vast.trackValue(cap, 0));
    try std.testing.expectEqual(@as(f64, 1e308), vast.trackValue(cap, cap));
    const half = vast.trackValue(cap, cap / 2);
    try std.testing.expect(half > 4e307 and half < 6e307);
    try std.testing.expectEqual(cap / 2, vast.trackPos(cap, half));
    try std.testing.expectEqualStrings("1e308", vast.text(&buf, 1e308));

    // A span past f64's range (max - min overflows): still min…max.
    n.props = .{ .range = .{ -1e308, 1e308, 1 } };
    const huge = Range.of(&n);
    try std.testing.expectEqual(@as(f64, -1e308), huge.trackValue(cap, 0));
    try std.testing.expectEqual(@as(f64, 1e308), huge.trackValue(cap, cap));
    try std.testing.expectEqual(cap / 2 + 1, huge.trackPos(cap, 0));

    // An empty span: one position.
    n.props = .{ .range = .{ 4, 4, 1 } };
    const empty = Range.of(&n);
    try std.testing.expectEqual(Range.Track{ .last = 0, .exact = true }, empty.track(cap));
    try std.testing.expectEqual(@as(f64, 4), empty.trackValue(cap, 9));
    try std.testing.expectEqual(@as(u32, 0), empty.trackPos(cap, 9));
}

/// A node's children in CSS paint order: negative z-index first, then the
/// boxes in the flow, then positioned ones (absolute, fixed, sticky,
/// relative) with z-index auto or 0, then positive z-index; tree order
/// within each layer. So a sticky header paints over the rows scrolled
/// under it, as in a browser. `reverse`: topmost first (hit testing). No
/// allocation: one pass per layer present (two when nothing is positioned).
/// A copy of `s` with each invalid UTF-8 sequence as U+FFFD. Text from
/// the direct bridge comes straight from QuickJS, which keeps a lone
/// surrogate as bytes no backend can draw (DirectWrite and CoreText drop
/// the whole run).
fn dupeUtf8Lossy(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(s)) return gpa.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (len > 0 and i + len <= s.len and std.meta.isError(std.unicode.utf8Decode(s[i .. i + len])) == false) {
            try out.appendSlice(gpa, s[i .. i + len]);
            i += len;
        } else {
            try out.appendSlice(gpa, "\u{FFFD}");
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

/// The page's JSON with each lone UTF-16 surrogate escape (\ud800-\udfff
/// without its pair: text cut inside an emoji) made \ufffd: std.json
/// rejects them, and with them a whole frame's ops. The input itself when
/// it has none (the usual case: no copy, one scan); else a copy in `a`, of
/// the same length (both escapes are six bytes).
pub fn wellFormedEscapes(a: std.mem.Allocator, json: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, json, "\\ud") == null and std.mem.indexOf(u8, json, "\\uD") == null) return json;
    const out = try a.alloc(u8, json.len);
    var o: usize = 0;
    var i: usize = 0;
    while (i < json.len) {
        if (json[i] != '\\' or i + 1 >= json.len) {
            out[o] = json[i];
            o += 1;
            i += 1;
            continue;
        }
        // An escape: two bytes, or six for \uXXXX (a backslash escaped
        // as \\ is two bytes, so the u after it starts no escape).
        const unit = if (json[i + 1] == 'u') hex4(json, i + 2) else null;
        const len: usize = if (unit != null) 6 else 2;
        if (unit) |u| if (u >= 0xD800 and u <= 0xDFFF) {
            const paired = u <= 0xDBFF and i + 12 <= json.len and json[i + 6] == '\\' and json[i + 7] == 'u' and
                if (hex4(json, i + 8)) |lo| lo >= 0xDC00 and lo <= 0xDFFF else false;
            if (paired) {
                @memcpy(out[o..][0..12], json[i..][0..12]);
                o += 12;
                i += 12;
            } else {
                @memcpy(out[o..][0..6], "\\ufffd");
                o += 6;
                i += 6;
            }
            continue;
        };
        @memcpy(out[o..][0..len], json[i..][0..len]);
        o += len;
        i += len;
    }
    return out[0..o];
}

fn hex4(s: []const u8, at: usize) ?u16 {
    if (at + 4 > s.len) return null;
    return std.fmt.parseInt(u16, s[at..][0..4], 16) catch null;
}

test "wellFormedEscapes makes lone surrogates U+FFFD, keeps the rest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const clean = "[\"p\",1,{\"t\":\"ok\"}]";
    try std.testing.expect((try wellFormedEscapes(a, clean)).ptr == clean.ptr);
    try std.testing.expectEqualStrings("\"a\\ufffdb\\ufffd\\ud83d\\ude00\\\\ud800\\ufffd\"", try wellFormedEscapes(a, "\"a\\ud83db\\ude00\\ud83d\\ude00\\\\ud800\\uDBFF\""));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, try wellFormedEscapes(a, "[\"x\\ud800\"]"), .{});
    try std.testing.expectEqualStrings("x\u{FFFD}", v.array.items[0].string);
}

test "dupeUtf8Lossy replaces invalid sequences" {
    const gpa = std.testing.allocator;
    const ok = try dupeUtf8Lossy(gpa, "héllo");
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("héllo", ok);
    const bad = try dupeUtf8Lossy(gpa, "\xed\xa0\x80x\xff");
    defer gpa.free(bad);
    try std.testing.expectEqualStrings("\u{FFFD}\u{FFFD}\u{FFFD}x\u{FFFD}", bad);
}

pub const PaintIter = struct {
    kids: []const *Node,
    reverse: bool = false,
    layer: ?i64 = null,
    i: usize = 0,

    /// The layer: 2 × z-index, +1 for a positioned box (above the flow at
    /// the same z); the flow is 0.
    pub fn layerOf(k: *const Node) i64 {
        const p = k.props;
        const positioned = p.pos != null or p.sticky != null or p.rel != null;
        const z: i64 = p.z orelse 0;
        return 2 * z + @intFromBool(positioned);
    }

    pub fn next(it: *PaintIter) ?*Node {
        while (true) {
            if (it.layer) |layer| {
                while (it.i < it.kids.len) {
                    const k = it.kids[if (it.reverse) it.kids.len - 1 - it.i else it.i];
                    it.i += 1;
                    if (layerOf(k) == layer) return k;
                }
            }
            // The next layer up (or down, reversed) that has a child.
            var found: ?i64 = null;
            for (it.kids) |k| {
                const l = layerOf(k);
                if (it.layer) |cur| if (if (it.reverse) l >= cur else l <= cur) continue;
                if (found == null or (if (it.reverse) l > found.? else l < found.?)) found = l;
            }
            it.layer = found orelse return null;
            it.i = 0;
        }
    }
};

pub const Node = struct {
    id: i64,
    /// Changes when a node ID is destroyed and reused.
    instance: u64 = 0,
    kind: Kind,
    yn: yg.YGNodeRef,
    parent: ?*Node = null,
    kids: std.ArrayList(*Node) = .empty,
    arena: std.heap.ArenaAllocator,
    props: Props = .{},
    /// Reserved during mounting; updates swap buffers, never grow them.
    ui_props_storage: ?UiPropsStorage = null,
    /// A typed image's bytes, released with the node; props.src is only a key.
    ui_image_data: ?[]u8 = null,
    ui_image_generation: u64 = 0,
    ui_template: ?[]const u8 = null,
    ui_mounted: bool = false,
    ui_base: i64 = 0,
    ui_style_base: i64 = 0,
    /// The value the page last set (fields); null once the backend took it.
    pending_value: ?[]const u8 = null,
    /// A value already edited by the native control; never echoed back.
    ui_value: ?[]u8 = null,
    /// A tooltip and an accessible label bound in an .oriel view (Tree.setBound):
    /// owned here, pointed to by props.tip and props.al.
    bound_tip: ?[]u8 = null,
    bound_label: ?[]u8 = null,
    /// For a canvas node: its drawing program, from props `cv` (in the
    /// props arena) or host.canvas (in canvas_arena, kept across props).
    canvas: ?[]const CanvasCmd = null,
    canvas_from_props: bool = false,
    /// The app's Zig code draws it (commitCanvas): the page's recordings
    /// (host.canvas, `cv`) are ignored until releaseCanvas.
    canvas_zig: bool = false,
    canvas_arena: ?*std.heap.ArenaAllocator = null,
    /// After layout: the frame in window coordinates, the visible part.
    frame: Rect = .{},
    clip: Rect = .{},
    /// Scroll containers: the content's height and the offset.
    content_h: f32 = 0,
    scroll_y: f32 = 0,
    scroll_x: f32 = 0,
    /// The scrollbar's room at the scroller's right (Tree.scrollbar; 0:
    /// none), taken from its content box as a browser's classic scrollbar.
    gutter: f32 = 0,
    /// Its offset changed since the page last heard (Tree.scrolled).
    scroll_noted: bool = false,
    content_w: f32 = 0,
    /// The backend's widget for this node, if any.
    native: ?*anyopaque = null,
    /// Backend natural text size; invalidated on props/text changes. A
    /// backend epoch invalidates it when font context settings change.
    measured_text_size: ?[2]f32 = null,
    /// A text node's first baseline below its content box's top, as its
    /// backend measured it (NaN: not given; baselineFn estimates it). Rows
    /// of inline content line their items up on it (align-items: baseline).
    baseline: f32 = std.math.nan(f32),
    /// A scroller: when the user last scrolled it (ms, the backend's clock), for a
    /// backend that draws overlay scroll indicators a moment after (0: never).
    flashed_at: i64 = 0,
    text_measure_epoch: u64 = 0,
    text_override: ?*TextOverride = null,
    /// A growing text item in a row (flex: 1): its longest word's width,
    /// set as its min width only when its share of the row comes out
    /// narrower (Tree.freezeGrowMins); nan: none.
    grow_min: f32 = std.math.nan(f32),
    /// Its min width set and its growth off for this layout.
    grow_frozen: bool = false,
    /// Its flex-basis is its unwrapped width (Tree.wrapBasis), not its
    /// props'.
    wrap_basis: bool = false,
    /// Its text changed and waits for Tree.settleTexts (measure_texts).
    text_pending: bool = false,
    /// From the last layout, before Yoga rounded it: its absolute left and
    /// its width (oriel_yoga_laid; Tree.leafOnly).
    yg_left: f64 = std.math.nan(f64),
    yg_width: f64 = std.math.nan(f64),
    /// A leaf made from a leaf style (createLeaf): its id, so a row stamped
    /// again keeps a leaf whose style is the same (0: not a leaf).
    leaf_style: i64 = 0,
    /// Made by the tree itself (stampRow, stampList), not by the page's
    /// ops: nothing else names it, so it goes with its parent, or when its
    /// parent's children are set without it.
    stamp_owned: bool = false,
    tree: *Tree,

    /// Draws something itself (vs. a box that only lays out its children).
    pub fn visual(n: *const Node) bool {
        if (n.kind != .view) return true;
        const p = n.props;
        return p.bg != null or p.bw != null or p.sh != null or p.scroll or p.clip or p.root;
    }

    /// Whether this node or any ancestor has props.dis set.
    pub fn disabledUp(start: ?*const Node) bool {
        var n: ?*const Node = start;
        while (n) |x| : (n = x.parent) if (x.props.dis) return true;
        return false;
    }

    /// Whether this node or any ancestor has props.click set and is not disabled.
    pub fn clickableUp(start: ?*const Node) bool {
        var n: ?*const Node = start;
        while (n) |x| : (n = x.parent) if (x.props.click) return !x.props.dis;
        return false;
    }

    /// The frame minus border and padding: where text and fields go.
    /// The padding box (the frame less its borders and a scrollbar's
    /// room): where a scroller's or clipping box's content shows.
    pub fn paddingRect(n: *const Node) Rect {
        const l = yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeLeft);
        const t = yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeTop);
        const r = yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeRight);
        const b = yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeBottom);
        return .{ .x = n.frame.x + l, .y = n.frame.y + t, .w = @max(0, n.frame.w - l - r), .h = @max(0, n.frame.h - t - b) };
    }

    pub fn content(n: *const Node) Rect {
        const l = yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeLeft) + yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeLeft);
        const t = yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeTop) + yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeTop);
        const r = yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeRight) + yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeRight);
        const b = yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeBottom) + yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeBottom);
        return .{ .x = n.frame.x + l, .y = n.frame.y + t, .w = @max(0, n.frame.w - l - r), .h = @max(0, n.frame.h - t - b) };
    }

    /// Circular radii (the smaller axis of an elliptical corner), for
    /// backends that draw no ellipses yet; radiusXY is the CSS one.
    pub fn radius(n: *const Node) [4]f32 {
        const br = n.props.br orelse return .{ 0, 0, 0, 0 };
        var out: [4]f32 = undefined;
        const lim = @min(n.frame.w, n.frame.h) / 2;
        for (br, 0..) |v, i| {
            out[i] = @min(lim, @min(v.x.len(@min(n.frame.w, n.frame.h)), v.y.len(@min(n.frame.w, n.frame.h))));
        }
        return out;
    }

    /// The corners as CSS draws them: x of the box's width, y of its
    /// height (percentages too), scaled down together to fit.
    pub fn radiusXY(n: *const Node) Radii {
        const br = n.props.br orelse return .{};
        var out: Radii = .{};
        for (br, 0..) |v, i| {
            out.x[i] = @max(0, v.x.len(n.frame.w));
            out.y[i] = @max(0, v.y.len(n.frame.h));
        }
        return out.fitted(n.frame.w, n.frame.h);
    }

    /// The rounded padding box a box's children are clipped to, its
    /// corners elliptical (paddingBoxXY).
    pub fn paddingClipXY(n: *const Node) RoundRectXY {
        return paddingBoxXY(n.frame, n.radiusXY(), n.props.bw);
    }

    /// Whether the box clips its children to its rounded corners: it clips
    /// (overflow hidden, or it scrolls) and has a border-radius.
    pub fn roundClips(n: *const Node) bool {
        const p = n.props;
        if (!(p.clip or p.scroll or p.scrollx)) return false;
        const r = n.radius();
        return r[0] > 0 or r[1] > 0 or r[2] > 0 or r[3] > 0;
    }

    /// The rounded padding box a box's children are clipped to.
    pub fn paddingClip(n: *const Node) RoundRect {
        return paddingBox(n.frame, n.radius(), n.props.bw);
    }
};

/// A rectangle with corner radii (top-left, top-right, bottom-right,
/// bottom-left).
pub const RoundRect = struct { rect: Rect, radii: [4]f32 };

/// The padding box of a box at `f` with radii `r` and border widths `bw`
/// (top, right, bottom, left): the border box inset by the border, each
/// radius less the wider of its corner's two borders (CSS's inner radius,
/// kept circular).
pub fn paddingBox(f: Rect, r: [4]f32, bw: ?[4]f32) RoundRect {
    const b = bw orelse return .{ .rect = f, .radii = r };
    const rect: Rect = .{ .x = f.x + b[3], .y = f.y + b[0], .w = @max(0, f.w - b[1] - b[3]), .h = @max(0, f.h - b[0] - b[2]) };
    return .{ .rect = rect, .radii = .{
        @max(0, r[0] - @max(b[0], b[3])),
        @max(0, r[1] - @max(b[0], b[1])),
        @max(0, r[2] - @max(b[2], b[1])),
        @max(0, r[3] - @max(b[2], b[3])),
    } };
}

/// A rectangle with elliptical corner radii.
pub const RoundRectXY = struct { rect: Rect, radii: Radii };

/// The padding box of a box at `f` with radii `r` and border widths `bw`
/// (top, right, bottom, left), as CSS makes it: each corner's x radius
/// less its side's (left or right) width, its y radius less the top's or
/// bottom's.
pub fn paddingBoxXY(f: Rect, r: Radii, bw: ?[4]f32) RoundRectXY {
    const b = bw orelse return .{ .rect = f, .radii = r };
    const rect: Rect = .{ .x = f.x + b[3], .y = f.y + b[0], .w = @max(0, f.w - b[1] - b[3]), .h = @max(0, f.h - b[0] - b[2]) };
    return .{ .rect = rect, .radii = .{
        .x = .{ @max(0, r.x[0] - b[3]), @max(0, r.x[1] - b[1]), @max(0, r.x[2] - b[1]), @max(0, r.x[3] - b[3]) },
        .y = .{ @max(0, r.y[0] - b[0]), @max(0, r.y[1] - b[0]), @max(0, r.y[2] - b[2]), @max(0, r.y[3] - b[2]) },
    } };
}

test "gradient: a calc() stop is its fraction plus its px over the line" {
    // linear-gradient(red 20px, blue 50%, green calc(100% - 20px)) on 200px.
    const stops = [_][5]f32{ .{ 255, 0, 0, 1, 20 }, .{ 0, 0, 255, 1, 0.5 }, .{ 0, 128, 0, 1, 1 } };
    const g: Gradient = .{ .stops = &stops, .su = "p%c", .sp = &.{ 0, 0, -20 } };
    var buf: [8]Gradient.Stop = undefined;
    const r = g.resolve(200, &buf);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), r.stops[0][4], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.stops[1][4], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), r.stops[2][4], 1e-5);
    // Without sp (an older page's props): just the fraction.
    const plain: Gradient = .{ .stops = &stops, .su = "p%c" };
    try std.testing.expectApproxEqAbs(@as(f32, 1), plain.resolve(200, &buf).stops[2][4], 1e-5);
}

test "radii: per axis, fitted as CSS does, inner ellipses" {
    const half: Radii = Radii.circle(.{ 60, 60, 60, 60 }).fitted(120, 80);
    // 50%-like: 60 each way on a 120x80 box scales to 40 (80 / 120).
    try std.testing.expectApproxEqAbs(@as(f32, 40), half.x[0], 1e-4);
    const ell: Radii = .{ .x = .{ 60, 60, 60, 60 }, .y = .{ 40, 40, 40, 40 } };
    try std.testing.expectEqual(ell, ell.fitted(120, 80));
    const pb = paddingBoxXY(.{ .x = 0, .y = 0, .w = 120, .h = 80 }, ell, .{ 4, 16, 4, 16 });
    try std.testing.expectEqual([4]f32{ 44, 44, 44, 44 }, pb.radii.x);
    try std.testing.expectEqual([4]f32{ 36, 36, 36, 36 }, pb.radii.y);
    try std.testing.expect(!ell.square());
    try std.testing.expect((Radii{ .x = .{ 5, 0, 0, 0 } }).square());
    try std.testing.expectEqual([4]f32{ 62, 62, 62, 62 }, ell.grown(2).x);
}

test "applyPaint: the x channel as numbers, unknown codes skipped" {
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try t.apply(
        \\[["c",1,"view"],["c",2,"view"],["k",1,[2]],["r",1]]
    );
    const nan = std.math.nan(f64);
    // An unknown code 9 with 6 values (a matrix, say) before node 2's paint.
    t.applyPaint(&.{ 9, 2, 6, 1, 0, 0, 1, 5, 5, 1, 2, 5, 10, -4.5, nan, 45, 0.5 });
    const n = t.nodes.get(2).?;
    try std.testing.expectEqual(@as(?f32, 10), n.props.tx);
    try std.testing.expectEqual(@as(?f32, -4.5), n.props.ty);
    try std.testing.expectEqual(@as(?f32, null), n.props.sc);
    try std.testing.expectEqual(@as(?f32, 45), n.props.rot);
    try std.testing.expectEqual(@as(?f32, 0.5), n.props.op);
    // A count past the end stops the read; a gone node is skipped.
    t.applyPaint(&.{ 1, 99, 5, 1, 1, 1, 1, 1, 1, 2, 50, 1 });
    try std.testing.expectEqual(@as(?f32, 10), n.props.tx);
}

test "Corner: one length or [x, y]" {
    const one = try std.json.parseFromSlice([4]Corner, std.testing.allocator, "[12, \"50%\", [10, 20], [\"50%\", 8]]", .{});
    defer one.deinit();
    try std.testing.expectEqual(Dim{ .px = 12 }, one.value[0].y);
    try std.testing.expectEqual(Dim{ .pct = 50 }, one.value[1].x);
    try std.testing.expectEqual(Dim{ .px = 20 }, one.value[2].y);
    try std.testing.expectEqual(Dim{ .pct = 50 }, one.value[3].x);
    try std.testing.expectEqual(Dim{ .px = 8 }, one.value[3].y);
}

test "Gradient.resolve: px stops, missing ones, repeating periods" {
    var buf: [16]Gradient.Stop = undefined;
    // red 0 10px, gold 10px 20px over a 200px line: a 20px period (0.1).
    const stripes: Gradient = .{ .rep = true, .su = "%ppp", .stops = &.{ .{ 255, 0, 0, 1, 0 }, .{ 255, 0, 0, 1, 10 }, .{ 255, 200, 0, 1, 10 }, .{ 255, 200, 0, 1, 20 } } };
    const r = stripes.resolve(200, &buf);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), r.period.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.stops[1][4], 1e-6);
    // A period not starting at 0 is phased to: 5px..25px starts at 5.
    const off: Gradient = .{ .rep = true, .su = "pp", .stops = &.{ .{ 0, 0, 0, 1, 5 }, .{ 255, 255, 255, 1, 25 } } };
    const o = off.resolve(100, &buf);
    try std.testing.expectApproxEqAbs(@as(f32, 0), o.stops[0][4], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), o.stops[o.stops.len - 1][4], 1e-6);
    // At 0 (= 20px, a period on from 5px... 0 is 15px past 5px's start: 0.75 in).
    try std.testing.expectApproxEqAbs(@as(f32, 191.25), o.stops[0][0], 1e-3);
    // Missing positions, evenly: red, (green), blue 40px on 100px.
    const mid: Gradient = .{ .su = "apa", .stops = &.{ .{ 255, 0, 0, 1, 0 }, .{ 0, 255, 0, 1, 40 }, .{ 0, 0, 255, 1, 0 } } };
    const m = mid.resolve(100, &buf);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), m.stops[1][4], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), m.stops[2][4], 1e-6);
    var big: [64]Gradient.Stop = undefined;
    const e = Gradient.expand(r, 1, &big);
    try std.testing.expectEqual(@as(usize, 40), e.len);
}

test "Gradient.resolve: a repeating gradient with more stops than fit is capped" {
    // 258 stops, the first not at 0 (so the period is phased and wrapped),
    // into a buffer room for 258 + 2: the wrap must stay in bounds.
    var stops: [258]Gradient.Stop = undefined;
    for (&stops, 0..) |*st, i| st.* = .{ 0, 0, 0, 1, 5 + @as(f32, @floatFromInt(i)) };
    const g: Gradient = .{ .rep = true, .su = "", .stops = &stops };
    var buf: [260]Gradient.Stop = undefined;
    const r = g.resolve(1000, &buf);
    try std.testing.expect(r.stops.len <= Gradient.max_stops + 2);
    try std.testing.expectApproxEqAbs(@as(f32, 1), r.stops[r.stops.len - 1][4], 1e-6);
}

test "paddingBox: the border box inset by the border, inner radii" {
    const pb = paddingBox(.{ .x = 10, .y = 20, .w = 100, .h = 50 }, .{ 12, 12, 4, 0 }, .{ 1, 2, 3, 4 });
    try std.testing.expectEqual(Rect{ .x = 14, .y = 21, .w = 94, .h = 46 }, pb.rect);
    try std.testing.expectEqual([4]f32{ 8, 10, 1, 0 }, pb.radii);
    const none = paddingBox(.{ .x = 0, .y = 0, .w = 10, .h = 10 }, .{ 3, 3, 3, 3 }, null);
    try std.testing.expectEqual([4]f32{ 3, 3, 3, 3 }, none.radii);
}

pub const Measure = *const fn (ctx: *anyopaque, node: *Node, max_width: f32, out: *[2]f32) void;

pub const Tree = struct {
    deleted_nodes: usize = 0,
    /// The backend's scrollbar widths, [auto, thin], in CSS px: room a
    /// scroller that overflows keeps at its right (Win32's classic 15 and
    /// 10, as WebView2); 0 for overlay scrollbars (no room).
    scrollbar: [2]f32 = .{ 0, 0 },
    /// Scrollers whose offset changed since the page last heard (a
    /// "scroll" event each, Engine.flushScrolls), by id.
    scrolled: std.ArrayListUnmanaged(i64) = .empty,
    leaf_styles: std.AutoHashMapUnmanaged(i64, *LeafStyle) = .empty,
    leaf_style_bytes: usize = 0,
    /// Row plans for stampRow's callers (defineStampPlan), by id - 1.
    stamp_plans: std.ArrayList(StampPlan) = .empty,
    gpa: std.mem.Allocator,
    nodes: std.AutoHashMap(i64, *Node),
    /// Nodes and text overrides come from slabs (slab_pool.zig): packed
    /// side by side, a freed one is the next one made, and a slab whose
    /// items are all freed goes back to the allocator.
    node_pool: SlabPool(Node) = .{},
    next_instance: u64 = 0,
    text_pool: SlabPool(TextOverride) = .{},
    root: ?*Node = null,
    config: yg.YGConfigRef,
    measure_ctx: *anyopaque,
    measure: Measure,
    /// Something changed since the last layout.
    dirty: bool = true,
    paint_dirty: bool = false,
    /// Backend supplies natural text sizes and context epochs. Equal,
    /// unwrapped metrics can reuse the current frames after a text edit.
    reuse_text_layout: bool = false,
    /// A horizontal scroller's range ends at its content's right edge plus
    /// its right padding (Chromium), or at the edge alone (WebKit, measured
    /// on macOS: a 1000px row in 5px padding scrolls 1005 wide; the bottom
    /// padding counts either way).
    inline_end_padding: bool = true,
    /// Backend measures fields as the WebView sizes them (a textarea's
    /// cols): measureFn doesn't narrow a textarea to its own estimate.
    fields_sized: bool = false,
    width: f32 = 800,
    height: f32 = 600,
    /// Called before a node goes (its widget is destroyed).
    on_remove: ?*const fn (ctx: *anyopaque, node: *Node) void = null,
    /// Called after a node's props changed, with the props as sent (backends
    /// that keep their own copy: Android).
    on_props: ?*const fn (ctx: *anyopaque, node: *Node, props: std.json.Value) void = null,
    /// Mirroring hosts need a wire value; desktop hooks read Node.props.
    props_need_value: bool = true,
    /// Shared, bounded scratch for synchronous mirroring callbacks.
    ui_wire_buffer: ?[]align(@alignOf(std.json.Value)) u8 = null,
    ui_wire_allocator: std.heap.FixedBufferAllocator = undefined,
    ui_wire_busy: bool = false,
    /// The accessibility entries (the "a" op), by element id, and a hook
    /// told when one changed or went (id -2: all cleared).
    ax: std.AutoHashMapUnmanaged(i64, *Ax) = .empty,
    on_ax: ?*const fn (ctx: *anyopaque, id: i64) void = null,
    /// The platform widgets the backend hosts for `.check` and `.button`
    /// (its platform JSON's `controls`); without one, oriel.ui draws it.
    controls: struct { check: bool = true, button: bool = true } = .{},
    /// The window's color scheme (the engine's `dark`): .oriel media blocks
    /// match it, and the window's width, through `media_views`.
    dark: bool = false,
    media_views: std.ArrayListUnmanaged(MediaView) = .empty,
    /// The node with the visible focus, and the nodes under the pointer, for
    /// the views' @when (focus) and (hover) looks (MediaView.look).
    look_focus: i64 = 0,
    look_hover: std.AutoHashMapUnmanaged(i64, void) = .empty,
    on_text: ?*const fn (ctx: *anyopaque, node: *Node) void = null,
    /// A leaf style was defined (defineLeafStyle), with its props JSON, and a
    /// node was made from one (on_create: createLeaf, which host.leaf and
    /// stamped rows and lists all go through). These nodes get no on_props,
    /// so a backend that mirrors props (Android) learns of them here.
    on_leaf_style: ?*const fn (ctx: *anyopaque, id: i64, json: []const u8) void = null,
    on_create: ?*const fn (ctx: *anyopaque, node: *Node) void = null,
    /// A node's transform or opacity changed alone (the "x" op: an
    /// animation's frame), its other props as they were: backends that
    /// mirror props (Android) send just those, without on_props' JSON.
    on_paint: ?*const fn (ctx: *anyopaque, node: *Node) void = null,
    /// A canvas node's program changed (host.canvas: setCanvas), not in its
    /// props: backends that mirror props send node.canvas themselves.
    on_canvas: ?*const fn (ctx: *anyopaque, node: *Node) void = null,
    /// Natural (unwrapped) text sizes for many nodes at once, into each
    /// node's measured_text_size and text_measure_epoch. With it, updateText
    /// doesn't measure: its nodes wait in pending_texts and are measured
    /// together before the next layout (Android: one trip to Kotlin, not
    /// one per row).
    measure_texts: ?*const fn (ctx: *anyopaque, nodes: []const *Node) void = null,
    /// Text updates that change only their own width skip the layout
    /// (leafOnly); off: always lay out (tests compare the two).
    leaf_only: bool = true,
    pending_texts: std.ArrayList(PendingText) = .empty,
    /// <canvas> nodes by their element's id attribute (render.js sends it
    /// as `eid`): what canvas.zig opens. Keys owned.
    canvas_eids: std.StringHashMapUnmanaged(i64) = .empty,
    settle_nodes: std.ArrayList(*Node) = .empty,

    /// A text changed, before its measure: what it was, for the
    /// same-layout check.
    const PendingText = struct { id: i64, size: ?[2]f32, epoch: u64 };

    pub fn init(gpa: std.mem.Allocator, measure_ctx: *anyopaque, measure: Measure) Tree {
        const config = yg.YGConfigNew();
        yg.YGConfigSetUseWebDefaults(config, true);
        yg.YGConfigSetPointScaleFactor(config, 1);
        return .{ .gpa = gpa, .nodes = .init(gpa), .config = config, .measure_ctx = measure_ctx, .measure = measure };
    }

    pub fn deinit(t: *Tree) void {
        if (t.ui_wire_buffer) |buffer| t.gpa.free(buffer);
        t.media_views.deinit(t.gpa);
        t.look_hover.deinit(t.gpa);
        t.clearAx();
        t.ax.deinit(t.gpa);
        t.scrolled.deinit(t.gpa);
        for (t.stamp_plans.items) |plan| t.gpa.free(plan.mem);
        t.stamp_plans.deinit(t.gpa);
        var it = t.nodes.valueIterator();
        while (it.next()) |n| freeNode(t, n.*);
        t.nodes.deinit();
        var styles = t.leaf_styles.valueIterator();
        while (styles.next()) |style| {
            yg.YGNodeFree(style.*.yn);
            style.*.arena.deinit();
            t.gpa.destroy(style.*);
        }
        t.leaf_styles.deinit(t.gpa);
        t.pending_texts.deinit(t.gpa);
        var eids = t.canvas_eids.keyIterator();
        while (eids.next()) |k| t.gpa.free(k.*);
        t.canvas_eids.deinit(t.gpa);
        t.settle_nodes.deinit(t.gpa);
        t.node_pool.deinit();
        t.text_pool.deinit();
        yg.YGConfigFree(t.config);
    }

    fn freeNode(t: *Tree, n: *Node) void {
        if (t.on_remove) |cb| cb(t.measure_ctx, n);
        if (n.kind == .canvas) t.forgetCanvasEid(n.id);
        if (n.canvas_arena) |ar| {
            ar.deinit();
            t.gpa.destroy(ar);
        }
        t.dropTextOverride(n);
        if (n.ui_image_data) |bytes| t.gpa.free(bytes);
        if (n.ui_value) |value| t.gpa.free(value);
        if (n.bound_tip) |value| t.gpa.free(value);
        if (n.bound_label) |value| t.gpa.free(value);
        yg.YGNodeFree(n.yn);
        n.kids.deinit(t.gpa);
        n.arena.deinit();
        if (n.ui_props_storage) |storage| t.gpa.free(storage.bytes);
        t.node_pool.destroy(n);
    }

    /// Give back the node and text slabs left empty (a list that went), but
    /// one of each: backends call it a while after a big removal, so a
    /// list rebuilt at once reuses them. The number of slabs released.
    pub fn trimPools(t: *Tree) usize {
        return t.node_pool.trim(1) + t.text_pool.trim(1);
    }

    pub fn get(t: *Tree, id: i64) ?*Node {
        return t.nodes.get(id);
    }

    /// Intern immutable typed props once; each new leaf shares them. The
    /// cache is bounded and lives until nodes are freed at tree destruction.
    pub fn defineLeafStyle(t: *Tree, id: i64, json: []const u8) !bool {
        if (t.leaf_styles.contains(id)) return false;
        if (t.leaf_styles.count() >= 1024 or json.len > 8192 or t.leaf_style_bytes + json.len > 2 * 1024 * 1024) return false;
        const style = try t.gpa.create(LeafStyle);
        errdefer t.gpa.destroy(style);
        style.* = .{ .arena = .init(t.gpa), .props = .{}, .yn = yg.YGNodeNewWithConfig(t.config) };
        errdefer yg.YGNodeFree(style.yn);
        errdefer style.arena.deinit();
        const a = style.arena.allocator();
        style.props = try std.json.parseFromSliceLeaky(Props, a, try wellFormedEscapes(a, json), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        applyYogaStyle(style.yn, style.props);
        try t.leaf_styles.put(t.gpa, id, style);
        t.leaf_style_bytes += json.len;
        if (t.on_leaf_style) |cb| cb(t.measure_ctx, id, json);
        return true;
    }

    /// .oriel styles are compile-time values: their slices live with the
    /// executable. Register them directly, without a JSON round trip.
    pub fn defineStaticStyle(t: *Tree, id: i64, comptime props: Props) !void {
        if (t.leaf_styles.contains(id)) return;
        if (t.leaf_styles.count() >= 1024) return error.TooManyStyles;
        const style = try t.gpa.create(LeafStyle);
        errdefer t.gpa.destroy(style);
        style.* = .{ .arena = .init(t.gpa), .props = props, .yn = yg.YGNodeNewWithConfig(t.config) };
        errdefer yg.YGNodeFree(style.yn);
        applyYogaStyle(style.yn, props);
        const json = if (t.on_leaf_style != null) try std.json.Stringify.valueAlloc(t.gpa, props, .{ .emit_null_optional_fields = false }) else null;
        defer if (json) |bytes| t.gpa.free(bytes);
        try t.leaf_styles.put(t.gpa, id, style);
        // Existing Android hosts mirror each immutable style once. Nodes
        // and text updates still use their packed native records.
        if (t.on_leaf_style) |cb| {
            cb(t.measure_ctx, id, json.?);
        }
    }

    /// A canvas has typed static props too, while existing backends receive
    /// its initial metadata through their usual property hook.
    pub fn createUiCanvas(t: *Tree, id: i64, style_id: i64) !void {
        try t.createUiNode(id, .canvas, style_id);
    }

    pub fn createUiNode(t: *Tree, id: i64, kind: Kind, style_id: i64) !void {
        if (t.nodes.contains(id)) return error.DuplicateNode;
        const style = t.leaf_styles.get(style_id) orelse return error.UnknownStyle;
        try t.create(id, kind);
        errdefer t.destroy(id);
        const n = t.get(id).?;
        n.props = style.props;
        n.pending_value = n.props.val;
        yg.YGNodeCopyStyle(n.yn, style.yn);
        n.leaf_style = style_id;
        try t.prepareUiWire();
        try t.notifyUiProps(n);
        t.dirty = true;
    }

    /// Create a new text/view node without reparsing and copying its style.
    /// View children can be attached through the ordinary kids operation.
    /// No existing node is replaced: a declined call leaves JSON fallback
    /// free to handle general updates and backend mirrored properties.
    pub fn createLeaf(t: *Tree, id: i64, kind: Kind, style_id: i64, text: []const u8) !bool {
        if (t.nodes.contains(id) or (kind != .text and kind != .view)) return false;
        const style = t.leaf_styles.get(style_id) orelse return false;
        if (kind == .text and (style.props.runs == null or style.props.runs.?.len != 1)) return false;
        if (kind == .view and style.props.runs != null) return false;
        try t.create(id, kind);
        errdefer t.destroy(id);
        const n = t.get(id).?;
        n.props = style.props;
        if (kind == .view and n.props.blb != null) yg.YGNodeSetBaselineFunc(n.yn, baselineFn);
        if (kind == .text) {
            const owned = try dupeUtf8Lossy(t.gpa, text);
            errdefer t.gpa.free(owned);
            const o = try t.text_pool.create();
            o.* = .{ .run = style.props.runs.?[0], .text = owned };
            o.run.t = owned;
            n.text_override = o;
            n.props.runs = @as(*const [1]Run, @ptrCast(&o.run));
        }
        // Copy only style: each node keeps its own measure callback,
        // context, children and layout. Avoid dozens of setters per row.
        yg.YGNodeCopyStyle(n.yn, style.yn);
        n.leaf_style = style_id;
        t.dirty = true;
        if (t.on_create) |cb| cb(t.measure_ctx, n);
        return true;
    }

    /// A row plan (defineStampPlan): for each child element, in source
    /// order, its leaf styles (text and box) and how its text is written;
    /// and the order the children are laid out in (CSS order).
    pub const StampPlan = struct {
        /// The one allocation holding both slices below.
        mem: []align(@alignOf(StampEntry)) u8,
        entries: []StampEntry,
        /// Into `entries`, laid-out order (the slice after them).
        order: []const u16,
    };
    pub const StampEntry = struct {
        text_style: i64,
        view_style: i64,
        transform: enum(u8) { none, upper, lower },
    };

    /// Register a row plan: [n, (text style, box style, transform) × n,
    /// order × n] as numbers (the page's runtime builds it). Its id (> 0),
    /// or 0 when malformed or past the bound.
    pub fn defineStampPlan(t: *Tree, v: []const f64) !u32 {
        if (v.len < 1 or t.stamp_plans.items.len >= 1024) return 0;
        const count = sat(usize, v[0]);
        if (count == 0 or count > 64 or v.len != 1 + count * 4) return 0;
        // One allocation: the entries, then the order.
        const bytes = count * @sizeOf(StampEntry) + count * @sizeOf(u16);
        const mem = try t.gpa.alignedAlloc(u8, .of(StampEntry), bytes);
        errdefer t.gpa.free(mem);
        const entries: []StampEntry = @as([*]StampEntry, @ptrCast(mem.ptr))[0..count];
        const order: []u16 = @as([*]u16, @ptrCast(@alignCast(mem.ptr + count * @sizeOf(StampEntry))))[0..count];
        for (entries, 0..) |*e, i| {
            const tr = sat(u8, v[1 + i * 3 + 2]);
            e.* = .{ .text_style = sat(i64, v[1 + i * 3]), .view_style = sat(i64, v[1 + i * 3 + 1]), .transform = if (tr == 1) .upper else if (tr == 2) .lower else .none };
        }
        for (order, 0..) |*o, i| {
            const at = sat(usize, v[1 + count * 3 + i]);
            if (at >= count) return error.BadPlan;
            o.* = @intCast(at);
        }
        try t.stamp_plans.append(t.gpa, .{ .mem = mem, .entries = entries, .order = order });
        return @intCast(t.stamp_plans.items.len);
    }

    pub fn stampPlan(t: *Tree, id: u32) ?StampPlan {
        if (id == 0 or id > t.stamp_plans.items.len) return null;
        return t.stamp_plans.items[id - 1];
    }

    /// A stamped child: its id, its kind and leaf style, its text.
    pub const StampLeaf = struct { id: i64, kind: Kind, style: i64, text: []const u8 };

    /// Make row `row_id`'s children these leaves (in laid-out order),
    /// without the page's ops: a leaf with the same id, kind and style is
    /// kept (its text updated), others are made from their leaf style, and
    /// the row's old stamped children not among them go. False when the
    /// row or a style is unknown (nothing changed then).
    pub fn stampRow(t: *Tree, row_id: i64, leaves: []const StampLeaf) !bool {
        const row = t.nodes.get(row_id) orelse return false;
        // A leaf naming the row or one above it would destroy (or nest) the row.
        for (leaves) |l| {
            if (!t.leaf_styles.contains(l.style)) return false;
            if (t.nodes.get(l.id)) |old| if (isAncestorOrSelf(old, row)) return false;
        }
        for (leaves) |l| {
            if (t.nodes.get(l.id)) |old| {
                if (old.kind == l.kind and old.leaf_style == l.style and old.leaf_style != 0) {
                    if (l.kind == .text) _ = try t.updateText(l.id, l.text);
                    continue;
                }
                t.destroy(l.id);
            }
            if (!try t.createLeaf(l.id, l.kind, l.style, l.text)) return false;
            t.nodes.get(l.id).?.stamp_owned = true;
        }
        // The same children in the same order (a text update): they stay
        // attached, each updated above (its min width with its text).
        same: {
            if (row.kids.items.len != leaves.len) break :same;
            for (row.kids.items, leaves) |k, l| if (k.id != l.id) break :same;
            return true;
        }
        const Ids = struct {
            leaves: []const StampLeaf,
            fn len(x: @This()) usize {
                return x.leaves.len;
            }
            fn at(x: @This(), i: usize) ?i64 {
                return x.leaves[i].id;
            }
        };
        try t.attachKids(row, Ids{ .leaves = leaves });
        return true;
    }

    /// Make list `list_id`'s children `ids`, in order (stampList: the rows
    /// the tree stamped, after the first, which the page's ops made).
    pub fn stampKids(t: *Tree, list_id: i64, ids: []const i64) !bool {
        const list = t.nodes.get(list_id) orelse return false;
        same: {
            if (list.kids.items.len != ids.len) break :same;
            for (list.kids.items, ids) |child, id| if (child.id != id) break :same;
            return true;
        }
        const Ids = struct {
            ids: []const i64,
            fn len(x: @This()) usize {
                return x.ids.len;
            }
            fn at(x: @This(), i: usize) ?i64 {
                return x.ids[i];
            }
        };
        try t.attachKids(list, Ids{ .ids = ids });
        return true;
    }

    fn dropTextOverride(t: *Tree, n: *Node) void {
        if (n.text_override) |o| {
            n.props.runs = null;
            t.gpa.free(o.text);
            t.text_pool.destroy(o);
            n.text_override = null;
        }
    }

    /// Direct bridge for one existing text run: unchanged font, paint and
    /// layout props need neither JSON decoding nor Yoga style setters.
    pub fn updateText(t: *Tree, id: i64, text: []const u8) !bool {
        const n = t.nodes.get(id) orelse return false;
        if (n.kind != .text) return false;
        const runs = n.props.runs orelse return false;
        if (runs.len != 1) return false;
        if (std.mem.eql(u8, runs[0].t, text)) return true;
        const previous_size = n.measured_text_size;
        const previous_epoch = n.text_measure_epoch;
        // Room for the pending entry first: nothing below may fail once
        // `owned` is installed on the node.
        if (t.measure_texts != null and !n.text_pending) try t.pending_texts.ensureUnusedCapacity(t.gpa, 1);
        const owned = try dupeUtf8Lossy(t.gpa, text);
        errdefer t.gpa.free(owned);
        const o = n.text_override orelse try t.text_pool.create();
        const run = runs[0];
        if (n.text_override != null) t.gpa.free(o.text);
        o.* = .{ .run = run, .text = owned };
        o.run.t = owned;
        n.text_override = o;
        n.props.runs = @as(*const [1]Run, @ptrCast(&o.run));
        n.measured_text_size = null;
        if (t.on_text) |cb| cb(t.measure_ctx, n);
        t.paint_dirty = true;
        if (t.measure_texts != null) {
            // Measured with the others before the layout (settleTexts).
            if (!n.text_pending) {
                t.pending_texts.appendAssumeCapacity(.{ .id = id, .size = previous_size, .epoch = previous_epoch });
                n.text_pending = true;
            }
            return true;
        }
        t.textMeasured(n, previous_size, previous_epoch);
        return true;
    }

    /// Whether a layout is due: the pending texts measured first (their
    /// sizes decide it).
    pub fn needsLayout(t: *Tree) bool {
        t.settleTexts();
        return t.dirty;
    }

    /// The texts updateText left for measure_texts: measured in one call,
    /// then each one's min width and layout as updateText does without it.
    pub fn settleTexts(t: *Tree) void {
        if (t.pending_texts.items.len == 0) return;
        defer t.pending_texts.clearRetainingCapacity();
        t.settle_nodes.clearRetainingCapacity();
        for (t.pending_texts.items) |p| {
            const n = t.nodes.get(p.id) orelse continue;
            if (!n.text_pending) continue;
            if (n.measured_text_size == null) t.settle_nodes.append(t.gpa, n) catch {};
        }
        if (t.settle_nodes.items.len > 0) if (t.measure_texts) |cb| cb(t.measure_ctx, t.settle_nodes.items);
        for (t.pending_texts.items) |p| {
            const n = t.nodes.get(p.id) orelse continue;
            if (!n.text_pending) continue;
            n.text_pending = false;
            t.textMeasured(n, p.size, p.epoch);
        }
        if (t.pending_texts.capacity > 4096) t.pending_texts.clearAndFree(t.gpa);
        if (t.settle_nodes.capacity > 4096) t.settle_nodes.clearAndFree(t.gpa);
    }

    /// After a text node's text changed: its min width (longest word) and
    /// whether the layout must run again (`previous`: its size before).
    fn textMeasured(t: *Tree, n: *Node, previous_size: ?[2]f32, previous_epoch: u64) void {
        // Its longest word changed with it (a min width in a row): else the
        // item keeps the old text's minimum ("1" as wide as "a longer chip").
        const old_min = yg.YGNodeStyleGetMinWidth(n.yn).value;
        const old_grow_min = n.grow_min;
        t.wordMinWidth(n);
        const new_min = yg.YGNodeStyleGetMinWidth(n.yn).value;
        var min_changed = !sameMin(old_min, new_min) or !sameMin(old_grow_min, n.grow_min);
        // A growing box around it (a flex: 1 button): its minimum follows.
        if (growBoxOf(n)) |box| {
            const old_box = box.grow_min;
            t.wordMinWidth(box);
            if (!sameMin(old_box, box.grow_min)) min_changed = true;
        }
        var same_layout = false;
        if (t.reuse_text_layout and !t.dirty and n.parent != null and previous_epoch != 0) {
            if (previous_size) |previous| {
                const content_width = yg.YGNodeLayoutGetWidth(n.yn) -
                    yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeLeft) - yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeRight) -
                    yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeLeft) - yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeRight);
                if (n.props.nowrap or content_width >= previous[0]) {
                    var current = [2]f32{ std.math.nan(f32), std.math.nan(f32) };
                    t.measure(t.measure_ctx, n, std.math.inf(f32), &current);
                    same_layout = previous_epoch == n.text_measure_epoch and previous[0] == current[0] and previous[1] == current[1];
                }
            }
        }
        // Yoga's measurement cache must still be invalidated: a future
        // resize may wrap these different words at different positions.
        yg.YGNodeMarkDirty(n.yn);
        if (!same_layout or min_changed) {
            if (t.dirty or !t.leafOnly(n, previous_size, previous_epoch)) t.dirty = true;
        }
    }

    /// A text whose new size changes nothing but its own width, set without
    /// laying the tree out: the last child of a row that starts its items
    /// at the left, with the same height, fitting the row before and after
    /// (so nothing shrinks), not growing, with no width, minimum or maximum
    /// of its own, in boxes whose widths don't depend on their content.
    /// Its width is what Yoga's layout would make it, rounded the same way;
    /// Yoga keeps it too (what reads the layout back), and its nodes stay
    /// dirty for the next real layout. False: lay out as usual.
    fn leafOnly(t: *Tree, n: *Node, previous_size: ?[2]f32, previous_epoch: u64) bool {
        if (!t.leaf_only) return false;
        const old = previous_size orelse return false;
        if (n.kind != .text or !yg.YGNodeHasMeasureFunc(n.yn)) return false;
        var nat = [2]f32{ std.math.nan(f32), std.math.nan(f32) };
        t.measure(t.measure_ctx, n, std.math.inf(f32), &nat);
        if (previous_epoch != n.text_measure_epoch or nat[1] != old[1] or !(nat[0] >= 0) or !std.math.isFinite(nat[0])) return false;
        const row = n.parent orelse return false;
        if (row.kids.items.len == 0 or row.kids.items[row.kids.items.len - 1] != n) return false;
        const rp = row.props;
        if (flexDir(rp.fd) != yg.YGFlexDirectionRow or rp.fw != null or justify(rp.jc) != yg.YGJustifyFlexStart) return false;
        if (alignOf(rp.ai, yg.YGAlignStretch) == yg.YGAlignBaseline or rp.table != null or rp.trow or rp.scrollx) return false;
        const p = n.props;
        if ((p.fg orelse 0) > 0 or p.w != null or p.minw != null or p.maxw != null or p.ar != null or p.sticky != null) return false;
        if (p.fb) |fb| if (fb != .auto and fb != .none) return false;
        if (p.pos != null and std.mem.eql(u8, p.pos.?, "absolute")) return false;
        if (alignOf(p.as, yg.YGAlignAuto) == yg.YGAlignBaseline or p.tcell != null) return false;
        var margin_right: f64 = 0;
        if (p.m) |m| {
            for (m) |d| if (d != .px) return false;
            margin_right = m[1].px;
        }
        if (!definiteWidth(row)) return false;
        // Yoga's numbers: the text's box is its measure plus its padding
        // and border (f32, as Yoga adds them); the row's content box.
        const inset = yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeLeft) + yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeRight) +
            yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeLeft) + yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeRight);
        const old_width: f32 = old[0] + inset;
        const new_width: f32 = nat[0] + inset;
        if (!(@abs(n.yg_width - old_width) < 1e-3) or !std.math.isFinite(n.yg_left) or !std.math.isFinite(row.yg_left)) return false;
        const content_right = row.yg_left + row.yg_width -
            yg.YGNodeLayoutGetPadding(row.yn, yg.YGEdgeRight) - yg.YGNodeLayoutGetBorder(row.yn, yg.YGEdgeRight);
        const slack = 0.01;
        if (n.yg_left + old_width + margin_right > content_right - slack) return false;
        if (n.yg_left + new_width + margin_right > content_right - slack) return false;
        // Rounded as roundLayoutResultsToPixelGrid rounds a measured node.
        const w: f64 = new_width;
        const frac = !nearly(fract1(w), 0) and !nearly(fract1(w), 1);
        const rounded: f32 = @floatCast(roundToPixel(n.yg_left + w, frac, !frac) - roundToPixel(n.yg_left, false, true));
        oriel_yoga_set_layout_width(n.yn, rounded);
        n.yg_width = w;
        n.frame.w = rounded;
        t.paint_dirty = true;
        return true;
    }

    /// A box whose width doesn't depend on its content: a px width, or
    /// stretched across a column whose width doesn't (up to the root).
    fn definiteWidth(n: *const Node) bool {
        const p = n.props;
        if (p.w) |w| switch (w) {
            .px => return true,
            .pct => return if (n.parent) |parent| definiteWidth(parent) else true,
            else => {},
        };
        const parent = n.parent orelse return true;
        if (p.pos != null and std.mem.eql(u8, p.pos.?, "absolute")) return false;
        if (p.table != null or p.trow or p.tcell != null or p.maxw != null or p.minw != null) return false;
        if (p.m) |m| if (m[1] == .auto or m[3] == .auto) return false;
        const dir = flexDir(parent.props.fd);
        if (dir != yg.YGFlexDirectionColumn and dir != yg.YGFlexDirectionColumnReverse) return false;
        const self = alignOf(p.as, yg.YGAlignAuto);
        const align_ = if (self == yg.YGAlignAuto) alignOf(parent.props.ai, yg.YGAlignStretch) else self;
        if (align_ != yg.YGAlignStretch or parent.props.table != null) return false;
        return definiteWidth(parent);
    }

    // -----------------------------------------------------------------
    // Operations

    pub fn apply(t: *Tree, json: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        const t0 = prof.now();
        const ops = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), try wellFormedEscapes(arena.allocator(), json), .{});
        const t1 = prof.now();
        prof.props_ms = 0;
        defer prof.report("apply parse {d:.2} ops {d:.2} (props {d:.2}) {d} bytes", .{ t1 - t0, prof.now() - t1, prof.props_ms, json.len });
        if (ops != .array) return error.BadOps;
        // Ops come from the page's runtime (and `__host.ops` is reachable from
        // the page): skip any that doesn't have the expected shape.
        var ax_changed = false;
        defer if (ax_changed and std.c.getenv("ORIEL_NUI_AXDUMP") != null) t.dumpAx();
        for (ops.array.items) |op| {
            if (op != .array or op.array.items.len < 2) continue;
            const a = op.array.items;
            if (a[0] != .string or a[0].string.len == 0) continue;
            const kind = a[0].string;
            const id = num(a[1]) orelse continue;
            const arg: ?std.json.Value = if (a.len > 2) a[2] else null;
            switch (kind[0]) {
                'c' => if (arg) |x| if (x == .string) try t.create(id, std.meta.stringToEnum(Kind, x.string) orelse .view),
                'p' => if (arg) |x| if (t.nodes.get(id)) |n| {
                    const p0 = prof.now();
                    try t.setProps(n, x);
                    prof.props_ms += prof.now() - p0;
                },
                'k' => if (arg) |x| if (x == .array) if (t.nodes.get(id)) |n| try t.setKids(n, x.array.items),
                'd' => t.destroy(id),
                'r' => t.root = t.nodes.get(id),
                // ["x", id, tx, ty, sc, rot, op] (each a number or null):
                // a node's transform and opacity alone.
                'x' => if (t.nodes.get(id)) |n| if (a.len >= 7) t.setPaint(n, a[2..7]),
                // ["a", id, ax | null]: an element's accessibility entry;
                // ["a", -2]: all of them gone (no assistive technology).
                'a' => {
                    if (id == -2) {
                        t.clearAx();
                        if (t.on_ax) |f| f(t.measure_ctx, -2);
                    } else if (arg) |x| {
                        if (x == .object) try t.setAx(id, x) else t.dropAx(id);
                    } else t.dropAx(id);
                    ax_changed = true;
                },
                else => {},
            }
        }
        // Rebuilding lists leaves tombstones in the node lookup table.
        // Compact in place after large removals before new ids arrive.
        if (t.deleted_nodes >= 1024) {
            t.nodes.rehash();
            t.deleted_nodes = 0;
        }
        t.dirty = true;
    }

    /// An element's accessibility entry from its "a" op's object.
    fn setAx(t: *Tree, id: i64, v: std.json.Value) !void {
        const entry = try t.gpa.create(Ax);
        entry.* = .{ .arena = .init(t.gpa) };
        errdefer {
            entry.arena.deinit();
            t.gpa.destroy(entry);
        }
        const a = entry.arena.allocator();
        const o = v.object;
        const str = struct {
            fn of(al: std.mem.Allocator, x: ?std.json.Value) !?[]const u8 {
                const y = x orelse return null;
                return if (y == .string) try al.dupe(u8, y.string) else null;
            }
        }.of;
        const int = struct {
            fn of(x: ?std.json.Value) i64 {
                const y = x orelse return 0;
                return switch (y) {
                    .integer => |i| i,
                    .float => |f| if (std.math.isFinite(f)) @intFromFloat(std.math.clamp(f, -1e9, 1e9)) else 0,
                    else => 0,
                };
            }
        }.of;
        const flt = struct {
            fn of(x: std.json.Value) f64 {
                return switch (x) {
                    .integer => |i| @floatFromInt(i),
                    .float => |f| f,
                    else => 0,
                };
            }
        }.of;
        if (o.get("r")) |r| if (r == .string) {
            entry.r = std.meta.stringToEnum(AxRole, r.string) orelse .generic;
        };
        entry.n = try str(a, o.get("n"));
        entry.d = try str(a, o.get("d"));
        entry.v = try str(a, o.get("v"));
        entry.s = @intCast(std.math.clamp(int(o.get("s")), 0, std.math.maxInt(u32)));
        entry.l = @intCast(std.math.clamp(int(o.get("l")), 0, 9));
        entry.live = @intCast(std.math.clamp(int(o.get("live")), 0, 2));
        entry.h = int(o.get("h")) != 0;
        if (o.get("rv")) |rv| if (rv == .array and rv.array.items.len == 3) {
            entry.rv = .{ flt(rv.array.items[0]), flt(rv.array.items[1]), flt(rv.array.items[2]) };
        };
        const gop = try t.ax.getOrPut(t.gpa, id);
        if (gop.found_existing) {
            gop.value_ptr.*.arena.deinit();
            t.gpa.destroy(gop.value_ptr.*);
        }
        gop.value_ptr.* = entry;
        if (t.on_ax) |f| f(t.measure_ctx, id);
    }

    /// An accessibility entry set from Zig (oriel.ui): the "a" op's fields,
    /// strings copied into the entry.
    pub const AxInit = struct {
        r: AxRole = .generic,
        n: ?[]const u8 = null,
        d: ?[]const u8 = null,
        v: ?[]const u8 = null,
        s: u32 = 0,
        l: u8 = 0,
        rv: ?[3]f64 = null,
        live: u8 = 0,
        h: bool = false,
    };

    pub fn setAxEntry(t: *Tree, id: i64, entry_init: AxInit) !void {
        const entry = try t.gpa.create(Ax);
        entry.* = .{ .arena = .init(t.gpa) };
        errdefer {
            entry.arena.deinit();
            t.gpa.destroy(entry);
        }
        const a = entry.arena.allocator();
        entry.r = entry_init.r;
        entry.n = if (entry_init.n) |s| try a.dupe(u8, s) else null;
        entry.d = if (entry_init.d) |s| try a.dupe(u8, s) else null;
        entry.v = if (entry_init.v) |s| try a.dupe(u8, s) else null;
        entry.s = entry_init.s;
        entry.l = entry_init.l;
        entry.rv = entry_init.rv;
        entry.live = entry_init.live;
        entry.h = entry_init.h;
        const gop = try t.ax.getOrPut(t.gpa, id);
        if (gop.found_existing) {
            gop.value_ptr.*.arena.deinit();
            t.gpa.destroy(gop.value_ptr.*);
        }
        gop.value_ptr.* = entry;
        if (t.on_ax) |f| f(t.measure_ctx, id);
    }

    /// The state bits a node's own props decide (disabled; checked/mixed
    /// for a checkable role), kept in step after a typed props update.
    fn syncAxState(t: *Tree, n: *const Node) void {
        const entry = t.ax.get(n.id) orelse return;
        var s = entry.s & ~(Ax.disabled | Ax.checked | Ax.mixed);
        if (n.props.dis) s |= Ax.disabled;
        switch (entry.r) {
            .checkbox, .radio, .@"switch" => {
                if (n.props.on) s |= Ax.checked;
                if (n.props.mix) s |= Ax.mixed;
            },
            else => {},
        }
        if (s == entry.s) return;
        entry.s = s;
        if (t.on_ax) |f| f(t.measure_ctx, n.id);
    }

    pub fn dropAx(t: *Tree, id: i64) void {
        const kv = t.ax.fetchRemove(id) orelse return;
        kv.value.arena.deinit();
        t.gpa.destroy(kv.value);
        if (t.on_ax) |f| f(t.measure_ctx, id);
    }

    fn clearAx(t: *Tree) void {
        var it = t.ax.valueIterator();
        while (it.next()) |e| {
            e.*.arena.deinit();
            t.gpa.destroy(e.*);
        }
        t.ax.clearRetainingCapacity();
    }

    /// ORIEL_NUI_AXDUMP: the accessibility tree as a backend would build it
    /// (node order; a node with an entry, a text node and the link runs in
    /// it), logged after the ops that changed it.
    pub fn dumpAx(t: *Tree) void {
        const root = t.root orelse return;
        log.info("ax tree ({d} entries):", .{t.ax.count()});
        dumpAxNode(t, root, 0);
    }

    fn dumpAxNode(t: *Tree, n: *Node, depth: usize) void {
        var d = depth;
        const pad = "                                                ";
        if (t.ax.get(n.id)) |e| {
            if (e.h) return;
            log.info("{s}{s} \"{s}\" s={d}{s}{s} @{d:.0},{d:.0} {d:.0}x{d:.0}", .{ pad[0..@min(pad.len, d * 2)], @tagName(e.r), e.n orelse "", e.s, if (e.v != null) " v=" else "", e.v orelse "", n.frame.x, n.frame.y, n.frame.w, n.frame.h });
            d += 1;
        } else if (n.kind == .text) if (n.props.runs) |runs| {
            var buf: [80]u8 = undefined;
            var len: usize = 0;
            for (runs) |r| {
                const k = @min(r.t.len, buf.len - len);
                @memcpy(buf[len..][0..k], r.t[0..k]);
                len += k;
            }
            log.info("{s}text \"{s}\"", .{ pad[0..@min(pad.len, d * 2)], buf[0..len] });
            for (runs) |r| if (r.k) |k| if (t.ax.get(k)) |e| {
                log.info("{s}  {s} \"{s}\" (run)", .{ pad[0..@min(pad.len, d * 2)], @tagName(e.r), e.n orelse "" });
            };
        };
        for (n.kids.items) |k| dumpAxNode(t, k, d);
    }

    /// A node id from a JS number: NaN, infinities and values outside i64
    /// (which @intFromFloat would panic on) name no node (render.js counts
    /// up from 1, with 0 and -1 for the window's nodes).
    pub fn idOf(x: f64) i64 {
        if (!std.math.isFinite(x) or x <= -0x1p63 or x >= 0x1p63) return std.math.minInt(i64);
        return @intFromFloat(x);
    }

    /// A node id from an op, or null when it isn't one (`apply` skips it).
    fn num(v: std.json.Value) ?i64 {
        return switch (v) {
            .integer => |i| i,
            .float => |x| if (idOf(x) == std.math.minInt(i64)) null else idOf(x),
            else => null,
        };
    }

    fn create(t: *Tree, id: i64, kind: Kind) !void {
        if (t.nodes.get(id) != null) t.destroy(id);
        const n = try t.node_pool.create();
        // From a blank copied whole, then the fields: assigning the literal
        // zero-fills the node (1.3 KB) with compiler-rt's memset, a byte at
        // a time (a third of stamping a row); memcpy moves words.
        const blank = comptime blk: {
            var b: Node = .{ .id = 0, .kind = .view, .yn = undefined, .arena = undefined, .tree = undefined };
            b.arena = .{ .child_allocator = undefined, .state = .{} };
            break :blk b;
        };
        @memcpy(std.mem.asBytes(n), std.mem.asBytes(&blank));
        n.id = id;
        t.next_instance += 1;
        n.instance = t.next_instance;
        n.kind = kind;
        n.yn = yg.YGNodeNewWithConfig(t.config);
        n.arena = .init(t.gpa);
        n.tree = t;
        errdefer {
            yg.YGNodeFree(n.yn);
            n.arena.deinit();
            t.node_pool.destroy(n);
        }
        yg.YGNodeSetContext(n.yn, n);
        // A native button (kind button): measured by its label (props.runs),
        // its baseline the label's, centered as a field's line.
        if (kind == .text or kind == .input or kind == .textarea or kind == .select or kind == .image or kind == .button) {
            yg.YGNodeSetMeasureFunc(n.yn, measureFn);
        }
        if (kind == .text or kind == .input or kind == .select or kind == .button) yg.YGNodeSetBaselineFunc(n.yn, baselineFn);
        try t.nodes.put(id, n);
    }

    pub fn destroy(t: *Tree, id: i64) void {
        t.dropAx(id);
        const n = t.nodes.get(id) orelse return;
        t.dirty = true;
        t.paint_dirty = true;
        _ = t.nodes.remove(id);
        t.deleted_nodes += 1;
        if (n.parent) |p| {
            for (p.kids.items, 0..) |k, i| if (k == n) {
                _ = p.kids.orderedRemove(i);
                break;
            };
            yg.YGNodeRemoveChild(p.yn, n.yn);
            // A box that lost its label drops its minimum (one left with
            // only a label gains one).
            if (p.kind != .text) growBoxMinWidth(t, p);
        }
        // Removing the first child repeatedly shifts Yoga's vector on
        // every iteration: quadratic work for a large list. Detach once.
        yg.YGNodeRemoveAllChildren(n.yn);
        for (n.kids.items) |k| k.parent = null;
        if (t.root == n) t.root = null;
        // Children the tree stamped itself: nothing else names them.
        // (Detached above: destroying one doesn't touch `n.kids`.)
        for (n.kids.items) |k| if (k.stamp_owned) t.destroy(k.id);
        freeNode(t, n);
    }

    /// A canvas node's program as numbers (host.canvas: decodeCanvas), kept
    /// in an arena of its own, outside its props.
    pub fn setCanvas(t: *Tree, id: i64, nums: []const f64, strs: []const []const u8) !bool {
        const n = t.nodes.get(id) orelse return false;
        if (n.canvas_zig) return true; // the app's Zig draws it
        const arena = n.canvas_arena orelse blk: {
            const ar = try t.gpa.create(std.heap.ArenaAllocator);
            ar.* = .init(t.gpa);
            n.canvas_arena = ar;
            break :blk ar;
        };
        n.canvas = null; // its old program is in the arena reset below
        // A game redraws each frame: keep a frame's worth, not a peak's.
        _ = arena.reset(.{ .retain_with_limit = 1 << 20 });
        n.canvas = try decodeCanvas(arena.allocator(), nums, strs);
        n.canvas_from_props = false;
        t.paint_dirty = true;
        if (t.on_canvas) |cb| cb(t.measure_ctx, n);
        return true;
    }

    /// A program from the app's Zig code (canvas.zig): `cmds` are in
    /// `arena`, whose memory the node takes; `arena` gets the memory of the
    /// node's last program back (the two arenas swap their contents, each
    /// struct staying with its owner), for the next program to reuse. From
    /// now on the page's recordings don't replace it (releaseCanvas).
    /// False: no canvas with this id (or no memory for its arena).
    pub fn commitCanvas(t: *Tree, id: i64, cmds: []const CanvasCmd, arena: *std.heap.ArenaAllocator) bool {
        const n = t.nodes.get(id) orelse return false;
        if (n.kind != .canvas) return false;
        const mine = n.canvas_arena orelse blk: {
            const ar = t.gpa.create(std.heap.ArenaAllocator) catch return false;
            ar.* = .init(t.gpa);
            n.canvas_arena = ar;
            break :blk ar;
        };
        std.mem.swap(std.heap.ArenaAllocator, mine, arena);
        n.canvas = cmds;
        n.canvas_from_props = false;
        n.canvas_zig = true;
        t.paint_dirty = true;
        if (t.on_canvas) |cb| cb(t.measure_ctx, n);
        return true;
    }

    /// The page draws node `id` again (its next recording replaces the
    /// Zig program).
    pub fn releaseCanvas(t: *Tree, id: i64) void {
        const n = t.nodes.get(id) orelse return;
        n.canvas_zig = false;
    }

    /// The canvas node whose element has this id attribute, if any.
    pub fn canvasByEid(t: *Tree, eid: []const u8) ?*Node {
        const id = t.canvas_eids.get(eid) orelse return null;
        const n = t.nodes.get(id) orelse return null;
        return if (n.kind == .canvas) n else null;
    }

    pub fn noteCanvasEid(t: *Tree, id: i64, eid: []const u8) void {
        if (t.canvas_eids.get(eid)) |have| if (have == id) return;
        t.forgetCanvasEid(id);
        if (eid.len == 0) return;
        if (t.canvas_eids.getEntry(eid)) |e| {
            e.value_ptr.* = id;
            return;
        }
        const key = t.gpa.dupe(u8, eid) catch return;
        t.canvas_eids.put(t.gpa, key, id) catch t.gpa.free(key);
    }

    fn forgetCanvasEid(t: *Tree, id: i64) void {
        var it = t.canvas_eids.iterator();
        while (it.next()) |e| if (e.value_ptr.* == id) {
            const key = e.key_ptr.*;
            t.canvas_eids.removeByPtr(e.key_ptr);
            t.gpa.free(key);
            return;
        };
    }

    /// tx, ty, sc, rot, op as given (null: unset): drawing and frames only
    /// (translate moves a box after layout), no Yoga style.
    fn setPaint(t: *Tree, n: *Node, v: []const std.json.Value) void {
        t.setPaintValues(n, .{ numF(v[0]), numF(v[1]), numF(v[2]), numF(v[3]), numF(v[4]) });
    }

    /// The "x" channel as numbers (host.paint): entries of [code, node id,
    /// count, count values], one after another. Code 1: a node's tx, ty,
    /// sc, rot, op (5 values, NaN for unset), as the "x" op. An entry with
    /// another code (or fewer values than its code needs) is skipped by its
    /// count, so new codes (a 2D matrix) can come without breaking readers.
    pub fn applyPaint(t: *Tree, nums: []const f64) void {
        var i: usize = 0;
        while (i + 3 <= nums.len) {
            const count_f = nums[i + 2];
            if (!(count_f >= 0) or count_f > @as(f64, @floatFromInt(nums.len - i - 3))) break;
            const count: usize = @intFromFloat(count_f);
            const v = nums[i + 3 .. i + 3 + count];
            if (nums[i] == 1 and count >= 5) if (t.nodes.get(idOf(nums[i + 1]))) |n| {
                t.setPaintValues(n, .{ finiteF(v[0]), finiteF(v[1]), finiteF(v[2]), finiteF(v[3]), finiteF(v[4]) });
            };
            i += 3 + count;
        }
        t.dirty = true;
    }

    fn finiteF(x: f64) ?f32 {
        return if (std.math.isFinite(x) and @abs(x) < 1e30) @floatCast(x) else null;
    }

    fn setPaintValues(t: *Tree, n: *Node, v: [5]?f32) void {
        n.props.tx = v[0];
        n.props.ty = v[1];
        n.props.sc = v[2];
        n.props.rot = v[3];
        n.props.op = v[4];
        // Frames are placed again with the new translation (Yoga has
        // nothing to lay out again).
        t.dirty = true;
        t.paint_dirty = true;
        if (t.on_paint) |cb| cb(t.measure_ctx, n);
    }

    fn numF(v: std.json.Value) ?f32 {
        return switch (v) {
            .integer => |i| @floatFromInt(i),
            // Past f32's range it would be inf: none, as finiteF.
            .float => |f| finiteF(f),
            else => null,
        };
    }

    /// Record a native edit without setting pending_value or moving the
    /// control cursor. Replaces the previous allocation on every edit.
    pub fn acceptUiValue(t: *Tree, id: i64, value: []const u8) !void {
        const n = t.get(id) orelse return error.UnknownNode;
        if (n.kind != .input and n.kind != .textarea and n.kind != .select) return error.InvalidField;
        const owned = try t.gpa.dupe(u8, value);
        if (n.ui_value) |old| t.gpa.free(old);
        n.ui_value = owned;
        n.props.val = owned;
        n.pending_value = null;
    }

    /// A mounted .oriel view with media blocks: `refresh` switches it to
    /// the variant the window matches (ui.zig), `mask` the one it shows.
    /// A mounted .oriel view with blocks: the ones it shows (`mask`), and
    /// the app's states that are on (ui.View.setState).
    /// A mounted view's look for one of its nodes as `look_focus` and
    /// `look_hover` have it now (ui.View's @when (focus) and (hover)
    /// blocks): false when the view says nothing of that node.
    pub const MediaView = struct {
        base: i64,
        refresh: *const fn (t: *Tree, base: i64, shown: u64, states: u64) anyerror!u64,
        mask: u64,
        states: u64 = 0,
        look: ?*const fn (t: *Tree, base: i64, id: i64) anyerror!bool = null,
    };

    /// Node `id` takes (`on`) or loses the visible focus: its view's focus
    /// look, if it has one (false: the platform's ring is its).
    pub fn focusLook(t: *Tree, id: i64, on: bool) !bool {
        if (on) t.look_focus = id else if (t.look_focus == id) t.look_focus = 0;
        return t.lookOf(id);
    }

    /// The nodes under the pointer (the hovered one and the ones around
    /// it, as CSS's :hover): the looks of those that start or stop being.
    pub fn setHovered(t: *Tree, ids: []const i64) !void {
        var old = t.look_hover;
        defer old.deinit(t.gpa);
        t.look_hover = .empty;
        for (ids) |id| try t.look_hover.put(t.gpa, id, {});
        var it = old.keyIterator();
        while (it.next()) |id| if (!t.look_hover.contains(id.*)) {
            _ = try t.lookOf(id.*);
        };
        for (ids) |id| if (!old.contains(id)) {
            _ = try t.lookOf(id);
        };
    }

    /// Node `id` and the nodes around it, innermost first, up to `out.len`.
    pub fn chainOf(t: *Tree, id: i64, out: []i64) []i64 {
        var len: usize = 0;
        var node = t.get(id);
        while (node) |n| : (node = n.parent) {
            if (len == out.len) break;
            out[len] = n.id;
            len += 1;
        }
        return out[0..len];
    }

    pub fn isHovered(t: *const Tree, id: i64) bool {
        return t.look_hover.contains(id);
    }

    fn lookOf(t: *Tree, id: i64) !bool {
        const n = t.get(id) orelse return false;
        if (n.ui_template == null) return false;
        for (t.media_views.items) |v| if (v.base == n.ui_base) {
            const f = v.look orelse return false;
            return f(t, v.base, id);
        };
        return false;
    }

    /// Node `id` has a view look for the focus.
    pub fn hasLook(t: *const Tree, n: *const Node) bool {
        if (n.ui_template == null) return false;
        for (t.media_views.items) |v| if (v.base == n.ui_base) return v.look != null;
        return false;
    }

    /// Remember a mounted view with media blocks (once per base).
    pub fn addMediaView(t: *Tree, view: MediaView) !void {
        for (t.media_views.items) |*v| if (v.base == view.base) {
            v.* = view;
            return;
        };
        try t.media_views.append(t.gpa, view);
    }

    /// The window's width or color scheme changed: each view to the variant
    /// it matches now (views no longer in the tree are forgotten).
    pub fn refreshMedia(t: *Tree) !void {
        var i: usize = 0;
        while (i < t.media_views.items.len) {
            const v = &t.media_views.items[i];
            if (t.get(v.base) == null) {
                _ = t.media_views.swapRemove(i);
                continue;
            }
            v.mask = try v.refresh(t, v.base, v.mask, v.states);
            i += 1;
        }
    }

    pub const Bound = enum { tip, label };

    /// Set a node's tooltip or accessible label to a copy of `value` (an
    /// .oriel `{binding}`); no change when it already says that. A native
    /// widget's backend hears of a new label.
    pub fn setBound(t: *Tree, id: i64, which: Bound, value: []const u8) !void {
        if (value.len > max_ui_string_bytes) return error.UiPropsTooLarge;
        const n = t.get(id) orelse return error.UnknownNode;
        const slot = switch (which) {
            .tip => &n.bound_tip,
            .label => &n.bound_label,
        };
        const current = switch (which) {
            .tip => n.props.tip,
            .label => n.props.al,
        };
        if (current) |c| if (slot.* != null and std.mem.eql(u8, c, value)) return;
        // Everything that can fail first, then the change: a failure leaves
        // the node and the backend as they were (and a retry tries again).
        const owned = try t.gpa.dupe(u8, value);
        errdefer t.gpa.free(owned);
        var props = n.props;
        switch (which) {
            .tip => props.tip = owned,
            .label => props.al = owned,
        }
        const notify = which == .label and n.kind != .view and n.kind != .text and t.on_props != null;
        var budget: UiBudget = .{};
        try validateUiValue(Props, props, &budget);
        const wire = if (notify) try t.uiWireProps(props) else .null;
        defer {
            if (notify) t.ui_wire_busy = false;
        }
        if (slot.*) |old| t.gpa.free(old);
        slot.* = owned;
        n.props = props;
        if (notify) t.on_props.?(t.measure_ctx, n, wire);
    }

    /// Initialization only: reserve the largest dynamic property payload
    /// this node will accept. Growing a live buffer copies its owned data.
    pub fn reserveUiProps(t: *Tree, id: i64, capacity: usize) !void {
        const n = t.get(id) orelse return error.UnknownNode;
        if (capacity == 0 or capacity > max_ui_props_bytes) return error.UiPropsTooLarge;
        try t.prepareUiWire();
        if (n.ui_props_storage) |storage| if (storage.capacity >= capacity) return;
        var budget: UiBudget = .{};
        try validateUiValue(Props, n.props, &budget);
        const pending_from_value = if (n.pending_value) |pending| if (n.props.val) |value| pending.ptr == value.ptr and pending.len == value.len else false else false;
        const pending_bytes = if (pending_from_value or n.pending_value == null) 0 else n.pending_value.?.len;
        if (pending_bytes > max_ui_string_bytes or pending_bytes > max_ui_props_bytes - budget.bytes) return error.UiPropsTooLarge;
        const aligned_capacity = std.mem.alignForward(usize, @max(capacity, budget.bytes + pending_bytes), @alignOf(Props));
        const bytes = try t.gpa.alignedAlloc(u8, .of(Props), aligned_capacity * 2);
        errdefer t.gpa.free(bytes);
        var fixed = std.heap.FixedBufferAllocator.init(bytes[0..aligned_capacity]);
        const owned = cloneUiValue(Props, fixed.allocator(), n.props) catch return error.UiPropsCapacityExceeded;
        const pending = if (pending_from_value) owned.val else if (n.pending_value) |v| fixed.allocator().dupe(u8, v) catch return error.UiPropsCapacityExceeded else null;
        const old = n.ui_props_storage;
        n.ui_props_storage = .{ .bytes = bytes, .capacity = aligned_capacity };
        t.dropTextOverride(n);
        n.props = owned;
        n.pending_value = pending;
        if (n.ui_value) |v| t.gpa.free(v);
        n.ui_value = null;
        if (!n.canvas_from_props) _ = n.arena.reset(.free_all);
        if (old) |storage| t.gpa.free(storage.bytes);
    }

    pub fn prepareUiWire(t: *Tree) !void {
        if (t.on_props != null and t.props_need_value and t.ui_wire_buffer == null) {
            t.ui_wire_buffer = try t.gpa.alignedAlloc(u8, .of(std.json.Value), max_ui_wire_bytes);
        }
    }

    fn uiWireProps(t: *Tree, props: Props) !std.json.Value {
        if (t.on_props == null or !t.props_need_value) return .null;
        if (t.ui_wire_busy) return error.ReentrantUiProps;
        const buffer = t.ui_wire_buffer orelse return error.UiPropsNotPrepared;
        // Managed JSON arrays retain their allocator: its context must
        // remain alive for the entire backend callback.
        t.ui_wire_allocator = .init(buffer);
        const value = uiWireValue(Props, t.ui_wire_allocator.allocator(), props) catch return error.UiWireCapacityExceeded;
        t.ui_wire_busy = true;
        return value;
    }

    fn notifyUiProps(t: *Tree, n: *Node) !void {
        const cb = t.on_props orelse return;
        var budget: UiBudget = .{};
        try validateUiValue(Props, n.props, &budget);
        const value = try t.uiWireProps(n.props);
        defer t.ui_wire_busy = false;
        cb(t.measure_ctx, n, value);
    }

    /// Supply a picture without putting its data URI in UI properties. A
    /// short, versioned asset key lets every platform use its normal decoder.
    /// The node owns a copy; replacement failure preserves the old picture.
    pub fn setImageData(t: *Tree, id: i64, bytes: ?[]const u8) !void {
        const n = t.get(id) orelse return error.UnknownNode;
        if (n.kind != .image) return error.NotImage;
        if (bytes) |data| if (data.len > max_ui_image_bytes) return error.UiImageTooLarge;
        const generation = std.math.add(u64, n.ui_image_generation, 1) catch return error.ImageGenerationExhausted;
        const owned = if (bytes) |data| try t.gpa.dupe(u8, data) else null;
        errdefer if (owned) |data| t.gpa.free(data);
        var key: [96]u8 = undefined;
        var props = n.props;
        props.src = if (bytes != null) try std.fmt.bufPrint(&key, "__oriel_image/{d}/{d}", .{ id, generation }) else null;
        const old_data = n.ui_image_data;
        const old_generation = n.ui_image_generation;
        // The synchronous backend callback must see the new bytes.
        n.ui_image_data = owned;
        n.ui_image_generation = generation;
        errdefer {
            n.ui_image_data = old_data;
            n.ui_image_generation = old_generation;
        }
        try t.updateUiProps(id, props);
        if (old_data) |data| t.gpa.free(data);
    }

    /// Resolve only this node's current key; old keys cannot serve a newer
    /// picture after asynchronous loading or a backend cache lookup.
    pub fn imageData(t: *Tree, path: []const u8) ?[]const u8 {
        const prefix = "__oriel_image/";
        if (!std.mem.startsWith(u8, path, prefix)) return null;
        var parts = std.mem.splitScalar(u8, path[prefix.len..], '/');
        const id = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
        const generation = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
        if (parts.next() != null) return null;
        const n = t.get(id) orelse return null;
        if (n.ui_image_generation != generation) return null;
        return n.ui_image_data;
    }

    /// Scalar patches retain current slices. New slices are copied into
    /// reserved scratch, then committed; failure leaves the old node intact.
    pub fn updateUiProps(t: *Tree, id: i64, props: Props) !void {
        const n = t.get(id) orelse return error.UnknownNode;
        var budget: UiBudget = .{};
        try validateUiValue(Props, props, &budget);
        const replaces_edit = if (n.ui_value) |edit| if (props.val) |value| value.ptr != edit.ptr or value.len != edit.len else true else false;
        const reuse = !replaces_edit and borrowsUiValue(Props, props, n.props);
        var owned = props;
        var pending = props.val orelse n.pending_value;
        if (!reuse) {
            const storage = n.ui_props_storage orelse return error.UiPropsNotPrepared;
            var fixed = std.heap.FixedBufferAllocator.init(storage.scratch());
            owned = cloneUiValue(Props, fixed.allocator(), props) catch return error.UiPropsCapacityExceeded;
            pending = owned.val orelse if (n.pending_value) |v| fixed.allocator().dupe(u8, v) catch return error.UiPropsCapacityExceeded else null;
        }
        const value = try t.uiWireProps(owned);
        defer t.ui_wire_busy = false;
        if (!reuse) {
            t.dropTextOverride(n);
            if (n.ui_value) |v| t.gpa.free(v);
            n.ui_value = null;
            n.ui_props_storage.?.active ^= 1;
            _ = n.arena.reset(.free_all);
        }
        n.props = owned;
        n.pending_value = pending;
        n.measured_text_size = null;
        n.baseline = std.math.nan(f32);
        if (n.kind == .view) yg.YGNodeSetBaselineFunc(n.yn, if (owned.blb != null) baselineFn else null);
        if (!n.canvas_zig and n.canvas_from_props) n.canvas = null;
        styleYoga(n);
        if (t.on_props) |cb| cb(t.measure_ctx, n, value);
        wordMinWidth(t, n);
        for (n.kids.items) |k| wordMinWidth(t, k);
        if (growBoxOf(n)) |box| wordMinWidth(t, box);
        if (yg.YGNodeHasMeasureFunc(n.yn)) yg.YGNodeMarkDirty(n.yn);
        t.syncAxState(n);
        t.dirty = true;
    }

    fn setProps(t: *Tree, n: *Node, value: std.json.Value) !void {
        // A value the backend hasn't taken yet lives in the arena reset
        // below: keep a copy, or it would point into reused memory when the
        // new props carry no `val` (fields send it only when it changed).
        const unconsumed: ?[]u8 = if (n.pending_value) |v| try t.gpa.dupe(u8, v) else null;
        defer if (unconsumed) |u| t.gpa.free(u);
        n.pending_value = null;
        n.measured_text_size = null;
        // New props, maybe a new font: the backend measures the baseline again.
        n.baseline = std.math.nan(f32);
        t.dropTextOverride(n);
        // Keep a little for the next props, not an old <img> data: URI's megabytes.
        _ = n.arena.reset(.{ .retain_with_limit = 64 * 1024 });
        // The old props' slices are gone with the reset: the new ones (or
        // none, if they don't parse) replace them before anything reads them.
        const a = n.arena.allocator();
        // Parsed from the ops' JSON into the node's arena (the ops arena goes
        // away): std.json copies strings and slices; Dims hold no pointers.
        n.props = std.json.parseFromValueLeaky(Props, a, value, .{ .ignore_unknown_fields = true }) catch |err| blk: {
            log.warn("node {d}: bad props ({s})", .{ n.id, @errorName(err) });
            break :blk .{};
        };
        if (n.ui_value) |old| t.gpa.free(old);
        n.ui_value = null;
        // A box with its own baseline (blb: a macOS checkbox) says it.
        if (n.kind == .view) yg.YGNodeSetBaselineFunc(n.yn, if (n.props.blb != null) baselineFn else null);
        if (n.props.val) |v| {
            n.pending_value = v;
        } else if (unconsumed) |u| {
            n.pending_value = try a.dupe(u8, u);
        }
        // A canvas's drawing program in its props (its arena holds the
        // strings); one host.canvas sent stays (it isn't in the props).
        if (n.kind == .canvas and value == .object) if (value.object.get("eid")) |eid| if (eid == .string) t.noteCanvasEid(n.id, eid.string);
        if (n.canvas_zig) {
            // The app's Zig draws it: its program stays.
        } else {
            if (n.canvas_from_props) n.canvas = null;
            if (value == .object) if (value.object.get("cv")) |cv| {
                if (parseCanvasCmds(a, cv)) |cmds| {
                    n.canvas = cmds;
                    n.canvas_from_props = true;
                } else |err| log.warn("node {d}: bad canvas ops ({s})", .{ n.id, @errorName(err) });
            };
        }
        styleYoga(n);
        // The props as sent, valid during the call (the ops arena).
        if (t.on_props) |cb| cb(t.measure_ctx, n, value);
        // After the backend saw the new props (GTK drops its cached size).
        wordMinWidth(t, n);
        // A row or a column now: its text items' min width follows.
        for (n.kids.items) |k| wordMinWidth(t, k);
        // A label's new font or text: the growing box around it follows.
        if (growBoxOf(n)) |box| wordMinWidth(t, box);
        if (yg.YGNodeHasMeasureFunc(n.yn)) yg.YGNodeMarkDirty(n.yn);
    }

    fn isAncestorOrSelf(k: *const Node, n: *const Node) bool {
        var p: ?*const Node = n;
        while (p) |x| : (p = x.parent) if (x == k) return true;
        return false;
    }

    fn setKids(t: *Tree, n: *Node, ids: []const std.json.Value) !void {
        const Ids = struct {
            values: []const std.json.Value,
            fn len(x: @This()) usize {
                return x.values.len;
            }
            fn at(x: @This(), i: usize) ?i64 {
                return num(x.values[i]);
            }
        };
        try t.attachKids(n, Ids{ .values = ids });
    }

    /// Make `ids` (len()/at(i)) `n`'s children, in order. Old children the
    /// tree stamped itself that aren't among them go (nothing else names them).
    fn attachKids(t: *Tree, n: *Node, ids: anytype) !void {
        try n.kids.ensureTotalCapacity(t.gpa, ids.len());
        t.dirty = true;
        t.paint_dirty = true;
        var stale: std.ArrayList(i64) = .empty;
        defer stale.deinit(t.gpa);
        for (n.kids.items) |k| if (k.stamp_owned) try stale.append(t.gpa, k.id);
        yg.YGNodeRemoveAllChildren(n.yn);
        for (n.kids.items) |k| k.parent = null;
        n.kids.clearRetainingCapacity();
        defer for (stale.items) |id| if (t.nodes.get(id)) |k| if (k.parent == null) t.destroy(id);
        for (0..ids.len()) |at| {
            const k = t.nodes.get(ids.at(at) orelse continue) orelse continue;
            // `n` itself or one of its ancestors as a child would make a
            // cycle (layout and paint would recurse forever).
            if (isAncestorOrSelf(k, n)) continue;
            if (k.parent) |old| {
                for (old.kids.items, 0..) |x, i| if (x == k) {
                    _ = old.kids.orderedRemove(i);
                    break;
                };
                yg.YGNodeRemoveChild(old.yn, k.yn);
                if (old.kind != .text) growBoxMinWidth(t, old);
            }
            if (yg.YGNodeHasMeasureFunc(n.yn)) {
                // A measured leaf can't have children: `k` is left detached
                // (not pointing at a parent that no longer lists it).
                k.parent = null;
                continue;
            }
            yg.YGNodeInsertChild(n.yn, k.yn, yg.YGNodeGetChildCount(n.yn));
            k.parent = n;
            n.kids.appendAssumeCapacity(k);
            wordMinWidth(t, k);
        }
        // A growing box's minimum comes from its only child (a button's label).
        if (n.kind != .text) wordMinWidth(t, n);
    }

    /// CSS's min-width: auto for a text item in a flex row: its longest
    /// word, so the row shrinks its other items (a slider) rather than
    /// breaking a label mid-word ("Rang/e"). Yoga has no min-content: the
    /// text's unwrapped width (the backend's measure), all of it for one
    /// word, else the longest word's share of the characters with a margin
    /// (never more than the whole). Not in a column, nor when the page sets
    /// min-width.
    fn wordMinWidth(t: *Tree, k: *Node) void {
        if (k.kind != .text) return growBoxMinWidth(t, k);
        unfreeze(k);
        k.grow_min = std.math.nan(f32);
        wrapBasis(t, k);
        if (k.props.minw != null) return;
        const in_row = if (k.parent) |p| std.mem.startsWith(u8, p.props.fd orelse "column", "row") else false;
        // A growing item (flex: 1, a segmented control's buttons): CSS
        // shares the room from its 0 basis, so equal buttons stay equal;
        // Yoga would start from this minimum and widen the longer labels.
        // Its minimum waits for the layout (freezeGrowMins).
        const grows = (k.props.fg orelse 0) > 0;
        const word = if (in_row and !k.props.nowrap) textWordWidth(t, k) else null;
        if (word == null or grows) yg.YGNodeStyleSetMinWidth(k.yn, std.math.nan(f32));
        const w = word orelse return;
        const min = ownInset(k) + w;
        if (grows) k.grow_min = min else yg.YGNodeStyleSetMinWidth(k.yn, min);
    }

    /// A text item in a wrapping row starts from its unwrapped width, CSS's
    /// hypothetical main size (max-content), so a label too wide for the
    /// rest of a line goes to the next one, and wraps inside only when it's
    /// wider than a whole line (flex-shrink takes it down to the line).
    /// Yoga measures the basis at the row's width instead: a backend's
    /// wrapped text comes back as wide as its widest line, which may fit
    /// beside the items before it. Not with a width or flex-basis of its
    /// own; back to auto when the row stops wrapping.
    fn wrapBasis(t: *Tree, k: *Node) void {
        const wraps = if (k.parent) |p| p.props.fw != null and std.mem.startsWith(u8, p.props.fd orelse "column", "row") else false;
        if (!wraps or k.props.fb != null or k.props.w != null) {
            // The props' own basis is in place (styleYoga) unless ours was.
            if (k.wrap_basis and k.props.fb == null) yg.YGNodeStyleSetFlexBasisAuto(k.yn);
            k.wrap_basis = false;
            return;
        }
        var out: [2]f32 = .{ 0, 0 };
        t.measure(t.measure_ctx, k, std.math.inf(f32), &out);
        if (!(out[0] > 0) or !std.math.isFinite(out[0])) {
            if (k.wrap_basis) yg.YGNodeStyleSetFlexBasisAuto(k.yn);
            k.wrap_basis = false;
            return;
        }
        yg.YGNodeStyleSetFlexBasis(k.yn, ownInset(k) + out[0]);
        k.wrap_basis = true;
    }

    /// A text node's longest word, as wide as the backend measures it: the
    /// text's unwrapped width, all of it for one word, else the longest
    /// word's share of the characters with a margin (never more than the
    /// whole). Null: no word, or no measure.
    fn textWordWidth(t: *Tree, k: *Node) ?f32 {
        const runs = k.props.runs orelse &.{};
        var total: usize = 0;
        var longest: usize = 0;
        var word: usize = 0;
        for (runs) |r| {
            var it = (std.unicode.Utf8View.init(r.t) catch continue).iterator();
            while (it.nextCodepoint()) |cp| {
                total += 1;
                if (cp == ' ' or cp == '\t' or cp == '\n') {
                    word = 0;
                } else {
                    word += 1;
                    longest = @max(longest, word);
                }
            }
        }
        if (longest == 0) return null;
        var out: [2]f32 = .{ 0, 0 };
        t.measure(t.measure_ctx, k, std.math.inf(f32), &out);
        if (!(out[0] > 0) or !std.math.isFinite(out[0])) return null;
        const share = out[0] * @as(f32, @floatFromInt(longest)) / @as(f32, @floatFromInt(total)) * 1.15;
        return if (longest == total) out[0] else @min(out[0], share);
    }

    /// Yoga's min-width is the border box: a node's own horizontal padding
    /// and border come on top of its content's (a padded label otherwise
    /// wraps its last letters).
    /// What a size set on `k` itself adds for its padding and border:
    /// none when its sizes are content-box (Yoga adds them then).
    fn ownInset(k: *const Node) f32 {
        return if (k.props.cb) 0 else horizontalInset(k);
    }

    fn horizontalInset(k: *const Node) f32 {
        var inset: f32 = 0;
        if (k.props.pad) |pd| inset += (dimPx(pd[1]) orelse 0) + (dimPx(pd[3]) orelse 0);
        if (k.props.bw) |bw| inset += bw[1] + bw[3];
        return inset;
    }

    /// A growing box in a row whose only child is one text node (a
    /// text-only <button> with flex: 1: render.js keeps a box to center its
    /// label): its grow_min is that text's longest word plus the text's and
    /// the box's horizontal padding and border, as for a growing text item.
    fn growBoxMinWidth(t: *Tree, k: *Node) void {
        unfreeze(k);
        k.grow_min = std.math.nan(f32);
        if (k.props.minw != null or !((k.props.fg orelse 0) > 0)) return;
        const in_row = if (k.parent) |p| std.mem.startsWith(u8, p.props.fd orelse "column", "row") else false;
        if (!in_row or k.kids.items.len != 1) return;
        const label = k.kids.items[0];
        if (label.kind != .text or label.props.nowrap or k.props.nowrap) return;
        const w = textWordWidth(t, label) orelse return;
        k.grow_min = ownInset(k) + horizontalInset(label) + w;
    }

    /// The growing box a text node is the only child of (growBoxMinWidth),
    /// whose minimum follows the text.
    fn growBoxOf(n: *const Node) ?*Node {
        const p = n.parent orelse return null;
        if (p.kind == .text or p.kids.items.len != 1 or !((p.props.fg orelse 0) > 0)) return null;
        return p;
    }

    fn sameMin(a: f32, b: f32) bool {
        return a == b or (std.math.isNan(a) and std.math.isNan(b));
    }

    /// Back to sharing the row from its basis (its props' growth, no min).
    fn unfreeze(k: *Node) void {
        if (!k.grow_frozen) return;
        k.grow_frozen = false;
        yg.YGNodeStyleSetFlexGrow(k.yn, k.props.fg orelse 0);
        // The page's own min-width, if it set one since (else none).
        dimNoAuto(k.yn, k.props.minw, yg.YGNodeStyleSetMinWidth, yg.YGNodeStyleSetMinWidthPercent);
    }

    /// Every frozen item under `n` unfrozen, for a new layout (the room
    /// may have grown).
    fn unfreezeAll(n: *Node) void {
        unfreeze(n);
        for (n.kids.items) |k| unfreezeAll(k);
    }

    /// CSS's flexible lengths (§9.7) for growing text items: each shares
    /// the row from its basis, and one whose share comes out narrower than
    /// its longest word is frozen at that width (min-width, no growth)
    /// while the others share the rest. True if one was frozen (the
    /// layout runs again).
    fn freezeGrowMins(n: *Node) bool {
        var any = false;
        if (!n.grow_frozen and n.grow_min > 0 and yg.YGNodeLayoutGetWidth(n.yn) + 0.5 < n.grow_min) {
            n.grow_frozen = true;
            yg.YGNodeStyleSetMinWidth(n.yn, n.grow_min);
            yg.YGNodeStyleSetFlexGrow(n.yn, 0);
            any = true;
        }
        for (n.kids.items) |k| {
            if (freezeGrowMins(k)) any = true;
        }
        return any;
    }

    // -----------------------------------------------------------------
    // Layout

    /// Levels of nesting laid out and drawn (an HTML parser's limit too):
    /// the walks below (Yoga's, place, paint, hit) recurse once per level,
    /// so a deeper page would overflow the UI thread's stack.
    pub const max_depth = 512;

    /// Children deeper than max_depth detached (still in `nodes`: the
    /// page names them; just not laid out or drawn). Iterative, on a stack
    /// of max_depth frames (the walk never goes deeper): nothing to
    /// allocate, so it can't fail and leave a deep tree to the recursive
    /// walks.
    fn capDepth(root: *Node) void {
        const At = struct { n: *Node, next: usize };
        var stack: [max_depth]At = undefined;
        stack[0] = .{ .n = root, .next = 0 };
        var len: usize = 1; // the top's depth
        while (len > 0) {
            const at = &stack[len - 1];
            if (len >= max_depth) {
                if (at.n.kids.items.len > 0) {
                    yg.YGNodeRemoveAllChildren(at.n.yn);
                    for (at.n.kids.items) |k| k.parent = null;
                    at.n.kids.clearRetainingCapacity();
                }
                len -= 1;
                continue;
            }
            if (at.next == at.n.kids.items.len) {
                len -= 1;
                continue;
            }
            stack[len] = .{ .n = at.n.kids.items[at.next], .next = 0 };
            at.next += 1;
            len += 1;
        }
    }

    pub fn layout(t: *Tree) void {
        t.settleTexts();
        const root = t.root orelse return;
        capDepth(root);
        yg.YGNodeStyleSetWidth(root.yn, t.width);
        yg.YGNodeStyleSetHeight(root.yn, t.height);
        prof.measures = 0;
        prof.measure_ms = 0;
        const y0 = prof.now();
        unfreezeAll(root);
        yg.YGNodeCalculateLayout(root.yn, t.width, t.height, yg.YGDirectionLTR);
        // Growing labels narrower than their longest word: frozen at it,
        // the others share the rest (a few rounds: freezing one can
        // narrow the others).
        // And calc() sizes put to px against their container's laid-out
        // size (Yoga has no calc): again when that size changed.
        var rounds: usize = 0;
        while (rounds < 4) : (rounds += 1) {
            const calcs = resolveCalcs(root);
            const frozen = freezeGrowMins(root);
            if (!calcs and !frozen) break;
            yg.YGNodeCalculateLayout(root.yn, t.width, t.height, yg.YGDirectionLTR);
        }
        prof.report("yoga {d:.2}, {d} measures {d:.2}", .{ prof.now() - y0, prof.measures, prof.measure_ms });
        // Tables need the first pass's widths, then fix their cells' widths
        // and lay out again (every layout: a cell's content may have changed).
        if (sizeTables(t, root)) yg.YGNodeCalculateLayout(root.yn, t.width, t.height, yg.YGDirectionLTR);
        // Retained but detached subtrees must not leave native fields at
        // their previous on-screen rectangles. place restores connected nodes.
        var frames = t.nodes.valueIterator();
        while (frames.next()) |node| {
            node.*.frame = .{};
            node.*.clip = .{};
        }
        const window: Rect = .{ .w = t.width, .h = t.height };
        place(root, 0, 0, window, window);
        // Scrollers that overflow (or always show one) keep their
        // scrollbar's room: laid out again with it (a few rounds: the room
        // can make or end an overflow).
        if (t.scrollbar[0] > 0 or t.scrollbar[1] > 0) {
            var r: usize = 0;
            while (r < 3 and t.gutters(root)) : (r += 1) {
                yg.YGNodeCalculateLayout(root.yn, t.width, t.height, yg.YGDirectionLTR);
                place(root, 0, 0, window, window);
            }
        }
        t.dirty = false;
    }

    /// CSS's automatic table layout, for every table under `n`: true if
    /// there was one. A column is as wide as its widest cell (a cell's
    /// natural width: its content's, or its CSS width if wider); a cell
    /// spanning columns widens them evenly if it needs more; the columns
    /// shrink in proportion when they don't fit the room, and grow to a
    /// table's CSS width.
    fn sizeTables(t: *Tree, n: *Node) bool {
        var any = false;
        if (n.props.table != null) {
            sizeTable(t, n) catch {};
            any = true;
        }
        for (n.kids.items) |k| {
            if (sizeTables(t, k)) any = true;
        }
        return any;
    }

    const max_table_cols = 1000;

    fn sizeTable(t: *Tree, table: *Node) !void {
        const gpa = t.gpa;
        const sp = table.props.table orelse 0;
        var rows: std.ArrayList(*Node) = .empty;
        defer rows.deinit(gpa);
        try collectRows(gpa, table, &rows);
        // Natural widths, in row and cell order (for the spanning pass).
        var natural: std.ArrayList(f32) = .empty;
        defer natural.deinit(gpa);
        var cols: std.ArrayList(f32) = .empty;
        defer cols.deinit(gpa);
        for (rows.items) |row| {
            var c: usize = 0;
            for (row.kids.items) |cell| {
                const span = cellSpan(cell) orelse continue;
                if (c + span > max_table_cols) break;
                const w = naturalWidth(cell);
                try natural.append(gpa, w);
                while (cols.items.len < c + span) try cols.append(gpa, 0);
                if (span == 1) cols.items[c] = @max(cols.items[c], w);
                c += span;
            }
        }
        const ncols = cols.items.len;
        if (ncols == 0) return;
        // Spanning cells: more room, shared by the columns they cover.
        var i: usize = 0;
        for (rows.items) |row| {
            var c: usize = 0;
            for (row.kids.items) |cell| {
                const span = cellSpan(cell) orelse continue;
                if (c + span > max_table_cols) break;
                const w = natural.items[i];
                i += 1;
                if (span > 1) {
                    const have = sumCols(cols.items[c .. c + span]) + sp * @as(f32, @floatFromInt(span - 1));
                    if (w > have) for (cols.items[c .. c + span]) |*col| {
                        col.* += (w - have) / @as(f32, @floatFromInt(span));
                    };
                }
                c += span;
            }
        }
        // The room: the table's own width when CSS sets it, else its
        // container's (the table shrinks to its columns up to that).
        const gaps = sp * @as(f32, @floatFromInt(ncols - 1));
        const own = edgesX(table.yn);
        const explicit = if (table.props.w) |d| d == .px or d == .pct else false;
        const room = blk: {
            if (explicit) break :blk yg.YGNodeLayoutGetWidth(table.yn) - own;
            const parent = table.parent orelse break :blk std.math.inf(f32);
            break :blk yg.YGNodeLayoutGetWidth(parent.yn) - edgesX(parent.yn) -
                yg.YGNodeLayoutGetMargin(table.yn, yg.YGEdgeLeft) - yg.YGNodeLayoutGetMargin(table.yn, yg.YGEdgeRight) - own;
        } - gaps;
        const sum = sumCols(cols.items);
        if (std.math.isFinite(room) and room >= 0) {
            if (sum > room and sum > 0) {
                const k = room / sum;
                for (cols.items) |*col| col.* *= k;
            } else if ((explicit or stretched(table)) and sum < room) {
                if (sum > 0) {
                    const k = room / sum;
                    for (cols.items) |*col| col.* *= k;
                } else for (cols.items) |*col| {
                    col.* = room / @as(f32, @floatFromInt(ncols));
                }
            }
        }
        // Each cell as wide as its columns (and the spacing between them).
        for (rows.items) |row| {
            var c: usize = 0;
            for (row.kids.items) |cell| {
                const span = cellSpan(cell) orelse continue;
                if (c + span > max_table_cols) break;
                const w = sumCols(cols.items[c .. c + span]) + sp * @as(f32, @floatFromInt(span - 1));
                yg.YGNodeStyleSetWidth(cell.yn, @max(0, w));
                c += span;
            }
        }
    }

    /// An auto-width table that its flex column stretches (no align-self;
    /// the column's items stretch): as wide as the column, as in a browser,
    /// its columns sharing the room. In a block, or with align-self, it
    /// shrinks to its columns (render.js gives it align-self: flex-start).
    fn stretched(table: *Node) bool {
        if (table.props.as != null) return false;
        const parent = table.parent orelse return false;
        const fd = parent.props.fd orelse "column";
        if (!std.mem.startsWith(u8, fd, "column")) return false;
        const ai = parent.props.ai orelse "stretch";
        return std.mem.eql(u8, ai, "stretch") or std.mem.eql(u8, ai, "normal");
    }

    /// The table's rows, through its row groups (not nested tables').
    fn collectRows(gpa: std.mem.Allocator, n: *Node, rows: *std.ArrayList(*Node)) !void {
        for (n.kids.items) |k| {
            if (k.props.trow) {
                try rows.append(gpa, k);
            } else if (k.props.table == null and k.props.tcell == null) {
                try collectRows(gpa, k, rows);
            }
        }
    }

    fn cellSpan(cell: *Node) ?usize {
        const s = cell.props.tcell orelse return null;
        if (!std.math.isFinite(s)) return 1;
        return @intFromFloat(std.math.clamp(s, 1, max_table_cols));
    }

    /// A cell laid out on its own with no width: its content's width.
    fn naturalWidth(cell: *Node) f32 {
        yg.YGNodeStyleSetWidthAuto(cell.yn);
        yg.YGNodeCalculateLayout(cell.yn, std.math.nan(f32), std.math.nan(f32), yg.YGDirectionLTR);
        var w = yg.YGNodeLayoutGetWidth(cell.yn);
        if (!std.math.isFinite(w)) w = 0;
        if (cell.props.w) |d| if (dimPx(d)) |px| {
            w = @max(w, px);
        };
        return w;
    }

    fn sumCols(cols: []const f32) f32 {
        var s: f32 = 0;
        for (cols) |c| s += c;
        return s;
    }

    /// Left + right padding and borders (a box's frame minus its content).
    /// calc(P% ± Npx) sizes under `n` (width, height, their min and max,
    /// flex-basis) set in px from the container's laid-out content box:
    /// true if one changed (the layout runs again). A height's calc needs
    /// a container with a height of its own, as a percentage does; else
    /// it stays its percentage (Yoga's auto).
    fn resolveCalcs(n: *Node) bool {
        var any = false;
        const p = n.props;
        if (n.parent) |par| if (Dim.isCalc(p.w) or Dim.isCalc(p.h) or Dim.isCalc(p.minw) or Dim.isCalc(p.minh) or
            Dim.isCalc(p.maxw) or Dim.isCalc(p.maxh) or Dim.isCalc(p.fb))
        {
            const y = n.yn;
            const cw = yg.YGNodeLayoutGetWidth(par.yn) - edgesX(par.yn);
            const ch = yg.YGNodeLayoutGetHeight(par.yn) - edgesY(par.yn);
            const definite_h = if (par.props.h) |h| h == .px or h == .pct or h == .calc else par.parent == null;
            const row = std.mem.startsWith(u8, par.props.fd orelse "column", "row");
            if (setCalc(y, p.w, cw, yg.YGNodeStyleGetWidth, yg.YGNodeStyleSetWidth)) any = true;
            if (setCalc(y, p.minw, cw, yg.YGNodeStyleGetMinWidth, yg.YGNodeStyleSetMinWidth)) any = true;
            if (setCalc(y, p.maxw, cw, yg.YGNodeStyleGetMaxWidth, yg.YGNodeStyleSetMaxWidth)) any = true;
            if (definite_h) {
                if (setCalc(y, p.h, ch, yg.YGNodeStyleGetHeight, yg.YGNodeStyleSetHeight)) any = true;
                if (setCalc(y, p.minh, ch, yg.YGNodeStyleGetMinHeight, yg.YGNodeStyleSetMinHeight)) any = true;
                if (setCalc(y, p.maxh, ch, yg.YGNodeStyleGetMaxHeight, yg.YGNodeStyleSetMaxHeight)) any = true;
            }
            // flex-basis: a percentage of the container's main size.
            if (row or definite_h) {
                if (setCalc(y, p.fb, if (row) cw else ch, yg.YGNodeStyleGetFlexBasis, yg.YGNodeStyleSetFlexBasis)) any = true;
            }
        };
        for (n.kids.items) |k| {
            if (resolveCalcs(k)) any = true;
        }
        return any;
    }

    fn setCalc(y: yg.YGNodeRef, d: ?Dim, total: f32, read: anytype, set: anytype) bool {
        const v = d orelse return false;
        if (v != .calc or !std.math.isFinite(total)) return false;
        const px = v.len(@max(0, total));
        const cur = read(y);
        if (cur.unit == yg.YGUnitPoint and @abs(cur.value - px) < 0.01) return false;
        set(y, px);
        return true;
    }

    fn edgesY(y: yg.YGNodeRef) f32 {
        return yg.YGNodeLayoutGetPadding(y, yg.YGEdgeTop) + yg.YGNodeLayoutGetPadding(y, yg.YGEdgeBottom) +
            yg.YGNodeLayoutGetBorder(y, yg.YGEdgeTop) + yg.YGNodeLayoutGetBorder(y, yg.YGEdgeBottom);
    }

    fn edgesX(y: yg.YGNodeRef) f32 {
        return yg.YGNodeLayoutGetPadding(y, yg.YGEdgeLeft) + yg.YGNodeLayoutGetPadding(y, yg.YGEdgeRight) +
            yg.YGNodeLayoutGetBorder(y, yg.YGEdgeLeft) + yg.YGNodeLayoutGetBorder(y, yg.YGEdgeRight);
    }

    /// `view`: the visible box of the nearest scroll container (what a
    /// sticky box sticks to).
    fn place(n: *Node, ox: f32, oy: f32, clip: Rect, view: Rect) void {
        const p = n.props;
        n.frame = .{
            .x = ox + yg.YGNodeLayoutGetLeft(n.yn) + (p.tx orelse 0),
            .y = oy + yg.YGNodeLayoutGetTop(n.yn) + (p.ty orelse 0),
            .w = yg.YGNodeLayoutGetWidth(n.yn),
            .h = yg.YGNodeLayoutGetHeight(n.yn),
        };
        if (p.sticky) |ins| if (n.parent) |parent| stick(&n.frame, ins, view, parent.frame);
        // display: none: nothing of it shows or takes a click. Yoga gives it
        // no size, but backends paint a little past a box (its shadow) and
        // a text laid out at width 0 would still draw, a letter a line.
        n.clip = if (p.none) .{ .x = n.frame.x, .y = n.frame.y } else clip;
        var child_clip = n.clip;
        var child_view = view;
        // Overflow is clipped at the padding box (inside the borders).
        if (p.scroll or p.scrollx or p.clip) child_clip = clip.intersect(n.paddingRect());
        if (p.scroll or p.scrollx) child_view = n.frame;
        if (p.scroll) {
            var bottom: f32 = 0;
            for (n.kids.items) |k| bottom = @max(bottom, overflowBottom(k, 0));
            // From the border box's top to below the bottom padding and
            // border: content_h - frame.h is how far it scrolls.
            n.content_h = bottom + yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeBottom) + yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeBottom);
            const y = std.math.clamp(n.scroll_y, 0, @max(0, n.content_h - n.frame.h));
            if (y != n.scroll_y) n.tree.noteScroll(n);
            n.scroll_y = y;
        }
        if (p.scrollx) {
            var right: f32 = 0;
            for (n.kids.items) |k| right = @max(right, overflowRight(k, 0));
            const pad_r = if (n.tree.inline_end_padding) yg.YGNodeLayoutGetPadding(n.yn, yg.YGEdgeRight) else 0;
            n.content_w = right + pad_r + yg.YGNodeLayoutGetBorder(n.yn, yg.YGEdgeRight);
            const x = std.math.clamp(n.scroll_x, 0, @max(0, n.content_w - n.frame.w));
            if (x != n.scroll_x) n.tree.noteScroll(n);
            n.scroll_x = x;
        }
        const sy = if (p.scroll) n.scroll_y else 0;
        const sx = if (p.scrollx) n.scroll_x else 0;
        for (n.kids.items) |k| place(k, n.frame.x - sx, n.frame.y - sy, child_clip, child_view);
    }

    /// position: sticky: the box stays in the scroll container's view (minus
    /// its insets) as the page scrolls, but never leaves its parent's box.
    fn stick(f: *Rect, ins: [4]?f32, view: Rect, parent: Rect) void {
        if (ins[0]) |top| {
            const want = @min(view.y + top, parent.y + parent.h - f.h);
            if (want > f.y) f.y = want;
        }
        if (ins[2]) |bottom| {
            const want = @max(view.y + view.h - bottom - f.h, parent.y);
            if (want < f.y) f.y = want;
        }
        if (ins[3]) |left| {
            const want = @min(view.x + left, parent.x + parent.w - f.w);
            if (want > f.x) f.x = want;
        }
        if (ins[1]) |right| {
            const want = @max(view.x + view.w - right - f.w, parent.x);
            if (want < f.x) f.x = want;
        }
    }

    /// How far right a node's box reaches, with what overflows it (the
    /// horizontal twin of overflowBottom).
    fn overflowRight(k: *Node, left: f32) f32 {
        const x = left + yg.YGNodeLayoutGetLeft(k.yn);
        var right = x + yg.YGNodeLayoutGetWidth(k.yn) + yg.YGNodeLayoutGetMargin(k.yn, yg.YGEdgeRight);
        if (!k.props.scroll and !k.props.scrollx and !k.props.clip) {
            for (k.kids.items) |c| right = @max(right, overflowRight(c, x));
        }
        return right;
    }

    /// How far down a node's box reaches, with what overflows it (CSS's
    /// scrollable overflow): a page whose body is `height: 100%` still
    /// scrolls its taller content. A box that clips or scrolls keeps its
    /// own overflow. `top`: the parent's top in the scroll container.
    fn overflowBottom(k: *Node, top: f32) f32 {
        const y = top + yg.YGNodeLayoutGetTop(k.yn);
        var bottom = y + yg.YGNodeLayoutGetHeight(k.yn) + yg.YGNodeLayoutGetMargin(k.yn, yg.YGEdgeBottom);
        if (!k.props.scroll and !k.props.scrollx and !k.props.clip) {
            for (k.kids.items) |c| bottom = @max(bottom, overflowBottom(c, y));
        }
        return bottom;
    }

    /// Debugging (ORIEL_NUI_DUMP=1): the laid-out tree on stderr.
    /// ORIEL_NUI_DUMP: the laid-out tree on stderr, a node a line (kind,
    /// id, frame, its first text); ORIEL_NUI_DUMP=props adds each node's
    /// props as JSON (porting a page to .oriel views: what it computed).
    pub fn dump(t: *Tree) void {
        const root = t.root orelse return;
        const props = if (std.c.getenv("ORIEL_NUI_DUMP")) |v| std.mem.eql(u8, std.mem.span(v), "props") else false;
        dumpNode(t.gpa, root, 0, props);
    }

    fn dumpNode(gpa: std.mem.Allocator, n: *Node, depth: usize, props: bool) void {
        var text: []const u8 = "";
        if (n.props.runs) |runs| if (runs.len > 0) {
            text = runs[0].t;
        };
        var pad: [64]u8 = undefined;
        @memset(&pad, ' ');
        std.debug.print("{s}{s}#{d} {d:.0},{d:.0} {d:.0}x{d:.0} \"{s}\"\n", .{ pad[0..@min(depth * 2, 64)], @tagName(n.kind), n.id, n.frame.x, n.frame.y, n.frame.w, n.frame.h, text[0..@min(text.len, 30)] });
        if (props) if (std.json.Stringify.valueAlloc(gpa, n.props, .{ .emit_null_optional_fields = false })) |json| {
            defer gpa.free(json);
            std.debug.print("{s}  {s}\n", .{ pad[0..@min(depth * 2, 64)], json });
        } else |_| {};
        if (depth >= max_walk_depth) return;
        for (n.kids.items) |k| dumpNode(gpa, k, depth + 1, props);
    }

    /// Re-place after a scroll (no new layout).
    pub fn replace(t: *Tree) void {
        const root = t.root orelse return;
        // Retained but detached subtrees must not leave native fields at
        // their previous on-screen rectangles. place restores connected nodes.
        var frames = t.nodes.valueIterator();
        while (frames.next()) |node| {
            node.*.frame = .{};
            node.*.clip = .{};
        }
        const window: Rect = .{ .w = t.width, .h = t.height };
        place(root, 0, 0, window, window);
    }

    /// The deepest node under a point (later siblings on top).
    pub fn hit(t: *Tree, x: f32, y: f32) ?*Node {
        const root = t.root orelse return null;
        return hitIn(root, x, y, true);
    }

    fn hitIn(n: *Node, x: f32, y: f32, inherited: bool) ?*Node {
        const receives = if (n.props.pe) |pe| !std.mem.eql(u8, pe, "none") else inherited;
        if (n.props.vis == false) return null;
        if (!n.clip.contains(x, y)) return null;
        // Topmost first: the paint order backwards.
        var it: PaintIter = .{ .kids = n.kids.items, .reverse = true };
        while (it.next()) |k| if (hitIn(k, x, y, receives)) |h| return h;
        return if (receives and n.frame.contains(x, y) and n.props.root == false) n else null;
    }

    /// Each scroller's scrollbar room as its overflow now asks: true when
    /// one changed (the layout is then done again).
    fn gutters(t: *Tree, n: *Node) bool {
        var changed = false;
        if (n.props.scroll) {
            const want: f32 = if (n.props.sbs or n.content_h > n.frame.h + 0.5) t.scrollbarOf(n) else 0;
            if (want != n.gutter) {
                n.gutter = want;
                setGutter(n);
                changed = true;
            }
        } else if (n.gutter > 0) {
            // No longer a scroller.
            n.gutter = 0;
            setGutter(n);
            changed = true;
        }
        for (n.kids.items) |k| {
            if (t.gutters(k)) changed = true;
        }
        return changed;
    }

    /// A scroller's scrollbar width: its scrollbar-width's (none: 0).
    pub fn scrollbarOf(t: *const Tree, n: *const Node) f32 {
        const w = n.props.sbw orelse return t.scrollbar[0];
        if (std.mem.eql(u8, w, "none")) return 0;
        if (std.mem.eql(u8, w, "thin")) return t.scrollbar[1];
        return t.scrollbar[0];
    }

    /// A scroller's offset changed: the page hears of it (once until it
    /// does).
    pub fn noteScroll(t: *Tree, n: *Node) void {
        if (n.scroll_noted) return;
        t.scrolled.append(t.gpa, n.id) catch return;
        n.scroll_noted = true;
    }

    /// The nearest scroll container around a node (or the node itself).
    pub fn scroller(_: *Tree, start: ?*Node) ?*Node {
        var n = start;
        while (n) |x| : (n = x.parent) if (x.props.scroll and x.content_h > x.frame.h + 0.5) return x;
        return null;
    }

    /// The nearest container that can scroll sideways.
    pub fn scrollerX(_: *Tree, start: ?*Node) ?*Node {
        var n = start;
        while (n) |x| : (n = x.parent) if (x.props.scrollx and x.content_w > x.frame.w + 0.5) return x;
        return null;
    }

    /// Scroll so a node is visible (block: start, end, center, nearest).
    pub fn scrollIntoView(t: *Tree, node: *Node, block: []const u8) void {
        var n: ?*Node = node.parent;
        var target = node.frame;
        while (n) |s| : (n = s.parent) {
            if (!s.props.scroll) continue;
            const want = scrollWant(block, target.y - s.frame.y + s.scroll_y, target.h, s.scroll_y, s.frame.h);
            const y = std.math.clamp(want, 0, @max(0, s.content_h - s.frame.h));
            if (y != s.scroll_y) t.noteScroll(s);
            s.scroll_y = y;
            target = s.frame;
        }
        t.replace();
    }
};

/// Where a scroller scrolls to show a box `top`…`top + h` of its content
/// (scrolled to `scroll_y`, `view_h` tall) at `block`, as
/// scrollIntoView's: "start" (the default), "end", "center", or "nearest"
/// (no scroll if it shows, else the nearer edge; a box taller than the view
/// shows its start).
fn scrollWant(block: []const u8, top: f32, h: f32, scroll_y: f32, view_h: f32) f32 {
    if (std.mem.eql(u8, block, "end")) return top + h - view_h;
    if (std.mem.eql(u8, block, "center")) return top + h / 2 - view_h / 2;
    if (std.mem.eql(u8, block, "nearest")) {
        if (top < scroll_y or h > view_h) return top;
        if (top + h > scroll_y + view_h) return top + h - view_h;
        return scroll_y;
    }
    return top;
}

test "scrollWant: start, end, center, nearest" {
    try std.testing.expectEqual(@as(f32, 500), scrollWant("start", 500, 40, 0, 300));
    try std.testing.expectEqual(@as(f32, 240), scrollWant("end", 500, 40, 0, 300));
    try std.testing.expectEqual(@as(f32, 370), scrollWant("center", 500, 40, 0, 300));
    // Showing: stays. Below: its bottom at the view's. Above: its top.
    try std.testing.expectEqual(@as(f32, 100), scrollWant("nearest", 150, 40, 100, 300));
    try std.testing.expectEqual(@as(f32, 240), scrollWant("nearest", 500, 40, 0, 300));
    try std.testing.expectEqual(@as(f32, 50), scrollWant("nearest", 50, 40, 100, 300));
    try std.testing.expectEqual(@as(f32, 500), scrollWant("nearest", 500, 400, 0, 300));
}

// Yoga's pixel rounding (src/native_ui/yoga/PixelGrid.cpp), for leafOnly:
// the same arithmetic, at a point scale factor of 1.
fn fract1(x: f64) f64 {
    return x - @trunc(x);
}

fn nearly(a: f64, b: f64) bool {
    return @abs(a - b) < 0.0001;
}

fn roundToPixel(value: f64, force_ceil: bool, force_floor: bool) f64 {
    var fractial = fract1(value);
    if (fractial < 0) fractial += 1;
    if (nearly(fractial, 0)) return value - fractial;
    if (nearly(fractial, 1)) return value - fractial + 1;
    if (force_ceil) return value - fractial + 1;
    if (force_floor) return value - fractial;
    return value - fractial + @as(f64, if (!std.math.isNan(fractial) and (fractial > 0.5 or nearly(fractial, 0.5))) 1 else 0);
}

extern fn oriel_yoga_set_layout_width(node: yg.YGNodeRef, width: f32) void;

/// Yoga's rounding pass, for each node: its unrounded absolute left and
/// width (leafOnly starts from them).
export fn oriel_yoga_laid(context: ?*anyopaque, absolute_left: f64, width: f64) void {
    const n: *Node = @ptrCast(@alignCast(context orelse return));
    n.yg_left = absolute_left;
    n.yg_width = width;
}

fn measureFn(node: yg.YGNodeConstRef, width: f32, width_mode: yg.YGMeasureMode, height: f32, height_mode: yg.YGMeasureMode) callconv(.c) yg.YGSize {
    _ = height;
    _ = height_mode;
    const n: *Node = @ptrCast(@alignCast(yg.YGNodeGetContext(node)));
    const max_w: f32 = if (width_mode == yg.YGMeasureModeUndefined or std.math.isNan(width)) std.math.inf(f32) else width;
    var out: [2]f32 = .{ 0, 0 };
    const m0 = prof.now();
    n.tree.measure(n.tree.measure_ctx, n, max_w, &out);
    if (prof.enabled) {
        prof.measure_ms += prof.now() - m0;
        prof.measures += 1;
    }
    // A textarea is `cols` characters wide (about 0.6 em each, plus its
    // padding), as in a browser, not as wide as it may be; stretched in a
    // flex column it still fills it (that width is exact).
    if (n.kind == .textarea and !n.tree.fields_sized) if (n.props.cols) |cols| {
        const fz = n.props.fz orelse 16;
        out[0] = @min(out[0], cols * fz * 0.6 + 8);
    };
    if (width_mode == yg.YGMeasureModeExactly) out[0] = width;
    if (width_mode == yg.YGMeasureModeAtMost and !n.props.mc) {
        if (n.props.fc and n.kind == .text) {
            var natural: [2]f32 = .{ 0, 0 };
            n.tree.measure(n.tree.measure_ctx, n, std.math.inf(f32), &natural);
            if (natural[0] > width) out[0] = width;
        }
        out[0] = @min(out[0], width);
    }
    return .{ .width = out[0], .height = out[1] };
}

/// A text node's first baseline from its top (Yoga's baseline function):
/// its top padding and border plus the backend's (`Node.baseline`), or,
/// from a backend that gives none, the line box's half-leading plus an
/// ascent of 0.9 em (most fonts' 0.85 to 0.95). A field's: its one line
/// of text centered in its content box.
fn baselineFn(node: yg.YGNodeConstRef, width: f32, height: f32) callconv(.c) f32 {
    _ = width;
    const n: *const Node = @ptrCast(@alignCast(yg.YGNodeGetContext(node)));
    const top = yg.YGNodeLayoutGetPadding(@constCast(node), yg.YGEdgeTop) + yg.YGNodeLayoutGetBorder(@constCast(node), yg.YGEdgeTop);
    const fz = n.props.fz orelse 16;
    if (n.kind != .text) {
        if (n.props.blb) |b| return @max(0, height - b);
        // A field (input, select): its text's, one line centered in its
        // content box (as the native control draws it).
        const bottom = yg.YGNodeLayoutGetPadding(@constCast(node), yg.YGEdgeBottom) + yg.YGNodeLayoutGetBorder(@constCast(node), yg.YGEdgeBottom);
        const inner = @max(0, height - top - bottom);
        // The backend's, from the middle (a text field: its font's ascent
        // less half its line), else an estimate from the font size.
        if ((n.kind == .input or n.kind == .select or n.kind == .button) and !std.math.isNan(n.baseline)) return @min(height, top + inner / 2 + n.baseline);
        return @min(height, top + inner / 2 + fz * (0.9 - 1.15 / 2.0));
    }
    if (!std.math.isNan(n.baseline)) return @min(height, top + n.baseline);
    const line = n.props.lh orelse @round(fz * 1.2);
    return @min(height, top + (line - fz * 1.15) / 2 + fz * 0.9);
}

// ---------------------------------------------------------------------------
// CSS → Yoga

/// A scroller's right border in Yoga: its own and the scrollbar's room.
fn setGutter(n: *Node) void {
    yg.YGNodeStyleSetBorder(n.yn, yg.YGEdgeRight, (if (n.props.bw) |bw| bw[1] else 0) + n.gutter);
    // A content-box width is the content's: the room comes out of it (as
    // a browser takes a scrollbar from the content box), not added.
    if (n.props.cb) if (n.props.w) |w| if (w == .px) yg.YGNodeStyleSetWidth(n.yn, @max(0, w.px - n.gutter));
}

fn styleYoga(n: *Node) void {
    applyYogaStyle(n.yn, n.props);
    if (n.gutter > 0) setGutter(n);
}

fn applyYogaStyle(y: yg.YGNodeRef, p: Props) void {
    yg.YGNodeStyleSetFlexDirection(y, flexDir(p.fd));
    yg.YGNodeStyleSetFlexWrap(y, if (p.fw) |w| (if (std.mem.eql(u8, w, "wrap-reverse")) yg.YGWrapWrapReverse else yg.YGWrapWrap) else yg.YGWrapNoWrap);
    yg.YGNodeStyleSetJustifyContent(y, justify(p.jc));
    yg.YGNodeStyleSetAlignItems(y, alignOf(p.ai, yg.YGAlignStretch));
    yg.YGNodeStyleSetAlignSelf(y, alignOf(p.as, yg.YGAlignAuto));
    yg.YGNodeStyleSetAlignContent(y, alignOf(p.ac, yg.YGAlignFlexStart));
    yg.YGNodeStyleSetFlexGrow(y, p.fg orelse 0);
    yg.YGNodeStyleSetFlexShrink(y, p.fs orelse 1);
    dim(y, p.fb, yg.YGNodeStyleSetFlexBasis, yg.YGNodeStyleSetFlexBasisPercent, yg.YGNodeStyleSetFlexBasisAuto);
    dim(y, p.w, yg.YGNodeStyleSetWidth, yg.YGNodeStyleSetWidthPercent, yg.YGNodeStyleSetWidthAuto);
    dim(y, p.h, yg.YGNodeStyleSetHeight, yg.YGNodeStyleSetHeightPercent, yg.YGNodeStyleSetHeightAuto);
    dimNoAuto(y, p.minw, yg.YGNodeStyleSetMinWidth, yg.YGNodeStyleSetMinWidthPercent);
    dimNoAuto(y, p.minh, yg.YGNodeStyleSetMinHeight, yg.YGNodeStyleSetMinHeightPercent);
    dimNoAuto(y, p.maxw, yg.YGNodeStyleSetMaxWidth, yg.YGNodeStyleSetMaxWidthPercent);
    dimNoAuto(y, p.maxh, yg.YGNodeStyleSetMaxHeight, yg.YGNodeStyleSetMaxHeightPercent);
    const edges = [4]yg.YGEdge{ yg.YGEdgeTop, yg.YGEdgeRight, yg.YGEdgeBottom, yg.YGEdgeLeft };
    for (edges, 0..) |e, i| {
        const m: Dim = if (p.m) |mm| mm[i] else .{ .px = 0 };
        switch (m) {
            .px => |v| yg.YGNodeStyleSetMargin(y, e, v),
            .pct => |v| yg.YGNodeStyleSetMarginPercent(y, e, v),
            .calc => |k| yg.YGNodeStyleSetMarginPercent(y, e, k.pct),
            .auto => yg.YGNodeStyleSetMarginAuto(y, e),
            .none => yg.YGNodeStyleSetMargin(y, e, 0),
        }
        const pd: Dim = if (p.pad) |pp| pp[i] else .{ .px = 0 };
        switch (pd) {
            .pct => |v| yg.YGNodeStyleSetPaddingPercent(y, e, v),
            else => yg.YGNodeStyleSetPadding(y, e, dimPx(pd) orelse 0),
        }
        yg.YGNodeStyleSetBorder(y, e, if (p.bw) |bw| bw[i] else 0);
        if (p.ins) |ins| {
            if (ins[i]) |v| switch (v) {
                .px => |x| yg.YGNodeStyleSetPosition(y, e, x),
                .pct => |x| yg.YGNodeStyleSetPositionPercent(y, e, x),
                else => yg.YGNodeStyleSetPositionAuto(y, e),
            } else yg.YGNodeStyleSetPositionAuto(y, e);
        } else if (p.rel) |rel| {
            if (rel[i]) |v| yg.YGNodeStyleSetPosition(y, e, v) else yg.YGNodeStyleSetPositionAuto(y, e);
        } else yg.YGNodeStyleSetPositionAuto(y, e);
    }
    yg.YGNodeStyleSetGap(y, yg.YGGutterRow, p.rg orelse 0);
    yg.YGNodeStyleSetGap(y, yg.YGGutterColumn, p.cg orelse 0);
    yg.YGNodeStyleSetPositionType(y, if (p.pos != null and std.mem.eql(u8, p.pos.?, "absolute")) yg.YGPositionTypeAbsolute else yg.YGPositionTypeRelative);
    yg.YGNodeStyleSetOverflow(y, if (p.scroll or p.scrollx) yg.YGOverflowScroll else if (p.clip) yg.YGOverflowHidden else yg.YGOverflowVisible);
    if (p.ar) |ar| yg.YGNodeStyleSetAspectRatio(y, ar) else yg.YGNodeStyleSetAspectRatio(y, std.math.nan(f32));
    yg.YGNodeStyleSetDisplay(y, if (p.none) yg.YGDisplayNone else yg.YGDisplayFlex);
    // Border-box is Yoga's default: set only what differs from it, or was.
    if (p.cb) {
        yg.YGNodeStyleSetBoxSizing(y, yg.YGBoxSizingContentBox);
    } else if (yg.YGNodeStyleGetBoxSizing(y) != yg.YGBoxSizingBorderBox) {
        yg.YGNodeStyleSetBoxSizing(y, yg.YGBoxSizingBorderBox);
    }
}

fn dimPx(v: Dim) ?f32 {
    return switch (v) {
        .px => |x| x,
        else => null,
    };
}

fn dim(y: yg.YGNodeRef, v: ?Dim, set: anytype, set_pct: anytype, set_auto: anytype) void {
    const d = v orelse return set_auto(y);
    switch (d) {
        .px => |x| set(y, x),
        .pct => |x| set_pct(y, x),
        // Its percentage until the layout puts the container's px to it
        // (Tree.resolveCalcs).
        .calc => |k| set_pct(y, k.pct),
        else => set_auto(y),
    }
}

fn dimNoAuto(y: yg.YGNodeRef, v: ?Dim, set: anytype, set_pct: anytype) void {
    const d = v orelse return set(y, std.math.nan(f32));
    switch (d) {
        .px => |x| set(y, x),
        .pct => |x| set_pct(y, x),
        .calc => |k| set_pct(y, k.pct),
        else => set(y, std.math.nan(f32)),
    }
}

fn flexDir(s: ?[]const u8) yg.YGFlexDirection {
    const v = s orelse return yg.YGFlexDirectionColumn;
    if (std.mem.eql(u8, v, "row")) return yg.YGFlexDirectionRow;
    if (std.mem.eql(u8, v, "row-reverse")) return yg.YGFlexDirectionRowReverse;
    if (std.mem.eql(u8, v, "column-reverse")) return yg.YGFlexDirectionColumnReverse;
    return yg.YGFlexDirectionColumn;
}

fn justify(s: ?[]const u8) yg.YGJustify {
    const v = s orelse return yg.YGJustifyFlexStart;
    if (std.mem.eql(u8, v, "center")) return yg.YGJustifyCenter;
    if (std.mem.eql(u8, v, "flex-end") or std.mem.eql(u8, v, "end") or std.mem.eql(u8, v, "right")) return yg.YGJustifyFlexEnd;
    if (std.mem.eql(u8, v, "space-between")) return yg.YGJustifySpaceBetween;
    if (std.mem.eql(u8, v, "space-around")) return yg.YGJustifySpaceAround;
    if (std.mem.eql(u8, v, "space-evenly")) return yg.YGJustifySpaceEvenly;
    return yg.YGJustifyFlexStart;
}

fn alignOf(s: ?[]const u8, default: yg.YGAlign) yg.YGAlign {
    const v = s orelse return default;
    if (std.mem.eql(u8, v, "center")) return yg.YGAlignCenter;
    if (std.mem.eql(u8, v, "flex-start") or std.mem.eql(u8, v, "start") or std.mem.eql(u8, v, "self-start")) return yg.YGAlignFlexStart;
    if (std.mem.eql(u8, v, "flex-end") or std.mem.eql(u8, v, "end") or std.mem.eql(u8, v, "self-end")) return yg.YGAlignFlexEnd;
    if (std.mem.eql(u8, v, "stretch") or std.mem.eql(u8, v, "normal")) return yg.YGAlignStretch;
    if (std.mem.eql(u8, v, "baseline")) return yg.YGAlignBaseline;
    if (std.mem.eql(u8, v, "space-between")) return yg.YGAlignSpaceBetween;
    if (std.mem.eql(u8, v, "space-around")) return yg.YGAlignSpaceAround;
    if (std.mem.eql(u8, v, "auto")) return yg.YGAlignAuto;
    return default;
}

fn testMeasure(_: *anyopaque, _: *Node, _: f32, out: *[2]f32) void {
    out.* = .{ 10, 10 };
}

test "shared leaf styles own strings and isolate text and general updates" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    const source = try std.testing.allocator.dupe(u8,
        \\{"w":"50%","pad":[1,2,3,4],"fz":18,"runs":[{"t":"","sz":18,"w":700,"c":[255,0,0,1]}]}
    );
    defer std.testing.allocator.free(source);
    try std.testing.expect(try t.defineLeafStyle(1, source));
    @memset(source, 'x');
    try std.testing.expect(try t.createLeaf(10, .text, 1, "first Ω\x00"));
    try std.testing.expect(try t.createLeaf(11, .text, 1, "second"));
    const a = t.get(10).?;
    const b = t.get(11).?;
    try std.testing.expectEqual(@as(f32, 50), a.props.w.?.pct);
    try std.testing.expectEqualStrings("first Ω\x00", a.props.runs.?[0].t);
    try std.testing.expectEqualStrings("second", b.props.runs.?[0].t);
    const width = yg.YGNodeStyleGetWidth(a.yn);
    try std.testing.expectEqual(@as(yg.YGUnit, yg.YGUnitPercent), width.unit);
    try std.testing.expectEqual(@as(f32, 50), width.value);
    try std.testing.expectEqual(@as(f32, 4), yg.YGNodeStyleGetPadding(a.yn, yg.YGEdgeLeft).value);
    try std.testing.expect(yg.YGNodeHasMeasureFunc(a.yn));
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(a)), yg.YGNodeGetContext(a.yn));
    try std.testing.expect(!try t.createLeaf(10, .text, 1, "duplicate"));
    try std.testing.expect(!try t.createLeaf(12, .input, 1, "field"));
    try std.testing.expect(!try t.createLeaf(12, .view, 1, "not text"));
    try std.testing.expect(!try t.createLeaf(12, .text, 99, "missing"));
    try std.testing.expect(try t.updateText(10, "updated"));
    try std.testing.expectEqualStrings("second", b.props.runs.?[0].t);
    try t.apply(
        \\[["p",10,{"w":90,"runs":[{"t":"general","sz":22}]}]]
    );
    try std.testing.expectEqualStrings("general", a.props.runs.?[0].t);
    try std.testing.expectEqual(@as(f32, 22), a.props.runs.?[0].sz);
    try std.testing.expectEqual(@as(f32, 18), b.props.runs.?[0].sz);
    try std.testing.expectEqual(@as(f32, 50), b.props.w.?.pct);
    try std.testing.expectEqual(@as(f32, 90), yg.YGNodeStyleGetWidth(a.yn).value);
    try std.testing.expectEqual(@as(yg.YGUnit, yg.YGUnitPercent), yg.YGNodeStyleGetWidth(b.yn).unit);
    try std.testing.expectEqual(@as(f32, 50), yg.YGNodeStyleGetWidth(b.yn).value);
    try std.testing.expect(try t.defineLeafStyle(2, "{\"w\":8,\"h\":8,\"bg\":{\"color\":[255,0,0,1]}}"));
    try std.testing.expect(try t.createLeaf(12, .view, 2, ""));
    try std.testing.expectEqual(@as(f32, 8), t.get(12).?.props.w.?.px);
    try std.testing.expect(!yg.YGNodeHasMeasureFunc(t.get(12).?.yn));
    try std.testing.expect(!try t.defineLeafStyle(2, "{}"));
}

test "a text changed in place gets its new longest word as min width in a row" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const Context = struct {
        // 10 px a character, unwrapped.
        fn measure(_: *anyopaque, n: *Node, _: f32, out: *[2]f32) void {
            out.* = .{ @floatFromInt(10 * n.props.runs.?[0].t.len), 10 };
        }
    };
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, Context.measure);
    defer t.deinit();
    try t.apply(
        \\[["c",0,"view"],["p",0,{"fd":"row"}],["c",1,"text"],["p",1,{"runs":[{"t":"longword"}]}],["k",0,[1]],["r",0]]
    );
    const n = t.get(1).?;
    try std.testing.expectEqual(@as(f32, 80), yg.YGNodeStyleGetMinWidth(n.yn).value);
    t.layout();
    try std.testing.expect(try t.updateText(1, "1"));
    try std.testing.expectEqual(@as(f32, 10), yg.YGNodeStyleGetMinWidth(n.yn).value);
    try std.testing.expect(t.dirty);
}

test "equal unwrapped text metrics reuse frames but invalidate future wrapping" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const Context = struct {
        epoch: u64 = 1,
        calls: usize = 0,
        fn measure(ctx: *anyopaque, n: *Node, width: f32, out: *[2]f32) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.calls += 1;
            const natural: [2]f32 = .{ if (std.mem.startsWith(u8, n.props.runs.?[0].t, "wide")) 30 else 20, 10 };
            n.measured_text_size = natural;
            n.text_measure_epoch = c.epoch;
            out.* = natural;
            if (!n.props.nowrap and width < natural[0]) {
                out.* = .{ width, if (std.mem.indexOfScalar(u8, n.props.runs.?[0].t, ' ') != null) 30 else 20 };
            }
        }
    };
    var ctx: Context = .{};
    var t = Tree.init(std.testing.allocator, &ctx, Context.measure);
    defer t.deinit();
    t.reuse_text_layout = true;
    try t.apply(
        \\[["c",0,"view"],["p",0,{"fd":"column"}],["c",1,"text"],["p",1,{"runs":[{"t":"aaaa"}]}],["k",0,[1]],["r",0]]
    );
    t.layout();
    const n = t.get(1).?;
    const original = n.frame;
    try std.testing.expect(try t.updateText(1, "a a"));
    try std.testing.expect(!t.dirty);
    try std.testing.expect(t.paint_dirty);
    try std.testing.expectEqualDeep(original, n.frame);
    try std.testing.expect(yg.YGNodeIsDirty(n.yn));
    // The retained frame was valid at the old width. A later narrow layout
    // must measure the new words rather than using Yoga's old text cache.
    t.width = 10;
    t.dirty = true;
    t.layout();
    try std.testing.expectEqual(@as(f32, 30), n.frame.h);
    try std.testing.expect(try t.updateText(1, "bbbb"));
    try std.testing.expect(t.dirty); // equal natural size, but currently wrapped
    t.layout();
    try std.testing.expectEqual(@as(f32, 20), n.frame.h);
    t.width = 800;
    t.dirty = true;
    t.layout();
    ctx.epoch += 1;
    try std.testing.expect(try t.updateText(1, "cccc"));
    try std.testing.expect(t.dirty); // same metrics, changed font context
    t.layout();
    try std.testing.expect(try t.updateText(1, "wide text"));
    try std.testing.expect(t.dirty); // changed intrinsic width
}

test "a video node: a replaced box with its own kind, object-fit and size" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    // render.js: width from CSS, the height from the video's ratio (16:9
    // once its metadata came).
    try t.apply(
        \\[["c",900,"view"],["c",901,"video"],["p",900,{"w":800,"h":600,"ai":"flex-start"}],
        \\["p",901,{"w":320,"ar":1.7777778,"fs":0,"fit":"cover","click":true}],
        \\["k",900,[901]],["r",900]]
    );
    t.layout();
    const v = t.get(901).?;
    try std.testing.expectEqual(Kind.video, v.kind);
    try std.testing.expectEqualStrings("cover", v.props.fit.?);
    const c = v.content();
    try std.testing.expectEqual(@as(f32, 320), c.w);
    try std.testing.expectApproxEqAbs(@as(f32, 180), c.h, 0.5);
    // Its children don't render: a video node is a leaf like an image.
    try t.apply(
        \\[["c",902,"video"],["p",902,{"w":300,"h":150}],["k",900,[901,902]]]
    );
    t.layout();
    try std.testing.expectEqual(@as(f32, 150), t.get(902).?.frame.h);
    try std.testing.expectEqual(Kind.video, std.meta.stringToEnum(Kind, "video").?);
}

test "a node can't become its own descendant" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try t.apply(
        \\[["c",900,"view"],["c",901,"view"],["k",900,[901]],["k",901,[900,901]],["r",900]]
    );
    try std.testing.expectEqual(@as(usize, 0), t.get(901).?.kids.items.len);
    try std.testing.expect(t.get(901).?.parent == t.get(900).?);
    t.layout();
}

test "bulk child replacement retains order and detached node ownership" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try t.apply(
        \\[["c",0,"view"],["c",1,"view"],["c",2,"view"],["c",3,"view"],["c",4,"view"],["k",0,[1,2,3]],["r",0]]
    );
    const one = t.get(1).?;
    const two = t.get(2).?;
    const three = t.get(3).?;
    try t.apply("[[\"k\",0,[3,1]]]");
    try std.testing.expectEqual(two, t.get(2).?);
    try std.testing.expect(two.parent == null);
    try std.testing.expect(yg.YGNodeGetOwner(two.yn) == null);
    try std.testing.expectEqual(three.yn, yg.YGNodeGetChild(t.get(0).?.yn, 0));
    try std.testing.expectEqual(one.yn, yg.YGNodeGetChild(t.get(0).?.yn, 1));
    try t.apply("[[\"k\",4,[1,2]],[\"k\",0,[3,4]]]");
    try std.testing.expectEqual(t.get(4).?, one.parent.?);
    try std.testing.expectEqual(t.get(4).?, two.parent.?);
    try std.testing.expectEqual(three, t.get(0).?.kids.items[0]);
    try t.apply("[[\"d\",4]]");
    try std.testing.expect(one.parent == null and two.parent == null);
    try std.testing.expect(yg.YGNodeGetOwner(one.yn) == null);
    try std.testing.expectEqual(one, t.get(1).?);
    try std.testing.expectEqual(@as(usize, 1), t.get(0).?.kids.items.len);
    try t.apply("[[\"k\",0,[]]]");
    try std.testing.expect(three.parent == null);
    try std.testing.expectEqual(@as(usize, 0), yg.YGNodeGetChildCount(t.get(0).?.yn));
}

test "children rejected by measured leaves detach before old parent destruction" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    for ([_]Kind{ .text, .input, .textarea, .select, .image }) |kind| {
        var ctx: u8 = 0;
        var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
        defer t.deinit();
        try t.apply(
            \\[["c",1,"view"],["c",2,"view"],["c",4,"view"],["k",1,[2]]]
        );
        const ops = try std.fmt.allocPrint(std.testing.allocator, "[[\"c\",3,\"{s}\"],[\"k\",3,[2]]]", .{@tagName(kind)});
        defer std.testing.allocator.free(ops);
        try t.apply(ops);
        const child = t.get(2).?;
        try std.testing.expect(child.parent == null);
        try std.testing.expect(yg.YGNodeGetOwner(child.yn) == null);
        try std.testing.expectEqual(@as(usize, 0), t.get(1).?.kids.items.len);
        try std.testing.expectEqual(@as(usize, 0), t.get(3).?.kids.items.len);
        // The old parent may now be freed; reattachment must not dereference it.
        try t.apply("[[\"d\",1],[\"k\",4,[2]],[\"r\",4]]");
        try std.testing.expectEqual(t.get(4).?, child.parent.?);
        try std.testing.expectEqual(child.yn, yg.YGNodeGetChild(t.get(4).?.yn, 0));
        t.layout();
    }
}

test "shared Yoga styles lay out like general property updates" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var shared = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer shared.deinit();
    var general = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer general.deinit();
    const root =
        \\[["c",0,"view"],["p",0,{"fd":"row","fw":"wrap","ai":"center","cg":7,"rg":3,"pad":[2,4,6,8]}],["r",0]]
    ;
    const props =
        \\{"w":"40%","minh":20,"maxw":350,"m":[3,5,7,9],"pad":[1,2,3,4],"bw":[0,1,2,3],"fg":1,"fs":0,"as":"flex-end","runs":[{"t":"first","sz":18}]}
    ;
    try shared.apply(root);
    try general.apply(root);
    try std.testing.expect(try shared.defineLeafStyle(1, props));
    for (1..4) |i| {
        const id: i64 = @intCast(i);
        try std.testing.expect(try shared.createLeaf(id, .text, 1, "first"));
        const ops = try std.fmt.allocPrint(std.testing.allocator, "[[\"c\",{d},\"text\"],[\"p\",{d},{s}]]", .{ id, id, props });
        defer std.testing.allocator.free(ops);
        try general.apply(ops);
    }
    try shared.apply("[[\"k\",0,[1,2,3]]]");
    try general.apply("[[\"k\",0,[1,2,3]]]");
    shared.layout();
    general.layout();
    for (0..4) |i| {
        const id: i64 = @intCast(i);
        try std.testing.expectEqualDeep(general.get(id).?.frame, shared.get(id).?.frame);
    }
}

fn leafAllocationFailures(gpa: std.mem.Allocator) !void {
    var ctx: u8 = 0;
    var t = Tree.init(gpa, &ctx, testMeasure);
    defer t.deinit();
    _ = try t.defineLeafStyle(1, "{\"w\":\"50%\",\"runs\":[{\"t\":\"\",\"sz\":18}]}");
    _ = try t.createLeaf(10, .text, 1, "owned text");
    _ = try t.updateText(10, "updated text");
}

test "leaf style and text creation clean up every allocation failure" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, leafAllocationFailures, .{});
}

test "native node lookup survives repeated large list removals" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var ctx: u8 = 0;
    var t = Tree.init(gpa, &ctx, testMeasure);
    defer t.deinit();
    _ = try t.defineLeafStyle(1, "{\"w\":8,\"h\":8}");
    _ = try t.createLeaf(99, .view, 1, "");
    const permanent = t.get(99).?;
    for (0..3) |round| {
        const base: i64 = @intCast(100 + round * 2000);
        var ops: std.ArrayList(u8) = .empty;
        defer ops.deinit(gpa);
        try ops.append(gpa, '[');
        for (0..1100) |i| {
            const id = base + @as(i64, @intCast(i));
            try std.testing.expect(try t.createLeaf(id, .view, 1, ""));
            if (i > 0) try ops.append(gpa, ',');
            var buf: [48]u8 = undefined;
            try ops.appendSlice(gpa, try std.fmt.bufPrint(&buf, "[\"d\",{d}]", .{id}));
        }
        try ops.append(gpa, ']');
        try t.apply(ops.items);
        try std.testing.expectEqual(@as(u32, 1), t.nodes.count());
        try std.testing.expectEqual(permanent, t.get(99).?);
        try std.testing.expect(t.get(base) == null);
    }
}

test "a button beside text sits on the text's baseline on the first layout" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const Context = struct {
        // 16px text: 18 tall, its baseline 14; 14px: 16 tall, baseline 12.
        fn measure(_: *anyopaque, n: *Node, _: f32, out: *[2]f32) void {
            const big = n.props.runs.?[0].sz >= 16;
            out.* = if (big) .{ 40, 18 } else .{ 20, 16 };
            n.baseline = if (big) 14 else 12;
        }
    };
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, Context.measure);
    defer t.deinit();
    try t.apply(
        \\[["c",0,"view"],["p",0,{"fd":"column","ai":"flex-start"}],["c",1,"view"],["p",1,{"fd":"row","ai":"baseline","w":400,"fs":0}],
        \\["c",2,"text"],["p",2,{"fs":1,"runs":[{"t":"Press","sz":16}]}],
        \\["c",3,"view"],["p",3,{"jc":"center","pad":[4,10,4,10],"bw":[2,2,2,2],"fs":0}],
        \\["c",4,"text"],["p",4,{"runs":[{"t":"Go","sz":14}]}],
        \\["k",3,[4]],["k",1,[2,3]],["k",0,[1]],["r",0]]
    );
    t.width = 300;
    t.height = 200;
    t.layout();
    // As render.js sends a <button> beside text: its label centered in it,
    // 4px padding and a 2px border. The button's baseline: 6 + 12 = 18; the
    // text's 14: the text 4 down, the button at the top, the row the
    // button's 28 (Yoga read the label at 0 the first time: the row 29).
    const row = t.get(1).?.frame;
    try std.testing.expectApproxEqAbs(@as(f32, 4), t.get(2).?.frame.y - row.y, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), t.get(3).?.frame.y - row.y, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 28), row.h, 1e-3);
}

test "a padded text in a flex row keeps its word plus its padding and border" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try t.apply(
        \\[["c",1,"view"],["p",1,{"fd":"row"}],["c",2,"text"],["p",2,{"pad":[0,6,0,6],"bw":[1,1,1,1],"runs":[{"t":"Alpha","sz":14}]}],["k",1,[2]],["r",1]]
    );
    // testMeasure: 10 wide; + 6 + 6 padding + 1 + 1 border.
    const mw = yg.YGNodeStyleGetMinWidth(t.get(2).?.yn);
    try std.testing.expectEqual(@as(f32, 24), mw.value);
}

test "a bordered scroller scrolls to its content's end and clips at its padding box" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    // 200 x 100 inside a 2px border, 400 tall content.
    try t.apply(
        \\[["c",1,"view"],["c",2,"view"],["p",2,{"w":204,"h":104,"bw":[2,2,2,2],"scroll":true}],["c",3,"view"],["p",3,{"h":400,"fs":0}],["k",2,[3]],["k",1,[2]],["r",1]]
    );
    t.width = 400;
    t.height = 300;
    t.layout();
    const s = t.get(2).?;
    // content_h - frame.h is the scroll range: 400 - 100, as a browser's
    // scrollHeight - clientHeight.
    try std.testing.expectApproxEqAbs(@as(f32, 300), s.content_h - s.frame.h, 1e-3);
    const kid = t.get(3).?;
    try std.testing.expectApproxEqAbs(s.frame.y + 2, kid.clip.y, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 100), kid.clip.h, 1e-3);
}

test "display: none leaves its subtree an empty clip" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    // A hidden panel with a text in it, beside a shown text.
    try t.apply(
        \\[["c",1,"view"],["p",1,{"fd":"row"}],["c",2,"view"],["p",2,{"none":true,"pad":[4,4,4,4]}],["c",3,"text"],["p",3,{"runs":[{"t":"Breakout","sz":16}]}],["k",2,[3]],["c",4,"text"],["p",4,{"runs":[{"t":"Score","sz":14}]}],["k",1,[2,4]],["r",1]]
    );
    t.width = 400;
    t.height = 300;
    t.layout();
    // Backends paint a little past a box: a clip with room would let the
    // text draw, laid out at width 0 (a letter a line).
    for ([_]i64{ 2, 3 }) |id| {
        const c = t.get(id).?.clip;
        try std.testing.expect(c.w == 0 and c.h == 0);
    }
    try std.testing.expect(t.get(4).?.clip.w > 0);
}

test "flex: 1 labels in a row stay equal with room and keep whole words without" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const Context = struct {
        // 10 px a character, unwrapped.
        fn measure(_: *anyopaque, n: *Node, _: f32, out: *[2]f32) void {
            const s = std.unicode.utf8CountCodepoints(n.props.runs.?[0].t) catch 0;
            out.* = .{ @floatFromInt(10 * s), 10 };
        }
    };
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, Context.measure);
    defer t.deinit();
    try t.apply(
        \\[["c",0,"view"],["p",0,{"fd":"row"}],
        \\["c",1,"text"],["p",1,{"fg":1,"fb":0,"runs":[{"t":"Auto"}]}],
        \\["c",2,"text"],["p",2,{"fg":1,"fb":0,"runs":[{"t":"English"}]}],
        \\["c",3,"text"],["p",3,{"fg":1,"fb":0,"runs":[{"t":"Español"}]}],
        \\["k",0,[1,2,3]],["r",0]]
    );
    const auto = t.get(1).?;
    const english = t.get(2).?;
    const espanol = t.get(3).?;
    // Room for every word: equal thirds, as in a browser.
    t.width = 300;
    t.height = 100;
    t.layout();
    for ([_]*Node{ auto, english, espanol }) |n| try std.testing.expectEqual(@as(f32, 100), yg.YGNodeLayoutGetWidth(n.yn));
    // A third (66.7) is less than "English" and "Español" (70): they keep
    // their words, "Auto" takes the rest.
    t.width = 200;
    t.layout();
    try std.testing.expectEqual(@as(f32, 70), yg.YGNodeLayoutGetWidth(english.yn));
    try std.testing.expectEqual(@as(f32, 70), yg.YGNodeLayoutGetWidth(espanol.yn));
    try std.testing.expectEqual(@as(f32, 60), yg.YGNodeLayoutGetWidth(auto.yn));
    // Wide again: equal again (nothing stays frozen).
    t.width = 300;
    t.layout();
    for ([_]*Node{ auto, english, espanol }) |n| try std.testing.expectEqual(@as(f32, 100), yg.YGNodeLayoutGetWidth(n.yn));
}

test "radial gradients: CSS sizes resolved against the box" {
    const G = Gradient;
    const pct = struct {
        fn d(x: f32) Dim {
            return .{ .pct = x };
        }
    }.d;
    const center: [4]Dim = .{ pct(50), pct(50), pct(71), pct(71) };
    const corner: [4]Dim = .{ pct(0), pct(0), pct(71), pct(71) };
    const eq = struct {
        fn f(want: [4]f32, got: ?[4]f32) !void {
            for (want, got.?) |a, b| try std.testing.expectApproxEqAbs(a, b, 0.01);
        }
    }.f;
    // 200 x 100, centered: the farthest corner (default), an ellipse with
    // the box's proportions, and a circle reaching the corners.
    try eq(.{ 100, 50, 100 * std.math.sqrt2, 50 * std.math.sqrt2 }, (G{ .radial = center, .ext = "farthest-corner" }).radialIn(200, 100));
    try eq(.{ 100, 50, std.math.hypot(@as(f32, 100), 50), std.math.hypot(@as(f32, 100), 50) }, (G{ .radial = center, .ext = "farthest-corner", .circle = true }).radialIn(200, 100));
    try eq(.{ 100, 50, 50, 50 }, (G{ .radial = center, .ext = "closest-side", .circle = true }).radialIn(200, 100));
    try eq(.{ 100, 50, 100, 100 }, (G{ .radial = center, .ext = "farthest-side", .circle = true }).radialIn(200, 100));
    // At the top left: the far corner is the bottom right.
    try eq(.{ 0, 0, 200 * std.math.sqrt2, 100 * std.math.sqrt2 }, (G{ .radial = corner, .ext = "farthest-corner" }).radialIn(200, 100));
    try eq(.{ 0, 0, 200, 100 }, (G{ .radial = corner, .ext = "farthest-side" }).radialIn(200, 100));
    // At 20% 30%: the nearer sides 40 and 30 away.
    const off: [4]Dim = .{ pct(20), pct(30), pct(71), pct(71) };
    try eq(.{ 40, 30, 50, 50 }, (G{ .radial = off, .ext = "closest-corner", .circle = true }).radialIn(200, 100));
    try eq(.{ 40, 30, 40 * std.math.sqrt2, 30 * std.math.sqrt2 }, (G{ .radial = off, .ext = "closest-corner" }).radialIn(200, 100));
    // Explicit lengths as given; a circle's one radius both ways.
    try eq(.{ 10, 20, 30, 30 }, (G{ .radial = .{ .{ .px = 10 }, .{ .px = 20 }, .{ .px = 30 }, .{ .px = 30 } }, .circle = true }).radialIn(200, 100));
    try eq(.{ 100, 50, 100, 25 }, (G{ .radial = .{ pct(50), pct(50), pct(50), pct(25) } }).radialIn(200, 100));
    try std.testing.expect((G{}).radialIn(200, 100) == null);
    // A size this build doesn't know: the default.
    try eq(.{ 100, 50, 100, 100 }, (G{ .radial = center, .ext = "farthest-side", .circle = true }).radialIn(200, 100));
    try eq(.{ 100, 50, std.math.hypot(@as(f32, 100), 50), std.math.hypot(@as(f32, 100), 50) }, (G{ .radial = center, .ext = "nearest-star", .circle = true }).radialIn(200, 100));
}

test "radial gradient props parse their size keyword" {
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try t.apply("[[\"c\",1,\"view\"],[\"p\",1,{\"bg\":{\"gradient\":{\"radial\":[\"0%\",\"0%\",\"71%\",\"71%\"],\"ext\":\"closest-side\",\"circle\":true,\"stops\":[[1,2,3,1,0]]}}}]]");
    const g = t.get(1).?.props.bg.?.gradient.?;
    try std.testing.expectEqualStrings("closest-side", g.ext.?);
    try std.testing.expect(g.circle);
}

test "flex: 1 boxes around one label (text-only buttons) keep its whole words" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const Context = struct {
        // 10 px a character, unwrapped.
        fn measure(_: *anyopaque, n: *Node, _: f32, out: *[2]f32) void {
            const s = std.unicode.utf8CountCodepoints(n.props.runs.?[0].t) catch 0;
            out.* = .{ @floatFromInt(10 * s), 10 };
        }
    };
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, Context.measure);
    defer t.deinit();
    // render.js's text-only <button>: a box that centers a text child.
    try t.apply(
        \\[["c",0,"view"],["p",0,{"fd":"row"}],
        \\["c",1,"view"],["p",1,{"fg":1,"fb":0,"pad":[0,6,0,6]}],["c",11,"text"],["p",11,{"runs":[{"t":"Auto"}]}],["k",1,[11]],
        \\["c",2,"view"],["p",2,{"fg":1,"fb":0,"pad":[0,6,0,6]}],["c",12,"text"],["p",12,{"runs":[{"t":"English"}]}],["k",2,[12]],
        \\["c",3,"view"],["p",3,{"fg":1,"fb":0,"pad":[0,6,0,6]}],["c",13,"text"],["p",13,{"runs":[{"t":"Español"}]}],["k",3,[13]],
        \\["k",0,[1,2,3]],["r",0]]
    );
    const auto = t.get(1).?;
    const english = t.get(2).?;
    const espanol = t.get(3).?;
    t.height = 100;
    // Room for every word: equal thirds.
    t.width = 330;
    t.layout();
    for ([_]*Node{ auto, english, espanol }) |n| try std.testing.expectEqual(@as(f32, 110), yg.YGNodeLayoutGetWidth(n.yn));
    // A third (80) is less than "English" and "Español" with their padding
    // (70 + 12): those keep their words, "Auto" takes the rest.
    t.width = 240;
    t.layout();
    try std.testing.expectEqual(@as(f32, 82), yg.YGNodeLayoutGetWidth(english.yn));
    try std.testing.expectEqual(@as(f32, 82), yg.YGNodeLayoutGetWidth(espanol.yn));
    try std.testing.expectEqual(@as(f32, 76), yg.YGNodeLayoutGetWidth(auto.yn));
    // Wide again: equal again.
    t.width = 330;
    t.layout();
    for ([_]*Node{ auto, english, espanol }) |n| try std.testing.expectEqual(@as(f32, 110), yg.YGNodeLayoutGetWidth(n.yn));
    // The label's text changes (host.text): its box's minimum follows it.
    try std.testing.expect(try t.updateText(11, "Automatically"));
    t.width = 400;
    t.layout();
    try std.testing.expectEqual(@as(f32, 142), yg.YGNodeLayoutGetWidth(auto.yn));
    try std.testing.expectEqual(@as(f32, 129), yg.YGNodeLayoutGetWidth(english.yn));
    try std.testing.expectEqual(@as(f32, 129), yg.YGNodeLayoutGetWidth(espanol.yn));
    // The page sets its own min-width on a box frozen at its words' width:
    // that min-width holds. (Yoga also starts a growing item's flex basis at
    // its min-width, unlike CSS, so the box ends wider than 100.)
    try t.apply(
        \\[["p",11,{"runs":[{"t":"Auto"}]}]]
    );
    t.width = 240;
    t.layout();
    try std.testing.expectEqual(@as(f32, 82), yg.YGNodeLayoutGetWidth(english.yn));
    try t.apply(
        \\[["p",2,{"fg":1,"fb":0,"pad":[0,6,0,6],"minw":100}]]
    );
    t.layout();
    try std.testing.expectEqual(@as(f32, 100), yg.YGNodeStyleGetMinWidth(english.yn).value);
    try std.testing.expect(yg.YGNodeLayoutGetWidth(english.yn) >= 100);
    try std.testing.expectEqual(@as(f32, 82), yg.YGNodeLayoutGetWidth(espanol.yn));
    // "English" moves into the third box (its old label goes away): the
    // second box, now empty, keeps no minimum from it.
    try t.apply(
        \\[["p",2,{"fg":1,"fb":0,"pad":[0,6,0,6]}],["k",3,[12]],["d",13]]
    );
    t.layout();
    try std.testing.expectEqual(@as(f32, 79), yg.YGNodeLayoutGetWidth(auto.yn));
    try std.testing.expectEqual(@as(f32, 79), yg.YGNodeLayoutGetWidth(english.yn));
    try std.testing.expectEqual(@as(f32, 82), yg.YGNodeLayoutGetWidth(espanol.yn));
    // Its label destroyed, the third box keeps none either.
    try t.apply(
        \\[["d",12]]
    );
    t.layout();
    for ([_]*Node{ auto, english, espanol }) |n| try std.testing.expectEqual(@as(f32, 80), yg.YGNodeLayoutGetWidth(n.yn));
    // A box with an icon and a label: no minimum; the icon goes, and the
    // box keeps the label's words like the others.
    try t.apply(
        \\[["c",14,"view"],["p",14,{"w":0}],["c",15,"text"],["p",15,{"runs":[{"t":"Deutsch"}]}],["k",3,[14,15]]]
    );
    t.layout();
    try std.testing.expectEqual(@as(f32, 80), yg.YGNodeLayoutGetWidth(espanol.yn));
    try t.apply(
        \\[["d",14]]
    );
    t.layout();
    try std.testing.expectEqual(@as(f32, 82), yg.YGNodeLayoutGetWidth(espanol.yn));
}

test "direct text updates preserve props, dirty layout, and release overrides" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try t.apply(
        \\[["c",1,"text"],["p",1,{"w":100,"fz":18,"pad":[1,2,3,4],"runs":[{"t":"old","sz":18,"w":700,"c":[255,0,0,1]}]}],["r",1]]
    );
    const n = t.get(1).?;
    t.layout();
    try std.testing.expect(!t.dirty);
    n.measured_text_size = .{ 10, 10 };
    try std.testing.expect(try t.updateText(1, "new Ω\x00text"));
    try std.testing.expect(n.measured_text_size == null);
    try std.testing.expect(t.dirty);
    try std.testing.expect(yg.YGNodeIsDirty(n.yn));
    const run = n.props.runs.?[0];
    try std.testing.expectEqualStrings("new Ω\x00text", run.t);
    try std.testing.expectEqual(@as(f32, 18), run.sz);
    try std.testing.expectEqual(@as(f32, 700), run.w);
    try std.testing.expectEqual(@as(f32, 255), run.c[0]);
    try std.testing.expectEqual(@as(f32, 100), n.props.w.?.px);
    try std.testing.expectEqual(@as(f32, 2), n.props.pad.?[1].px);
    for (0..10) |_| try std.testing.expect(try t.updateText(1, "again"));
    try std.testing.expect(!try t.updateText(99, "unknown"));
    try t.apply(
        \\[["p",1,{"runs":[{"t":"general"}]}]]
    );
    try std.testing.expect(n.text_override == null);
    try std.testing.expectEqualStrings("general", n.props.runs.?[0].t);
    try t.apply(
        \\[["p",1,{"runs":[{"t":"one"},{"t":"two"}]}]]
    );
    try std.testing.expect(!try t.updateText(1, "mixed"));
}

test "text updates wait for one measure_texts call before the layout" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const Context = struct {
        var batches: usize = 0;
        var batched: usize = 0;
        var singles: usize = 0;
        // 10 px a character, unwrapped.
        fn size(n: *Node) [2]f32 {
            const c = std.unicode.utf8CountCodepoints(n.props.runs.?[0].t) catch 0;
            return .{ @floatFromInt(10 * c), 10 };
        }
        fn measure(_: *anyopaque, n: *Node, _: f32, out: *[2]f32) void {
            if (n.measured_text_size) |m| {
                out.* = m;
                return;
            }
            singles += 1;
            out.* = size(n);
        }
        fn measureTexts(_: *anyopaque, nodes: []const *Node) void {
            batches += 1;
            for (nodes) |n| {
                batched += 1;
                n.measured_text_size = size(n);
                n.text_measure_epoch = 1;
            }
        }
    };
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, Context.measure);
    defer t.deinit();
    t.measure_texts = Context.measureTexts;
    try t.apply(
        \\[["c",0,"view"],["p",0,{"fd":"column"}],
        \\["c",1,"view"],["p",1,{"fd":"row"}],["c",2,"text"],["p",2,{"runs":[{"t":"a b"}]}],["k",1,[2]],
        \\["c",3,"view"],["p",3,{"fd":"row"}],["c",4,"text"],["p",4,{"runs":[{"t":"c d"}]}],["k",3,[4]],
        \\["k",0,[1,3]],["r",0]]
    );
    t.width = 300;
    t.height = 100;
    t.layout();
    try std.testing.expect(!t.needsLayout());
    Context.singles = 0;
    try std.testing.expect(try t.updateText(2, "longer words"));
    try std.testing.expect(try t.updateText(4, "x"));
    try std.testing.expect(try t.updateText(2, "longest wordsss"));
    // Nothing measured yet: both wait, once each.
    try std.testing.expectEqual(@as(usize, 0), Context.batches);
    try std.testing.expectEqual(@as(usize, 2), t.pending_texts.items.len);
    try std.testing.expect(t.needsLayout());
    try std.testing.expectEqual(@as(usize, 1), Context.batches);
    try std.testing.expectEqual(@as(usize, 2), Context.batched);
    try std.testing.expectEqual(@as(usize, 0), Context.singles);
    try std.testing.expectEqual(@as(usize, 0), t.pending_texts.items.len);
    // Its min width is its longest word's share, from the batched size.
    try std.testing.expect(yg.YGNodeStyleGetMinWidth(t.get(2).?.yn).value > 0);
    t.layout();
    try std.testing.expectEqual(@as(f32, 150), yg.YGNodeLayoutGetWidth(t.get(2).?.yn));
    try std.testing.expectEqual(@as(f32, 10), yg.YGNodeLayoutGetWidth(t.get(4).?.yn));
    // A pending node that goes before the layout is skipped.
    try std.testing.expect(try t.updateText(4, "gone"));
    t.destroy(4);
    t.layout();
    try std.testing.expectEqual(@as(usize, 1), Context.batches);
    // A growing box around one label (a flex: 1 button): its minimum
    // follows the label's batched size.
    try t.apply(
        \\[["c",5,"view"],["p",5,{"fg":1,"fb":0}],["c",6,"text"],["p",6,{"runs":[{"t":"ab"}]}],["k",5,[6]],["k",3,[5]]]
    );
    t.layout();
    Context.singles = 0;
    try std.testing.expect(try t.updateText(6, "abcdefgh"));
    try std.testing.expect(t.needsLayout());
    try std.testing.expectEqual(@as(usize, 2), Context.batches);
    try std.testing.expectEqual(@as(usize, 0), Context.singles);
    try std.testing.expectEqual(@as(f32, 80), t.get(5).?.grow_min);
}

test "a text that only changes its own width gets the frame a layout would give it" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const Context = struct {
        // 7.3 px a character (fractional, like real text), 17 high.
        fn measure(_: *anyopaque, n: *Node, w: f32, out: *[2]f32) void {
            const c: f32 = @floatFromInt(std.unicode.utf8CountCodepoints(n.props.runs.?[0].t) catch 0);
            const nat = [2]f32{ 7.3 * c, 17 };
            n.measured_text_size = nat;
            out.* = if (w >= nat[0]) nat else .{ w, 34 };
        }
    };
    var ctx: u8 = 0;
    var trees: [2]Tree = .{ Tree.init(std.testing.allocator, &ctx, Context.measure), Tree.init(std.testing.allocator, &ctx, Context.measure) };
    defer for (&trees) |*t| t.deinit();
    trees[1].leaf_only = false;
    // The render bench's rows (a number, a dot, a label), and rows the
    // leaf-only path must refuse: centered, a growing label, a label
    // that isn't last, a shrink-to-fit row (in a row), a label with padding.
    const page =
        \\[["c",1,"view"],["p",1,{"fd":"column","pad":[16,16,16,16]}],
        \\["c",2,"view"],["p",2,{"fd":"column","clip":true}],
        \\["c",10,"view"],["p",10,{"fd":"row","cg":8,"ai":"center","pad":[3,8,3,8],"bw":[0,0,1,0]}],
        \\["c",11,"text"],["p",11,{"w":48,"runs":[{"t":"1"}]}],["c",12,"view"],["p",12,{"w":8,"h":8}],
        \\["c",13,"text"],["p",13,{"runs":[{"t":"Row 1: the quick brown fox"}]}],["k",10,[11,12,13]],
        \\["c",20,"view"],["p",20,{"fd":"row","jc":"center"}],["c",21,"text"],["p",21,{"runs":[{"t":"centered"}]}],["k",20,[21]],
        \\["c",30,"view"],["p",30,{"fd":"row"}],["c",31,"text"],["p",31,{"fg":1,"runs":[{"t":"grows"}]}],["k",30,[31]],
        \\["c",40,"view"],["p",40,{"fd":"row"}],["c",41,"text"],["p",41,{"runs":[{"t":"first"}]}],["c",42,"text"],["p",42,{"runs":[{"t":"last"}]}],["k",40,[41,42]],
        \\["c",50,"view"],["p",50,{"fd":"row"}],["c",51,"view"],["p",51,{"fd":"row"}],["c",52,"text"],["p",52,{"runs":[{"t":"inner"}]}],["k",51,[52]],["k",50,[51]],
        \\["c",60,"view"],["p",60,{"fd":"row","gap":3}],["c",61,"text"],["p",61,{"pad":[1,2.5,1,3.25],"runs":[{"t":"padded"}]}],["k",60,[61]],
        \\["k",2,[10,20,30,40,50,60]],["k",1,[2]],["r",1]]
    ;
    for (&trees) |*t| {
        try t.apply(page);
        t.width = 300.5;
        t.height = 400;
        t.layout();
    }
    const texts = [_][]const u8{ "Row 1: updated", "Row 1: updated again and again", "x", "a much longer label that will not fit in three hundred px at all", "Row 1", "" };
    var skipped: usize = 0;
    for (texts) |text| {
        for ([_]i64{ 13, 21, 31, 41, 42, 52, 61 }) |id| {
            for (&trees) |*t| _ = try t.updateText(id, text);
            if (!trees[0].dirty) skipped += 1;
            for (&trees) |*t| if (t.needsLayout()) t.layout();
            var it = trees[1].nodes.iterator();
            while (it.next()) |e| {
                const a = trees[0].get(e.key_ptr.*).?.frame;
                const b = e.value_ptr.*.frame;
                if (a.x != b.x or a.y != b.y or a.w != b.w or a.h != b.h) {
                    std.debug.print("node {d} after {d} = \"{s}\": {any} vs {any}\n", .{ e.key_ptr.*, id, text, a, b });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
    // The bench's label and the padded one, while they fit before and
    // after (the others always lay out).
    try std.testing.expect(skipped >= 3);
    // A scroll re-places from Yoga's layout: the same frames.
    trees[0].replace();
    trees[1].replace();
    var it = trees[1].nodes.iterator();
    while (it.next()) |e| try std.testing.expectEqual(e.value_ptr.*.frame, trees[0].get(e.key_ptr.*).?.frame);
}

test "a field's pending value survives a props update without one" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var ctx: u8 = 0;
    var t = Tree.init(gpa, &ctx, testMeasure);
    defer t.deinit();
    try t.apply("[[\"c\",1,\"input\"],[\"r\",1]]");
    const long = "x" ** 3000;
    try t.apply("[[\"p\",1,{\"val\":\"" ++ long ++ "\"}]]");
    // A large update without `val` (a transition, a placeholder): the props
    // arena is reset and grows past its old buffer.
    try t.apply("[[\"p\",1,{\"ph\":\"" ++ ("y" ** 20000) ++ "\"}]]");
    const n = t.get(1).?;
    try std.testing.expectEqualStrings(long, n.pending_value.?);
}

test "props' strings outlive the ops they came in" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try t.apply("[[\"c\",1,\"view\"],[\"p\",1,{\"w\":\"50%\",\"m\":[\"auto\",1,2,\"10%\"],\"ins\":[null,\"5%\",3,null],\"bg\":{\"gradient\":{\"radial\":[\"50%\",\"25%\",8,\"71%\"],\"stops\":[[1,2,3,1,0]]}},\"fd\":\"row\"}]]");
    // Another apply reuses the freed ops memory.
    try t.apply("[[\"c\",2,\"view\"],[\"p\",2,{\"w\":\"XXXXXXXX\",\"m\":[\"XXXXXXX\",1,2,\"XXXXXX\"],\"fd\":\"column\"}]]");
    const p = t.get(1).?.props;
    try std.testing.expectEqual(@as(f32, 50), p.w.?.pct);
    try std.testing.expectEqual(Dim.auto, p.m.?[0]);
    try std.testing.expectEqual(@as(f32, 10), p.m.?[3].pct);
    try std.testing.expectEqual(@as(f32, 5), p.ins.?[1].?.pct);
    try std.testing.expectEqual(@as(f32, 71), p.bg.?.gradient.?.radial.?[3].pct);
    try std.testing.expectEqualStrings("row", p.fd.?);
}

test "ops with a bad shape or id are skipped" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var ctx: u8 = 0;
    var t = Tree.init(gpa, &ctx, testMeasure);
    defer t.deinit();
    try t.apply("[1,[],[\"\"],[\"c\"],[\"c\",1e300,\"view\"],[\"c\",2],[\"k\",3,5],[\"p\",4]]");
    try std.testing.expectEqual(@as(usize, 0), t.nodes.count());
    try std.testing.expectError(error.BadOps, t.apply("{}"));
}

test "canvas ops parse" {
    // Pure JSON → CanvasCmd, no Yoga or native_ui needed.
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\[["sv"],["sf",[255,0,0,1]],["ss",["g",3]],["fr",1,2,3,4],["ar",5,6,7,8,9,1],["tx","hi",10,11],["fo",1,700,16,"sans-serif"],["gs",3,0.5,1,2,3,4]]
    , .{});
    const cmds = try parseCanvasCmds(a, json);
    try t.expectEqual(8, cmds.len);
    try t.expectEqual(CanvasCmd.save, cmds[0]);
    try t.expectEqual([4]f32{ 255, 0, 0, 1 }, cmds[1].fill_style.color);
    try t.expectEqual(@as(u16, 3), cmds[2].stroke_style.grad);
    try t.expectEqual([4]f32{ 1, 2, 3, 4 }, cmds[3].fill_rect);
    try t.expectEqual(@as(f32, 5), cmds[4].arc.x);
    try t.expectEqual(@as(f32, 7), cmds[4].arc.r);
    try t.expect(cmds[4].arc.ccw);
    try t.expectEqualStrings("hi", cmds[5].fill_text.t);
    try t.expectEqual(@as(f32, 16), cmds[6].font.size);
    try t.expect(cmds[6].font.italic);
    try t.expectEqual(@as(f32, 0.5), cmds[7].color_stop.off);
    // Words as canvas.js sends them, and gradients' points after their id.
    const words = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\[["lc","round"],["lj","bevel"],["ta","end"],["tb","middle"],["tb","ideographic"],["lc","nope"],["gl",4,1,2,3,5],["gr",5,1,2,3,4,6,7]]
    , .{});
    const wc = try parseCanvasCmds(a, words);
    try t.expectEqual(7, wc.len);
    try t.expectEqual(@as(u2, 1), wc[0].line_cap);
    try t.expectEqual(@as(u2, 2), wc[1].line_join);
    try t.expectEqual(@as(u2, 2), wc[2].text_align);
    try t.expectEqual(@as(u3, 3), wc[3].text_baseline);
    try t.expectEqual(@as(u3, 4), wc[4].text_baseline);
    try t.expectEqual(@as(u16, 4), wc[5].linear_gradient.id);
    try t.expectEqual(@as(f32, 1), wc[5].linear_gradient.x0);
    try t.expectEqual(@as(f32, 5), wc[5].linear_gradient.y1);
    try t.expectEqual(@as(u16, 5), wc[6].radial_gradient.id);
    try t.expectEqual(@as(f32, 3), wc[6].radial_gradient.r0);
    try t.expectEqual(@as(f32, 4), wc[6].radial_gradient.x1);
    try t.expectEqual(@as(f32, 7), wc[6].radial_gradient.r1);
    // Junk ops are dropped, not fatal.
    const junk = try std.json.parseFromSliceLeaky(std.json.Value, a, "[[42],[\"zz\",1],[\"sf\"],[\"ss\"],[\"fo\",0,400,12,7],[\"fr\",1,2,3,4]]", .{});
    const ok = try parseCanvasCmds(a, junk);
    try t.expectEqual(1, ok.len);
    // Arguments that overflow f32 (a browser ignores non-finite calls).
    const huge = try std.json.parseFromSliceLeaky(std.json.Value, a, "[[\"ts\",1e300,1],[\"fr\",1,2,3,4]]", .{});
    try t.expectEqual(1, (try parseCanvasCmds(a, huge)).len);
}

test "idOf: JS numbers to node ids" {
    try std.testing.expectEqual(@as(i64, 42), Tree.idOf(42));
    try std.testing.expectEqual(@as(i64, -1), Tree.idOf(-1));
    try std.testing.expectEqual(@as(i64, 0), Tree.idOf(0));
    const none = std.math.minInt(i64);
    try std.testing.expectEqual(none, Tree.idOf(std.math.nan(f64)));
    try std.testing.expectEqual(none, Tree.idOf(std.math.inf(f64)));
    try std.testing.expectEqual(none, Tree.idOf(-std.math.inf(f64)));
    try std.testing.expectEqual(none, Tree.idOf(1e300));
    try std.testing.expectEqual(none, Tree.idOf(-1e300));
}

test "a field's value set by the page survives props that don't repeat it" {
    // Yoga is linked only with -Dnative_ui.
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const Dummy = struct {
        fn measure(_: *anyopaque, _: *Node, _: f32, out: *[2]f32) void {
            out.* = .{ 10, 10 };
        }
    };
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, Dummy.measure);
    defer t.deinit();
    try t.apply("[[\"c\",1,\"input\"],[\"p\",1,{\"val\":\"typed by the page\"}]]");
    // Before the backend took it: new props without `val` (fields send it
    // only when it changed) reset the node's arena.
    try t.apply("[[\"p\",1,{\"ph\":\"a placeholder that reuses the arena's memory\"}]]");
    const n = t.get(1).?;
    try std.testing.expectEqualStrings("typed by the page", n.pending_value.?);
    try std.testing.expectEqualStrings("a placeholder that reuses the arena's memory", n.props.ph.?);
}

test "paint order: the flow, then positioned boxes, z-index around them" {
    const t = std.testing;
    var nodes: [6]Node = undefined;
    for (&nodes, 0..) |*n, i| n.* = .{ .id = @intCast(i), .kind = .view, .yn = undefined, .arena = undefined, .tree = undefined };
    nodes[0].props.sticky = .{ 0, null, null, null }; // a sticky header, first in the tree
    nodes[2].props.z = -1;
    nodes[3].props.pos = "absolute";
    nodes[3].props.z = 2;
    nodes[4].props.rel = .{ 1, null, null, null };
    var kids: [6]*Node = undefined;
    for (&kids, &nodes) |*k, *n| k.* = n;
    var order: [6]i64 = undefined;
    var it: PaintIter = .{ .kids = &kids };
    var i: usize = 0;
    while (it.next()) |n| : (i += 1) order[i] = n.id;
    try t.expectEqual(6, i);
    try t.expectEqualSlices(i64, &.{ 2, 1, 5, 0, 4, 3 }, &order);
    var rev: PaintIter = .{ .kids = &kids, .reverse = true };
    i = 0;
    while (rev.next()) |n| : (i += 1) order[i] = n.id;
    try t.expectEqualSlices(i64, &.{ 3, 4, 0, 5, 1, 2 }, &order);
    // Nothing positioned: tree order.
    var plain: [3]Node = undefined;
    for (&plain, 0..) |*n, j| n.* = .{ .id = @intCast(j), .kind = .view, .yn = undefined, .arena = undefined, .tree = undefined };
    var pk = [3]*Node{ &plain[0], &plain[1], &plain[2] };
    var pit: PaintIter = .{ .kids = &pk };
    try t.expectEqual(@as(i64, 0), pit.next().?.id);
    try t.expectEqual(@as(i64, 1), pit.next().?.id);
    try t.expectEqual(@as(i64, 2), pit.next().?.id);
    try t.expect(pit.next() == null);
}

test "sticky: kept in the view, never out of its parent" {
    const view: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 600 };
    const parent: Rect = .{ .x = 0, .y = -300, .w = 400, .h = 1200 };
    // A footer (bottom: 0) below the view moves up to its bottom edge.
    var f: Rect = .{ .x = 0, .y = 840, .w = 400, .h = 60 };
    Tree.stick(&f, .{ null, null, 0, null }, view, parent);
    try std.testing.expectEqual(@as(f32, 540), f.y);
    // In view already: it stays.
    f = .{ .x = 0, .y = 200, .w = 400, .h = 60 };
    Tree.stick(&f, .{ null, null, 0, null }, view, parent);
    try std.testing.expectEqual(@as(f32, 200), f.y);
    // A header (top: 0) scrolled above the view comes down to its top...
    f = .{ .x = 0, .y = -100, .w = 400, .h = 40 };
    Tree.stick(&f, .{ 0, null, null, null }, view, parent);
    try std.testing.expectEqual(@as(f32, 0), f.y);
    // ...but not past the end of its parent (which ends at -80).
    f = .{ .x = 0, .y = -200, .w = 400, .h = 40 };
    Tree.stick(&f, .{ 0, null, null, null }, view, .{ .x = 0, .y = -300, .w = 400, .h = 220 });
    try std.testing.expectEqual(@as(f32, -120), f.y);
}

test "tables: columns as wide as their widest cell, spans widen them" {
    const noMeasure = struct {
        fn f(_: *anyopaque, _: *Node, _: f32, out: *[2]f32) void {
            out.* = .{ 0, 0 };
        }
    }.f;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, noMeasure);
    defer t.deinit();
    t.width = 1000;
    t.height = 800;
    // A table (spacing 2) with two rows of fixed-width content, then a row
    // whose one cell spans both columns and needs more room than they have.
    try t.apply(
        \\[["c",0,"view"],["c",1,"view"],["c",2,"view"],["c",3,"view"],["c",12,"view"],
        \\ ["c",4,"view"],["c",5,"view"],["c",6,"view"],["c",7,"view"],["c",13,"view"],
        \\ ["c",8,"view"],["c",9,"view"],["c",10,"view"],["c",11,"view"],["c",14,"view"],
        \\ ["p",0,{"root":true,"fd":"column","ai":"stretch"}],
        \\ ["p",1,{"table":2,"fd":"column","ai":"stretch","as":"flex-start","rg":2,"pad":[2,2,2,2]}],
        \\ ["p",2,{"trow":true,"fd":"row","ai":"stretch","cg":2}],
        \\ ["p",3,{"trow":true,"fd":"row","ai":"stretch","cg":2}],
        \\ ["p",12,{"trow":true,"fd":"row","ai":"stretch","cg":2}],
        \\ ["p",4,{"tcell":1,"fs":0}],["p",5,{"tcell":1,"fs":0}],["p",6,{"tcell":1,"fs":0}],["p",7,{"tcell":1,"fs":0}],
        \\ ["p",13,{"tcell":2,"fs":0}],
        \\ ["p",8,{"w":50,"h":10}],["p",9,{"w":100,"h":10}],["p",10,{"w":80,"h":10}],["p",11,{"w":20,"h":10}],
        \\ ["p",14,{"w":250,"h":10}],
        \\ ["k",4,[8]],["k",5,[9]],["k",6,[10]],["k",7,[11]],["k",13,[14]],
        \\ ["k",2,[4,5]],["k",3,[6,7]],["k",12,[13]],["k",1,[2,3,12]],["k",0,[1]],["r",0]]
    );
    t.layout();
    const w = struct {
        fn of(tree: *Tree, id: i64) f32 {
            return tree.get(id).?.frame.w;
        }
    }.of;
    // Columns 80 and 100 (182 with the gap) widened to the spanning 250:
    // 34 more each.
    try std.testing.expectEqual(@as(f32, 114), w(&t, 4));
    try std.testing.expectEqual(@as(f32, 134), w(&t, 5));
    try std.testing.expectEqual(@as(f32, 114), w(&t, 6));
    try std.testing.expectEqual(@as(f32, 134), w(&t, 7));
    try std.testing.expectEqual(@as(f32, 250), w(&t, 13));
    // The table: its columns, the gap and its padding.
    try std.testing.expectEqual(@as(f32, 254), w(&t, 1));
}

test "stampRow makes, keeps, updates and drops a row's leaves" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try std.testing.expect(try t.defineLeafStyle(1, "{\"fz\":14,\"runs\":[{\"t\":\"\",\"sz\":14,\"w\":400,\"c\":[0,0,0,1]}]}"));
    try std.testing.expect(try t.defineLeafStyle(2, "{\"w\":8,\"h\":8}"));
    try t.apply("[[\"c\",0,\"view\"],[\"c\",5,\"view\"],[\"p\",5,{\"fd\":\"row\"}],[\"k\",0,[5]],[\"r\",0]]");
    // A plan: two children, laid out in reverse order.
    const plan = try t.defineStampPlan(&.{ 2, 1, 2, 0, 1, 2, 1, 1, 0 });
    try std.testing.expect(plan > 0);
    try std.testing.expectEqual(@as(usize, 2), t.stampPlan(plan).?.entries.len);
    try std.testing.expectEqual(@as(u32, 0), try t.defineStampPlan(&.{ 2, 1, 2, 0 }));

    const first = [_]Tree.StampLeaf{ .{ .id = 11, .kind = .view, .style = 2, .text = "" }, .{ .id = 10, .kind = .text, .style = 1, .text = "Row 1" } };
    try std.testing.expect(try t.stampRow(5, &first));
    const row = t.get(5).?;
    try std.testing.expect(t.get(10).?.stamp_owned and t.get(11).?.stamp_owned);
    try std.testing.expectEqual(@as(usize, 2), row.kids.items.len);
    try std.testing.expectEqual(@as(i64, 11), row.kids.items[0].id);
    const text = t.get(10).?;
    try std.testing.expectEqualStrings("Row 1", text.props.runs.?[0].t);

    // Again with a new text: the same leaf, updated in place.
    const second = [_]Tree.StampLeaf{ .{ .id = 11, .kind = .view, .style = 2, .text = "" }, .{ .id = 10, .kind = .text, .style = 1, .text = "Row 1, updated" } };
    try std.testing.expect(try t.stampRow(5, &second));
    try std.testing.expect(t.get(10).? == text);
    try std.testing.expectEqualStrings("Row 1, updated", text.props.runs.?[0].t);

    // The text child empty now: a box; the other child gone.
    const third = [_]Tree.StampLeaf{.{ .id = 10, .kind = .view, .style = 2, .text = "" }};
    try std.testing.expect(try t.stampRow(5, &third));
    try std.testing.expect(t.get(11) == null);
    try std.testing.expectEqual(Kind.view, t.get(10).?.kind);
    try std.testing.expectEqual(@as(usize, 1), row.kids.items.len);

    // An unknown style changes nothing.
    const bad = [_]Tree.StampLeaf{.{ .id = 12, .kind = .view, .style = 9, .text = "" }};
    try std.testing.expect(!try t.stampRow(5, &bad));
    try std.testing.expect(t.get(10) != null);
    // A leaf naming an ancestor of the row (the root) changes nothing.
    const up = [_]Tree.StampLeaf{.{ .id = 0, .kind = .view, .style = 2, .text = "" }};
    try std.testing.expect(!try t.stampRow(5, &up));
    try std.testing.expect(t.get(0) != null and t.get(5).?.parent == t.get(0).?);

    // The page's ops set its children: the stamped ones go.
    try t.apply("[[\"c\",20,\"view\"],[\"k\",5,[20]]]");
    try std.testing.expect(t.get(10) == null);

    // Stamped again: the ops' child is detached, not destroyed (the page's
    // runtime still names it); then the row goes, its leaves with it.
    try std.testing.expect(try t.stampRow(5, &first));
    try std.testing.expect(t.get(20).?.parent == null);
    try t.apply("[[\"d\",5]]");
    try std.testing.expect(t.get(10) == null and t.get(11) == null);
}

test "layout: nesting deeper than max_depth is detached, not recursed into" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    const depth = Tree.max_depth + 20;
    var ops: std.ArrayList(u8) = .empty;
    defer ops.deinit(std.testing.allocator);
    try ops.append(std.testing.allocator, '[');
    for (0..depth) |i| try ops.print(std.testing.allocator, "[\"c\",{d},\"view\"],", .{i});
    for (1..depth) |i| try ops.print(std.testing.allocator, "[\"k\",{d},[{d}]],", .{ i - 1, i });
    try ops.appendSlice(std.testing.allocator, "[\"r\",0]]");
    try t.apply(ops.items);
    t.layout();
    try std.testing.expectEqual(@as(usize, 0), t.get(Tree.max_depth - 1).?.kids.items.len);
    try std.testing.expect(t.get(Tree.max_depth).?.parent == null);
    try std.testing.expect(t.get(depth - 1) != null);
}

test "the x op sets transform and opacity alone and moves the frame" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    const Hook = struct {
        var calls: usize = 0;
        fn paint(_: *anyopaque, _: *Node) void {
            calls += 1;
        }
    };
    t.on_paint = Hook.paint;
    try t.apply("[[\"c\",0,\"view\"],[\"c\",1,\"view\"],[\"p\",1,{\"w\":10,\"h\":10,\"bg\":{\"color\":[1,2,3,1]}}],[\"k\",0,[1]],[\"r\",0]]");
    t.layout();
    const n = t.get(1).?;
    try std.testing.expectEqual(@as(f32, 0), n.frame.x);
    try t.apply("[[\"x\",1,5,6,2,null,0.5]]");
    try std.testing.expect(t.dirty and Hook.calls == 1);
    try std.testing.expectEqual(@as(?f32, 2), n.props.sc);
    try std.testing.expectEqual(@as(?f32, null), n.props.rot);
    try std.testing.expect(n.props.bg != null); // the rest as it was
    t.layout();
    try std.testing.expectEqual(@as(f32, 5), n.frame.x);
    try std.testing.expectEqual(@as(f32, 6), n.frame.y);
    try t.apply("[[\"x\",1,null,null,null,null,null],[\"x\",99,1,1,1,1,1]]");
    try std.testing.expectEqual(@as(?f32, null), n.props.tx);
}

test "decodeCanvas makes the commands parseCanvasCmds makes from JSON" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\[["sv"],["sf",[255,0,0,0.5]],["ss",["g",3]],["lw",2],["lc","round"],["lj","bevel"],["ta","end"],["tb","middle"],
        \\ ["fo",1,700,12,"serif"],["bp"],["ar",10,20,5,0,6.28,1],["fl",0],["tx","hi",1,2],["sx","yo",3,4],
        \\ ["gl",3,0,0,10,0],["gs",3,0.5,1,2,3,1],["gr",4,1,2,3,4,5,6],["tl",1,2],["ts",2,2],["tr",0.5],
        \\ ["mv",1,1],["ln",2,2],["rc",0,0,4,4],["bz",1,2,3,4,5,6],["cp"],["cl",1],["st"],["fr",0,0,1,1],
        \\ ["sr",0,0,2,2],["cr",0,0,3,3],["ga",0.25],["rs"]]
    , .{});
    const strs = [_][]const u8{ "serif", "hi", "yo" };
    const nums = [_]f64{
        1,  21, 0,   255, 0,  0,   0.5, 22, 1,   3,  0,  0,    0,  23, 2, 25, 1, 26, 2, 27, 2,  28,   3,
        29, 1,  700, 12,  0,  3,   14,  10, 20,  5,  0,  6.28, 1,  6,  0, 19, 1, 1,  2, 20, 2,  3,    4,
        30, 3,  0,   0,   10, 0,   32,  3,  0.5, 1,  2,  3,    1,  31, 4, 1,  2, 3,  4, 5,  6,  8,    1,
        2,  9,  2,   2,   10, 0.5, 11,  1,  1,   12, 2,  2,    13, 0,  0, 4,  4, 15, 1, 2,  3,  4,    5,
        6,  4,  7,   1,   5,  16,  0,   0,  1,   1,  17, 0,    0,  2,  2, 18, 0, 0,  3, 3,  24, 0.25, 2,
    };
    const want = try parseCanvasCmds(a, json);
    const got = try decodeCanvas(a, &nums, &strs);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqual(std.meta.activeTag(w), std.meta.activeTag(g));
        switch (w) {
            .fill_text => |x| try std.testing.expectEqualStrings(x.t, g.fill_text.t),
            .stroke_text => |x| try std.testing.expectEqualStrings(x.t, g.stroke_text.t),
            .font => |x| {
                try std.testing.expectEqualStrings(x.family, g.font.family);
                try std.testing.expectEqual(x.size, g.font.size);
            },
            else => try std.testing.expect(std.meta.eql(w, g)),
        }
    }
    // A non-finite argument skips that op; a malformed tail ends the program.
    const bad = [_]f64{ 8, std.math.inf(f64), 1, 99, 1 };
    try std.testing.expectEqual(@as(usize, 0), (try decodeCanvas(a, &bad, &.{})).len);
}

test "a text in a wrapping row starts from its unwrapped width, as CSS's max-content" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const Context = struct {
        // 10 px a character; at a narrower width, wrapped lines come back
        // as wide as the widest one (shorter than the width), as
        // DirectWrite's and Pango's do.
        fn measure(_: *anyopaque, n: *Node, width: f32, out: *[2]f32) void {
            const len: f32 = @floatFromInt(10 * n.props.runs.?[0].t.len);
            if (width >= len) {
                out.* = .{ len, 10 };
            } else {
                const lines = @ceil(len / @max(1, width * 0.75));
                out.* = .{ width * 0.75, 10 * lines };
            }
        }
    };
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, Context.measure);
    defer t.deinit();
    try t.apply(
        \\[["c",0,"view"],["p",0,{"fd":"column"}],
        \\["c",9,"view"],["p",9,{"fd":"row","fw":"wrap","w":260,"cg":8}],
        \\["c",1,"text"],["p",1,{"w":40,"runs":[{"t":"6"}]}],
        \\["c",2,"text"],["p",2,{"pad":[0,4,0,4],"runs":[{"t":"Now a much longer label in the wrapping row"}]}],
        \\["c",8,"view"],["p",8,{"fd":"row","fw":"wrap","w":260,"cg":8}],
        \\["c",3,"text"],["p",3,{"w":40,"runs":[{"t":"7"}]}],
        \\["c",4,"text"],["p",4,{"runs":[{"t":"Fits beside"}]}],
        \\["c",7,"view"],["p",7,{"fd":"row","w":260,"cg":8}],
        \\["c",5,"text"],["p",5,{"w":40,"runs":[{"t":"8"}]}],
        \\["c",6,"text"],["p",6,{"runs":[{"t":"Now a much longer label in a row that doesn't wrap"}]}],
        \\["k",9,[1,2]],["k",8,[3,4]],["k",7,[5,6]],["k",0,[9,8,7]],["r",0]]
    );
    t.width = 600;
    t.height = 400;
    t.layout();
    // Too wide for the rest of the line: on its own line, as wide as the
    // line, its text wrapped there (430 + 8 of padding, shrunk to 260).
    const long = t.get(2).?;
    try std.testing.expectEqual(@as(f32, 438), yg.YGNodeStyleGetFlexBasis(long.yn).value);
    try std.testing.expectEqual(@as(f32, 0), long.frame.x - t.get(9).?.frame.x);
    try std.testing.expect(long.frame.y > t.get(1).?.frame.y);
    try std.testing.expectEqual(@as(f32, 260), long.frame.w);
    // One that fits stays beside.
    try std.testing.expectEqual(@as(f32, 48), t.get(4).?.frame.x - t.get(8).?.frame.x);
    try std.testing.expectEqual(t.get(3).?.frame.y, t.get(4).?.frame.y);
    // A row that doesn't wrap: unchanged (an auto basis; the label shrinks
    // beside the number).
    const kept = t.get(6).?;
    try std.testing.expectEqual(@as(yg.YGUnit, yg.YGUnitAuto), yg.YGNodeStyleGetFlexBasis(kept.yn).unit);
    try std.testing.expectEqual(@as(f32, 48), kept.frame.x - t.get(7).?.frame.x);
    // The row stops wrapping: back to an auto basis.
    try t.apply(
        \\[["p",9,{"fd":"row","w":260,"cg":8}]]
    );
    try std.testing.expectEqual(@as(yg.YGUnit, yg.YGUnitAuto), yg.YGNodeStyleGetFlexBasis(long.yn).unit);
    // Its own width wins.
    try t.apply(
        \\[["p",8,{"fd":"row","fw":"wrap","w":260,"cg":8}],["p",4,{"w":90,"runs":[{"t":"Fits beside"}]}]]
    );
    try std.testing.expectEqual(@as(yg.YGUnit, yg.YGUnitAuto), yg.YGNodeStyleGetFlexBasis(t.get(4).?.yn).unit);
}

test {
    _ = @import("slab_pool.zig");
    _ = @import("damage.zig");
    _ = @import("zig_canvas.zig");
}

test "a program committed from Zig: found by the element's id, kept over the page's, released" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var ctx: u8 = 0;
    var t = Tree.init(gpa, &ctx, testMeasure);
    defer t.deinit();
    try t.apply(
        \\[["c",1,"view"],["c",2,"canvas"],["p",2,{"eid":"game","cw":300,"ch":150}],["k",1,[2]],["r",1]]
    );
    const n = t.canvasByEid("game").?;
    try std.testing.expectEqual(@as(i64, 2), n.id);
    try std.testing.expect(t.canvasByEid("other") == null);
    // Two frames: each commit swaps arenas, the program reuses the last.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..2) |frame| {
        _ = arena.reset(.retain_capacity);
        const cmds = try arena.allocator().alloc(CanvasCmd, 2);
        cmds[0] = .{ .fill_style = .{ .color = .{ 1, 2, 3, 1 } } };
        cmds[1] = .{ .fill_rect = .{ 0, 0, @floatFromInt(frame + 10), 5 } };
        t.paint_dirty = false;
        try std.testing.expect(t.commitCanvas(2, cmds, &arena));
        try std.testing.expect(t.paint_dirty);
        try std.testing.expectEqual(@as(f32, @floatFromInt(frame + 10)), n.canvas.?[1].fill_rect[2]);
    }
    // The page's recording doesn't replace it, nor its props.
    try std.testing.expect(try t.setCanvas(2, &.{ 16, 0, 0, 1, 1 }, &.{}));
    try std.testing.expectEqual(@as(usize, 2), n.canvas.?.len);
    try t.apply(
        \\[["p",2,{"eid":"game","cw":300,"ch":150,"cv":[["fr",0,0,1,1]]}]]
    );
    try std.testing.expectEqual(@as(usize, 2), n.canvas.?.len);
    // Released: the page draws it again.
    t.releaseCanvas(2);
    try std.testing.expect(try t.setCanvas(2, &.{ 16, 0, 0, 1, 1 }, &.{}));
    try std.testing.expectEqual(@as(usize, 1), n.canvas.?.len);
    // Not a canvas, or gone: nothing taken.
    try std.testing.expect(!t.commitCanvas(1, &.{}, &arena));
    try t.apply(
        \\[["d",2]]
    );
    try std.testing.expect(t.canvasByEid("game") == null);
    try std.testing.expect(!t.commitCanvas(2, &.{}, &arena));
}

test "box-sizing: content-box sizes leave out the padding and border (cb)" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    // Breakout's pause card: min-width 220px, padding 18px 22px, a 1px
    // border: 266 wide in a browser. A width as a percentage of the content
    // box too; border-box as it was.
    try t.apply(
        \\[["c",1,"view"],["p",1,{"fd":"column","ai":"flex-start","w":400}],
        \\["c",2,"view"],["p",2,{"minw":220,"pad":[18,22,18,22],"bw":[1,1,1,1],"cb":true}],
        \\["c",3,"view"],["p",3,{"w":"50%","pad":[0,10,0,10],"cb":true}],
        \\["c",6,"view"],["p",6,{"w":"50%","pad":[0,10,0,10]}],
        \\["c",4,"view"],["p",4,{"w":100,"ar":2,"pad":[5,5,5,5],"cb":true}],
        \\["c",5,"view"],["p",5,{"w":100,"pad":[5,5,5,5]}],
        \\["k",1,[2,3,4,5,6]],["r",1]]
    );
    t.width = 800;
    t.height = 600;
    t.layout();
    try std.testing.expectEqual(@as(f32, 266), t.get(2).?.frame.w);
    // The root is the window's width (800): 50% is 400, plus the padding.
    try std.testing.expectEqual(@as(f32, 420), t.get(3).?.frame.w);
    try std.testing.expectEqual(@as(f32, 400), t.get(6).?.frame.w);
    try std.testing.expectEqual(@as(f32, 110), t.get(4).?.frame.w);
    // Yoga keeps the aspect ratio of the border box (110x55); CSS, of the
    // content box (110x60): a ratio with padding is a little off.
    try std.testing.expectEqual(@as(f32, 55), t.get(4).?.frame.h);
    try std.testing.expectEqual(@as(f32, 100), t.get(5).?.frame.w);
}

test "calc(50% - 8px) sizes resolve against the container: the Vite starters' 2x2 links" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Dim));
    // #social ul: a wrapping row, 8px gaps; each li `flex: calc(50% - 8px)`
    // (render.js: grow 1, shrink 1, basis "50%-8px").
    try t.apply(
        \\[["c",0,"view"],["p",0,{"fd":"column"}],
        \\["c",9,"view"],["p",9,{"fd":"row","fw":"wrap","w":400,"rg":8,"cg":8,"pad":[0,10,0,10]}],
        \\["c",1,"view"],["p",1,{"fg":1,"fs":1,"fb":"50%-8px","h":20}],
        \\["c",2,"view"],["p",2,{"fg":1,"fs":1,"fb":"50%-8px","h":20}],
        \\["c",3,"view"],["p",3,{"fg":1,"fs":1,"fb":"50%-8px","h":20}],
        \\["c",4,"view"],["p",4,{"fg":1,"fs":1,"fb":"50%-8px","h":20}],
        \\["c",5,"view"],["p",5,{"w":"25%+10px","h":10}],
        \\["c",6,"view"],["p",6,{"w":"50%","h":10}],
        \\["k",9,[1,2,3,4]],["k",0,[9,5,6]],["r",0]]
    );
    try std.testing.expect(t.get(1).?.props.fb.? == .calc);
    t.width = 600;
    t.height = 400;
    t.layout();
    const at = struct {
        fn f(tr: *Tree, id: i64) [3]f32 {
            const n = tr.get(id).?;
            return .{ n.frame.x - tr.get(9).?.frame.x, n.frame.y - tr.get(9).?.frame.y, n.frame.w };
        }
    }.f;
    // Two a line: a basis of 50% of 380 less 8 (182), grown to share
    // the line (186 each, 8 between them).
    try std.testing.expectEqual([3]f32{ 10, 0, 186 }, at(&t, 1));
    try std.testing.expectEqual([3]f32{ 204, 0, 186 }, at(&t, 2));
    try std.testing.expectEqual([3]f32{ 10, 28, 186 }, at(&t, 3));
    try std.testing.expectEqual([3]f32{ 204, 28, 186 }, at(&t, 4));
    // A calc width: 25% of the window's 600 plus 10; a plain percentage
    // as before.
    try std.testing.expectEqual(@as(f32, 160), t.get(5).?.frame.w);
    try std.testing.expectEqual(@as(f32, 300), t.get(6).?.frame.w);
    // The container changes size: resolved again.
    try t.apply(
        \\[["p",9,{"fd":"row","fw":"wrap","w":200,"rg":8,"cg":8}]]
    );
    t.layout();
    try std.testing.expectEqual([3]f32{ 0, 0, 96 }, at(&t, 1));
    try std.testing.expectEqual([3]f32{ 104, 0, 96 }, at(&t, 2));
    try std.testing.expectEqual([3]f32{ 0, 28, 96 }, at(&t, 3));
    t.width = 800;
    t.layout();
    try std.testing.expectEqual(@as(f32, 210), t.get(5).?.frame.w);
}

test "a margin in a wrapping row moves its item down (align-items: flex-start)" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    t.width = 300;
    t.height = 200;
    try t.apply(
        \\[["c",0,"view"],["c",1,"view"],["p",1,{"fd":"row","fw":"wrap","ai":"flex-start"}],["c",2,"view"],["p",2,{"w":50,"h":20,"m":[10,10,10,10]}],["k",1,[2]],["k",0,[1]],["r",0]]
    );
    t.layout();
    try std.testing.expectEqual(@as(f32, 10), t.get(2).?.frame.y);
    try std.testing.expectEqual(@as(f32, 10), t.get(2).?.frame.x);
}

test "the a op keeps accessibility entries apart from the nodes" {
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try t.apply(
        \\[["c",1,"view"],["c",2,"text"],["p",2,{"runs":[{"t":"Help"}]}],["k",1,[2]],["r",1],
        \\ ["a",1,{"r":"heading","n":"Title","l":2,"s":1024}],["a",77,{"r":"link","n":"Help"}],["a",3,{"r":"nonsense","rv":[0,10,5]}]]
    );
    const h = t.ax.get(1).?;
    try std.testing.expectEqual(AxRole.heading, h.r);
    try std.testing.expectEqualStrings("Title", h.n.?);
    try std.testing.expectEqual(@as(u8, 2), h.l);
    try std.testing.expectEqual(Ax.focusable, h.s);
    // A link run's id (no node) has its entry too; an unknown role is generic.
    try std.testing.expectEqualStrings("Help", t.ax.get(77).?.n.?);
    try std.testing.expectEqual(AxRole.generic, t.ax.get(3).?.r);
    try std.testing.expectEqual(@as(f64, 5), t.ax.get(3).?.rv.?[2]);
    // Replaced, cleared by null, dropped with its node, all gone with -2.
    try t.apply(
        \\[["a",1,{"r":"heading","n":"New"}],["a",77,null]]
    );
    try std.testing.expectEqualStrings("New", t.ax.get(1).?.n.?);
    try std.testing.expect(t.ax.get(77) == null);
    try t.apply(
        \\[["d",1]]
    );
    try std.testing.expect(t.ax.get(1) == null);
    try t.apply(
        \\[["a",-2]]
    );
    try std.testing.expectEqual(@as(u32, 0), t.ax.count());
}

test "typed dimensions and corners round trip through the native property wire format" {
    const a = std.testing.allocator;
    const dims = [_]Dim{ .{ .px = 48 }, .{ .pct = 50 }, .{ .calc = .{ .pct = 50, .px = -8 } }, .{ .calc = .{ .pct = 25, .px = 4 } }, .auto, .none };
    for (dims) |d| {
        const encoded = try std.json.Stringify.valueAlloc(a, d, .{});
        defer a.free(encoded);
        const decoded = try std.json.parseFromSlice(Dim, a, encoded, .{});
        defer decoded.deinit();
        try std.testing.expectEqualDeep(d, decoded.value);
    }
    const corner: Corner = .{ .x = .{ .pct = 50 }, .y = .{ .px = 10 } };
    const encoded = try std.json.Stringify.valueAlloc(a, corner, .{});
    defer a.free(encoded);
    const decoded = try std.json.parseFromSlice(Corner, a, encoded, .{});
    defer decoded.deinit();
    try std.testing.expectEqualDeep(corner, decoded.value);
}

test "typed props own nested slices, retain pending values and notify hosts" {
    const Host = struct {
        fn measure(_: *anyopaque, _: *Node, _: f32, out: *[2]f32) void {
            out.* = .{ 40, 18 };
        }
        fn props(ctx: *anyopaque, n: *Node, value: std.json.Value) void {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
            if (value == .null) return;
            const parsed = std.json.parseFromValue(Props, std.testing.allocator, value, .{}) catch unreachable;
            defer parsed.deinit();
            std.testing.expectEqualDeep(n.props, parsed.value) catch unreachable;
        }
    };
    var count: usize = 0;
    var t = Tree.init(std.testing.allocator, &count, Host.measure);
    defer t.deinit();
    t.on_props = Host.props;
    try t.create(1, .input);
    try t.reserveUiProps(1, default_ui_props_bytes);
    var label = [_]u8{ 'o', 'l', 'd' };
    const options = [_][2][]const u8{.{ &label, "value" }};
    const runs = [_]Run{.{ .t = &label, .ff = "serif" }};
    var props = Props{ .runs = &runs, .options = &options, .val = &label, .w = .{ .pct = 50 }, .bg = .{ .gradient = .{ .stops = &.{.{ 1, 2, 3, 1, 0 }} } } };
    try t.updateUiProps(1, props);
    @memset(&label, 'x');
    const n = t.get(1).?;
    try std.testing.expectEqualStrings("old", n.props.runs.?[0].t);
    try std.testing.expectEqualStrings("old", n.props.options.?[0][0]);
    props = n.props;
    props.val = null;
    props.h = .{ .px = 25 };
    try t.updateUiProps(1, props);
    try std.testing.expectEqualStrings("old", n.pending_value.?);
    try std.testing.expectEqualStrings("old", n.props.runs.?[0].t);
    try std.testing.expectEqual(@as(usize, 2), count);
    t.props_need_value = false;
    try t.updateUiProps(1, n.props);
    try std.testing.expectEqual(@as(usize, 3), count);
}

fn typedPropsAllocationFailures(a: std.mem.Allocator) !void {
    const Host = struct {
        fn measure(_: *anyopaque, _: *Node, _: f32, out: *[2]f32) void {
            out.* = .{ 40, 18 };
        }
        fn props(_: *anyopaque, _: *Node, _: std.json.Value) void {}
    };
    var ctx: u8 = 0;
    var t = Tree.init(a, &ctx, Host.measure);
    defer t.deinit();
    try t.create(1, .input);
    try t.reserveUiProps(1, default_ui_props_bytes);
    try t.updateUiProps(1, .{ .val = "original", .options = &.{.{ "label", "value" }} });
    const n = t.get(1).?;
    const old_props = n.props;
    const old_pending = n.pending_value;
    t.on_props = Host.props;
    try t.prepareUiWire();
    var next = n.props;
    next.val = "changed";
    next.w = .{ .calc = .{ .pct = 50, .px = -8 } };
    t.updateUiProps(1, next) catch |err| {
        try std.testing.expectEqualDeep(old_props, n.props);
        try std.testing.expectEqualDeep(old_pending, n.pending_value);
        return err;
    };
    try std.testing.expectEqualStrings("changed", n.props.val.?);
}

test "typed property allocation failures preserve the old node" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, typedPropsAllocationFailures, .{});
}

test "prepared typed updates allocate no heap memory and preserve failures" {
    const Host = struct {
        fn measure(_: *anyopaque, _: *Node, _: f32, out: *[2]f32) void {
            out.* = .{ 40, 18 };
        }
        fn props(_: *anyopaque, _: *Node, value: std.json.Value) void {
            std.debug.assert(value == .object);
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ctx: u8 = 0;
    var t = Tree.init(failing.allocator(), &ctx, Host.measure);
    defer t.deinit();
    t.on_props = Host.props;
    try t.create(1, .input);
    try t.reserveUiProps(1, default_ui_props_bytes);
    try t.updateUiProps(1, .{ .val = "initial", .options = &.{.{ "label", "value" }} });
    const allocations = failing.allocations;
    const deallocations = failing.deallocations;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const n = t.get(1).?;
    for (0..100) |i| {
        var props = n.props;
        props.val = if (i % 2 == 0) "changed" else "initial";
        props.w = .{ .px = @floatFromInt(i) };
        try t.updateUiProps(1, props);
        props = n.props;
        props.h = .{ .px = @floatFromInt(i + 1) };
        try t.updateUiProps(1, props);
    }
    try std.testing.expectEqual(allocations, failing.allocations);
    try std.testing.expectEqual(deallocations, failing.deallocations);
    const old = n.props;
    const pending = n.pending_value;
    try std.testing.expectError(error.OutOfMemory, t.reserveUiProps(1, default_ui_props_bytes * 2));
    try std.testing.expectEqualDeep(old, n.props);
    try std.testing.expectEqualDeep(pending, n.pending_value);
    var too_large: [default_ui_props_bytes + 1]u8 = @splat('x');
    var props = n.props;
    props.val = &too_large;
    try std.testing.expectError(error.UiPropsCapacityExceeded, t.updateUiProps(1, props));
    try std.testing.expectEqualDeep(old, n.props);
    try std.testing.expectEqualDeep(pending, n.pending_value);
    var excessive: [max_ui_string_bytes + 1]u8 = @splat('x');
    props.val = &excessive;
    try std.testing.expectError(error.UiPropsTooLarge, t.updateUiProps(1, props));
    try std.testing.expectEqualDeep(old, n.props);
    var options: [max_ui_slice_elements + 1][2][]const u8 = @splat(.{ "label", "value" });
    props = n.props;
    props.options = &options;
    try std.testing.expectError(error.UiPropsTooLarge, t.updateUiProps(1, props));
    try std.testing.expectEqualDeep(old, n.props);
}

test "mirroring scratch survives callbacks and rejects reentrant updates" {
    const Host = struct {
        fn measure(_: *anyopaque, _: *Node, _: f32, out: *[2]f32) void {
            out.* = .{ 40, 18 };
        }
        fn props(ctx: *anyopaque, node: *Node, value: std.json.Value) void {
            const t: *Tree = @ptrCast(@alignCast(ctx));
            const options = value.object.get("options").?.array;
            std.testing.expect(options.allocator.ptr == @as(*anyopaque, @ptrCast(&t.ui_wire_allocator))) catch unreachable;
            std.testing.expectError(error.ReentrantUiProps, t.updateUiProps(node.id, node.props)) catch unreachable;
            std.testing.expectEqualStrings("label", options.items[0].array.items[0].string) catch unreachable;
        }
    };
    var t = Tree.init(std.testing.allocator, undefined, Host.measure);
    defer t.deinit();
    t.measure_ctx = &t;
    t.on_props = Host.props;
    try t.create(1, .select);
    try t.reserveUiProps(1, default_ui_props_bytes);
    try t.updateUiProps(1, .{ .options = &.{.{ "label", "value" }} });
    try std.testing.expect(!t.ui_wire_busy);
}

fn typedImageAllocationCheck(a: std.mem.Allocator) !void {
    const Host = struct {
        fn measure(_: *anyopaque, _: *Node, _: f32, out: *[2]f32) void {
            out.* = .{ 40, 18 };
        }
        fn props(ctx: *anyopaque, n: *Node, _: std.json.Value) void {
            const tree: *Tree = @ptrCast(@alignCast(ctx));
            if (n.props.src) |key| std.debug.assert(tree.imageData(key) != null);
        }
    };
    var t: Tree = undefined;
    t = Tree.init(a, &t, Host.measure);
    defer t.deinit();
    t.on_props = Host.props;
    try t.create(1, .image);
    try t.reserveUiProps(1, default_ui_props_bytes);
    var data: [64 * 1024]u8 = @splat(17);
    try t.setImageData(1, &data);
    const old_key = try a.dupe(u8, t.get(1).?.props.src.?);
    defer a.free(old_key);
    @memset(&data, 99);
    try std.testing.expectEqual(@as(u8, 17), t.imageData(old_key).?[0]);
    var props = t.get(1).?.props;
    props.none = true;
    try t.updateUiProps(1, props);
    try t.setImageData(1, "replacement");
    try std.testing.expect(t.imageData(old_key) == null);
    try std.testing.expectEqualStrings("replacement", t.imageData(t.get(1).?.props.src.?).?);
    try t.setImageData(1, null);
    try std.testing.expect(t.get(1).?.ui_image_data == null);
    try std.testing.expect(t.get(1).?.props.src == null);
}

test "typed images own binary payloads outside bounded props, with allocation failure cleanup" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, typedImageAllocationCheck, .{});
}

test "pointer-events overlays pass hits through and children can restore auto" {
    if (!@import("build_options").native_ui) return error.SkipZigTest;
    var ctx: u8 = 0;
    var t = Tree.init(std.testing.allocator, &ctx, testMeasure);
    defer t.deinit();
    try t.apply(
        \\[["c",1,"view"],["p",1,{"root":true,"w":200,"h":200}],["c",2,"view"],["p",2,{"w":200,"h":200}],["c",3,"view"],["p",3,{"pos":"absolute","w":200,"h":200,"pe":"none"}],["c",4,"view"],["p",4,{"w":100,"h":100}],["k",3,[4]],["k",1,[2,3]],["r",1]]
    );
    t.layout();
    try std.testing.expectEqual(@as(i64, 2), t.hit(10, 10).?.id);
    try t.apply(
        \\[["p",4,{"w":100,"h":100,"pe":"auto"}]]
    );
    t.layout();
    try std.testing.expectEqual(@as(i64, 4), t.hit(10, 10).?.id);
    try std.testing.expectEqual(@as(i64, 2), t.hit(150, 150).?.id);
}
