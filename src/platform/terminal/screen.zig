//! Replay the native tree into a bounded terminal cell grid.
const std = @import("std");
const native = @import("../../native_ui/tree.zig");
const Rect = native.Rect;
const Color = native.Color;
const Node = native.Node;

pub const cell_width = 8;
pub const cell_height = 16;
pub const max_cols = 300;
pub const max_rows = 120;
const Rgb = [3]u8;
// Braille dots 1, 2, 4 and 5 approximate an upper half-block without the
// East Asian Ambiguous width of U+2580.
const upper_half: u21 = '⠛';
const ellipsis: u21 = '⋯';
const Cell = struct {
    char: u21 = ' ',
    ink: Rgb = .{ 235, 235, 235 },
    paper: Rgb = .{ 15, 17, 21 },
    top: Rgb = .{ 15, 17, 21 },
    focus: bool = false,
    bold: bool = false,

    fn glyph(c: Cell) u21 {
        return if (c.char == ' ' and !std.meta.eql(c.top, c.paper)) upper_half else c.char;
    }
    fn foreground(c: Cell) Rgb {
        return if (c.glyph() == upper_half and c.char == ' ') c.top else c.ink;
    }
};

pub const Screen = struct {
    cols: usize,
    rows: usize,
    cells: [max_cols * max_rows]Cell = undefined,
    targets: [max_cols * max_rows]i64 = undefined,
    previous: [max_cols * max_rows]Cell = undefined,
    previous_size: [2]usize = .{ 0, 0 },

    pub fn width(s: *const Screen) f32 {
        return @floatFromInt(s.cols * cell_width);
    }

    pub fn height(s: *const Screen) f32 {
        return @floatFromInt(s.rows * cell_height);
    }

    fn bounds(s: *const Screen) Rect {
        return .{ .w = s.width(), .h = s.height() };
    }

    pub fn draw(s: *Screen, root: ?*Node, focus_id: i64) void {
        @memset(s.cells[0 .. s.cols * s.rows], .{});
        @memset(s.targets[0 .. s.cols * s.rows], 0);
        if (root) |node| s.visit(node, focus_id, 0, null, true, null);
    }

    pub fn targetAt(s: *const Screen, col: usize, row: usize) i64 {
        if (col >= s.cols or row >= s.rows) return 0;
        return s.targets[row * s.cols + col];
    }

    fn visit(s: *Screen, n: *Node, focus_id: i64, depth: usize, row_center: ?f32, inherited: bool, label_for: ?*Node) void {
        if (depth == native.max_walk_depth or n.props.vis == false or n.props.op == 0) return;
        const clip = n.clip.intersect(s.bounds());
        if (clip.w <= 0 or clip.h <= 0) return;
        const box = n.frame.intersect(clip);
        const focused = focus_id != 0 and n.id == focus_id;
        const receives = if (n.props.pe) |pe| !std.mem.eql(u8, pe, "none") else inherited;
        const target = if (receives and !n.props.root) n.id else 0;
        const background = if (n.props.bg) |bg| bg.color else null;
        if (target != 0) s.targetBox(box, target);
        const direction = n.props.fd orelse "";
        const horizontal = std.mem.eql(u8, direction, "row") or std.mem.eql(u8, direction, "row-reverse");
        const centered_row = horizontal and std.mem.eql(u8, n.props.ai orelse "", "center");
        const field = isField(n);
        const content = if (row_center != null or centered_row or n.kind == .canvas or n.kind == .text or field) n.content() else n.frame;
        const center = content.y + content.h / 2;
        // Yoga can round each child's edges separately. Allow one pixel of
        // rounding drift, while respecting separately positioned children.
        const shared_center = if (row_center) |y|
            if (@abs(center - y) <= 1) row_center else null
        else
            null;
        const simple_button = isButton(n) and n.kids.items.len == 1 and n.kids.items[0].kind == .text;
        if (background) |color| s.fill(box, color);
        if (focused and simple_button) s.highlight(box);
        if (n.kind == .canvas) {
            drawCanvas(s, content, box, n.canvas orelse &.{});
        } else if (n.kind == .text or field) {
            s.nodeText(n, content, clip, focus_id, shared_center, target, label_for);
        } else if (box.w > 0 and box.h > 0 and (n.kind == .select or (n.kind == .input and n.props.range != null))) {
            s.drawValueControl(n, clip, focused, target);
        } else if (n.props.ctl) |control| {
            if (box.w > 0 and box.h > 0) s.drawControl(n, control, clip, focused, target);
        }
        const child_center = if (n.props.scroll or n.props.scrollx or n.props.fw != null)
            null
        else if (centered_row)
            shared_center orelse center
        else if (horizontal or n.kids.items.len == 1)
            shared_center
        else
            null;
        var children: native.PaintIter = .{ .kids = n.kids.items };
        while (children.next()) |child| {
            const p = child.props;
            const alignment = p.as orelse "auto";
            const anchored = !std.mem.eql(u8, p.pos orelse "", "absolute") and p.sticky == null and (p.ty orelse 0) == 0 and p.ins == null and p.rel == null and
                (!horizontal or std.mem.eql(u8, alignment, "auto") or std.mem.eql(u8, alignment, "center") or std.mem.eql(u8, alignment, "stretch"));
            s.visit(child, focus_id, depth + 1, if (anchored) child_center else null, receives, if (anchored and simple_button) n else null);
        }
        if (focused and n.kind != .text and !field and !simple_button) s.highlight(box);
    }

    fn targetBox(s: *Screen, box: Rect, target: i64) void {
        if (box.w <= 0 or box.h <= 0) return;
        const xs = sampleSpan(box.x, box.w, cell_width, s.cols);
        const ys = sampleSpan(box.y, box.h, cell_height, s.rows);
        for (ys[0]..ys[1]) |y| @memset(s.targets[y * s.cols ..][xs[0]..xs[1]], target);
    }

    fn drawControl(s: *Screen, n: *const Node, control: []const u8, clip: Rect, focused: bool, target: i64) void {
        // The mark includes the outline, so it stays visible at one column.
        const mark: u21 = if (std.mem.eql(u8, control, "radio"))
            if (n.props.on) '◉' else '◦'
        else if (n.props.mix)
            '⊟'
        else if (n.props.on)
            '☑'
        else
            '☐';
        const frame = n.frame;
        const cy = frame.y + frame.h / 2;
        const cx = frame.x + frame.w / 2;
        if (!clip.contains(cx, cy)) return;
        const x = @floor(cx / cell_width);
        const y = @floor(cy / cell_height);
        const cell = cellRect(x, y);
        if (!frame.intersect(clip).contains(cell.x + cell_width / 2, cell.y + cell_height / 2)) {
            if (n.props.bg) |bg| if (bg.color) |color| s.fill(cell, color);
        }
        s.put(x, y, cell, mark, n.props.acc orelse n.props.col orelse default_ink, focused, false, target);
    }

    fn drawValueControl(s: *Screen, n: *const Node, clip: Rect, focused: bool, target: i64) void {
        const box = n.content();
        if (box.w <= 0 or box.h <= 0) return;
        const center = box.y + box.h / 2;
        if (center < clip.y or center >= clip.y + clip.h) return;
        const row = @floor(center / cell_height);
        const x = @round(box.x / cell_width);
        const columns = columnsIn(box);
        if (columns == 0) return;
        const ink = n.props.col orelse default_ink;
        if (n.kind == .select) {
            const marker: usize = if (n.props.na) 0 else 1;
            if (selectedOption(n)) |selected| {
                var pen: Pen = .{ .box = box, .clip = clip, .cols = columns - marker, .single_line = true, .target = target, .snapped_row = row };
                pen.put(s, n.props.options.?[selected][1], ink, focused, false);
            }
            if (marker != 0) s.put(x + @as(f32, @floatFromInt(columns - 1)), row, clip, '▾', ink, focused, false, target);
        } else {
            const range = native.Range.of(n);
            const value = range.parse(fieldValue(n));
            // The rail spans the full range even when there are fewer steps
            // than cells. Halving keeps the distance finite at extreme bounds.
            const span = range.max / 2 - range.min / 2;
            const fraction = if (span > 0) (value / 2 - range.min / 2) / span else 0;
            const position = @round(fraction * @as(f64, @floatFromInt(columns - 1)));
            for (0..columns) |column| {
                const col: f32 = @floatFromInt(column);
                const mark: u21 = if (col == position) '◉' else '─';
                s.put(x + col, row, clip, mark, n.props.acc orelse ink, focused, false, target);
            }
        }
    }

    fn nodeText(s: *Screen, n: *Node, content: Rect, visible: Rect, focus_id: i64, row_center: ?f32, target: i64, label_for: ?*Node) void {
        const runs = n.props.runs orelse &.{};
        var len: usize = 0;
        var hard_break = false;
        for (runs) |run| {
            if (hard_break) break;
            const first_line = firstLine(run.t);
            len +|= glyphCount(first_line);
            hard_break = first_line.len != run.t.len;
        }
        const button_box = if (label_for) |button| button.content() else content;
        const button_label = !hard_break and if (label_for != null)
            len <= columnsIn(button_box) or content.h < cell_height * 2 or n.props.nowrap
        else
            isButton(n);
        const box = if (button_label) button_box else content;
        const clip = if (button_label and label_for != null) visible.intersect(label_for.?.frame) else visible;
        const focused = focus_id != 0 and n.id == focus_id;
        const label_focused = focus_id != 0 and if (label_for) |button| button.id == focus_id else false;
        if (focused and button_label) s.highlight(n.frame.intersect(clip));
        const columns = columnsIn(box);
        if (columns == 0) return;
        const single_line = button_label or singleLine(n) or box.h < cell_height * 2;
        var pen: Pen = .{ .box = box, .clip = clip, .cols = columns, .single_line = single_line, .target = if (button_label) target else 0 };
        if (isField(n)) {
            s.paintField(n, &pen, focused);
            return;
        }
        // A button centered by its parent shares the row's pixel anchor.
        // Rounding the button independently can put its label a row lower.
        const anchor = row_center orelse if (button_label) box.y + box.h / 2 else null;
        if (anchor) |center| {
            if (single_line or (len <= columns and !hard_break)) {
                pen.snapped_row = @floor(center / cell_height);
                pen.clip = clipToSnappedRow(clip, center);
            }
        }
        const alignment = n.props.ta orelse if (label_for) |button| button.props.ta orelse "center" else if (button_label) "center" else "left";
        if (single_line or n.props.ta != null) {
            const spare = columns -| len;
            if (std.mem.eql(u8, alignment, "center")) pen.col = spare / 2;
            if (std.mem.eql(u8, alignment, "right")) pen.col = spare;
        }
        if (single_line) {
            var end = columns;
            const hidden = @round((box.x + box.w) / cell_width) - @round((clip.x + clip.w) / cell_width);
            if (hidden > 0 and !inHorizontalScroller(n)) {
                end -|= @as(usize, @intFromFloat(clean(hidden, max_cols)));
            }
            const visible_start = @round(clip.x / cell_width) - @round(box.x / cell_width);
            if (end > pen.col and @as(f32, @floatFromInt(end)) > visible_start and len > end - pen.col)
                pen.ellipsis_col = end - 1;
        }
        for (runs) |run| {
            if (pen.stopped) break;
            pen.bold = run.w >= 600 or (n.props.fwt orelse 0) >= 600;
            pen.put(s, run.t, run.c, focused or label_focused or (run.k != null and focus_id == run.k.?), false);
        }
    }

    fn paintField(s: *Screen, n: *const Node, pen: *Pen, focused: bool) void {
        const value = fieldValue(n);
        const shown = if (value.len == 0) n.props.ph orelse "" else value;
        if (focused and n.kind == .input and value.len > 0) {
            // A terminal field edits at the end. Keep its end visible.
            pen.skip = glyphCount(firstLine(shown)) -| pen.cols;
        }
        pen.put(s, shown, n.props.col orelse default_ink, focused, n.props.pw and value.len > 0);
        if (focused) s.highlight(n.frame.intersect(pen.clip));
    }

    fn highlight(s: *Screen, r: Rect) void {
        if (r.w <= 0 or r.h <= 0) return;
        const ys = sampleSpan(r.y, r.h, cell_height, s.rows);
        const xs = sampleSpan(r.x, r.w, cell_width, s.cols);
        for (ys[0]..ys[1]) |y| {
            for (xs[0]..xs[1]) |x| s.cells[y * s.cols + x].focus = true;
        }
    }

    fn fill(s: *Screen, r: Rect, color: Color) void {
        if (r.w <= 0 or r.h <= 0 or !(color[3] > 0)) return;
        const ys = sampleSpan(r.y, r.h, cell_height, s.rows);
        const xs = sampleSpan(r.x, r.w, cell_width, s.cols);
        for (ys[0]..ys[1]) |y| {
            for (xs[0]..xs[1]) |x| {
                const cell = &s.cells[y * s.cols + x];
                cell.paper = blend(cell.paper, color);
                cell.top = blend(cell.top, color);
                if (color[3] >= 1) {
                    cell.char = ' ';
                    cell.focus = false;
                    cell.bold = false;
                }
            }
        }
    }

    fn fillCanvas(s: *Screen, rect: Rect, clip: Rect, color: Color) void {
        if (rect.w <= 0 or rect.h <= 0 or !(color[3] > 0)) return;
        const xs = clampSpan(cellSpan(rect.x, rect.w, cell_width, s.cols), cellSpan(clip.x, clip.w, cell_width, s.cols));
        const ys = clampSpan(cellSpan(rect.y, rect.h, cell_height / 2, s.rows * 2), cellSpan(clip.y, clip.h, cell_height / 2, s.rows * 2));
        for (ys[0]..ys[1]) |y| for (xs[0]..xs[1]) |x| s.paintHalf(x, y, color);
    }

    fn paintHalf(s: *Screen, x: usize, half_row: usize, color: Color) void {
        const c = &s.cells[(half_row / 2) * s.cols + x];
        const dest = if (half_row % 2 == 0) &c.top else &c.paper;
        dest.* = blend(dest.*, color);
    }

    fn put(s: *Screen, col: f32, row: f32, clip: Rect, char: u21, ink: Color, focused: bool, bold: bool, target: i64) void {
        if (!(col >= 0 and col < @as(f32, @floatFromInt(s.cols)) and row >= 0 and row < @as(f32, @floatFromInt(s.rows)))) return;
        const x: usize = @intFromFloat(col);
        const y: usize = @intFromFloat(row);
        const xs = cellSpan(clip.x, clip.w, cell_width, s.cols);
        const ys = cellSpan(clip.y, clip.h, cell_height, s.rows);
        if (x < xs[0] or x >= xs[1] or y < ys[0] or y >= ys[1]) return;
        const cell = &s.cells[y * s.cols + x];
        cell.char = char;
        cell.ink = blend(cell.paper, ink);
        cell.focus = focused;
        cell.bold = bold;
        if (target != 0) s.targets[y * s.cols + x] = target;
    }

    pub fn write(s: *Screen, w: *std.Io.Writer) !void {
        const resized = s.previous_size[0] != s.cols or s.previous_size[1] != s.rows;
        var started = false;
        for (0..s.rows) |y| {
            const row = s.cells[y * s.cols ..][0..s.cols];
            const old = s.previous[y * s.cols ..][0..s.cols];
            if (!resized and !rowChanged(row, old)) continue;
            if (!started) {
                try w.writeAll("\x1b[?2026h");
                if (resized) try w.writeAll("\x1b[0m\x1b[2J");
                started = true;
            }
            // Erase before replacing the entire changed row. Both operations
            // are in the same synchronized update on supporting terminals.
            try w.print("\x1b[0m\x1b[{d};1H\x1b[2K", .{y + 1});
            var last: ?Cell = null;
            for (row) |cell| {
                const fg = cell.foreground();
                const bg = cell.paper;
                if (last == null or !std.meta.eql(last.?.foreground(), fg) or !std.meta.eql(last.?.paper, bg) or last.?.focus != cell.focus or last.?.bold != cell.bold) {
                    try w.print("\x1b[{d};{d};38;2;{d};{d};{d};48;2;{d};{d};{d}m", .{
                        @as(u8, if (cell.focus) 7 else 27), @as(u8, if (cell.bold) 1 else 22), fg[0], fg[1], fg[2], bg[0], bg[1], bg[2],
                    });
                    last = cell;
                }
                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cell.glyph(), &utf8) catch unreachable;
                try w.writeAll(utf8[0..len]);
            }
            @memcpy(old, row);
        }
        s.previous_size = .{ s.cols, s.rows };
        if (started) try w.writeAll("\x1b[0m\x1b[?2026l");
    }
};

