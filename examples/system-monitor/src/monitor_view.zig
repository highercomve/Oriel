//! The parts of the .oriel view shared by its driver (oriel_monitor.zig) and
//! the terminal's changes to it (monitor_terminal.zig): the templates both
//! address, the shell's node ids and edits of single nodes.
const oriel = @import("oriel");
const ui = oriel.ui;

pub const Shell = ui.View(@embedFile("monitor.oriel"));
pub const Row = ui.View(@embedFile("process.oriel"));
pub const GpuRow = ui.View(@embedFile("gpu_process.oriel"));
pub const Actions = ui.View(@embedFile("actions.oriel"));

/// Where the shell is mounted.
pub const root_id: i64 = 10;

/// A named node of the mounted shell.
pub fn sid(comptime name: []const u8) i64 {
    return Shell.id(name, root_id);
}
pub fn text(e: *ui.Engine, id: i64, value: []const u8) !void {
    if (!try e.tree.updateText(id, value)) return error.InvalidTextNode;
}
pub fn label(e: *ui.Engine, id: i64, value: []const u8) !void {
    var props = e.tree.get(id).?.props;
    const runs = [_]@TypeOf(props.runs.?[0]){.{ .t = value, .sz = props.fz orelse 14, .c = props.col orelse .{ 230, 232, 236, 1 } }};
    props.runs = &runs;
    props.al = value;
    try e.tree.updateUiProps(id, props);
}
pub fn height(e: *ui.Engine, id: i64, px: f32) !void {
    var props = e.tree.get(id).?.props;
    if (props.h != null and props.h.? == .px and props.h.?.px == px) return;
    props.h = .{ .px = px };
    try e.tree.updateUiProps(id, props);
}
/// display: none or not (the web frontend's `hidden` class).
pub fn display(e: *ui.Engine, id: i64, on: bool) !void {
    var props = e.tree.get(id).?.props;
    if (props.none == !on) return;
    props.none = !on;
    try e.tree.updateUiProps(id, props);
}
