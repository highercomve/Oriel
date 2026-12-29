//! How the System Monitor differs in a terminal (-Dtui): its header, footer,
//! table columns, chart metrics, cell-sized controls, available actions,
//! shortcuts and sampling workers. The app reads these choices and calls these
//! hooks at fixed points; on the desktop they keep the shared behavior.
const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const ui = oriel.ui;
const view = @import("monitor_view.zig");
const sid = view.sid;
const text = view.text;
const label = view.label;
const display = view.display;

const enabled = oriel.options.tui;

/// A terminal build isn't updated from inside the app.
pub const can_update = !enabled;
/// Process rows show and hide columns with the width, so a resize renders them.
pub const process_columns_follow_width = enabled;
/// Height of one row in the memory chart, in layout pixels.
pub const memory_row_height: f32 = if (enabled) 32 else 35;
/// Telemetry commands share a sampler lock. A second worker leaves room for
/// other work without idle workers rotating through samples.
/// Null: Oriel's default.
pub const command_workers = if (enabled and builtin.os.tag == .linux) 2 else null;

// View widths, in layout pixels.
/// Full title, sampling status and all shortcut hints.
const standard_width = 520;
/// Presenter name, sample time and version too.
const wide_width = 760;
/// Room for the user, state and threads columns.
const full_table_width = 840;

const action_columns = 12;
const extra_columns = .{ "process-user-column", "process-state-column", "process-threads-column" };

/// Once, after the shell is mounted.
pub fn setup(e: *ui.Engine) !void {
    if (!enabled) return;
    // The shared view is static here; the terminal changes the row's
    // flex wrap and keeps the footer status elastic at narrow widths.
    try e.tree.reserveUiProps(sid("toolbar"), 4096);
    try e.tree.reserveUiProps(sid("footer-status"), 4096);
    try display(e, sid("brand-icon"), false);
    try display(e, sid("update"), false);
    try text(e, sid("presenter"), "TUI");
    try label(e, sid("settings"), "Settings");
    var footer = e.tree.get(sid("footer-status")).?.props;
    footer.nowrap = true;
    footer.fs = 1;
    footer.minw = .{ .px = 0 };
    try e.tree.updateUiProps(sid("footer-status"), footer);
    var toolbar = e.tree.get(sid("toolbar")).?.props;
    toolbar.fw = "wrap";
    try e.tree.updateUiProps(sid("toolbar"), toolbar);
    try table_header(e);
    try header(e);
}

fn table_header(e: *ui.Engine) !void {
    const cell = oriel.platform.terminalCellSize() orelse return;
    const action_heading = sid("process-action-heading");
    for (e.tree.get(sid("process-header")).?.kids.items) |column| {
        try e.tree.reserveUiProps(column.id, 1024);
        var props = column.props;
        props.nowrap = true;
        if (column.id == action_heading) {
            props.w = .{ .px = action_columns * cell.width };
            props.ta = "center";
        } else {
            props.fs = 1;
            props.minw = .{ .px = 0 };
        }
        try e.tree.updateUiProps(column.id, props);
    }
}

/// Fits the header, footer hint and table header to the current width.
pub fn header(e: *ui.Engine) !void {
    if (!enabled) return;
    const wide = e.tree.width >= wide_width;
    const standard = e.tree.width >= standard_width;
    try display(e, sid("sample-dot"), standard);
    try display(e, sid("presenter"), wide);
    try display(e, sid("perf"), wide);
    try display(e, sid("app-version"), wide);
    try display(e, sid("status"), standard);
    try text(e, sid("brand-title"), if (standard) "Oriel System Monitor" else "System Monitor");
    try text(e, sid("footer-hint"), if (standard) "O Overview · P Processes · Tab Focus · Ctrl+C Quit" else "P Processes · Ctrl+C Quit");
    inline for (extra_columns) |name| try display(e, sid(name), e.tree.width >= full_table_width);
}