fn rowChanged(current: []const Cell, previous: []const Cell) bool {
    for (current, previous) |new, old| if (!std.meta.eql(new, old)) return true;
    return false;
}

const default_ink: Color = .{ 235, 235, 235, 1 };

fn blend(base: Rgb, color: Color) Rgb {
    const alpha = clean(color[3], 1);
    var out: Rgb = undefined;
    for (&out, base, color[0..3]) |*channel, before, after| {
        channel.* = @intFromFloat(@round(clean(after, 255) * alpha + @as(f32, @floatFromInt(before)) * (1 - alpha)));
    }
    return out;
}

fn clean(value: f32, max: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, 0, max) else 0;
}

fn countCells(value: f32, comptime span: f32, limit: usize) usize {
    return @intFromFloat(clean(@floor(value / span), @floatFromInt(limit)));
}

/// Adjacent boxes share a rounded edge. Sub-cell rectangles may cover no samples.
fn cellSpan(origin: f32, size: f32, comptime span: f32, limit: usize) [2]usize {
    if (!std.math.isFinite(origin) or !std.math.isFinite(size)) return .{ 0, 0 };
    const max: f32 = @floatFromInt(limit);
    const start: usize = @intFromFloat(clean(@round(origin / span), max));
    const end: usize = @intFromFloat(clean(@round((origin + size) / span), max));
    return .{ start, @max(start, end) };
}

fn sampleSpan(origin: f32, size: f32, comptime span: f32, limit: usize) [2]usize {
    if (!std.math.isFinite(origin) or !std.math.isFinite(size)) return .{ 0, 0 };
    const max: f32 = @floatFromInt(limit);
    const start: usize = @intFromFloat(clean(@ceil(origin / span - 0.5), max));
    const end: usize = @intFromFloat(clean(@ceil((origin + size) / span - 0.5), max));
    return .{ start, @max(start, end) };
}

fn cellRect(x: f32, y: f32) Rect {
    return .{ .x = x * cell_width, .y = y * cell_height, .w = cell_width, .h = cell_height };
}

fn clampSpan(span: [2]usize, clip: [2]usize) [2]usize {
    const start = @max(span[0], clip[0]);
    return .{ start, @max(start, @min(span[1], clip[1])) };
}

fn clipToSnappedRow(clip: Rect, center: f32) Rect {
    // Test the shared position before snapping. A rounded wrapper edge
    // can otherwise drop a label whose shared center is inside the clip.
    const y = @floor(center / cell_height) * cell_height;
    const visible = center >= clip.y and center < clip.y + clip.h;
    return .{ .x = clip.x, .w = clip.w, .y = y, .h = if (visible) cell_height else 0 };
}

fn isButton(n: *const Node) bool {
    return if (n.tree.ax.get(n.id)) |ax| ax.r == .button else false;
}

fn singleLine(n: *const Node) bool {
    return n.props.nowrap or n.props.ctl != null or n.kind == .input or isButton(n);
}

fn inHorizontalScroller(n: *const Node) bool {
    var parent = n.parent;
    while (parent) |ancestor| : (parent = ancestor.parent) {
        if (ancestor.props.scrollx) return true;
    }
    return false;
}

fn columnsIn(box: Rect) usize {
    const space = @round((box.x + box.w) / cell_width) - @round(box.x / cell_width);
    return @intFromFloat(clean(space, max_cols));
}

pub fn isField(n: *const Node) bool {
    return n.kind == .input and n.props.range == null or n.kind == .textarea;
}

pub fn fieldValue(n: *const Node) []const u8 {
    return n.pending_value orelse n.props.val orelse "";
}

pub fn selectedOption(n: *const Node) ?usize {
    const options = n.props.options orelse return null;
    const value = fieldValue(n);
    for (options, 0..) |option, index| {
        if (std.mem.eql(u8, option[0], value)) return index;
    }
    return null;
}