/// The header's sample time and status, shorter than the desktop's.
/// False on the desktop: the driver writes its own.
pub fn sample_status(e: *ui.Engine, sample_time_ms: f64, paused: bool, clock: []const u8) !bool {
    if (!enabled) return false;
    var buf: [128]u8 = undefined;
    try text(e, sid("perf"), try std.fmt.bufPrint(&buf, "{d:.1} ms", .{sample_time_ms}));
    try text(e, sid("status"), if (paused) "Paused" else try std.fmt.bufPrint(&buf, "Live · {s}", .{clock}));
    return true;
}

/// The CPU legend spaced in whole cells; entries that don't fit are left out.
/// False on the desktop: the chart draws its own.
pub fn cpu_legend(p: *ui.Program, width: f32, names: []const []const u8, values: []const f64, colors: []const u24) !bool {
    const cell = oriel.platform.terminalCellSize() orelse return false;
    var x: f32 = 0;
    for (names, values, colors) |name, value, color| {
        var buf: [48]u8 = undefined;
        const caption = try std.fmt.bufPrint(&buf, "{s} {d:.1}%", .{ name, value });
        const caption_width = @as(f32, @floatFromInt(caption.len)) * cell.width;
        if (x + caption_width > width) break;
        p.fillStyle(oriel.canvas.rgb(color));
        p.fillText(caption, x, 13);
        x += caption_width + 3 * cell.width;
    }
    return true;
}

/// The desktop's 6 px bar can disappear between terminal rows.
/// Give it a full cell so it has room between the two text rows.
pub fn disk_bar(e: *ui.Engine, id: i64) !void {
    const cell = oriel.platform.terminalCellSize() orelse return;
    try view.height(e, id, cell.height);
}

/// A newly mounted GPU row: a terminal has no clipboard, so no copy buttons.
pub fn gpu_row(e: *ui.Engine, id: i64) !void {
    if (!enabled) return;
    try display(e, view.GpuRow.id("copy-path", id), false);
    try display(e, view.GpuRow.id("copy-command", id), false);
}

/// A newly mounted process row: one cell-sized action, no copy button.
pub fn process_row(e: *ui.Engine, id: i64) !void {
    const cell = oriel.platform.terminalCellSize() orelse return;
    try display(e, view.Row.id("copy", id), false);
    const column = view.Row.id("action-column", id);
    try e.tree.reserveUiProps(column, 1024);
    var track = e.tree.get(column).?.props;
    track.w = .{ .px = action_columns * cell.width };
    track.fs = 0;
    track.ai = "center";
    try e.tree.updateUiProps(column, track);

    const action = view.Row.id("actions", id);
    try e.tree.reserveUiProps(action, 1024);
    var props = e.tree.get(action).?.props;
    props.w = track.w;
    props.h = .{ .px = cell.height };
    props.bg = .{ .color = oriel.canvas.rgb(0x21262d) };
    props.col = oriel.canvas.rgb(0xf0f6fc);
    try e.tree.updateUiProps(action, props);
    if (builtin.os.tag != .windows) try label(e, action, "Terminate…");
}

/// Shows the same columns in a process row as in the table header.
pub fn process_columns(e: *ui.Engine, id: i64) !void {
    if (!enabled) return;
    inline for (extra_columns) |name| try display(e, view.Row.id(name, id), e.tree.width >= full_table_width);
}

/// The process menu without its clipboard section.
pub fn process_actions(e: *ui.Engine, id: i64) !void {
    if (!enabled) return;
    try display(e, view.Actions.id("copy-section", id), false);
    try display(e, view.Actions.id("copy-divider", id), false);
}

pub const Shortcut = enum { overview, processes };

/// An unmodified O or P, not a repeat, in a "key" event's [key, modifiers, repeat].
pub fn shortcut(args: []const std.json.Value) ?Shortcut {
    if (!enabled) return null;
    if (args.len != 3 or args[0] != .string or args[1] != .integer or args[1].integer != 0 or args[2] != .bool or args[2].bool) return null;
    if (std.ascii.eqlIgnoreCase(args[0].string, "p")) return .processes;
    if (std.ascii.eqlIgnoreCase(args[0].string, "o")) return .overview;
    return null;
}