const Glyphs = struct {
    bytes: []const u8,

    fn next(it: *Glyphs) ?u21 {
        while (it.bytes.len > 0) {
            const len = std.unicode.utf8ByteSequenceLength(it.bytes[0]) catch 1;
            const end = if (len <= it.bytes.len and std.unicode.utf8ValidateSlice(it.bytes[0..len])) len else 1;
            const cp = if (end == len) std.unicode.utf8Decode(it.bytes[0..end]) catch '?' else '?';
            it.bytes = it.bytes[end..];
            switch (cp) {
                // The presenter requires a UTF-8 terminal with East Asian
                // Ambiguous characters configured as narrow. Keep a bounded
                // allowlist and replace unsupported wide and emoji glyphs.
                '\n', ' '...'~', 0x00a1...0x00ac, 0x00ae...0x024f, 0x0370...0x0377, 0x037a...0x037f, 0x0384...0x038a, 0x038c, 0x038e...0x03a1, 0x03a3...0x0482, 0x048a...0x052f, 0x1e00...0x1eff, 0x2018...0x201f, '€', '─', '│', '├', '└', '┌', '┐', '┘', '┤', '┬', '┴', '┼', '‹', '›', '▴', '▾', '▸', '✓', '−', '⟳', '⏸', '⌕', '◉', '◦', ellipsis => return cp,
                0x00ad, 0x0300...0x036f, 0x0483...0x0489, 0x200b...0x200d, 0xfe0e, 0xfe0f => continue,
                0xa0 => return ' ',
                0x2010...0x2015 => return '-',
                '…' => return ellipsis,
                '←' => return '‹',
                '→' => return '›',
                '↑', '▲' => return '▴',
                '↓', '▼' => return '▾',
                '•', '●' => return '◉',
                '○' => return '◦',
                '▶' => return '▸',
                '⚡' => return '~',
                '⚙' => return '*',
                '🔍' => return '⌕',
                '⚠' => return '!',
                '📋' => return '#',
                else => return '?',
            }
        }
        return null;
    }
};

fn firstLine(bytes: []const u8) []const u8 {
    return bytes[0 .. std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len];
}

fn glyphCount(bytes: []const u8) usize {
    var glyphs: Glyphs = .{ .bytes = bytes };
    var len: usize = 0;
    while (glyphs.next()) |_| len += 1;
    return len;
}

const Pen = struct {
    box: Rect,
    clip: Rect,
    cols: usize,
    col: usize = 0,
    row: usize = 0,
    snapped_row: ?f32 = null,
    skip: usize = 0,
    single_line: bool = false,
    ellipsis_col: ?usize = null,
    stopped: bool = false,
    canvas_text: bool = false,
    bold: bool = false,
    target: i64 = 0,

    fn put(p: *Pen, s: *Screen, bytes: []const u8, ink: Color, focused: bool, mask: bool) void {
        var glyphs: Glyphs = .{ .bytes = bytes };
        while (glyphs.next()) |char| {
            if (p.single_line and (char == '\n' or p.col >= p.cols)) {
                p.stopped = true;
                return;
            }
            if (p.skip > 0) {
                p.skip -= 1;
                continue;
            }
            if (char == '\n' or p.col >= p.cols) {
                p.row += 1;
                p.col = 0;
                if (char == '\n') continue;
            }
            const x = @round(p.box.x / cell_width) + @as(f32, @floatFromInt(p.col));
            const y0 = if (p.canvas_text) p.box.y else if (p.single_line)
                (p.box.y + (p.box.h - cell_height) / 2) / cell_height
            else
                p.box.y / cell_height;
            const y = (p.snapped_row orelse @round(y0)) + @as(f32, @floatFromInt(p.row));
            if (!p.canvas_text and p.snapped_row == null and y >= @round((p.box.y + p.box.h) / cell_height)) return;
            const shown: u21 = if (mask) '*' else if (p.ellipsis_col == p.col) ellipsis else char;
            s.put(x, y, p.clip, shown, ink, focused, p.bold, p.target);
            p.col += 1;
        }
    }
};

pub fn measure(_: *anyopaque, n: *Node, max_width: f32, out: *[2]f32) void {
    if (n.kind == .select or (n.kind == .input and n.props.range != null)) {
        var columns: usize = 12;
        if (n.kind == .select) {
            columns = 1;
            for (n.props.options orelse &.{}) |option| {
                columns = @max(columns, glyphCount(firstLine(option[1])));
            }
            if (!n.props.na) columns += 1;
        }
        out.* = .{ @floatFromInt(columns * cell_width), @max(cell_height, n.props.lh orelse 0) };
        return;
    }
    var longest: usize = 0;
    var columns: usize = 0;
    var rows: usize = 1;
    const single_line = singleLine(n);
    const wraps = !single_line and !n.props.mc;
    const limit = if (wraps and std.math.isFinite(max_width))
        @max(1, countCells(max_width, cell_width, max_cols))
    else
        std.math.maxInt(usize);
    const field: native.Run = .{ .t = if (isField(n)) if (fieldValue(n).len == 0) n.props.ph orelse "" else fieldValue(n) else "" };
    const runs = if (isField(n)) &[_]native.Run{field} else n.props.runs orelse &.{};
    line: for (runs) |run| {
        var glyphs: Glyphs = .{ .bytes = run.t };
        while (glyphs.next()) |char| {
            if (single_line and char == '\n') break :line;
            if (char == '\n' or columns == limit) {
                longest = @max(longest, columns);
                columns = 0;
                rows += 1;
                if (char == '\n') continue;
            }
            columns += 1;
        }
    }
    const height = @max(@as(f32, @floatFromInt(rows * cell_height)), n.props.lh orelse 0);
    out.* = .{ @floatFromInt(@max(if (isField(n)) @as(usize, 1) else 0, @max(longest, columns)) * cell_width), height };
}

const Point = [2]f32;
const Paint = struct {
    clip: Rect,
    fill: Color = .{ 0, 0, 0, 1 },
    stroke: Color = .{ 0, 0, 0, 1 },
    alpha: f32 = 1,
    offset: Point = .{ 0, 0 },
    scale: Point = .{ 1, 1 },
    alignment: u2 = 0,
    baseline: u3 = 0,
    bold: bool = false,

    fn point(p: Paint, x: f32, y: f32) Point {
        return .{ x * p.scale[0] + p.offset[0], y * p.scale[1] + p.offset[1] };
    }

    fn color(p: Paint, base: Color) Color {
        var out = base;
        out[3] *= p.alpha;
        return out;
    }
};

const Path = struct {
    points: [256]Point = undefined,
    moves: [256]bool = undefined,
    len: usize = 0,
    start: usize = 0,
    rectangle: ?Rect = null,

    fn add(p: *Path, pt: Point) void {
        p.rectangle = null;
        if (p.len == p.points.len or !std.math.isFinite(pt[0]) or !std.math.isFinite(pt[1])) return;
        p.points[p.len] = pt;
        p.moves[p.len] = p.len == p.start;
        p.len += 1;
    }

    fn move(p: *Path, pt: Point) void {
        p.start = p.len;
        p.add(pt);
    }

    fn polygon(p: *const Path, s: *Screen, clip: Rect, ink: Color, even_odd: bool) void {
        if (p.len < 3) return;
        var min = p.points[0];
        var max = min;
        for (p.points[1..p.len]) |pt| {
            for (0..2) |axis| {
                min[axis] = @min(min[axis], pt[axis]);
                max[axis] = @max(max[axis], pt[axis]);
            }
        }
        const rect = (Rect{ .x = min[0], .y = min[1], .w = max[0] - min[0], .h = max[1] - min[1] }).intersect(clip);
        if (rect.w <= 0 or rect.h <= 0) return;
        const xs = cellSpan(rect.x, rect.w, cell_width, s.cols);
        const ys = cellSpan(rect.y, rect.h, cell_height / 2, s.rows * 2);
        for (ys[0]..ys[1]) |y| for (xs[0]..xs[1]) |x| {
            const px: f32 = @floatFromInt(x * cell_width + cell_width / 2);
            const py: f32 = @floatFromInt(y * (cell_height / 2) + cell_height / 4);
            const winding = p.windingAt(px, py);
            if (if (even_odd) @mod(winding, 2) != 0 else winding != 0) s.paintHalf(x, y, ink);
        };
    }

    fn windingAt(p: *const Path, x: f32, y: f32) i32 {
        var winding: i32 = 0;
        var start: usize = 0;
        for (0..p.len) |i| {
            // Filling closes each subpath implicitly.
            const end = i + 1 == p.len or p.moves[i + 1];
            const a = p.points[i];
            const b = p.points[if (end) start else i + 1];
            if ((a[1] > y) != (b[1] > y) and x < (b[0] - a[0]) * (y - a[1]) / (b[1] - a[1]) + a[0])
                winding += if (b[1] > a[1]) @as(i32, 1) else -1;
            if (end) start = i + 1;
        }
        return winding;
    }
};

fn line(s: *Screen, a: Point, b: Point, clip: Rect, color: Color) void {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    const count = @max(1, countCells(@max(@abs(dx) * 2, @abs(dy)), cell_width, max_cols * 4));
    for (0..count + 1) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
        const x = a[0] + dx * t;
        const y = a[1] + dy * t;
        if (!clip.contains(x, y)) continue;
        const col: usize = @intFromFloat(x / cell_width);
        const row: usize = @intFromFloat(y / (cell_height / 2));
        const xs = cellSpan(clip.x, clip.w, cell_width, s.cols);
        const ys = cellSpan(clip.y, clip.h, cell_height / 2, s.rows * 2);
        if (col >= xs[0] and col < xs[1] and row >= ys[0] and row < ys[1]) s.paintHalf(col, row, color);
    }
}

fn arcSweep(start: f32, end: f32, ccw: bool) f32 {
    const turn: f32 = 2 * std.math.pi;
    const difference = @as(f64, end) - @as(f64, start);
    const delta = if (ccw) -difference else difference;
    const sweep: f32 = @floatCast(if (delta >= turn) turn else @mod(delta, turn));
    return if (ccw) -sweep else sweep;
}

fn drawCanvas(s: *Screen, content: Rect, clip: Rect, commands: []const native.CanvasCmd) void {
    const box = content.intersect(clip);
    var paint: Paint = .{ .clip = box, .offset = .{ content.x, content.y } };
    var path: Path = .{};
    var stack: [32]Paint = undefined;
    var depth: usize = 0;
    for (commands) |cmd| switch (cmd) {
        .save => {
            if (depth < stack.len) stack[depth] = paint;
            depth += 1;
        },
        .restore => if (depth > 0) {
            depth -= 1;
            if (depth < stack.len) paint = stack[depth];
        },
        .translate => |v| paint.offset = paint.point(v[0], v[1]),
        .scale => |v| paint.scale = .{ paint.scale[0] * v[0], paint.scale[1] * v[1] },
        .fill_style => |v| if (v == .color) {
            paint.fill = v.color;
        },
        .stroke_style => |v| if (v == .color) {
            paint.stroke = v.color;
        },
        .global_alpha => |v| paint.alpha = v,
        .text_align => |v| paint.alignment = v,
        .font => |v| paint.bold = v.weight >= 600,
        .text_baseline => |v| paint.baseline = v,
        .fill_rect => |r| {
            const a = paint.point(r[0], r[1]);
            const b = paint.point(r[0] + r[2], r[1] + r[3]);
            s.fillCanvas((Rect{ .x = @min(a[0], b[0]), .y = @min(a[1], b[1]), .w = @abs(b[0] - a[0]), .h = @abs(b[1] - a[1]) }).intersect(paint.clip), paint.clip, paint.color(paint.fill));
        },
        .begin_path => path = .{},
        .move_to => |v| path.move(paint.point(v[0], v[1])),
        .line_to => |v| path.add(paint.point(v[0], v[1])),
        .rect => |r| {
            const only = path.len == 0;
            const origin = paint.point(r[0], r[1]);
            path.move(origin);
            path.add(paint.point(r[0] + r[2], r[1]));
            path.add(paint.point(r[0] + r[2], r[1] + r[3]));
            path.add(paint.point(r[0], r[1] + r[3]));
            path.add(origin);
            if (only and path.len == 5) {
                const limit = path.points[2];
                path.rectangle = .{ .x = @min(origin[0], limit[0]), .y = @min(origin[1], limit[1]), .w = @abs(limit[0] - origin[0]), .h = @abs(limit[1] - origin[1]) };
            }
        },
        .clip => if (path.rectangle) |rect| {
            paint.clip = paint.clip.intersect(rect);
        },
        .close_path => if (path.start < path.len) {
            path.add(path.points[path.start]);
        },
        .arc => |a| {
            const sweep = arcSweep(a.a0, a.a1, a.ccw);
            const segments: usize = if (sweep == 0 or a.r == 0) 0 else 16;
            for (0..segments + 1) |i| {
                const angle = a.a0 + sweep * @as(f32, @floatFromInt(i)) / 16;
                path.add(paint.point(a.x + a.r * @cos(angle), a.y + a.r * @sin(angle)));
            }
        },
        .fill => |even_odd| path.polygon(s, paint.clip, paint.color(paint.fill), even_odd),
        .stroke => {
            if (path.len > 1) for (1..path.len) |i| {
                if (!path.moves[i]) line(s, path.points[i - 1], path.points[i], paint.clip, paint.color(paint.stroke));
            };
        },
        .fill_text => |v| {
            const anchor = paint.point(v.x, v.y);
            const w: f32 = @floatFromInt(glyphCount(firstLine(v.t)) * cell_width);
            const shift = if (paint.alignment == 1) w / 2 else if (paint.alignment == 2) w else 0;
            const local_y = anchor[1] - content.y;
            const offset: f32 = if (paint.baseline == 1 or paint.baseline == 2) 0 else if (paint.baseline == 3) cell_height / 2 else 1;
            const row = @round(content.y / cell_height) + @floor((local_y - offset) / cell_height);
            var pen: Pen = .{ .box = .{ .x = anchor[0] - shift, .y = row }, .clip = paint.clip, .cols = max_cols, .single_line = true, .canvas_text = true, .bold = paint.bold };
            pen.put(s, v.t, paint.color(paint.fill), false, false);
        },
        else => {},
    };
}

test "terminal text cannot emit control sequences" {
    var glyphs: Glyphs = .{ .bytes = "a\x1b[2J\xc2\x9b\xe2\x86\x92" };
    var bytes: [8]u21 = undefined;
    var len: usize = 0;
    while (glyphs.next()) |ch| : (len += 1) bytes[len] = ch;
    try std.testing.expectEqualSlices(u21, &.{ 'a', '?', '[', '2', 'J', '?', '›' }, bytes[0..len]);
}

test "centered rows snap single-line labels across every cell phase" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 21, .rows = 4 };
    var ctx: u8 = 0;
    var tree = native.Tree.init(gpa, &ctx, measure);
    defer tree.deinit();
    try tree.apply(
        \\[["c",0,"view"],["c",2,"view"],["p",2,{"fd":"row","ai":"center","h":34,"fs":0,"bw":[0,0,1,0]}],
        \\["c",3,"view"],["p",3,{"w":32,"jc":"center","clip":true}],
        \\["c",4,"text"],["p",4,{"lh":18,"nowrap":true,"runs":[{"t":"P"}]}],["k",3,[4]],
        \\["c",5,"view"],["p",5,{"w":32,"jc":"center","clip":true}],
        \\["c",6,"text"],["p",6,{"lh":16.5,"nowrap":true,"ta":"center","runs":[{"t":"C"}]}],["k",5,[6]],
        \\["c",7,"text"],["p",7,{"w":32,"lh":18,"ta":"right","runs":[{"t":"R"}]}],
        \\["c",8,"view"],["p",8,{"w":16,"jc":"center","clip":true}],
        \\["c",9,"text"],["p",9,{"w":32,"nowrap":true,"runs":[{"t":"ABCD"}]}],["k",8,[9]],
        \\["c",10,"view"],["p",10,{"w":16}],
        \\["c",11,"text"],["p",11,{"nowrap":true,"runs":[{"t":"T"}]}],
        \\["c",12,"text"],["p",12,{"nowrap":true,"runs":[{"t":"B"}]}],["k",10,[11,12]],
        \\["c",13,"text"],["p",13,{"w":16,"runs":[{"t":"M\nN"}]}],
        \\["c",14,"text"],["p",14,{"pos":"absolute","ins":[0,null,null,160],"runs":[{"t":"I"}]}],
        \\["k",2,[3,5,7,8,10,13,14]],["k",0,[2]],["r",0]]
    );
    tree.width = s.width();
    tree.height = s.height();
    var split_independently = false;
    for (0..cell_height) |phase| {
        var buf: [64]u8 = undefined;
        try tree.apply(try std.fmt.bufPrint(&buf, "[[\"x\",2,0,{d},null,null,null]]", .{phase}));
        tree.layout();
        const content = tree.get(2).?.content();
        try std.testing.expectEqual(@as(f32, @floatFromInt(phase)), content.y);
        const pid = tree.get(4).?.content();
        const command = tree.get(6).?.content();
        split_independently = split_independently or
            @round((pid.y + (pid.h - cell_height) / 2) / cell_height) !=
                @round((command.y + (command.h - cell_height) / 2) / cell_height);
        s.draw(tree.get(0), -1);
        const row: usize = @intFromFloat(@floor((content.y + content.h / 2) / cell_height));
        const multiline_top: usize = @intFromFloat(@round(tree.get(13).?.content().y / cell_height));
        const independent_row = (phase + 8) / cell_height;
        for (0..s.rows) |y| {
            const cells = s.cells[y * s.cols ..][0..s.cols];
            try std.testing.expectEqual(@as(u21, if (y == row) 'P' else ' '), cells[0].char);
            try std.testing.expectEqual(@as(u21, if (y == row) 'C' else ' '), cells[5].char);
            try std.testing.expectEqual(@as(u21, if (y == row) 'R' else ' '), cells[11].char);
            try std.testing.expectEqual(@as(u21, if (y == row) 'A' else ' '), cells[12].char);
            try std.testing.expectEqual(@as(u21, if (y == row) ellipsis else ' '), cells[13].char);
            try std.testing.expectEqual(@as(u21, if (y == multiline_top) 'T' else if (y == multiline_top + 1) 'B' else ' '), cells[14].char);
            try std.testing.expectEqual(@as(u21, ' '), cells[15].char);
            try std.testing.expectEqual(@as(u21, if (y == multiline_top) 'M' else if (y == multiline_top + 1) 'N' else ' '), cells[16].char);
            try std.testing.expectEqual(@as(u21, if (y == independent_row) 'I' else ' '), cells[20].char);
        }
    }
    try std.testing.expect(split_independently);
}

test "terminal repaints shortened rows in a synchronized update" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 5, .rows = 1 };
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    s.draw(null, -1);
    var pen: Pen = .{ .box = s.bounds(), .clip = s.bounds(), .cols = s.cols };
    pen.put(s, "é\u{ad}→☃äZ", default_ink, false, false);
    try s.write(&output.writer);
    try std.testing.expect(std.mem.endsWith(u8, output.written(), "é›?äZ\x1b[0m\x1b[?2026l"));

    output.clearRetainingCapacity();
    s.draw(null, -1);
    pen.col = 0;
    pen.put(s, "é", default_ink, false, false);
    pen.col = 4;
    pen.put(s, "Z", default_ink, false, false);
    try s.write(&output.writer);
    try std.testing.expectEqualStrings("\x1b[?2026h\x1b[0m\x1b[1;1H\x1b[2K\x1b[27;22;38;2;235;235;235;48;2;15;17;21mé   Z\x1b[0m\x1b[?2026l", output.written());
    output.clearRetainingCapacity();
    try s.write(&output.writer);
    try std.testing.expectEqualStrings("", output.written());
}

test "drawn checkbox and radio marks show their state at one column" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 5, .rows = 1 };
    var ctx: u8 = 0;
    var tree = native.Tree.init(gpa, &ctx, measure);
    defer tree.deinit();
    try tree.apply(
        \\[["c",0,"view"],["p",0,{"fd":"row","ai":"center"}],
        \\["c",1,"view"],["p",1,{"ctl":"checkbox","w":8,"h":12}],
        \\["c",2,"view"],["p",2,{"ctl":"checkbox","on":true,"w":8,"h":12}],
        \\["c",3,"view"],["p",3,{"ctl":"checkbox","mix":true,"w":8,"h":12}],
        \\["c",4,"view"],["p",4,{"ctl":"radio","w":8,"h":12}],
        \\["c",5,"view"],["p",5,{"ctl":"radio","on":true,"w":8,"h":12}],
        \\["k",0,[1,2,3,4,5]],["r",0]]
    );
    tree.width = s.width();
    tree.height = s.height();
    tree.layout();
    s.draw(tree.get(0), 3);
    for ([_]u21{ '☐', '☑', '⊟', '◦', '◉' }, s.cells[0..5]) |mark, cell| {
        try std.testing.expectEqual(mark, cell.char);
    }
    try std.testing.expect(s.cells[2].focus);
}

test "terminal controls share a paint and target cell across all vertical phases" {
    const V = @import("../../native_ui/ui.zig").View(
        \\<row id="root" height="34" align="center" shrink="0" gap="4">
        \\  <control id="drawn" value="D" width="56" height="22" padding="2,8,0,0" background="#204060" />
        \\  <button id="button" width="56" height="33" padding="4,8,0,0" background="#204060">
        \\    <text id="label">B</text>
        \\  </button>
        \\  <checkbox id="check" width="4" height="7" checked="true" background="#204060" />
        \\  <radio id="radio" width="4" height="9" />
        \\  <view id="plain" width="3" height="7" />
        \\</row>
    );
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 18, .rows = 4 };
    var ctx: u8 = 0;
    var tree = native.Tree.init(gpa, &ctx, measure);
    defer tree.deinit();
    tree.controls = .{ .check = false, .button = false };
    try V.prepare(&tree, 100);
    const root = try V.mount(&tree, 1, 100, &.{});
    const drawn = V.id("drawn", 1);
    const button = V.id("button", 1);
    const label = V.id("label", 1);
    const check = V.id("check", 1);
    const radio = V.id("radio", 1);
    tree.root = tree.get(root);
    tree.width = s.width();
    tree.height = s.height();
    for (0..cell_height) |phase| {
        var buf: [64]u8 = undefined;
        try tree.apply(try std.fmt.bufPrint(&buf, "[[\"x\",{d},0,{d},null,null,null]]", .{ root, phase }));
        tree.layout();
        const controls = [_]struct { id: i64, target: i64, glyph: u21, text: bool }{
            .{ .id = drawn, .target = drawn, .glyph = 'D', .text = true },
            .{ .id = button, .target = label, .glyph = 'B', .text = true },
            .{ .id = check, .target = check, .glyph = '☑', .text = false },
            .{ .id = radio, .target = radio, .glyph = '◦', .text = false },
        };
        for (controls) |control| {
            s.draw(tree.root, control.id);
            const node = tree.get(control.id).?;
            const box = if (control.text) node.content() else node.frame;
            const x: usize = if (control.text)
                @as(usize, @intFromFloat(@round(box.x / cell_width))) + (columnsIn(box) - 1) / 2
            else
                @intFromFloat(@floor((box.x + box.w / 2) / cell_width));
            const box_center = box.y + box.h / 2;
            const layout_row = tree.root.?.content();
            const row_center = layout_row.y + layout_row.h / 2;
            const expected_center = if (control.text and @abs(box_center - row_center) <= 1) row_center else box_center;
            const y: usize = @intFromFloat(@floor(expected_center / cell_height));
            const cell = s.cells[y * s.cols + x];
            try std.testing.expectEqual(control.glyph, cell.char);
            try std.testing.expect(cell.focus);
            try std.testing.expectEqual(control.target, s.targetAt(x, y));
            if (control.text or control.id == check) try std.testing.expectEqual(Rgb{ 32, 64, 96 }, cell.paper);
        }
        for (0..s.rows) |y| for (0..s.cols) |x| {
            try std.testing.expect(s.targetAt(x, y) != V.id("plain", 1));
        };
    }
}

test "terminal mark targets follow clipping, paint order and pointer events" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 4, .rows = 3 };
    var ctx: u8 = 0;
    var tree = native.Tree.init(gpa, &ctx, measure);
    defer tree.deinit();
    try tree.apply(
        \\[["c",0,"view"],["c",1,"view"],["p",1,{"w":32,"h":20,"clip":true}],
        \\["c",2,"view"],["p",2,{"pos":"absolute","ins":[16,null,null,1],"w":4,"h":8,"ctl":"checkbox","click":true}],
        \\["c",3,"view"],["p",3,{"pos":"absolute","ins":[16,null,null,9],"w":4,"h":8,"ctl":"radio","click":true}],
        \\["c",4,"view"],["p",4,{"pos":"absolute","ins":[16,null,null,17],"w":4,"h":8,"ctl":"radio","click":true,"dis":true}],
        \\["c",5,"view"],["p",5,{"pos":"absolute","ins":[16,null,null,8],"w":8,"h":16,"bg":{"color":[60,70,80,1]}}],
        \\["k",1,[2]],["k",0,[1,3,4,5]],["r",0]]
    );
    tree.width = s.width();
    tree.height = s.height();
    tree.layout();
    s.draw(tree.root, 0);
    try std.testing.expectEqual(@as(u21, ' '), s.cells[s.cols].char);
    try std.testing.expect(s.targetAt(0, 1) != 2);
    try std.testing.expectEqual(@as(u21, ' '), s.cells[s.cols + 1].char);
    try std.testing.expectEqual(@as(i64, 5), s.targetAt(1, 1));
    try std.testing.expectEqual(@as(u21, '◦'), s.cells[s.cols + 2].char);
    try std.testing.expectEqual(@as(i64, 4), s.targetAt(2, 1));
    try tree.apply(
        \\[["p",3,{"pos":"absolute","ins":[16,null,null,9],"w":4,"h":8,"ctl":"radio","click":true,"pe":"none"}],
        \\["x",5,16,0,null,null,null]]
    );
    tree.layout();
    s.draw(tree.root, 0);
    try std.testing.expectEqual(@as(u21, '◦'), s.cells[s.cols + 1].char);
    try std.testing.expect(s.targetAt(1, 1) != 3);
}

test "canvas fills separate subpaths and honors fill rules" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 8, .rows = 4 };
    const bounds = s.bounds();
    const red: Color = .{ 255, 0, 0, 1 };
    s.draw(null, -1);
    drawCanvas(s, bounds, bounds, &.{
        .{ .fill_style = .{ .color = red } },
        .{ .move_to = .{ 0, 0 } },
        .{ .line_to = .{ 16, 0 } },
        .{ .line_to = .{ 16, 16 } },
        .{ .line_to = .{ 0, 16 } },
        .{ .rect = .{ 32, 0, 16, 16 } },
        .{ .fill = false },
    });
    for (0..6) |x| {
        try std.testing.expectEqual(if (x < 2 or x >= 4) @as(Rgb, .{ 255, 0, 0 }) else (Cell{}).top, s.cells[x].top);
    }
    for ([_]bool{ false, true }) |even_odd| {
        s.draw(null, -1);
        drawCanvas(s, bounds, bounds, &.{
            .{ .fill_style = .{ .color = red } },
            .{ .rect = .{ 0, 0, 40, 40 } },
            .{ .rect = .{ 8, 8, 24, 24 } },
            .{ .fill = even_odd },
        });
        try std.testing.expectEqual(if (even_odd) (Cell{}).top else @as(Rgb, .{ 255, 0, 0 }), s.cells[s.cols + 2].top);
    }
    s.draw(null, -1);
    s.fillCanvas(.{ .w = cell_width, .h = cell_height / 2 }, bounds, red);
    try std.testing.expectEqual(upper_half, s.cells[0].glyph());
    try std.testing.expectEqual(@as(Rgb, .{ 255, 0, 0 }), s.cells[0].foreground());
}

test "terminal canvas fills full arcs in either direction" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 6, .rows = 3 };
    const bounds = s.bounds();
    const turn: f32 = 2 * std.math.pi;
    for ([_]bool{ false, true }) |ccw| {
        s.draw(null, -1);
        drawCanvas(s, bounds, bounds, &.{
            .{ .fill_style = .{ .color = .{ 255, 0, 0, 1 } } },
            .{ .arc = .{ .x = 24, .y = 24, .r = 16, .a0 = 0, .a1 = if (ccw) -turn else turn, .ccw = ccw } },
            .{ .fill = false },
        });
        try std.testing.expectEqual(@as(Rgb, .{ 255, 0, 0 }), s.cells[s.cols + 2].top);
        try std.testing.expectEqual((Cell{}).top, s.cells[s.cols].top);
    }
}

test "monitor separators accents and tree labels retain their glyphs" {
    var glyphs: Glyphs = .{ .bytes = "45°C · José ├─ Łódź Телеграм Αθήνα € ș" };
    var actual: [96]u8 = undefined;
    var len: usize = 0;
    while (glyphs.next()) |cp| len += try std.unicode.utf8Encode(cp, actual[len..]);
    try std.testing.expectEqualStrings("45°C · José ├─ Łódź Телеграм Αθήνα € ș", actual[0..len]);
}

test "canvas rect clip contains text and restores the prior viewport" {
    const s = try std.testing.allocator.create(Screen);
    defer std.testing.allocator.destroy(s);
    s.* = .{ .cols = 6, .rows = 2 };
    s.draw(null, -1);
    const bounds = s.bounds();
    drawCanvas(s, bounds, bounds, &.{
        .save,
        .begin_path,
        .{ .rect = .{ 0, 0, 16, 16 } },
        .{ .clip = false },
        .{ .fill_text = .{ .t = "ABCDEF", .x = 0, .y = 12 } },
        .restore,
        .{ .fill_text = .{ .t = "Z", .x = 40, .y = 12 } },
    });
    try std.testing.expectEqual(@as(u21, 'A'), s.cells[0].char);
    try std.testing.expectEqual(@as(u21, 'B'), s.cells[1].char);
    try std.testing.expectEqual(@as(u21, ' '), s.cells[2].char);
    try std.testing.expectEqual(@as(u21, 'Z'), s.cells[5].char);
}

test "single-line text and fields measure and paint only through the first hard break" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 5, .rows = 1 };
    var ctx: u8 = 0;
    var tree = native.Tree.init(gpa, &ctx, measure);
    defer tree.deinit();
    try tree.apply(
        \\[["c",2,"text"],["p",2,{"nowrap":true,"ta":"right","runs":[{"t":"A"},{"t":"B\nC"},{"t":"DEFG"}]}],
        \\["c",3,"input"],["p",3,{"ph":"AB\nCDEF"}],["c",4,"input"],["p",4,{"val":"AB\nCDEF"}]]
    );
    for ([_]i64{ 2, 3, 4 }) |id| {
        const node = tree.get(id).?;
        var size: [2]f32 = undefined;
        measure(&ctx, node, s.width(), &size);
        try std.testing.expectEqual([2]f32{ 16, 16 }, size);
        s.draw(null, 0);
        const box = if (id == 4) Rect{ .w = cell_width, .h = cell_height } else s.bounds();
        s.nodeText(node, box, s.bounds(), 4, null, 0, null);
        const expected = if (id == 2) "   AB" else if (id == 3) "AB   " else "B    ";
        for (s.cells[0..5], expected) |cell, char| try std.testing.expectEqual(@as(u21, char), cell.char);
    }
}

test "horizontal scrollers clip text at its original alignment" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 4, .rows = 1 };
    var ctx: u8 = 0;
    var tree = native.Tree.init(gpa, &ctx, measure);
    defer tree.deinit();
    try tree.apply(
        \\[["c",2,"view"],["p",2,{"scrollx":true}],["c",3,"text"],
        \\["p",3,{"nowrap":true,"ta":"right","runs":[{"t":"ABCD"}]}],["k",2,[3]]]
    );
    const node = tree.get(3).?;
    const box: Rect = .{ .x = -16, .w = 48, .h = 16 };
    const clip: Rect = .{ .w = 16, .h = 16 };
    for ([_]bool{ true, false }) |scrolls| {
        tree.get(2).?.props.scrollx = scrolls;
        s.draw(null, 0);
        s.nodeText(node, box, clip, 0, null, 0, null);
        try std.testing.expectEqual(@as(u21, 'A'), s.cells[0].char);
        try std.testing.expectEqual(@as(u21, if (scrolls) 'B' else ellipsis), s.cells[1].char);
        try std.testing.expectEqual(@as(u21, ' '), s.cells[2].char);
    }
}

test "terminal canvas normalizes arc sweeps in the requested direction" {
    const turn: f32 = 2 * std.math.pi;
    for ([_]bool{ false, true }) |ccw| {
        const direction: f32 = if (ccw) -1 else 1;
        try std.testing.expectEqual(direction * turn, arcSweep(0, direction * turn, ccw));
        try std.testing.expectEqual(direction * turn, arcSweep(0, direction * turn * 2, ccw));
        try std.testing.expectEqual(@as(f32, 0), arcSweep(0, -direction * turn, ccw));
        try std.testing.expectEqual(@as(f32, 0), arcSweep(0, -direction * turn * 2, ccw));
        try std.testing.expectApproxEqAbs(direction * turn * 0.75, arcSweep(0, -direction * turn * 0.25, ccw), 0.00001);
        try std.testing.expectApproxEqAbs(direction * turn * 0.25, arcSweep(0, direction * turn * 0.25, ccw), 0.00001);
    }
}

test "terminal paints selected labels and the slider thumb as focus targets" {
    const gpa = std.testing.allocator;
    const s = try gpa.create(Screen);
    defer gpa.destroy(s);
    s.* = .{ .cols = 5, .rows = 2 };
    var ctx: u8 = 0;
    var tree = native.Tree.init(gpa, &ctx, measure);
    defer tree.deinit();
    try tree.apply(
        \\[["c",1,"view"],["p",1,{"fd":"column"}],
        \\ ["c",2,"select"],["p",2,{"w":40,"h":16,"options":[["a","A"],["b","Beta"]],"val":"b"}],
        \\ ["c",3,"input"],["p",3,{"w":40,"h":16,"range":[0,4,1],"val":"2"}],
        \\ ["k",1,[2,3]],["r",1]]
    );
    tree.width = s.width();
    tree.height = s.height();
    tree.layout();
    s.draw(tree.root, 3);
    for ([_]u21{ 'B', 'e', 't', 'a', '▾' }, 0..) |char, col| {
        try std.testing.expectEqual(char, s.cells[col].char);
        try std.testing.expectEqual(@as(i64, 2), s.targetAt(col, 0));
    }
    for ([_]u21{ '─', '─', '◉', '─', '─' }, 0..) |char, col| {
        try std.testing.expectEqual(char, s.cells[5 + col].char);
        try std.testing.expectEqual(@as(i64, 3), s.targetAt(col, 1));
        try std.testing.expect(s.cells[5 + col].focus);
    }
    try tree.acceptUiValue(3, "4");
    s.draw(tree.root, 3);
    try std.testing.expectEqual(@as(u21, '◉'), s.cells[9].char);
}
