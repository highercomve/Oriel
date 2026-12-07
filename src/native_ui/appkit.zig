//! The native renderer's AppKit backend (macOS, docs/native-renderer.md).
//!
//! Like the GTK backend: one view (`OrielNuiView`, flipped, so y goes down)
//! draws the boxes, text and icons with CoreGraphics and CoreText
//! (apple_draw.zig, shared with UIKit), and real NSTextField / NSTextView /
//! NSPopUpButton controls sit over the fields at their nodes' frames.
//! Clicks, scrolling and keys are hit-tested on the node tree in Zig.
//!
//! Main thread only. A surface is found by its token (timers and command
//! answers that arrive after its window closed find nothing).

const std = @import("std");
const apple = @import("../platform/apple/apple.zig");
const engine_mod = @import("engine.zig");
const tree_mod = @import("tree.zig");
const drop_mod = @import("drop.zig");
const draw = @import("apple_draw.zig");
const media = @import("media.zig");
const Shell = @import("../platform/macos/Shell.zig");
const Engine = engine_mod.Engine;
const Node = tree_mod.Node;
const Object = apple.Object;
const id = apple.id;
const SEL = apple.c.SEL;
const BOOL = apple.c.BOOL;
const NSRect = apple.NSRect;
const NSPoint = apple.NSPoint;
const NSSize = apple.NSSize;

const log = std.log.scoped(.native_ui);

/// Run a command for the surface `token`; answer with `resolve(token, ...)`.
pub const Invoke = *const fn (ctx: ?*anyopaque, token: u64, call_id: u32, cmd: []const u8, args_json: []const u8) void;

pub const Surface = struct {
    gpa: std.mem.Allocator,
    token: u64,
    engine: *Engine = undefined,
    /// The display link (+1) pacing the page's animation frames
    /// (request_display_frame), or nil until the page asks for one.
    display_link: Object = apple.nil,
    /// The page asked for an animation frame since the last one.
    frame_wanted: bool = false,
    /// Fonts to load while idle (warm_fonts), the commonest first.
    warm: std.ArrayListUnmanaged(engine_mod.FontSpec) = .empty,
    /// The page's pending timers and when they're due (CFAbsoluteTime):
    /// an idle warm waits while one is due soon.
    timer_dues: std.ArrayListUnmanaged(TimerDue) = .empty,
    /// The drawing view (+1), the window's content view.
    view: Object,
    transparent: bool,
    invoke_fn: Invoke,
    invoke_ctx: ?*anyopaque,
    /// Field controls by node id (+1 each, subviews of `view`).
    fields: std.AutoHashMapUnmanaged(i64, Field) = .empty,
    /// <video> players by node (media.zig), made by the page's first
    /// host.media call for one; placed like fields (syncVideos).
    videos: std.AutoHashMapUnmanaged(i64, *Video) = .empty,
    /// Sampling the players is queued (every media.sample_ms while there
    /// are any), and a sooner one after an operation.
    video_timer: bool = false,
    video_kick: bool = false,
    /// A player was made since the last syncVideos (from a call that may
    /// lay nothing out): placed at the next sample.
    video_unplaced: bool = false,
    hovered: i64 = 0,
    updating: bool = false,
    dark: bool = false,
    /// The text measures kept in the nodes (apple_draw.measureText) hold
    /// while this holds; bumped when the text may measure differently.
    text_epoch: u64 = 1,
    pointer_hand: bool = false,
    /// The field node that has the keyboard (0: none), as the page last
    /// heard it ("focus"/"blur"), and whether a check is queued.
    focused: i64 = 0,
    focus_check_queued: bool = false,
    /// The mouse's last move, sent to the page at the next display frame
    /// (one a frame, however fast the mouse reports).
    /// The tree's node count after the last layout, and whether a trim of
    /// its emptied pool slabs is due (trimPools, 2 s after a big drop).
    node_count: usize = 0,
    trim_queued: bool = false,
    /// Scroll indicators showing (flash): redrawn each frame until then.
    flash_queued: bool = false,
    flash_until: i64 = 0,
    move: ?PendingMove = null,
    /// Accessibility: on since an assistive technology asked (the page
    /// sends its tree), the elements made for it by id (+1 each), and
    /// whether to tell it the layout changed after the next layout.
    a11y: bool = false,
    ax_elements: std.AutoHashMapUnmanaged(i64, Object) = .empty,
    ax_dirty: bool = false,
    /// The accent color the page last heard (platform.accent, "accent").
    accent: [3]u8 = .{ 0, 0, 0 },
    /// Drags over the page (draggingEntered): one session per drag that
    /// enters, a drag is over the page now (until it leaves or drops),
    /// what it carries, and the operation AppKit was last told.
    drag_session: u32 = 0,
    drag_inside: bool = false,
    drag_kinds: DragKinds = .{},
    drag_op: c_ulong = 0,
    /// The window's label (ORIEL_NUI_SNAPSHOT file names).
    label: []u8 = &.{},
    snapshot_queued: bool = false,
    /// How long the last frame's render took (µs): the next waits at least
    /// twice that, so rendering leaves the main thread half free.
    render_us: u64 = 0,
};

const Field = struct {
    /// A plain view (+1) in the page's view, clipped to the part of the
    /// field the page shows (a field half scrolled out of its container is
    /// cut there, as in a browser): the control is its only subview.
    holder: Object,
    /// The text field, popup, or (text areas) the scroll view around the
    /// text view (held by `holder`).
    outer: Object,
    /// What has the text: the same, or the text view.
    inner: Object,
    /// An NSSlider (<input type=range>): no text, placeholder or font.
    slider: bool = false,
    /// An NSButton checkbox or radio (kind check): its state is the page's
    /// (Props on/mix), set again after each click.
    check: bool = false,
    /// An NSButton push button (kind button): the page's label, font and
    /// color in its title, the bezel the platform's.
    button: bool = false,
    /// A push button's look as last set (buttonLook's hash of it).
    look: u64 = 0,
    /// <input type=date>: a non-editable text field showing the date; its
    /// value (YYYY-MM-DD, empty for none), and once first opened its
    /// popover (+1) with the calendar and Clear button it holds.
    date: bool = false,
    iso: [10]u8 = undefined,
    iso_len: u8 = 0,
    popover: Object = apple.nil,
    picker: Object = apple.nil,
    clear: Object = apple.nil,
    /// The calendar's date as last seen (year, month, day): tells a pick
    /// from browsing months (datePicked).
    shown: [3]c_long = .{ 0, 0, 0 },
};

/// Live surfaces by token, and which surface and node a view or control
/// belongs to. Process-wide: grown with smp_allocator, never a surface's.
var surfaces: std.AutoHashMapUnmanaged(u64, *Surface) = .empty;
var by_view: std.AutoHashMapUnmanaged(usize, *Surface) = .empty;
const Owner = struct { token: u64, node: i64 };
var by_control: std.AutoHashMapUnmanaged(usize, Owner) = .empty;
var next_token: u64 = 1;

var view_class: ?apple.Class = null;
var holder_class: ?apple.Class = null;
var video_class: ?apple.Class = null;
var field_delegate: Object = apple.nil;

fn key(o: id) usize {
    return @intFromPtr(o);
}

pub fn get(token: u64) ?*Surface {
    return surfaces.get(token);
}

/// A command's answer, on the main thread (the surface may be gone by then).
pub fn resolve(token: u64, call_id: u32, ok: bool, text: []const u8) void {
    const s = surfaces.get(token) orelse return;
    s.engine.resolve(call_id, ok, text);
}

fn classes() void {
    if (view_class != null) return;
    installKeyUpMonitor();
    view_class = apple.defineSubclass("OrielNuiView", "NSView", &.{}, .{
        .{ "nuiDisplayFrame:", onDisplayFrame },
        .{ "isFlipped", yes },
        .{ "isOpaque", isOpaque },
        .{ "acceptsFirstResponder", yes },
        .{ "acceptsFirstMouse:", acceptsFirstMouse },
        .{ "drawRect:", drawRect },
        .{ "resizeSubviewsWithOldSize:", resizeSubviews },
        .{ "mouseDown:", mouseDown },
        .{ "mouseUp:", mouseUp },
        .{ "rightMouseDown:", otherButtonDown },
        .{ "rightMouseUp:", otherButtonUp },
        .{ "rightMouseDragged:", mouseDragged },
        .{ "otherMouseDown:", otherButtonDown },
        .{ "otherMouseUp:", otherButtonUp },
        .{ "otherMouseDragged:", mouseDragged },
        .{ "mouseMoved:", mouseMoved },
        .{ "mouseDragged:", mouseDragged },
        .{ "mouseExited:", mouseExited },
        .{ "scrollWheel:", scrollWheel },
        // Drops into the page (docs/design/drag-and-drop-design.md, section 5).
        .{ "draggingEntered:", draggingEntered },
        .{ "draggingUpdated:", draggingUpdated },
        .{ "draggingExited:", draggingExited },
        .{ "prepareForDragOperation:", prepareForDragOperation },
        .{ "performDragOperation:", performDragOperation },
        .{ "keyDown:", keyDown },
        .{ "viewDidChangeEffectiveAppearance", appearanceChanged },
        .{ "nuiSystemColorsChanged:", systemColorsChanged },
        .{ "viewDidChangeBackingProperties", backingChanged },
        // Its accessibility (docs/design/native-controls-a11y-design.md 2.x): not an
        // element itself, its children the page's (a flat list in reading
        // order), built on demand.
        .{ "isAccessibilityElement", no },
        .{ "accessibilityChildren", axChildren },
        .{ "accessibilityHitTest:", axHitTest },
    });
    ax_class = apple.defineSubclass("OrielAxElement", "NSAccessibilityElement", &.{}, .{
        .{ "isAccessibilityElement", yes },
        .{ "accessibilityRole", axRole },
        .{ "accessibilitySubrole", axSubrole },
        .{ "accessibilityLabel", axLabel },
        .{ "accessibilityHelp", axHelp },
        .{ "accessibilityValue", axValue },
        .{ "accessibilityFrame", axFrame },
        .{ "accessibilityParent", axParent },
        .{ "isAccessibilityEnabled", axEnabled },
        .{ "accessibilityPerformPress", axPress },
        .{ "isAccessibilityFocused", axFocused },
        .{ "setAccessibilityFocused:", axSetFocused },
    });
    // A field's holder: flipped like the page, so frames read top-down.
    holder_class = apple.defineSubclass("OrielNuiFlippedView", "NSView", &.{}, .{
        .{ "isFlipped", yes },
    });
    // A video's holder and the view its player layer fills: flipped, and
    // never hit (clicks go to the page's element under them).
    video_class = apple.defineSubclass("OrielNuiVideoView", "NSView", &.{}, .{
        .{ "isFlipped", yes },
        .{ "hitTest:", hitNothing },
    });
    // The fields: their class's own, telling the page when they take the
    // keyboard (a click into a text field calls no delegate).
    // An edit in a text field (its field editor's delegate is the field)
    // asks the page first (beforeinput).
    text_field_class = apple.defineSubclass("OrielNuiTextField", "NSTextField", &.{}, .{
        .{ "becomeFirstResponder", textFieldBecomeFirst },
        .{ "textView:shouldChangeTextInRange:replacementString:", textFieldShouldChange },
    });
    // A date field: not edited (no field editor), it takes the keyboard
    // itself, and a click, Return or Space opens its calendar.
    date_field_class = apple.defineSubclass("OrielNuiDateField", "NSTextField", &.{}, .{
        .{ "acceptsFirstResponder", dateFieldAccepts },
        .{ "becomeFirstResponder", dateFieldBecomeFirst },
        .{ "resignFirstResponder", dateFieldResignFirst },
        .{ "mouseDown:", dateFieldMouseDown },
        .{ "keyDown:", dateFieldKeyDown },
    });
    // A native checkbox, radio or push button: it tells the page when it
    // takes the keyboard (with Full Keyboard Access; without it NSButton doesn't).
    check_class = apple.defineSubclass("OrielNuiCheck", "NSButton", &.{}, .{
        .{ "becomeFirstResponder", checkBecomeFirst },
    });
    secure_field_class = apple.defineSubclass("OrielNuiSecureTextField", "NSSecureTextField", &.{}, .{
        .{ "becomeFirstResponder", secureFieldBecomeFirst },
        .{ "textView:shouldChangeTextInRange:replacementString:", secureFieldShouldChange },
    });
    // No drags of their own (a text view would insert a dropped file's
    // path): drops over a field reach the page's view, and the page (its
    // drop, or the default that inserts dropped text) decides.
    text_view_class = apple.defineSubclass("OrielNuiTextView", "NSTextView", &.{}, .{
        .{ "becomeFirstResponder", textViewBecomeFirst },
        .{ "resignFirstResponder", textViewResignFirst },
        .{ "updateDragTypeRegistration", noDragTypes },
        .{ "acceptableDragTypes", noAcceptableDragTypes },
    });
    field_delegate = apple.new(apple.defineClass("OrielNuiFieldDelegate", &.{ "NSTextFieldDelegate", "NSTextViewDelegate" }, .{
        .{ "controlTextDidChange:", controlTextDidChange },
        .{ "controlTextDidBeginEditing:", fieldEditingChanged },
        .{ "controlTextDidEndEditing:", fieldEditingChanged },
        .{ "textDidBeginEditing:", fieldEditingChanged },
        .{ "textDidEndEditing:", fieldEditingChanged },
        .{ "control:textView:doCommandBySelector:", controlCommand },
        .{ "textDidChange:", textDidChange },
        .{ "textView:doCommandBySelector:", textViewCommand },
        .{ "textView:shouldChangeTextInRange:replacementString:", textViewShouldChange },
        .{ "popupChanged:", popupChanged },
        .{ "checkClicked:", checkClicked },
        .{ "checkResync:", checkResync },
        .{ "buttonClicked:", buttonClicked },
        .{ "sliderChanged:", sliderChanged },
        .{ "datePicked:", datePicked },
        .{ "dateCleared:", dateCleared },
    }));
}

/// The platform JSON with what's read as the window opens:
/// `fullKeyboardAccess`, whether macOS's keyboard navigation setting lets
/// Tab reach every control (WKWebView's Tab then visits buttons and links
/// too), and `dpr`, the main screen's backing scale (devicePixelRatio).
/// Owned by the caller (the engine copies it); null: as is.
fn withPlatformExtras(gpa: std.mem.Allocator, platform_json: [:0]const u8) ?[:0]const u8 {
    const trimmed = std.mem.trimEnd(u8, platform_json, " \n");
    if (trimmed.len < 2 or trimmed[trimmed.len - 1] != '}') return null;
    const app = apple.class("NSApplication").msgSend(Object, "sharedApplication", .{});
    const fka = apple.isTrue(app.msgSend(BOOL, "isFullKeyboardAccessEnabled", .{}));
    const screen = apple.class("NSScreen").msgSend(Object, "mainScreen", .{});
    const dpr: f64 = if (screen.value != null) screen.msgSend(f64, "backingScaleFactor", .{}) else 1;
    const body = trimmed[0 .. trimmed.len - 1];
    const sep: []const u8 = if (std.mem.trimEnd(u8, body, " \n").len > 1) "," else "";
    const a = systemAccent();
    return std.fmt.allocPrintSentinel(gpa, "{s}{s}\"fullKeyboardAccess\":{},\"dpr\":{d},\"accent\":[{d},{d},{d}],\"controls\":[\"check\",\"button\",\"video\"]}}", .{ body, sep, fka, dpr, a[0], a[1], a[2] }, 0) catch null;
}

/// The user's accent color (System Settings > Appearance) in sRGB 0-255:
/// platform.accent, the focus ring's and accent-colored controls'.
fn systemAccent() [3]u8 {
    const blue: [3]u8 = .{ 0, 122, 255 };
    const c = apple.class("NSColor").msgSend(Object, "controlAccentColor", .{});
    if (c.value == null) return blue;
    const space = apple.class("NSColorSpace").msgSend(Object, "sRGBColorSpace", .{});
    const rgb = c.msgSend(Object, "colorUsingColorSpace:", .{space});
    if (rgb.value == null) return blue;
    var out: [3]u8 = undefined;
    inline for (.{ "redComponent", "greenComponent", "blueComponent" }, 0..) |sel, i| {
        const v = rgb.msgSend(f64, sel, .{});
        out[i] = @intFromFloat(std.math.clamp(@round(v * 255), 0, 255));
    }
    return out;
}

/// The accent changed (or may have): the page hears the new one.
fn accentCheck(s: *Surface) void {
    const a = systemAccent();
    if (std.mem.eql(u8, &a, &s.accent)) return;
    s.accent = a;
    var buf: [32]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "[{d},{d},{d}]", .{ a[0], a[1], a[2] }) catch return;
    _ = s.engine.event(0, "accent", json);
}

fn systemColorsChanged(self: id, _: SEL, _: id) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    accentCheck(s);
}

/// Create a window's page at `width`×`height` points and run it.
pub fn create(gpa: std.mem.Allocator, assets: []const engine_mod.Asset, platform_json: [:0]const u8, label: [:0]const u8, url: [:0]const u8, width: f32, height: f32, transparent: bool, invoke_fn: Invoke, invoke_ctx: ?*anyopaque) !*Surface {
    classes();
    const s = try gpa.create(Surface);
    errdefer gpa.destroy(s);
    const frame: NSRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = width, .height = height } };
    const view = view_class.?.msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{frame});
    if (view.value == null) return error.CreateViewFailed;
    errdefer view.release();
    s.* = .{
        .gpa = gpa,
        .token = next_token,
        .view = view,
        .transparent = transparent,
        .invoke_fn = invoke_fn,
        .invoke_ctx = invoke_ctx,
        .label = try gpa.dupe(u8, label),
    };
    errdefer gpa.free(s.label);
    next_token += 1;
    // Mouse moves (hover, the hand cursor) wherever the view is.
    const tracking = apple.class("NSTrackingArea").msgSend(Object, "alloc", .{}).msgSend(Object, "initWithRect:options:owner:userInfo:", .{
        frame, @as(c_ulong, 0x01 | 0x02 | 0x80 | 0x200), view, apple.nil, // entered/exited, moved, always, in visible rect
    });
    view.msgSend(void, "addTrackingArea:", .{tracking});
    tracking.release();
    s.accent = systemAccent();
    // The accent color (and other system colors) changing.
    if (apple.nsString("NSSystemColorsDidChangeNotification")) |name| {
        defer name.release();
        apple.class("NSNotificationCenter").msgSend(Object, "defaultCenter", .{}).msgSend(void, "addObserver:selector:name:object:", .{ view, apple.objc.sel("nuiSystemColorsChanged:").value, name, apple.nil });
    }
    registerDragTypes(view);
    try surfaces.put(std.heap.smp_allocator, s.token, s);
    errdefer _ = surfaces.remove(s.token);
    try by_view.put(std.heap.smp_allocator, key(view.value), s);
    errdefer _ = by_view.remove(key(view.value));
    s.dark = isDark(view);
    const extras = withPlatformExtras(gpa, platform_json);
    // Scroll bars always shown (System Settings, or a mouse without
    // gestures): WebKit's classic ones keep room in the layout, 15 px (11
    // thin); overlay ones (the default) none.
    const legacy = apple.class("NSScroller").msgSend(c_long, "preferredScrollerStyle", .{}) == 0;
    defer if (extras) |j| gpa.free(j);
    const platform = extras orelse platform_json;
    s.engine = try Engine.create(gpa, .{
        .ctx = s,
        .measure = measure,
        .laid_out = laidOut,
        .ax_changed = axChanged,
        .removed = removed,
        .add_timer = addTimer,
        .invoke = invoke,
        .focus = focus,
        .media = mediaOp,
        .props = propsChanged,
        .text = textChanged,
        .request_frame = requestFrame,
        .request_display_frame = if (hasDisplayLink(view)) requestDisplayFrame else null,
        .warm_fonts = warmFonts,
        .font_metrics = fontMetrics,
        .font_metrics_family = fontMetricsFamily,
        .run_rects = runRects,
        .font_x_height = fontXHeight,
        .selection = selection,
        .set_selection = setSelection,
    }, assets, platform, label, url, width, height);
    if (legacy) s.engine.tree.scrollbar = .{ 15, 11 };
    // Text-only updates that keep a text's size keep the layout (its
    // natural size is kept per node: measureText).
    s.engine.tree.reuse_text_layout = true;
    s.engine.tree.inline_end_padding = false;
    // Fields sized as WKWebView's (draw.fieldSizeMac): a textarea's cols too.
    s.engine.tree.fields_sized = true;
    // After the app's setup, as a web view page starts (Engine.bootSoon).
    s.engine.bootSoon(s.dark, false);
    return s;
}

/// Tear a surface down (its window is closing). From inside the page's
/// call or a frame hook (a close on the main thread is synchronous): again
/// from the main queue, once that code has returned into a live engine.
pub fn destroy(s: *Surface) void {
    if (s.engine.busy()) return Shell.dispatchToMainThread(&destroyLater, s);
    if (s.display_link.value != null) {
        s.display_link.msgSend(void, "invalidate", .{});
        releaseLater(s.display_link); // it may be in its own callback
    }
    _ = surfaces.remove(s.token);
    _ = by_view.remove(key(s.view.value));
    var axs = s.ax_elements.valueIterator();
    while (axs.next()) |e| {
        _ = ax_refs.remove(key(e.value));
        e.release();
    }
    s.ax_elements.deinit(s.gpa);
    s.ax_elements = .empty; // the engine's teardown below calls `removed`
    apple.class("NSNotificationCenter").msgSend(Object, "defaultCenter", .{}).msgSend(void, "removeObserver:", .{s.view});
    s.warm.deinit(s.gpa);
    s.timer_dues.deinit(s.gpa);
    // The engine first: freeing its tree calls `removed` for every node,
    // which drops that node's control from `fields`.
    s.engine.destroy();
    var it = s.fields.iterator();
    while (it.next()) |e| dropField(e.value_ptr.*);
    s.fields.deinit(s.gpa);
    var vit = s.videos.valueIterator();
    while (vit.next()) |v| dropVideo(s, v.*);
    s.videos.deinit(s.gpa);
    s.view.msgSend(void, "removeFromSuperview", .{});
    releaseLater(s.view); // it may be in one of its own callbacks
    s.gpa.free(s.label);
    s.gpa.destroy(s);
}

fn destroyLater(ctx: ?*anyopaque) void {
    destroy(@ptrCast(@alignCast(ctx.?)));
}

fn dropField(f: Field) void {
    _ = by_control.remove(key(f.outer.value));
    _ = by_control.remove(key(f.inner.value));
    // Its pending edit: a control made later may land at its address.
    if (pending_control == f.outer.value or pending_control == f.inner.value) {
        pending_control = null;
        pending_type = null;
    }
    // A date field's popover: closed, its controls no longer the node's
    // nor targeting the delegate (they may outlive it in a pool).
    if (f.popover.value != null) {
        _ = date_controls.remove(key(f.picker.value));
        _ = date_controls.remove(key(f.clear.value));
        f.picker.msgSend(void, "setTarget:", .{apple.nil});
        f.clear.msgSend(void, "setTarget:", .{apple.nil});
        f.popover.msgSend(void, "close", .{});
        releaseLater(f.popover);
    }
    // A delegate outlives nothing: clear it before the control goes.
    if (f.inner.getClass()) |cls| if (cls.respondsToSelector(apple.objc.sel("setDelegate:"))) f.inner.msgSend(void, "setDelegate:", .{apple.nil});
    // A text field being edited: end it, so the window's field editor
    // doesn't keep a delegate that's going away.
    if (f.inner.getClass()) |cls| if (cls.respondsToSelector(apple.objc.sel("abortEditing"))) {
        _ = f.inner.msgSend(BOOL, "abortEditing", .{});
    };
    f.holder.msgSend(void, "removeFromSuperview", .{});
    // Released later, not now: the page may drop a field from inside that
    // control's own callback (a handler for its Enter), or while its menu is
    // open (timers and commands run during menu tracking, each draining its
    // own pool, so autorelease isn't late enough). A delayed perform runs in
    // the default run loop mode only: after tracking ends.
    releaseLater(f.holder); // and with it the control
}

/// Release `o` (our reference) once the run loop is back in its default
/// mode. The delayed perform retains `o` and releases it after performing,
/// so the performed `release` is the one that drops ours.
fn releaseLater(o: Object) void {
    o.msgSend(void, "performSelector:withObject:afterDelay:", .{ apple.objc.sel("release").value, apple.nil, @as(f64, 0) });
}

fn surfaceOf(ctx: *anyopaque) *Surface {
    return @ptrCast(@alignCast(ctx));
}

fn isDark(view: Object) bool {
    if (std.c.getenv("ORIEL_COLOR_SCHEME")) |v| return std.mem.eql(u8, std.mem.span(v), "dark");
    const appearance = view.msgSend(Object, "effectiveAppearance", .{});
    const name = apple.utf8(appearance.msgSend(Object, "name", .{})) orelse return false;
    return std.mem.indexOf(u8, name, "Dark") != null;
}

// ---------------------------------------------------------------------------
// Backend hooks

fn measure(ctx: *anyopaque, n: *Node, max_width: f32, out: *[2]f32) void {
    switch (n.kind) {
        .text => out.* = draw.measureText("NSFont", n, max_width, surfaceOf(ctx).text_epoch),
        .image => out.* = draw.measureImage(surfaceOf(ctx).engine, n, max_width),
        // One line of the field's font (WebKit's control sizes come from
        // it); a textarea `rows` of them (2 by default).
        .input, .select, .textarea => {
            out.* = draw.fieldSizeMac(n, max_width);
            // A text field's baseline, from its middle (tree.zig baselineFn);
            // a pop-up button's 4px under it (WKWebView: 13 down in 18).
            if (n.kind == .input) n.baseline = draw.fieldBaseline("NSFont", n);
            if (n.kind == .select) n.baseline = 4;
        },
        // Its label on one line; its baseline centered as a text field's.
        .button => {
            out.* = draw.buttonLabelSize("NSFont", n);
            n.baseline = draw.fieldBaseline("NSFont", n);
        },
        else => out.* = .{ 0, 0 },
    }
}

fn invoke(ctx: *anyopaque, _: *Engine, call_id: u32, cmd: []const u8, args_json: []const u8) void {
    const s = surfaceOf(ctx);
    s.invoke_fn(s.invoke_ctx, s.token, call_id, cmd, args_json);
}

/// The page renders at most once per display frame (~60 a second), however
/// many events reach it (a chat streams a hundred tokens a second). A page
/// whose render takes long gets fewer frames: commands and events (a Stop
/// button) still get through between them.
fn requestFrame(ctx: *anyopaque) void {
    const s = surfaceOf(ctx);
    const t = std.heap.smp_allocator.create(u64) catch return s.engine.frame();
    t.* = s.token;
    const ms: u32 = @intCast(std.math.clamp(s.render_us * 2 / 1000, 16, 100));
    apple.afterMain(ms, t, onFrame);
}

fn nowUs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

fn onFrame(p: ?*anyopaque) callconv(.c) void {
    const t: *u64 = @ptrCast(@alignCast(p.?));
    const token = t.*;
    std.heap.smp_allocator.destroy(t);
    const s = surfaces.get(token) orelse return;
    const pool = apple.objc.AutoreleasePool.init();
    defer pool.deinit();
    const start = nowUs();
    s.engine.frame();
    // The surface may have gone during the frame (the page closed its window).
    if (surfaces.get(token)) |still| still.render_us = nowUs() - start;
}

// ---------------------------------------------------------------------------
// Display frames: the page's requestAnimationFrame at the display's refresh
// (a ProMotion panel's 120 Hz, an external display's 144), not a 60 Hz timer.
// The link runs only while the page asks: each frame takes the request, and
// a frame with no new one pauses the link.

extern const NSRunLoopCommonModes: id;

const CAFrameRateRange = extern struct { minimum: f32, maximum: f32, preferred: f32 };

fn hasDisplayLink(view: Object) bool {
    // NSView.displayLink(target:selector:): macOS 14; before, the timer grid.
    const cls = view.getClass() orelse return false;
    return cls.respondsToSelector(apple.objc.sel("displayLinkWithTarget:selector:"));
}

fn requestDisplayFrame(ctx: *anyopaque) void {
    const s = surfaceOf(ctx);
    s.frame_wanted = true;
    runDisplayLink(s);
}

/// Start (or resume) the display link: a frame the page asked for, or a
/// pointer move to send.
fn runDisplayLink(s: *Surface) void {
    if (s.display_link.value != null) {
        s.display_link.msgSend(void, "setPaused:", .{apple.boolean(false)});
        return;
    }
    const link = s.view.msgSend(Object, "displayLinkWithTarget:selector:", .{ s.view, apple.objc.sel("nuiDisplayFrame:").value });
    if (link.value == null) return;
    s.display_link = link.retain();

    const loop = apple.class("NSRunLoop").msgSend(Object, "currentRunLoop", .{});
    link.msgSend(void, "addToRunLoop:forMode:", .{ loop, Object{ .value = NSRunLoopCommonModes } });
}

fn onDisplayFrame(self: id, _: SEL, link_id: id) callconv(.c) void {
    const link: Object = .{ .value = link_id };
    const s = by_view.get(key(self)) orelse return;
    // Input first, then the frame (as a browser): the page's handler can
    // ask for the frame that shows it.
    if (s.move != null) {
        const token = s.token;
        flushMove(s);
        if (surfaces.get(token) == null) return; // the page closed its window
    }
    if (!s.frame_wanted) {
        link.msgSend(void, "setPaused:", .{apple.boolean(true)});
        return;
    }
    s.frame_wanted = false;
    // The refresh interval: this frame's to the next (a variable-rate panel
    // changes it), else the link's nominal duration.
    var interval = (link.msgSend(f64, "targetTimestamp", .{}) - link.msgSend(f64, "timestamp", .{})) * 1000;
    if (!(interval > 0) or !std.math.isFinite(interval)) interval = link.msgSend(f64, "duration", .{}) * 1000;
    if (!(interval > 0) or !std.math.isFinite(interval)) interval = 0;
    const token = s.token;
    const pool = apple.objc.AutoreleasePool.init();
    defer pool.deinit();
    s.engine.displayFrame(interval);
    // The page may have closed its window during the frame (destroy
    // invalidated the link); else the link runs on only if it asked again.
    const still = surfaces.get(token) orelse return;
    if (!still.frame_wanted) link.msgSend(void, "setPaused:", .{apple.boolean(true)});
}

/// Backend.warm_fonts: fonts load when the main run loop is idle (about to
/// sleep: kCFRunLoopBeforeWaiting), one per idle moment, and not while a
/// timer is due within `warm_margin` or the page wants an animation frame:
/// a cold font takes a few ms, which shouldn't make a due timer late.
/// Backend.font_metrics: the text font's ascent and descent at a size.
fn fontMetrics(_: *anyopaque, size: f32, mono: bool, out: *[3]f32) bool {
    return draw.fontMetrics("NSFont", size, mono, out);
}

/// Backend.run_rects: an inline element's line fragments (CoreText).
fn runRects(_: *anyopaque, n: *Node, first: usize, last: usize, out: [][4]f32) usize {
    return draw.runRects("NSFont", n, first, last, out);
}

/// Backend.font_x_height (vertical-align: middle).
fn fontXHeight(_: *anyopaque, size: f32, mono: bool, family: []const u8) ?f32 {
    return draw.xHeight("NSFont", size, mono, family);
}

fn fontMetricsFamily(_: *anyopaque, size: f32, mono: bool, family: []const u8, out: *[3]f32) bool {
    return draw.fontMetricsFamily("NSFont", size, mono, family, out);
}

fn warmFonts(ctx: *anyopaque, specs: []const engine_mod.FontSpec) void {
    const s = surfaceOf(ctx);
    s.warm.appendSlice(s.gpa, specs) catch return;
    startWarmObserver();
}

const TimerDue = struct { id: u32, due: f64 };
const warm_margin: f64 = 0.010; // s

extern fn CFAbsoluteTimeGetCurrent() f64;
extern fn CFRunLoopGetMain() ?*anyopaque;
extern fn CFRunLoopWakeUp(rl: ?*anyopaque) void;
extern fn CFRunLoopObserverCreate(alloc: ?*anyopaque, activities: c_ulong, repeats: u8, order: c_long, callout: *const fn (?*anyopaque, c_ulong, ?*anyopaque) callconv(.c) void, context: ?*anyopaque) ?*anyopaque;
extern fn CFRunLoopAddObserver(rl: ?*anyopaque, observer: ?*anyopaque, mode: ?*anyopaque) void;
extern fn CFRunLoopRemoveObserver(rl: ?*anyopaque, observer: ?*anyopaque, mode: ?*anyopaque) void;
extern fn CFRunLoopObserverInvalidate(observer: ?*anyopaque) void;
extern fn CFRelease(cf: ?*anyopaque) void;
extern const kCFRunLoopCommonModes: ?*anyopaque;
const kCFRunLoopBeforeWaiting: c_ulong = 1 << 5;

var warm_observer: ?*anyopaque = null;

fn startWarmObserver() void {
    if (warm_observer != null) return;
    warm_observer = CFRunLoopObserverCreate(null, kCFRunLoopBeforeWaiting, 1, 0, onIdle, null) orelse return;
    CFRunLoopAddObserver(CFRunLoopGetMain(), warm_observer, kCFRunLoopCommonModes);
    CFRunLoopWakeUp(CFRunLoopGetMain()); // an idle moment soon, even with nothing else to do
}

fn stopWarmObserver() void {
    const o = warm_observer orelse return;
    warm_observer = null;
    CFRunLoopRemoveObserver(CFRunLoopGetMain(), o, kCFRunLoopCommonModes);
    CFRunLoopObserverInvalidate(o);
    CFRelease(o);
}

/// The run loop is about to sleep: warm one font, unless a page is busy
/// (a frame wanted or pending, a timer due soon); wake the loop again while
/// fonts are left, so the next idle moment comes.
fn onIdle(_: ?*anyopaque, _: c_ulong, _: ?*anyopaque) callconv(.c) void {
    const now = CFAbsoluteTimeGetCurrent();
    var left = false;
    var busy = false;
    var it = surfaces.valueIterator();
    while (it.next()) |sp| {
        const s = sp.*;
        if (s.warm.items.len > 0) left = true;
        if (s.frame_wanted or s.engine.frame_pending) busy = true;
        for (s.timer_dues.items) |t| if (t.due - now < warm_margin) {
            busy = true;
        };
    }
    if (!left) return stopWarmObserver();
    if (busy) return; // the timer or frame wakes the loop; a later idle moment warms
    it = surfaces.valueIterator();
    while (it.next()) |sp| {
        const s = sp.*;
        if (s.warm.items.len == 0) continue;
        const spec = s.warm.orderedRemove(0);
        const pool = apple.objc.AutoreleasePool.init();
        defer pool.deinit();
        draw.warmFont("NSFont", spec);
        break;
    }
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

const TimerData = struct { token: u64, id: u32 };

fn addTimer(ctx: *anyopaque, _: *Engine, timer_id: u32, ms: u32) void {
    const s = surfaceOf(ctx);
    const d = std.heap.smp_allocator.create(TimerData) catch return;
    d.* = .{ .token = s.token, .id = timer_id };
    s.timer_dues.append(s.gpa, .{ .id = timer_id, .due = CFAbsoluteTimeGetCurrent() + @as(f64, @floatFromInt(ms)) / 1000 }) catch {};
    apple.afterMain(ms, d, onTimer);
}

fn onTimer(p: ?*anyopaque) callconv(.c) void {
    const d: *TimerData = @ptrCast(@alignCast(p.?));
    const token = d.token;
    const timer_id = d.id;
    std.heap.smp_allocator.destroy(d);
    const s = surfaces.get(token) orelse return; // the window is gone
    for (s.timer_dues.items, 0..) |t, i| if (t.id == timer_id) {
        _ = s.timer_dues.swapRemove(i);
        break;
    };
    const pool = apple.objc.AutoreleasePool.init();
    defer pool.deinit();
    s.engine.timerFired(timer_id);
}

fn focus(ctx: *anyopaque, n: *Node) void {
    const s = surfaceOf(ctx);
    const win = s.view.msgSend(Object, "window", .{});
    // Not a native field (a button the page's Tab reached): the page takes
    // the keyboard back from a field that had it.
    const f = s.fields.get(n.id) orelse {
        if (s.focused != 0) _ = win.msgSend(BOOL, "makeFirstResponder:", .{s.view});
        return;
    };
    // A control that won't take the keyboard (a popup without Full
    // Keyboard Access): the page takes it from a field that had it.
    if (!apple.isTrue(win.msgSend(BOOL, "makeFirstResponder:", .{f.inner})) or
        !apple.isTrue(f.inner.msgSend(BOOL, "acceptsFirstResponder", .{})))
    {
        if (s.focused != 0) _ = win.msgSend(BOOL, "makeFirstResponder:", .{s.view});
    }
}

fn removed(ctx: *anyopaque, n: *Node) void {
    const s = surfaceOf(ctx);
    draw.dropNative(n);
    if (s.fields.fetchRemove(n.id)) |kv| dropField(kv.value);
    if (s.videos.fetchRemove(n.id)) |kv| dropVideo(s, kv.value);
    // Its accessibility element: an assistive app may still hold it (it
    // then reads as gone) or be in one of its callbacks.
    if (s.ax_elements.fetchRemove(n.id)) |kv| {
        _ = ax_refs.remove(key(kv.value.value));
        releaseLater(kv.value);
    }
}

/// New props: a text node's CoreText objects are stale.
fn propsChanged(_: *anyopaque, n: *Node, _: std.json.Value) void {
    draw.dropText(n);
    draw.imagePropsChanged(n);
    n.measured_text_size = null;
}

fn textChanged(_: *anyopaque, n: *Node) void {
    draw.dropText(n);
    n.measured_text_size = null;
}

fn laidOut(ctx: *anyopaque) void {
    const s = surfaceOf(ctx);
    queueTrim(s);
    syncFields(s);
    syncVideos(s);
    // Assistive technology: the page changed (its entries, or any render:
    // text and frames), so it reads the tree again.
    if (s.a11y and s.ax_dirty) {
        s.ax_dirty = false;
        NSAccessibilityPostNotification(s.view.value, ns_layout_changed);
    }
    s.view.msgSend(void, "setNeedsDisplay:", .{apple.boolean(true)});
    if (std.c.getenv("ORIEL_NUI_SNAPSHOT") != null and !s.snapshot_queued) {
        const t = std.heap.smp_allocator.create(u64) catch return;
        s.snapshot_queued = true;
        t.* = s.token;
        apple.afterMain(400, t, snapshot);
    }
}

/// Debugging (ORIEL_NUI_SNAPSHOT=<dir>): the window as drawn, fields
/// included, in <dir>/<label>.png, a moment after each layout.
fn snapshot(p: ?*anyopaque) callconv(.c) void {
    const t: *u64 = @ptrCast(@alignCast(p.?));
    const token = t.*;
    std.heap.smp_allocator.destroy(t);
    const s = surfaces.get(token) orelse return;
    s.snapshot_queued = false;
    const dir = std.c.getenv("ORIEL_NUI_SNAPSHOT") orelse return;
    const pool = apple.objc.AutoreleasePool.init();
    defer pool.deinit();
    const bounds = s.view.msgSend(NSRect, "bounds", .{});
    const bitmap = s.view.msgSend(Object, "bitmapImageRepForCachingDisplayInRect:", .{bounds});
    if (bitmap.value == null) return;
    s.view.msgSend(void, "cacheDisplayInRect:toBitmapImageRep:", .{ bounds, bitmap });
    const props = apple.class("NSDictionary").msgSend(Object, "dictionary", .{});
    const png = bitmap.msgSend(Object, "representationUsingType:properties:", .{ @as(c_ulong, 4), props }); // PNG
    var buf: [1024]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}.png", .{ std.mem.span(dir), s.label }) catch return;
    const ns = apple.nsString(path) orelse return;
    defer ns.release();
    _ = png.msgSend(BOOL, "writeToFile:atomically:", .{ ns, apple.boolean(true) });
}

// ---------------------------------------------------------------------------
// Fields: NSTextField (input), NSTextView in an NSScrollView (textarea),
// NSPopUpButton (select)

fn syncFields(s: *Surface) void {
    var it = s.engine.tree.nodes.valueIterator();
    while (it.next()) |np| {
        const n = np.*;
        if (n.kind != .input and n.kind != .textarea and n.kind != .select and n.kind != .check and n.kind != .button) continue;
        const f = s.fields.get(n.id) orelse blk: {
            const f = makeField(s, n) orelse continue;
            s.fields.put(s.gpa, n.id, f) catch {
                dropField(f);
                continue;
            };
            break :blk f;
        };
        s.updating = true;
        defer s.updating = false;
        if (n.pending_value) |v| {
            n.pending_value = null;
            if (f.date) {
                if (s.fields.getPtr(n.id)) |fp| showDate(fp, v);
            } else setValue(n, f, v);
        }
        style(n, f);
        if (f.check) checkState(n, f.inner);
        if (f.button) if (s.fields.getPtr(n.id)) |fp| buttonLook(n, fp);
        // The page changes placeholders ("Select text first…" → "Tell
        // GhostPen what to do…"); a text area's is drawn under it.
        if (n.kind == .input and !f.slider) if (apple.nsString(n.props.ph orelse "")) |ph| {
            defer ph.release();
            f.inner.msgSend(void, "setPlaceholderString:", .{ph});
        };
        // The holder covers the visible part of the field; the control sits
        // at the field's place inside it.
        const r = n.content();
        // (A push button's bezel fills its box; its shadow and focus ring
        // hang out of it, cut as the box would be.)
        const ctl = if (f.button) buttonFrame(n, f.inner) else r;
        const shown = draw.visibleRect(&s.engine.tree, n, ctl);
        f.holder.msgSend(void, "setFrame:", .{NSRect{ .origin = .{ .x = shown.x, .y = shown.y }, .size = .{ .width = shown.w, .height = shown.h } }});
        f.outer.msgSend(void, "setFrame:", .{NSRect{ .origin = .{ .x = ctl.x - shown.x, .y = ctl.y - shown.y }, .size = .{ .width = @max(1, ctl.w), .height = @max(1, ctl.h) } }});
        const visible = shown.h > 1 and shown.w > 1 and n.props.vis != false;
        f.holder.msgSend(void, "setHidden:", .{apple.boolean(!visible)});
        if (n.kind != .textarea) {
            // (A check sized to its box: small under 14px, mini under 12.)
            if (f.check) f.inner.msgSend(void, "setControlSize:", .{@as(c_ulong, if (r.h >= 14) 0 else if (r.h >= 12) 1 else 2)});
            f.inner.msgSend(void, "setEnabled:", .{apple.boolean(!n.props.dis)});
            // A date field gone disabled, readonly or out of sight: its calendar too.
            if (f.popover.value != null and (n.props.dis or n.props.ro or !visible)) f.popover.msgSend(void, "close", .{});
        } else {
            // A disabled text area: neither edited nor selected (nor focused,
            // as a browser's); a readonly one selected only.
            f.inner.msgSend(void, "setEditable:", .{apple.boolean(!n.props.dis and !n.props.ro)});
            f.inner.msgSend(void, "setSelectable:", .{apple.boolean(!n.props.dis)});
            f.inner.msgSend(void, "setContinuousSpellCheckingEnabled:", .{apple.boolean(n.props.spellcheck)});
        }
        setAccessibilityLabel(f.inner, n.props.al);
    }
}

// ---------------------------------------------------------------------------
// <video>: AVPlayer, its AVPlayerLayer the layer of a view placed at the
// node's content box inside a holder clipped to what the page shows of it
// (draw.visibleRect), as a field's. The page drives it through host.media
// (mediaOp); a timer samples it (sampleVideos) and sends what changed
// (media.Tracker): no KVO.

/// CoreMedia's CMTime (laid out here: CoreMedia isn't linked).
const CMTime = extern struct { value: i64, timescale: i32, flags: u32, epoch: i64 };
const cm_valid: u32 = 1;
const cm_infinite: u32 = 4 | 8 | 16; // ±infinity, indefinite

fn cmSeconds(t: CMTime) f64 {
    if (t.flags & cm_valid == 0) return std.math.nan(f64);
    if (t.flags & cm_infinite != 0) return std.math.inf(f64);
    if (t.timescale == 0) return std.math.nan(f64);
    return @as(f64, @floatFromInt(t.value)) / @as(f64, @floatFromInt(t.timescale));
}

fn cmTime(seconds: f64) CMTime {
    const scale: i32 = 600_000;
    return .{ .value = @intFromFloat(@round(std.math.clamp(seconds, 0, 1e7) * scale)), .timescale = scale, .flags = cm_valid, .epoch = 0 };
}

const cm_zero: CMTime = .{ .value = 0, .timescale = 1, .flags = cm_valid, .epoch = 0 };

const Video = struct {
    /// The holder (+1) in the page's view, clipped; `inner` (held by it)
    /// at the whole box, its layer `layer` (+1).
    holder: Object,
    inner: Object,
    layer: Object,
    player: Object = apple.nil,
    url: ?[]u8 = null,
    tracker: media.Tracker = .{},
    muted: bool = false,
    volume: f64 = 1,
    rate: f64 = 1,
    loop: bool = false,
    gravity: u8 = 255,
    /// A seek in flight until its completion handler (onSeekDone) says
    /// so; `seek_serial` tells which.
    seeking: bool = false,
    seek_serial: usize = 0,
    message_buf: [200]u8 = undefined,
    message_len: usize = 0,
};

var next_seek_serial: usize = 1;

fn hitNothing(_: id, _: SEL, _: NSPoint) callconv(.c) id {
    return null;
}

fn makeVideo(s: *Surface, n: *Node) !*Video {
    try s.videos.ensureUnusedCapacity(s.gpa, 1);
    const zero: NSRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 1, .height = 1 } };
    const holder = video_class.?.msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
    if (holder.value == null) return error.NoView;
    errdefer holder.release();
    holder.msgSend(void, "setWantsLayer:", .{apple.boolean(true)});
    if (holder.getClass().?.respondsToSelector(apple.objc.sel("setClipsToBounds:"))) holder.msgSend(void, "setClipsToBounds:", .{apple.boolean(true)});
    holder.msgSend(Object, "layer", .{}).msgSend(void, "setMasksToBounds:", .{apple.boolean(true)});
    const inner = video_class.?.msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
    if (inner.value == null) return error.NoView;
    const layer = apple.class("AVPlayerLayer").msgSend(Object, "playerLayerWithPlayer:", .{apple.nil}).retain();
    // A layer-hosting view: the player layer is its layer.
    inner.msgSend(void, "setLayer:", .{layer});
    inner.msgSend(void, "setWantsLayer:", .{apple.boolean(true)});
    holder.msgSend(void, "addSubview:", .{inner});
    inner.release(); // the holder keeps it
    holder.msgSend(void, "setHidden:", .{apple.boolean(true)});
    s.view.msgSend(void, "addSubview:", .{holder});
    const v = s.gpa.create(Video) catch {
        holder.msgSend(void, "removeFromSuperview", .{});
        layer.release();
        return error.OutOfMemory;
    };
    v.* = .{ .holder = holder, .inner = inner, .layer = layer };
    s.videos.putAssumeCapacity(n.id, v);
    s.video_unplaced = true;
    return v;
}

fn closePlayer(v: *Video) void {
    if (v.player.value == null) return;
    v.player.msgSend(void, "pause", .{});
    v.layer.msgSend(void, "setPlayer:", .{apple.nil});
    v.player.msgSend(void, "replaceCurrentItemWithPlayerItem:", .{apple.nil});
    v.player.release();
    v.player = apple.nil;
    v.seeking = false;
}

fn dropVideo(s: *Surface, v: *Video) void {
    const pool = apple.objc.AutoreleasePool.init();
    defer pool.deinit();
    closePlayer(v);
    if (v.url) |u| s.gpa.free(u);
    v.holder.msgSend(void, "removeFromSuperview", .{});
    releaseLater(v.holder);
    v.layer.release();
    s.gpa.destroy(v);
}

/// A new URL ("" none): true when the player loads afresh.
fn loadVideo(s: *Surface, v: *Video, url: []const u8) bool {
    if (v.url) |old| if (std.mem.eql(u8, old, url)) return false;
    const copy = s.gpa.dupe(u8, url) catch return false;
    closePlayer(v);
    if (v.url) |old| s.gpa.free(old);
    v.url = copy;
    v.tracker.reset();
    v.message_len = 0;
    if (url.len == 0) return true;
    const ns_url = apple.nsUrl(url);
    if (ns_url.value == null) {
        setMessage(v, "not a URL AVFoundation takes");
        return true;
    }
    const item = apple.class("AVPlayerItem").msgSend(Object, "playerItemWithURL:", .{ns_url});
    const player = apple.class("AVPlayer").msgSend(Object, "alloc", .{}).msgSend(Object, "initWithPlayerItem:", .{item});
    if (player.value == null) {
        setMessage(v, "AVPlayer could not be made");
        return true;
    }
    // At the end it pauses (a loop seeks back: sampleVideo).
    player.msgSend(void, "setActionAtItemEnd:", .{@as(c_long, 1)}); // AVPlayerActionAtItemEndPause
    player.msgSend(void, "setMuted:", .{apple.boolean(v.muted)});
    player.msgSend(void, "setVolume:", .{@as(f32, @floatCast(v.volume))});
    v.player = player;
    v.layer.msgSend(void, "setPlayer:", .{player});
    return true;
}

fn setMessage(v: *Video, text: []const u8) void {
    v.message_len = @min(text.len, v.message_buf.len);
    @memcpy(v.message_buf[0..v.message_len], text[0..v.message_len]);
}

fn startPlaying(v: *Video) void {
    if (v.player.value == null) return;
    if (v.rate == 1) v.player.msgSend(void, "play", .{}) else v.player.msgSend(void, "playImmediatelyAtRate:", .{@as(f32, @floatCast(v.rate))});
}

fn seekVideo(v: *Video, t: f64) void {
    if (v.player.value == null) return;
    v.seeking = true;
    v.seek_serial = next_seek_serial;
    next_seek_serial +%= 1;
    if (next_seek_serial == 0) next_seek_serial = 1;
    var block = apple.contextBlock(onSeekDone, @ptrFromInt(v.seek_serial));
    v.player.msgSend(void, "seekToTime:toleranceBefore:toleranceAfter:completionHandler:", .{ cmTime(t), cm_zero, cm_zero, block.ptr() });
}

/// A seek's completion handler (any queue): on the main queue, the video
/// whose seek it was is done seeking.
fn onSeekDone(block: *apple.ContextBlock, _: BOOL) callconv(.c) void {
    apple.asyncMain(block.ctx, seekDoneMain);
}

fn seekDoneMain(ctx: ?*anyopaque) callconv(.c) void {
    const serial = @intFromPtr(ctx);
    var sit = surfaces.valueIterator();
    while (sit.next()) |sp| {
        var vit = sp.*.videos.valueIterator();
        while (vit.next()) |v| if (v.*.seek_serial == serial) {
            v.*.seeking = false;
            queueVideoSample(sp.*, 1);
            return;
        };
    }
}

fn mediaOp(ctx: *anyopaque, node: *Node, op: media.Op, value: f64, text: []const u8, out: *f64) bool {
    const s = surfaceOf(ctx);
    const pool = apple.objc.AutoreleasePool.init();
    defer pool.deinit();
    const v = s.videos.get(node.id) orelse makeVideo(s, node) catch return false;
    const now = nowMs();
    switch (op) {
        .src => out.* = if (loadVideo(s, v, text)) 1 else 0,
        .play => {
            v.tracker.play(now);
            startPlaying(v);
        },
        .pause => {
            v.tracker.pause();
            if (v.player.value != null) v.player.msgSend(void, "pause", .{});
        },
        .seek => {
            v.tracker.seek(@max(0, value), now);
            seekVideo(v, value);
        },
        .muted => {
            v.muted = value != 0;
            if (v.player.value != null) v.player.msgSend(void, "setMuted:", .{apple.boolean(v.muted)});
        },
        .volume => {
            v.volume = std.math.clamp(value, 0, 1);
            if (v.player.value != null) v.player.msgSend(void, "setVolume:", .{@as(f32, @floatCast(v.volume))});
        },
        .rate => {
            v.rate = std.math.clamp(value, 0.0625, 16);
            if (v.player.value != null and v.tracker.want_play) v.player.msgSend(void, "setRate:", .{@as(f32, @floatCast(v.rate))});
        },
        .loop => v.loop = value != 0,
        // A read changes nothing (see gtk.zig's).
        .time => {
            out.* = if (v.player.value != null) cmSeconds(v.player.msgSend(CMTime, "currentTime", .{})) else 0;
            if (!std.math.isFinite(out.*)) out.* = 0;
            return true;
        },
    }
    if (op != .src or out.* == 1) queueVideoSample(s, 16);
    return true;
}

fn nowMs() i64 {
    return @intFromFloat(CFAbsoluteTimeGetCurrent() * 1000);
}

/// Sample the players in `ms` (a kick after an operation), and every
/// media.sample_ms while there are any.
fn queueVideoSample(s: *Surface, ms: u32) void {
    if (!s.video_kick) {
        s.video_kick = true;
        apple.afterMain(ms, @ptrFromInt(s.token), onVideoKick);
    }
    if (!s.video_timer) {
        s.video_timer = true;
        apple.afterMain(media.sample_ms, @ptrFromInt(s.token), onVideoTimer);
    }
}

fn onVideoKick(p: ?*anyopaque) callconv(.c) void {
    const s = surfaces.get(@intFromPtr(p)) orelse return;
    s.video_kick = false;
    if (s.video_unplaced) syncVideos(s);
    sampleVideos(s.token);
}

fn onVideoTimer(p: ?*anyopaque) callconv(.c) void {
    const s = surfaces.get(@intFromPtr(p)) orelse return;
    if (s.videos.count() == 0) {
        s.video_timer = false;
        return;
    }
    apple.afterMain(media.sample_ms, p, onVideoTimer);
    sampleVideos(s.token);
}

/// Each player's sample, its events sent to the page. The page's handlers
/// may remove players or close the window: looked up again each time.
fn sampleVideos(token: u64) void {
    const pool = apple.objc.AutoreleasePool.init();
    defer pool.deinit();
    var ids: [64]i64 = undefined;
    var count: usize = 0;
    {
        const s = surfaces.get(token) orelse return;
        var it = s.videos.keyIterator();
        while (it.next()) |k| {
            if (count == ids.len) break;
            ids[count] = k.*;
            count += 1;
        }
    }
    for (ids[0..count]) |vid| {
        const s = surfaces.get(token) orelse return;
        const v = s.videos.get(vid) orelse continue;
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const any = v.tracker.update(sampleVideo(v), nowMs(), &w) catch false;
        if (any) _ = s.engine.event(vid, "media", w.buffered());
    }
}

fn sampleVideo(v: *Video) media.Sample {
    if (v.message_len > 0) return .{ .err = .src_not_supported, .message = v.message_buf[0..v.message_len] };
    if (v.player.value == null) return .{};
    const item = v.player.msgSend(Object, "currentItem", .{});
    if (item.value == null) return .{};
    const status = item.msgSend(c_long, "status", .{});
    if (status == 2) { // AVPlayerItemStatusFailed
        const err = item.msgSend(Object, "error", .{});
        const desc = if (err.value != null) err.msgSend(Object, "localizedDescription", .{}) else apple.nil;
        setMessage(v, if (desc.value != null) (apple.utf8(desc) orelse "") else "AVFoundation could not play it");
        return .{ .err = if (v.tracker.ready) .decode else .src_not_supported, .message = v.message_buf[0..v.message_len] };
    }
    if (status != 1) return .{}; // not ready yet
    const time = cmSeconds(v.player.msgSend(CMTime, "currentTime", .{}));
    const dur = cmSeconds(item.msgSend(CMTime, "duration", .{}));
    const size = item.msgSend(NSSize, "presentationSize", .{});
    // Paused at the end (AVPlayerTimeControlStatusPaused).
    var ended = std.math.isFinite(dur) and time >= dur - 0.05 and v.player.msgSend(c_long, "timeControlStatus", .{}) == 0 and !v.seeking;
    if (ended and v.loop) {
        ended = false;
        seekVideo(v, 0);
        startPlaying(v);
    }
    return .{
        .ready = true,
        .time = if (std.math.isFinite(time)) time else 0,
        .duration = dur,
        .width = std.math.lossyCast(u32, size.width),
        .height = std.math.lossyCast(u32, size.height),
        .seeking = v.seeking,
        .ended = ended,
    };
}

/// AVLayerVideoGravity for CSS object-fit: contain (ResizeAspect), cover
/// (ResizeAspectFill), fill (Resize).
fn gravityOf(fit: ?[]const u8) u8 {
    const f = fit orelse return 0;
    if (std.mem.eql(u8, f, "cover")) return 1;
    if (std.mem.eql(u8, f, "fill")) return 2;
    return 0;
}

/// Each player's view at its node's content box, its holder cut to what
/// the page shows of it.
fn syncVideos(s: *Surface) void {
    s.video_unplaced = false;
    var it = s.videos.iterator();
    while (it.next()) |e| {
        const v = e.value_ptr.*;
        const n = s.engine.tree.get(e.key_ptr.*) orelse {
            v.holder.msgSend(void, "setHidden:", .{apple.boolean(true)});
            continue;
        };
        const g = gravityOf(n.props.fit);
        if (g != v.gravity) {
            v.gravity = g;
            const name: []const u8 = switch (g) {
                1 => "AVLayerVideoGravityResizeAspectFill",
                2 => "AVLayerVideoGravityResize",
                else => "AVLayerVideoGravityResizeAspect",
            };
            if (apple.nsString(name)) |ns| {
                defer ns.release();
                v.layer.msgSend(void, "setVideoGravity:", .{ns});
            }
        }
        const r = n.content();
        const shown = draw.visibleRect(&s.engine.tree, n, r);
        v.holder.msgSend(void, "setFrame:", .{NSRect{ .origin = .{ .x = shown.x, .y = shown.y }, .size = .{ .width = @max(0, shown.w), .height = @max(0, shown.h) } }});
        v.inner.msgSend(void, "setFrame:", .{NSRect{ .origin = .{ .x = r.x - shown.x, .y = r.y - shown.y }, .size = .{ .width = @max(1, r.w), .height = @max(1, r.h) } }});
        const visible = shown.h > 1 and shown.w > 1 and n.frame.w > 1 and n.frame.h > 1 and n.props.vis != false;
        v.holder.msgSend(void, "setHidden:", .{apple.boolean(!visible)});
    }
}

/// A control's accessibility label: the page's name for it (Props.al), or
/// none (VoiceOver then reads its placeholder or value).
fn setAccessibilityLabel(control: Object, al: ?[]const u8) void {
    const label = if (al) |t| apple.nsString(t) else null;
    defer if (label) |l| l.release();
    control.msgSend(void, "setAccessibilityLabel:", .{if (label) |l| l.value else apple.nil.value});
}

fn makeField(s: *Surface, n: *Node) ?Field {
    const zero: NSRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 10, .height = 10 } };
    var f: Field = switch (n.kind) {
        .input => if (n.props.range != null) blk: {
            const sl = apple.class("NSSlider").msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
            if (sl.value == null) return null;
            const r = draw.Range.of(n);
            sl.msgSend(void, "setMinValue:", .{r.min});
            sl.msgSend(void, "setMaxValue:", .{r.max});
            sl.msgSend(void, "setDoubleValue:", .{r.min});
            sl.msgSend(void, "setContinuous:", .{apple.boolean(true)});
            sl.msgSend(void, "setTarget:", .{field_delegate});
            sl.msgSend(void, "setAction:", .{apple.objc.sel("sliderChanged:").value});
            break :blk .{ .holder = apple.nil, .outer = sl, .inner = sl, .slider = true };
        } else blk: {
            const date = isDateField(n);
            const cls = (if (date) date_field_class else if (n.props.pw) secure_field_class else text_field_class).?;
            const tf = cls.msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
            if (tf.value == null) return null;
            if (date) {
                tf.msgSend(void, "setEditable:", .{apple.boolean(false)});
                tf.msgSend(void, "setSelectable:", .{apple.boolean(false)});
            }
            tf.msgSend(void, "setBezeled:", .{apple.boolean(false)});
            tf.msgSend(void, "setBordered:", .{apple.boolean(false)});
            tf.msgSend(void, "setDrawsBackground:", .{apple.boolean(false)});
            tf.msgSend(void, "setFocusRingType:", .{@as(c_ulong, 1)}); // none: the page draws its own
            tf.msgSend(void, "setUsesSingleLineMode:", .{apple.boolean(true)});
            if (n.props.ph) |ph| if (apple.nsString(ph)) |str| {
                defer str.release();
                tf.msgSend(void, "setPlaceholderString:", .{str});
            };
            tf.msgSend(void, "setDelegate:", .{field_delegate});
            break :blk .{ .holder = apple.nil, .outer = tf, .inner = tf, .date = date };
        },
        .textarea => blk: {
            const sv = apple.class("NSScrollView").msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
            if (sv.value == null) return null;
            sv.msgSend(void, "setDrawsBackground:", .{apple.boolean(false)});
            sv.msgSend(void, "setBorderType:", .{@as(c_ulong, 0)});
            sv.msgSend(void, "setHasVerticalScroller:", .{apple.boolean(true)});
            sv.msgSend(void, "setAutohidesScrollers:", .{apple.boolean(true)});
            const tv = text_view_class.?.msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
            if (tv.value == null) {
                sv.release();
                return null;
            }
            tv.msgSend(void, "setDrawsBackground:", .{apple.boolean(false)});
            tv.msgSend(void, "setRichText:", .{apple.boolean(false)});
            // Cmd+Z undoes typing, as in a browser's text area.
            tv.msgSend(void, "setAllowsUndo:", .{apple.boolean(true)});
            tv.msgSend(void, "setAutomaticQuoteSubstitutionEnabled:", .{apple.boolean(false)});
            // Spelling checked as typed, as a browser's text area (and the
            // system's own text views) do by default.
            tv.msgSend(void, "setContinuousSpellCheckingEnabled:", .{apple.boolean(true)});
            tv.msgSend(void, "setEnabledTextCheckingTypes:", .{@as(u64, 1 << 1)});
            tv.msgSend(void, "setVerticallyResizable:", .{apple.boolean(true)});
            tv.msgSend(void, "setHorizontallyResizable:", .{apple.boolean(false)});
            tv.msgSend(void, "setAutoresizingMask:", .{@as(c_ulong, 2)}); // width sizable
            tv.msgSend(void, "setTextContainerInset:", .{NSSize{ .width = 0, .height = 0 }});
            tv.msgSend(Object, "textContainer", .{}).msgSend(void, "setLineFragmentPadding:", .{@as(f64, 0)});
            tv.msgSend(void, "setDelegate:", .{field_delegate});
            sv.msgSend(void, "setDocumentView:", .{tv});
            tv.release(); // the scroll view holds it
            break :blk .{ .holder = apple.nil, .outer = sv, .inner = tv };
        },
        .select => blk: {
            const pb = apple.class("NSPopUpButton").msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:pullsDown:", .{ zero, apple.boolean(false) });
            if (pb.value == null) return null;
            pb.msgSend(void, "setBordered:", .{apple.boolean(false)});
            // Each item carries its option's index as its tag: titles may
            // repeat (addItemWithTitle: replaces an equal one) or be skipped.
            const no_key = apple.nsString("") orelse {
                pb.release();
                return null;
            };
            defer no_key.release();
            const menu = pb.msgSend(Object, "menu", .{});
            if (n.props.options) |opts| for (opts, 0..) |o, i| if (apple.nsString(o[1])) |str| {
                defer str.release();
                const item = menu.msgSend(Object, "addItemWithTitle:action:keyEquivalent:", .{ str, @as(apple.c.SEL, null), no_key });
                item.msgSend(void, "setTag:", .{@as(c_long, @intCast(i))});
            };
            pb.msgSend(void, "setTarget:", .{field_delegate});
            pb.msgSend(void, "setAction:", .{apple.objc.sel("popupChanged:").value});
            break :blk .{ .holder = apple.nil, .outer = pb, .inner = pb };
        },
        // A checkbox or radio (kind check: the backend lists "check" in
        // its controls): an NSButton, non-auto in effect (its state is set
        // from the page's after every click, design 1.5), radios never
        // grouped (each in its own holder: exclusivity is the page's).
        .check => blk: {
            const b = check_class.?.msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
            if (b.value == null) return null;
            const radio = if (n.props.ctl) |c| std.mem.eql(u8, c, "radio") else false;
            b.msgSend(void, "setButtonType:", .{@as(c_ulong, if (radio) 4 else 3)}); // NSButtonTypeRadio, Switch
            if (apple.nsString("")) |empty| {
                defer empty.release();
                b.msgSend(void, "setTitle:", .{empty});
            }
            b.msgSend(void, "setAllowsMixedState:", .{apple.boolean(!radio)});
            b.msgSend(void, "setTarget:", .{field_delegate});
            b.msgSend(void, "setAction:", .{apple.objc.sel("checkClicked:").value});
            break :blk .{ .holder = apple.nil, .outer = b, .inner = b, .check = true };
        },
        // A push button (kind button: rule 1.4 left its box to the
        // platform): its title and bezel set on every sync (buttonLook).
        .button => blk: {
            const b = check_class.?.msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
            if (b.value == null) return null;
            b.msgSend(void, "setButtonType:", .{@as(c_ulong, 7)}); // NSButtonTypeMomentaryPushIn
            b.msgSend(void, "setTarget:", .{field_delegate});
            b.msgSend(void, "setAction:", .{apple.objc.sel("buttonClicked:").value});
            break :blk .{ .holder = apple.nil, .outer = b, .inner = b, .button = true };
        },
        else => return null,
    };
    const holder = holder_class.?.msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
    if (holder.value == null) {
        f.outer.release();
        return null;
    }
    if (holder.getClass().?.respondsToSelector(apple.objc.sel("setClipsToBounds:"))) holder.msgSend(void, "setClipsToBounds:", .{apple.boolean(true)}); // macOS 14+; before, views always clip
    holder.msgSend(void, "addSubview:", .{f.outer});
    f.outer.release(); // the holder keeps it
    f.holder = holder;
    by_control.put(std.heap.smp_allocator, key(f.outer.value), .{ .token = s.token, .node = n.id }) catch {};
    by_control.put(std.heap.smp_allocator, key(f.inner.value), .{ .token = s.token, .node = n.id }) catch {};
    s.view.msgSend(void, "addSubview:", .{holder});
    return f;
}

fn setValue(n: *Node, f: Field, v: []const u8) void {
    if (f.slider) return f.inner.msgSend(void, "setDoubleValue:", .{draw.Range.of(n).parse(v)});
    switch (n.kind) {
        .input => if (apple.nsString(v)) |str| {
            defer str.release();
            f.inner.msgSend(void, "setStringValue:", .{str});
        },
        .textarea => if (apple.nsString(v)) |str| {
            defer str.release();
            f.inner.msgSend(void, "setString:", .{str});
        },
        .select => if (n.props.options) |opts| for (opts, 0..) |o, i| {
            if (std.mem.eql(u8, o[0], v)) _ = f.inner.msgSend(BOOL, "selectItemWithTag:", .{@as(c_long, @intCast(i))});
        },
        else => {},
    }
}

fn style(n: *Node, f: Field) void {
    if (f.check) return; // the platform's look
    if (f.button) return; // buttonLook
    if (f.slider) {
        // The page's min/max/step may change; accent-color tints the track.
        const r = draw.Range.of(n);
        f.inner.msgSend(void, "setMinValue:", .{r.min});
        f.inner.msgSend(void, "setMaxValue:", .{r.max});
        if (n.props.acc) |a| if (f.inner.getClass()) |cls| if (cls.respondsToSelector(apple.objc.sel("setTrackFillColor:"))) {
            f.inner.msgSend(void, "setTrackFillColor:", .{apple.class("NSColor").msgSend(Object, "colorWithSRGBRed:green:blue:alpha:", .{
                @as(f64, a[0] / 255), @as(f64, a[1] / 255), @as(f64, a[2] / 255), @as(f64, a[3]),
            })});
        };
        return;
    }
    const c = n.props.col orelse tree_mod.Color{ 0, 0, 0, 1 };
    const color = apple.class("NSColor").msgSend(Object, "colorWithSRGBRed:green:blue:alpha:", .{
        @as(f64, c[0] / 255), @as(f64, c[1] / 255), @as(f64, c[2] / 255), @as(f64, c[3]),
    });
    const font = apple.class("NSFont").msgSend(Object, "systemFontOfSize:", .{@as(f64, n.props.fz orelse 16)});
    f.inner.msgSend(void, "setFont:", .{font});
    if (n.kind == .select) return;
    f.inner.msgSend(void, "setTextColor:", .{color});
    if (n.kind == .textarea) f.inner.msgSend(void, "setInsertionPointColor:", .{color});
}

fn ownerOf(control: id) ?struct { s: *Surface, n: *Node } {
    const o = by_control.get(key(control)) orelse return null;
    const s = surfaces.get(o.token) orelse return null;
    const n = s.engine.tree.get(o.node) orelse return null;
    return .{ .s = s, .n = n };
}

// ---------------------------------------------------------------------------
// Edits: the page hears each one before the field makes it (beforeinput,
// which it may prevent) and after (input, with the same type and data), as
// WKWebView's: inputType from the key or command that made it.

const NSRange = extern struct { location: c_ulong, length: c_ulong };

/// The edit the page let through, for the input that follows it (only
/// the same control's: one that never came leaves no type behind).
var pending_type: ?[]const u8 = null;
var pending_control: id = null;
var pending_data: std.ArrayListUnmanaged(u8) = .empty;
var pending_has_data = false;

/// An edit's inputType (Chromium's names) and data, from the event that
/// made it: null for one that isn't the user's (the page set the value).
fn editKind(repl: []const u8, textarea: bool) ?struct { t: []const u8, data: bool } {
    const app = apple.class("NSApplication").msgSend(Object, "sharedApplication", .{});
    const ev = app.msgSend(Object, "currentEvent", .{});
    var code: c_ushort = 0xffff;
    var flags: c_ulong = 0;
    if (ev.value != null and ev.msgSend(c_ulong, "type", .{}) == 10) { // a key down
        code = ev.msgSend(c_ushort, "keyCode", .{});
        flags = ev.msgSend(c_ulong, "modifierFlags", .{});
    }
    const cmd = flags & (1 << 20) != 0;
    const alt = flags & (1 << 19) != 0;
    const shift = flags & (1 << 17) != 0;
    const ctrl = flags & (1 << 18) != 0;
    // By key code (Shift and Caps Lock change the characters): z, x, v.
    if (cmd and code == 6) return .{ .t = if (shift) "historyRedo" else "historyUndo", .data = false };
    if (cmd and code == 7) return .{ .t = "deleteByCut", .data = false };
    if (repl.len > 0) {
        if (cmd and code == 9) return .{ .t = "insertFromPaste", .data = true };
        if (textarea and std.mem.eql(u8, repl, "\n")) return .{ .t = "insertLineBreak", .data = false };
        return .{ .t = "insertText", .data = true };
    }
    if (ctrl and code == 2) return .{ .t = "deleteContentForward", .data = false }; // Ctrl+D
    return switch (code) {
        117 => .{ .t = if (alt) "deleteWordForward" else "deleteContentForward", .data = false },
        51 => .{ .t = if (cmd) "deleteSoftLineBackward" else if (alt) "deleteWordBackward" else "deleteContentBackward", .data = false },
        else => .{ .t = "deleteContentBackward", .data = false },
    };
}

/// Ask the page about an edit of `control`'s text (made by `tv`, replacing
/// `range` with `repl`): false when it prevented it. While an input method
/// composes (marked text) the edits are the field's alone.
fn askEdit(control: id, tv: id, repl_id: id, textarea: bool) bool {
    pending_type = null;
    // An attributes-only change (no replacement string) isn't an edit.
    if (repl_id == null) return true;
    const o = ownerOf(control) orelse return true;
    if (o.s.updating) return true;
    const t: Object = .{ .value = tv };
    if (t.value != null and apple.isTrue(t.msgSend(BOOL, "hasMarkedText", .{}))) return true;
    const repl = if (repl_id != null) (apple.utf8(.{ .value = repl_id }) orelse "") else "";
    const kind = editKind(repl, textarea) orelse return true;
    const gpa = o.s.gpa;
    const data = std.json.Stringify.valueAlloc(gpa, repl, .{}) catch return true;
    defer gpa.free(data);
    const json = std.fmt.allocPrint(gpa, "[\"{s}\",{s}]", .{ kind.t, if (kind.data) data else "null" }) catch return true;
    defer gpa.free(json);
    if (o.s.engine.event(o.n.id, "beforeinput", json)) return false;
    pending_type = kind.t;
    pending_control = control;
    pending_data.clearRetainingCapacity();
    pending_has_data = kind.data;
    if (kind.data) pending_data.appendSlice(std.heap.smp_allocator, repl) catch {
        pending_has_data = false;
    };
    return true;
}

fn textFieldShouldChange(self: id, _: SEL, tv: id, range: NSRange, repl: id) callconv(.c) BOOL {
    if (readOnly(self)) return apple.boolean(false);
    if (!askEdit(self, tv, repl, false)) return apple.boolean(false);
    return superShouldChange(self, apple.class("NSTextField"), tv, range, repl);
}

fn secureFieldShouldChange(self: id, _: SEL, tv: id, range: NSRange, repl: id) callconv(.c) BOOL {
    if (readOnly(self)) return apple.boolean(false);
    if (!askEdit(self, tv, repl, false)) return apple.boolean(false);
    return superShouldChange(self, apple.class("NSSecureTextField"), tv, range, repl);
}

/// The field class's own answer (yes when it has none); a no drops the
/// edit the page was told of.
/// A readonly field (Props.ro): no edit goes in (typing, paste, a drop),
/// while it stays a text field (selectable; VoiceOver's text field, which a
/// non-editable NSTextField isn't).
fn readOnly(field: id) bool {
    const o = ownerOf(field) orelse return false;
    return o.n.props.ro;
}

fn superShouldChange(self: id, class: apple.objc.Class, tv: id, range: NSRange, repl: id) BOOL {
    const sel = apple.objc.sel("textView:shouldChangeTextInRange:replacementString:");
    if (!apple.isTrue(class.msgSend(BOOL, "instancesRespondToSelector:", .{sel.value}))) return apple.boolean(true);
    const ok = (Object{ .value = self }).msgSendSuper(class, BOOL, "textView:shouldChangeTextInRange:replacementString:", .{ tv, range, repl });
    if (!apple.isTrue(ok)) pending_type = null;
    return ok;
}

fn textViewShouldChange(_: id, _: SEL, tv: id, _: NSRange, repl: id) callconv(.c) BOOL {
    return apple.boolean(askEdit(tv, tv, repl, true));
}

/// After an edit: "input" with [value, inputType, data] (the edit the page
/// heard of), or the value alone.
fn sendInput(control: id, s: *Surface, n: *Node, text: []const u8) void {
    const kind = (if (pending_control == control) pending_type else null) orelse return sendValue(s, n, "input", text);
    pending_type = null;
    const gpa = s.gpa;
    const v = std.json.Stringify.valueAlloc(gpa, text, .{}) catch return;
    defer gpa.free(v);
    const d = if (pending_has_data) (std.json.Stringify.valueAlloc(gpa, pending_data.items, .{}) catch return) else null;
    defer if (d) |x| gpa.free(x);
    const json = std.fmt.allocPrint(gpa, "[{s},\"{s}\",{s}]", .{ v, kind, d orelse "null" }) catch return;
    defer gpa.free(json);
    _ = s.engine.event(n.id, "input", json);
}

/// Backend.selection: a text field's or text area's selection, [start,
/// end] in UTF-16 units (none while a text field isn't being edited).
fn selection(ctx: *anyopaque, n: *Node, out: *[2]u32) bool {
    const s = surfaceOf(ctx);
    const f = s.fields.get(n.id) orelse return false;
    const tv = editorOf(f) orelse return false;
    const r = tv.msgSend(NSRange, "selectedRange", .{});
    const len: c_ulong = @intCast(@max(0, tv.msgSend(Object, "string", .{}).msgSend(c_long, "length", .{})));
    if (r.location > len) return false; // NSNotFound: none
    const end = @min(len, r.location + @min(r.length, len));
    out.* = .{ @intCast(r.location), @intCast(end) };
    return true;
}

/// Backend.set_selection: select [start, end] of a field being edited.
fn setSelection(ctx: *anyopaque, n: *Node, start: u32, end: u32) void {
    const s = surfaceOf(ctx);
    const f = s.fields.get(n.id) orelse return;
    const tv = editorOf(f) orelse return;
    const len: u32 = @intCast(@max(0, tv.msgSend(Object, "string", .{}).msgSend(c_long, "length", .{})));
    const a = @min(start, len);
    const b = @min(@max(end, a), len);
    tv.msgSend(void, "setSelectedRange:", .{NSRange{ .location = a, .length = b - a }});
}

/// The text view with a field's text: a text area's own, a text field's
/// field editor while it's edited.
fn editorOf(f: Field) ?Object {
    if (apple.isTrue(f.inner.msgSend(BOOL, "isKindOfClass:", .{apple.class("NSTextView").value}))) return f.inner;
    if (!apple.isTrue(f.inner.msgSend(BOOL, "isKindOfClass:", .{apple.class("NSTextField").value}))) return null;
    const ed = f.inner.msgSend(Object, "currentEditor", .{});
    return if (ed.value != null) ed else null;
}

/// Nothing of the surface is read after the event: a window's close is
/// queued today, but a handler that ended the surface would free it.
fn sendValue(s: *Surface, n: *Node, kind: []const u8, text: []const u8) void {
    const gpa = s.gpa;
    const json = std.json.Stringify.valueAlloc(gpa, text, .{}) catch return;
    defer gpa.free(json);
    _ = s.engine.event(n.id, kind, json);
}

// ---------------------------------------------------------------------------
// Focus: the page hears which field has the keyboard ("focus" and "blur",
// so :focus, :focus-visible and document.activeElement follow it). A text
// field hands the keyboard to the window's field editor; its owner is the
// editor's delegate. Checked once things settle after a change.

var text_field_class: ?apple.objc.Class = null;
var check_class: ?apple.objc.Class = null;

fn checkBecomeFirst(self: id, _: SEL) callconv(.c) BOOL {
    const ok = (Object{ .value = self }).msgSendSuper(apple.class("NSButton"), BOOL, "becomeFirstResponder", .{});
    focusChangedNear(self);
    return ok;
}
var secure_field_class: ?apple.objc.Class = null;
var text_view_class: ?apple.objc.Class = null;

fn textFieldBecomeFirst(self: id, _: SEL) callconv(.c) BOOL {
    const ok = (Object{ .value = self }).msgSendSuper(apple.class("NSTextField"), BOOL, "becomeFirstResponder", .{});
    noFieldEditorDrags(self);
    focusChangedNear(self);
    return ok;
}

fn secureFieldBecomeFirst(self: id, _: SEL) callconv(.c) BOOL {
    const ok = (Object{ .value = self }).msgSendSuper(apple.class("NSSecureTextField"), BOOL, "becomeFirstResponder", .{});
    noFieldEditorDrags(self);
    focusChangedNear(self);
    return ok;
}

/// A text field's editor (the window's field editor, a text view) takes no
/// drags: they reach the page's view (see text_view_class). The editor
/// registers its types again as it edits, so it becomes a subclass of its
/// class that has none (as KVO subclasses an object), once.
fn noFieldEditorDrags(field: id) void {
    const editor = (Object{ .value = field }).msgSend(Object, "currentEditor", .{});
    if (editor.value == null) return;
    // Spelling checked as typed in a text field (a password's isn't, nor
    // one with spellcheck="false": Props.spellcheck).
    const secure = apple.isTrue((Object{ .value = field }).msgSend(BOOL, "isKindOfClass:", .{apple.class("NSSecureTextField").value}));
    const wanted = if (ownerOf(field)) |o| o.n.props.spellcheck else true;
    editor.msgSend(void, "setContinuousSpellCheckingEnabled:", .{apple.boolean(!secure and wanted)});
    // Only spelling: no capitalizing or correcting as typed (a browser's
    // fields don't). NSTextCheckingTypeSpelling.
    editor.msgSend(void, "setEnabledTextCheckingTypes:", .{@as(u64, 1 << 1)});
    const cls = editor.getClass() orelse return;
    if (std.mem.startsWith(u8, editor.getClassName(), "OrielNuiFieldEditor")) return;
    const sub = fieldEditorClass(cls, editor.getClassName()) orelse return;
    _ = apple.objc.c.object_setClass(editor.value, @ptrCast(sub.value));
    editor.msgSend(void, "unregisterDraggedTypes", .{});
}

/// The no-drags subclass of a field editor's class (made once per class).
var field_editor_subclasses: std.AutoHashMapUnmanaged(usize, apple.objc.Class) = .empty;
fn fieldEditorClass(cls: apple.objc.Class, name: [:0]const u8) ?apple.objc.Class {
    const k = @intFromPtr(cls.value);
    if (field_editor_subclasses.get(k)) |sub| return sub;
    const gpa = std.heap.smp_allocator;
    const sub_name = std.fmt.allocPrintSentinel(gpa, "OrielNuiFieldEditor_{s}", .{name}, 0) catch return null;
    // (The runtime keeps the name for the class's life.)
    const sub = apple.objc.allocateClassPair(cls, sub_name) orelse {
        gpa.free(sub_name);
        return null;
    };
    if (!sub.addMethod("updateDragTypeRegistration", noDragTypes) or !sub.addMethod("acceptableDragTypes", noAcceptableDragTypes)) {
        apple.objc.c.objc_disposeClassPair(@ptrCast(sub.value));
        gpa.free(sub_name);
        return null;
    }
    apple.objc.registerClassPair(sub);
    field_editor_subclasses.put(gpa, k, sub) catch {};
    return sub;
}

fn noDragTypes(self: id, _: SEL) callconv(.c) void {
    (Object{ .value = self }).msgSend(void, "unregisterDraggedTypes", .{});
}

fn noAcceptableDragTypes(_: id, _: SEL) callconv(.c) id {
    return apple.class("NSArray").msgSend(Object, "array", .{}).value;
}

fn textViewBecomeFirst(self: id, _: SEL) callconv(.c) BOOL {
    const ok = (Object{ .value = self }).msgSendSuper(apple.class("NSTextView"), BOOL, "becomeFirstResponder", .{});
    focusChangedNear(self);
    return ok;
}

fn textViewResignFirst(self: id, _: SEL) callconv(.c) BOOL {
    const ok = (Object{ .value = self }).msgSendSuper(apple.class("NSTextView"), BOOL, "resignFirstResponder", .{});
    focusChangedNear(self);
    return ok;
}

fn fieldEditingChanged(_: id, _: SEL, note: id) callconv(.c) void {
    focusChangedNear((Object{ .value = note }).msgSend(Object, "object", .{}).value);
}

/// A field of some page may have taken or lost the keyboard.
fn focusChangedNear(control: id) void {
    const o = by_control.get(key(control)) orelse return;
    const s = surfaces.get(o.token) orelse return;
    queueFocusCheck(s);
}

fn queueFocusCheck(s: *Surface) void {
    if (s.focus_check_queued) return;
    const t = std.heap.smp_allocator.create(u64) catch return;
    t.* = s.token;
    s.focus_check_queued = true;
    apple.afterMain(0, t, onFocusCheck);
}

fn onFocusCheck(p: ?*anyopaque) callconv(.c) void {
    const t: *u64 = @ptrCast(@alignCast(p.?));
    const token = t.*;
    std.heap.smp_allocator.destroy(t);
    const s = surfaces.get(token) orelse return;
    s.focus_check_queued = false;
    // The field node whose control has the keyboard, if any.
    var nid: i64 = 0;
    const window = s.view.msgSend(Object, "window", .{});
    if (window.value != null) {
        var r = window.msgSend(Object, "firstResponder", .{});
        if (r.value != null and apple.isTrue(r.msgSend(BOOL, "isKindOfClass:", .{apple.class("NSTextView").value})) and
            apple.isTrue(r.msgSend(BOOL, "isFieldEditor", .{}))) r = r.msgSend(Object, "delegate", .{});
        if (r.value != null) if (by_control.get(key(r.value))) |o| {
            if (o.token == token) nid = o.node;
        };
    }
    if (nid == s.focused) return;
    const old = s.focused;
    s.focused = nid;
    if (old != 0) {
        _ = s.engine.event(old, "blur", "null");
        if (surfaces.get(token) == null) return; // the page closed its window
    }
    if (nid != 0) _ = s.engine.event(nid, "focus", "null");
}

fn controlTextDidChange(_: id, _: SEL, note: id) callconv(.c) void {
    const field = (Object{ .value = note }).msgSend(Object, "object", .{});
    const o = ownerOf(field.value) orelse return;
    if (o.s.updating) return;
    const text = apple.utf8(field.msgSend(Object, "stringValue", .{})) orelse "";
    sendInput(field.value, o.s, o.n, text);
}

/// Enter (and Escape) in a field: the page's keydown; true when it
/// prevented the default (no newline in a text area).
fn commandKey(control: id, selector: SEL) ?bool {
    const name: []const u8 = if (selector == apple.objc.sel("insertNewline:").value)
        "Enter"
    else if (selector == apple.objc.sel("cancelOperation:").value)
        "Escape"
    else
        return null;
    const o = ownerOf(control) orelse return null;
    const event = apple.class("NSApplication").msgSend(Object, "sharedApplication", .{}).msgSend(Object, "currentEvent", .{});
    // The page heard this key as it came (onKeyEvent) and let it through.
    if (event.value != null and event.value == field_key) {
        holdEvent(&field_key, null);
        return false;
    }
    const flags = if (event.value != null) modFlags(event.msgSend(c_ulong, "modifierFlags", .{})) else 0;
    var buf: [48]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "[\"{s}\",{d}]", .{ name, flags }) catch return null;
    return o.s.engine.event(o.n.id, "key", json);
}

fn controlCommand(_: id, _: SEL, control: id, _: id, selector: SEL) callconv(.c) BOOL {
    return apple.boolean(commandKey(control, selector) orelse false);
}

fn textDidChange(_: id, _: SEL, note: id) callconv(.c) void {
    const tv = (Object{ .value = note }).msgSend(Object, "object", .{});
    const o = ownerOf(tv.value) orelse return;
    if (o.s.updating) return;
    // The placeholder under it comes and goes with the text.
    o.s.view.msgSend(void, "setNeedsDisplay:", .{apple.boolean(true)});
    const text = apple.utf8(tv.msgSend(Object, "string", .{})) orelse "";
    sendInput(tv.value, o.s, o.n, text);
}

fn textViewCommand(_: id, _: SEL, tv: id, selector: SEL) callconv(.c) BOOL {
    return apple.boolean(commandKey(tv, selector) orelse false);
}

/// A check's state as the page has it (NSControlStateValueOn 1, Off 0,
/// Mixed -1).
fn checkState(n: *const Node, b: Object) void {
    const state: c_long = if (n.props.mix) -1 else if (n.props.on) 1 else 0;
    if (b.msgSend(c_long, "state", .{}) != state) b.msgSend(void, "setState:", .{state});
}

/// A click on a native check: the page's click (activate(): it toggles,
/// or a handler cancels it), then the button shows the page's state again
/// (a cancelled click or a controlled box that ends where it began sends
/// no props).
fn checkClicked(_: id, _: SEL, sender: id) callconv(.c) void {
    const o = ownerOf(sender) orelse return;
    if (o.s.updating) return;
    const token = o.s.token;
    const nid = o.n.id;
    const app = apple.class("NSApplication").msgSend(Object, "sharedApplication", .{});
    const ev = app.msgSend(Object, "currentEvent", .{});
    const flags: c_ulong = if (ev.value != null) ev.msgSend(c_ulong, "modifierFlags", .{}) else 0;
    var buf: [16]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "{d}", .{modFlags(flags)}) catch return;
    _ = o.s.engine.event(nid, "click", json);
    const s = surfaces.get(token) orelse return; // the page closed its window
    const n = s.engine.tree.get(nid) orelse return;
    checkState(n, .{ .value = sender });
    // And after the page's render (its new props, if any).
    field_delegate.msgSend(void, "performSelector:withObject:afterDelay:", .{ apple.objc.sel("checkResync:").value, sender, @as(f64, 0) });
}

/// A click on a native push button: the page's click (activate(): a
/// submit button submits its form, a reset one resets it).
fn buttonClicked(_: id, _: SEL, sender: id) callconv(.c) void {
    const o = ownerOf(sender) orelse return;
    if (o.s.updating) return;
    const app = apple.class("NSApplication").msgSend(Object, "sharedApplication", .{});
    const ev = app.msgSend(Object, "currentEvent", .{});
    const flags: c_ulong = if (ev.value != null) ev.msgSend(c_ulong, "modifierFlags", .{}) else 0;
    var buf: [16]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "{d}", .{modFlags(flags)}) catch return;
    _ = o.s.engine.event(o.n.id, "click", json);
}

extern const NSAppearanceNameAqua: id;
extern const NSAppearanceNameDarkAqua: id;
extern const NSFontAttributeName: id;
extern const NSForegroundColorAttributeName: id;
extern const NSParagraphStyleAttributeName: id;

/// The bezels' heights (their alignment rects) by control size: regular,
/// small, mini, large (NSControlSize 0-3).
const bezel_heights = [_]f32{ 20, 16, 13, 28 };

/// A push button's bezel and size for its box: the rounded one where the
/// box is within 2px of a control size's height (centered in it), else
/// the flexible push bezel, which stretches to any height.
fn bezelFor(h: f32) struct { style: c_ulong, size: c_ulong } {
    for (bezel_heights, 0..) |bh, i| if (@abs(h - bh) <= 2) return .{ .style = 1, .size = i }; // NSBezelStyleRounded
    return .{ .style = 2, .size = if (h >= 20) 0 else if (h >= 16) 1 else 2 }; // NSBezelStyleFlexiblePush
}

/// A push button's look: bezel, size, appearance and title (its label in
/// the page's font; its color if the page set one, dimmed when disabled).
fn buttonLook(n: *const Node, f: *Field) void {
    const b = f.inner;
    const bz = bezelFor(n.frame.h);
    const text = draw.buttonLabel(std.heap.smp_allocator, n) orelse return;
    defer std.heap.smp_allocator.free(text);
    // Set again only when something it shows changed (a sync per layout).
    var h = std.hash.Wyhash.init(0);
    h.update(text);
    h.update(n.props.ff orelse "");
    const col = n.props.col orelse tree_mod.Color{ -1, -1, -1, -1 };
    const nums = [_]f32{ n.props.fz orelse -1, n.props.fwt orelse -1, col[0], col[1], col[2], col[3] };
    h.update(std.mem.asBytes(&nums));
    h.update(&.{ @intCast(bz.style), @intCast(bz.size), @intFromBool(n.props.it), @intFromBool(n.props.mono), @intFromBool(n.props.dis), @intFromBool(n.props.dk) });
    const look = h.final() | 1;
    if (look == f.look) return;
    f.look = look;
    b.msgSend(void, "setBezelStyle:", .{bz.style});
    b.msgSend(void, "setControlSize:", .{bz.size});
    // (The page's scheme, not the system's: a light page in dark mode.)
    b.msgSend(void, "setAppearance:", .{apple.class("NSAppearance").msgSend(Object, "appearanceNamed:", .{if (n.props.dk) NSAppearanceNameDarkAqua else NSAppearanceNameAqua})});
    const str = apple.nsString(text) orelse return;
    defer str.release();
    const fz = n.props.fz orelse 16;
    const fnt: Object = .{ .value = @ptrCast(@alignCast(draw.font("NSFont", fz, n.props.fwt orelse 400, n.props.it, n.props.mono, n.props.ff) orelse return)) };
    // The page's color only when it colored the button (render.js sends
    // col then), else the system's label color for the bezel.
    const NSColor = apple.class("NSColor");
    const color = if (n.props.col) |c|
        NSColor.msgSend(Object, "colorWithSRGBRed:green:blue:alpha:", .{ @as(f64, c[0] / 255), @as(f64, c[1] / 255), @as(f64, c[2] / 255), @as(f64, c[3]) * @as(f64, if (n.props.dis) 0.4 else 1) })
    else
        NSColor.msgSend(Object, if (n.props.dis) "disabledControlTextColor" else "controlTextColor", .{});
    const para = apple.class("NSMutableParagraphStyle").msgSend(Object, "new", .{});
    defer para.release();
    para.msgSend(void, "setAlignment:", .{@as(c_long, 1)}); // centered (NSTextAlignmentCenter)
    para.msgSend(void, "setLineBreakMode:", .{@as(c_ulong, 4)}); // truncated at the end
    const attrs = apple.class("NSDictionary").msgSend(Object, "dictionaryWithObjects:forKeys:count:", .{
        &[_]id{ fnt.value, color.value, para.value },
        &[_]id{ NSFontAttributeName, NSForegroundColorAttributeName, NSParagraphStyleAttributeName },
        @as(c_ulong, 3),
    });
    const title = apple.class("NSAttributedString").msgSend(Object, "alloc", .{}).msgSend(Object, "initWithString:attributes:", .{ str, attrs });
    defer title.release();
    b.msgSend(void, "setAttributedTitle:", .{title});
}

/// Where a push button goes: its bezel (alignment rect) over the node's
/// box, a rounded one vertically centered at its own height; the frame
/// takes in the shadow and focus ring around it.
fn buttonFrame(n: *const Node, b: Object) tree_mod.Rect {
    var box = n.frame;
    const bz = bezelFor(box.h);
    if (bz.style == 1) {
        const bh = bezel_heights[bz.size];
        box.y += @round((box.h - bh) / 2);
        box.h = bh;
    }
    const fr = b.msgSend(NSRect, "frameForAlignmentRect:", .{NSRect{ .origin = .{ .x = box.x, .y = box.y }, .size = .{ .width = box.w, .height = box.h } }});
    return .{ .x = @floatCast(fr.origin.x), .y = @floatCast(fr.origin.y), .w = @floatCast(fr.size.width), .h = @floatCast(fr.size.height) };
}

fn checkResync(_: id, _: SEL, sender: id) callconv(.c) void {
    const o = ownerOf(sender) orelse return;
    checkState(o.n, .{ .value = sender });
}

fn popupChanged(_: id, _: SEL, sender: id) callconv(.c) void {
    const o = ownerOf(sender) orelse return;
    if (o.s.updating) return;
    const item = (Object{ .value = sender }).msgSend(Object, "selectedItem", .{});
    if (item.value == null) return;
    const i = item.msgSend(c_long, "tag", .{});
    const opts = o.n.props.options orelse return;
    if (i < 0 or @as(usize, @intCast(i)) >= opts.len) return;
    sendValue(o.s, o.n, "change", opts[@intCast(i)][0]);
}

/// A slider moved: `input` while the mouse drags it, `input` and `change`
/// when it lets go or a key moved it (as Android's SeekBar sends them).
fn sliderChanged(_: id, _: SEL, sender: id) callconv(.c) void {
    const o = ownerOf(sender) orelse return;
    if (o.s.updating) return;
    const sl: Object = .{ .value = sender };
    const r = draw.Range.of(o.n);
    var buf: [48]u8 = undefined;
    const text = r.text(&buf, sl.msgSend(f64, "doubleValue", .{}));
    sl.msgSend(void, "setDoubleValue:", .{r.snap(sl.msgSend(f64, "doubleValue", .{}))});
    sendValue(o.s, o.n, "input", text);
    const event = apple.class("NSApplication").msgSend(Object, "sharedApplication", .{}).msgSend(Object, "currentEvent", .{});
    const kind = if (event.value != null) event.msgSend(c_ulong, "type", .{}) else 0;
    // NSEventTypeLeftMouseDown 1, LeftMouseDragged 6: still dragging.
    if (kind == 1 or kind == 6) return;
    // The page may have closed the window or rebuilt the node.
    const again = ownerOf(sender) orelse return;
    sendValue(again.s, again.n, "change", text);
}

// ---------------------------------------------------------------------------
// <input type=date> (as gtk.zig's): a non-editable text field showing the
// date in the locale's format; a click, Return or Space opens an NSPopover
// under it with a calendar NSDatePicker and a Clear button. The page's value
// is YYYY-MM-DD, read and written as Gregorian year/month/day at noon in the
// local time zone, so neither the user's calendar nor a zone shift changes
// the day.

var date_field_class: ?apple.objc.Class = null;
/// A date popover's picker and Clear button by address: their field's node.
/// Apart from by_control, so keys in the popover aren't the field's.
var date_controls: std.AutoHashMapUnmanaged(usize, Owner) = .empty;

fn isDateField(n: *const Node) bool {
    return n.kind == .input and n.props.range == null and if (n.props.itype) |t| std.mem.eql(u8, t, "date") else false;
}

fn localZone() Object {
    return apple.class("NSTimeZone").msgSend(Object, "localTimeZone", .{});
}

/// The Gregorian calendar in the local zone (autoreleased).
fn gregorian() ?Object {
    const name = apple.nsString("gregorian") orelse return null; // NSCalendarIdentifierGregorian
    defer name.release();
    const cal = apple.class("NSCalendar").msgSend(Object, "calendarWithIdentifier:", .{name});
    if (cal.value == null) return null;
    cal.msgSend(void, "setTimeZone:", .{localZone()});
    return cal;
}

fn ymdOf(cal: Object, date: Object) [3]c_long {
    const units: c_ulong = 4 | 8 | 16; // NSCalendarUnitYear, Month, Day
    const c = cal.msgSend(Object, "components:fromDate:", .{ units, date });
    return .{ c.msgSend(c_long, "year", .{}), c.msgSend(c_long, "month", .{}), c.msgSend(c_long, "day", .{}) };
}

/// The NSDate (autoreleased) of an ISO date, or null when it's not one (a
/// day the month doesn't have, as a browser's sanitizer).
fn isoDate(cal: Object, iso: []const u8) ?Object {
    if (iso.len != 10 or iso[4] != '-' or iso[7] != '-') return null;
    for (iso, 0..) |ch, i| if (i != 4 and i != 7 and !std.ascii.isDigit(ch)) return null;
    const ymd: [3]c_long = .{
        std.fmt.parseInt(c_long, iso[0..4], 10) catch return null,
        std.fmt.parseInt(c_long, iso[5..7], 10) catch return null,
        std.fmt.parseInt(c_long, iso[8..10], 10) catch return null,
    };
    if (ymd[0] < 1) return null;
    const comps = apple.new(apple.class("NSDateComponents"));
    if (comps.value == null) return null;
    defer comps.release();
    comps.msgSend(void, "setYear:", .{ymd[0]});
    comps.msgSend(void, "setMonth:", .{ymd[1]});
    comps.msgSend(void, "setDay:", .{ymd[2]});
    comps.msgSend(void, "setHour:", .{@as(c_long, 12)});
    const date = cal.msgSend(Object, "dateFromComponents:", .{comps});
    if (date.value == null) return null;
    // dateFromComponents: rolls Feb 30 over into March: not a date.
    if (!std.mem.eql(c_long, &ymdOf(cal, date), &ymd)) return null;
    return date;
}

/// The ISO date `iso` ("" for none) on a date field: kept, shown in the
/// locale's medium style.
fn showDate(f: *Field, iso: []const u8) void {
    const cal = gregorian();
    const date = if (cal) |c| isoDate(c, iso) else null;
    f.iso_len = 0;
    var shown: Object = apple.nil;
    if (date) |d| {
        @memcpy(&f.iso, iso[0..10]);
        f.iso_len = 10;
        const fmt = apple.new(apple.class("NSDateFormatter"));
        if (fmt.value != null) {
            defer fmt.release();
            fmt.msgSend(void, "setDateStyle:", .{@as(c_ulong, 2)}); // NSDateFormatterMediumStyle
            fmt.msgSend(void, "setTimeStyle:", .{@as(c_ulong, 0)}); // none
            fmt.msgSend(void, "setTimeZone:", .{localZone()});
            shown = fmt.msgSend(Object, "stringFromDate:", .{d});
        }
    }
    const empty = apple.nsString("") orelse return;
    defer empty.release();
    f.inner.msgSend(void, "setStringValue:", .{if (shown.value != null) shown else empty});
}

fn dateFieldAccepts(self: id, _: SEL) callconv(.c) BOOL {
    return (Object{ .value = self }).msgSend(BOOL, "isEnabled", .{});
}

fn dateFieldBecomeFirst(self: id, _: SEL) callconv(.c) BOOL {
    const ok = (Object{ .value = self }).msgSendSuper(apple.class("NSTextField"), BOOL, "becomeFirstResponder", .{});
    focusChangedNear(self);
    return ok;
}

fn dateFieldResignFirst(self: id, _: SEL) callconv(.c) BOOL {
    const ok = (Object{ .value = self }).msgSendSuper(apple.class("NSTextField"), BOOL, "resignFirstResponder", .{});
    focusChangedNear(self);
    return ok;
}

/// A click: the field takes the keyboard (as a browser's) and opens.
fn dateFieldMouseDown(self: id, _: SEL, _: id) callconv(.c) void {
    const field: Object = .{ .value = self };
    if (!apple.isTrue(field.msgSend(BOOL, "isEnabled", .{}))) return;
    const win = field.msgSend(Object, "window", .{});
    if (win.value != null) _ = win.msgSend(BOOL, "makeFirstResponder:", .{field});
    openDatePicker(self);
}

/// Return, Enter or Space (the page heard it first, onKeyEvent, and let
/// it through): open; other keys as a text field's.
fn dateFieldKeyDown(self: id, _: SEL, event: id) callconv(.c) void {
    switch ((Object{ .value = event }).msgSend(c_ushort, "keyCode", .{})) {
        36, 76, 49 => openDatePicker(self),
        else => (Object{ .value = self }).msgSendSuper(apple.class("NSTextField"), void, "keyDown:", .{event}),
    }
}

fn openDatePicker(field: id) void {
    const o = ownerOf(field) orelse return;
    if (o.n.props.dis or o.n.props.ro) return;
    const f = o.s.fields.getPtr(o.n.id) orelse return;
    if (!f.date) return;
    if (f.popover.value == null and !makeDatePopover(o.s, o.n.id, f)) return;
    if (apple.isTrue(f.popover.msgSend(BOOL, "isShown", .{}))) return;
    const cal = gregorian() orelse return;
    // The field's date selected (today when empty); setDateValue: sends
    // no action, so nothing goes back to the page.
    const date = isoDate(cal, f.iso[0..f.iso_len]) orelse apple.class("NSDate").msgSend(Object, "date", .{});
    f.picker.msgSend(void, "setDateValue:", .{date});
    f.shown = ymdOf(cal, date);
    const view: Object = .{ .value = field };
    // Under the field: NSMaxYEdge in a flipped view, NSMinYEdge otherwise.
    const edge: c_ulong = if (apple.isTrue(view.msgSend(BOOL, "isFlipped", .{}))) 3 else 1;
    f.popover.msgSend(void, "showRelativeToRect:ofView:preferredEdge:", .{ view.msgSend(NSRect, "bounds", .{}), view, edge });
}

/// The popover (+1, in `f`) with its calendar and Clear button, targeting
/// the field delegate.
fn makeDatePopover(s: *Surface, nid: i64, f: *Field) bool {
    // Both controls' owners are registered without allocating, below.
    date_controls.ensureUnusedCapacity(std.heap.smp_allocator, 2) catch return false;
    const zero: NSRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 10, .height = 10 } };
    const picker = apple.class("NSDatePicker").msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{zero});
    if (picker.value == null) return false;
    picker.msgSend(void, "setDatePickerStyle:", .{@as(c_ulong, 1)}); // NSDatePickerStyleClockAndCalendar
    picker.msgSend(void, "setDatePickerElements:", .{@as(c_ulong, 0x00e0)}); // NSDatePickerElementFlagYearMonthDay
    picker.msgSend(void, "setBezeled:", .{apple.boolean(false)});
    picker.msgSend(void, "setBordered:", .{apple.boolean(false)});
    picker.msgSend(void, "setDrawsBackground:", .{apple.boolean(false)});
    picker.msgSend(void, "setTimeZone:", .{localZone()});
    picker.msgSend(void, "setTarget:", .{field_delegate});
    picker.msgSend(void, "setAction:", .{apple.objc.sel("datePicked:").value});
    picker.msgSend(void, "sizeToFit", .{});
    const title = apple.nsString("Clear") orelse {
        picker.release();
        return false;
    };
    // Autoreleased, sized to its title; the container holds it.
    const clear = apple.class("NSButton").msgSend(Object, "buttonWithTitle:target:action:", .{ title, field_delegate, apple.objc.sel("dateCleared:").value });
    title.release();
    const ps = picker.msgSend(NSRect, "frame", .{}).size;
    const bs = clear.msgSend(NSRect, "frame", .{}).size;
    const pad: f64 = 8;
    const size: NSSize = .{ .width = @max(ps.width, bs.width) + 2 * pad, .height = ps.height + bs.height + 3 * pad };
    // Not flipped: y goes up, the button under the calendar.
    const box = apple.class("NSView").msgSend(Object, "alloc", .{}).msgSend(Object, "initWithFrame:", .{NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = size }});
    const vc = apple.new(apple.class("NSViewController"));
    const pop = apple.new(apple.class("NSPopover"));
    if (box.value == null or vc.value == null or pop.value == null or clear.value == null) {
        for ([_]Object{ picker, box, vc, pop }) |x| if (x.value != null) x.release();
        return false;
    }
    picker.msgSend(void, "setFrameOrigin:", .{NSPoint{ .x = (size.width - ps.width) / 2, .y = 2 * pad + bs.height }});
    clear.msgSend(void, "setFrameOrigin:", .{NSPoint{ .x = size.width - pad - bs.width, .y = pad }});
    box.msgSend(void, "addSubview:", .{picker});
    box.msgSend(void, "addSubview:", .{clear});
    picker.release(); // the container holds it
    vc.msgSend(void, "setView:", .{box});
    box.release();
    pop.msgSend(void, "setContentViewController:", .{vc});
    vc.release();
    pop.msgSend(void, "setContentSize:", .{size});
    pop.msgSend(void, "setBehavior:", .{@as(c_long, 1)}); // NSPopoverBehaviorTransient: a click outside closes it
    f.popover = pop;
    f.picker = picker;
    f.clear = clear;
    date_controls.putAssumeCapacity(key(picker.value), .{ .token = s.token, .node = nid });
    date_controls.putAssumeCapacity(key(clear.value), .{ .token = s.token, .node = nid });
    return true;
}

fn dateOwner(control: id) ?struct { s: *Surface, n: *Node } {
    const o = date_controls.get(key(control)) orelse return null;
    const s = surfaces.get(o.token) orelse return null;
    const n = s.engine.tree.get(o.node) orelse return null;
    return .{ .s = s, .n = n };
}

/// A day clicked in the calendar: the page's value, "input" then "change",
/// as a browser's picker. Its arrows move the date a month, same day:
/// browsing, not a pick (the popover stays).
fn datePicked(_: id, _: SEL, sender: id) callconv(.c) void {
    const o = dateOwner(sender) orelse return;
    if (o.s.updating) return;
    const f = o.s.fields.getPtr(o.n.id) orelse return;
    const cal = gregorian() orelse return;
    const ymd = ymdOf(cal, (Object{ .value = sender }).msgSend(Object, "dateValue", .{}));
    const prev = f.shown;
    f.shown = ymd;
    if (ymd[2] == prev[2] and (ymd[0] != prev[0] or ymd[1] != prev[1])) return;
    if (ymd[0] < 1 or ymd[0] > 9999) return;
    var buf: [16]u8 = undefined;
    const iso = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(ymd[0])), @as(u32, @intCast(ymd[1])), @as(u32, @intCast(ymd[2])) }) catch return;
    pickDate(o.s, o.n, iso);
}

fn dateCleared(_: id, _: SEL, sender: id) callconv(.c) void {
    const o = dateOwner(sender) orelse return;
    if (o.s.updating) return;
    pickDate(o.s, o.n, "");
}

/// `iso` (the caller's, not the field's) shown, the popover closed, and the
/// page told.
fn pickDate(s: *Surface, n: *Node, iso: []const u8) void {
    const f = s.fields.getPtr(n.id) orelse return;
    s.updating = true;
    showDate(f, iso);
    s.updating = false;
    f.popover.msgSend(void, "performClose:", .{apple.nil});
    const token = s.token;
    const nid = n.id;
    sendValue(s, n, "input", iso);
    // The page may have closed the window or removed the field.
    const again = surfaces.get(token) orelse return;
    const n2 = again.engine.tree.get(nid) orelse return;
    sendValue(again, n2, "change", iso);
}

// ---------------------------------------------------------------------------
// The view

fn yes(_: id, _: SEL) callconv(.c) BOOL {
    return apple.boolean(true);
}

fn acceptsFirstMouse(_: id, _: SEL, _: id) callconv(.c) BOOL {
    return apple.boolean(true);
}

fn isOpaque(self: id, _: SEL) callconv(.c) BOOL {
    const s = by_view.get(key(self)) orelse return apple.boolean(false);
    return apple.boolean(!s.transparent);
}

fn drawRect(self: id, _: SEL, _: NSRect) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    const ctx = apple.class("NSGraphicsContext").msgSend(Object, "currentContext", .{});
    const cg: ?*anyopaque = ctx.msgSend(?*anyopaque, "CGContext", .{});
    // A canvas's bitmap is as many pixels per point as the screen has.
    const win = s.view.msgSend(Object, "window", .{});
    const scale: f64 = if (win.value != null) win.msgSend(f64, "backingScaleFactor", .{}) else 2;
    draw.paint("NSFont", @ptrCast(cg orelse return), s.engine, s.transparent, .{ .ctx = s, .empty = fieldEmpty, .dark = s.dark }, scale);
}

/// A text area's control is empty: its placeholder is drawn under it.
fn fieldEmpty(ctx: *anyopaque, n: *Node) bool {
    const s = surfaceOf(ctx);
    const f = s.fields.get(n.id) orelse return true;
    return f.inner.msgSend(Object, "string", .{}).msgSend(c_ulong, "length", .{}) == 0;
}

fn resizeSubviews(self: id, _: SEL, _: NSSize) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    const b = (Object{ .value = self }).msgSend(NSRect, "bounds", .{});
    s.engine.resize(@floatCast(b.size.width), @floatCast(b.size.height), s.dark);
}

fn appearanceChanged(self: id, _: SEL) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    const token = s.token;
    accentCheck(s);
    if (surfaces.get(token) == null) return;
    const dark = isDark(s.view);
    if (dark == s.dark) return;
    s.dark = dark;
    s.text_epoch +%= 1;
    if (s.text_epoch == 0) s.text_epoch = 1;
    // Same size: force the page to hear the new color scheme.
    const w = s.engine.tree.width;
    s.engine.tree.width = -1;
    s.engine.resize(w, s.engine.tree.height, dark);
}

/// The window went to a screen with another scale (or the view into a
/// window): the page's devicePixelRatio ("dpr"; main.js ignores the same).
fn backingChanged(self: id, _: SEL) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    const win = s.view.msgSend(Object, "window", .{});
    if (win.value == null) return;
    const scale: f64 = win.msgSend(f64, "backingScaleFactor", .{});
    if (!(scale > 0)) return;
    var buf: [32]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "{d}", .{scale}) catch return;
    _ = s.engine.event(0, "dpr", json);
}

fn point(view: id, event: id) [2]f32 {
    const ev: Object = .{ .value = event };
    const p = ev.msgSend(NSPoint, "locationInWindow", .{});
    const q = (Object{ .value = view }).msgSend(NSPoint, "convertPoint:fromView:", .{ p, apple.nil });
    return .{ @floatCast(q.x), @floatCast(q.y) };
}

/// NSEventModifierFlags to the page's (shift 1, control 2, alt 4, meta 8).
fn modFlags(flags: c_ulong) u32 {
    var f: u32 = 0;
    if (flags & (1 << 17) != 0) f |= 1;
    if (flags & (1 << 18) != 0) f |= 2;
    if (flags & (1 << 19) != 0) f |= 4;
    if (flags & (1 << 20) != 0) f |= 8;
    return f;
}

fn mouseDown(self: id, _: SEL, event: id) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    // A click on the page takes the keyboard from a field.
    _ = s.view.msgSend(Object, "window", .{}).msgSend(BOOL, "makeFirstResponder:", .{s.view});
    if (s.focused != 0) queueFocusCheck(s);
    const p = point(self, event);
    const token = s.token;
    const mods = modFlags((Object{ .value = event }).msgSend(c_ulong, "modifierFlags", .{}));
    // :active while the button is down.
    const under = underPointer(s, p);
    if (under.id != 0) _ = s.engine.event(under.id, "press", "null");
    if (surfaces.get(token) == null) return;
    // A move still waiting goes before the down.
    if (s.move != null) flushMove(s);
    if (surfaces.get(token) == null) return;
    _ = sendPointer(s, "down", p, pressedButtons() | 1, mods);
    if (surfaces.get(token) == null) return;
    // Control-click: the context menu, as on every Mac; WebKit's comes with
    // the press, the primary button's (button 0, buttons 1), and the click
    // still follows the release (measured).
    if (mods & 2 != 0) {
        const at = underPointer(s, p);
        if (at.id != 0) contextMenu(s, at.id, p, 0, 1, mods);
    }
}

/// The buttons held now, as the DOM's `buttons` (NSEvent's bits are the
/// same for the first three: left 1, right 2, other 4; then back 8,
/// forward 16).
fn pressedButtons() u32 {
    return @truncate(apple.class("NSEvent").msgSend(c_ulong, "pressedMouseButtons", .{}) & 0x1f);
}

/// The right or another button went down: the page's pointer down (its
/// `button` is the bit that changed, main.js), and for the right one
/// WebKit's context menu right after it, as AppKit opens menus on the
/// press (measured: pointerdown, mousedown, contextmenu, pointerup,
/// mouseup, auxclick).
fn otherButtonDown(self: id, _: SEL, event: id) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    _ = s.view.msgSend(Object, "window", .{}).msgSend(BOOL, "makeFirstResponder:", .{s.view});
    if (s.focused != 0) queueFocusCheck(s);
    const token = s.token;
    const p = point(self, event);
    if (s.move != null) flushMove(s);
    if (surfaces.get(token) == null) return;
    const ev: Object = .{ .value = event };
    _ = sendPointer(s, "down", p, pressedButtons() | buttonBit(ev), modFlags(ev.msgSend(c_ulong, "modifierFlags", .{})));
    if (surfaces.get(token) == null) return;
    if (ev.msgSend(isize, "buttonNumber", .{}) == 1) {
        const at = underPointer(s, p);
        if (at.id != 0) contextMenu(s, at.id, p, 2, pressedButtons() | 2, modFlags(ev.msgSend(c_ulong, "modifierFlags", .{})));
    }
}

/// Its release: the page's pointer up, then auxclick (main.js).
fn otherButtonUp(self: id, _: SEL, event: id) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    const token = s.token;
    if (s.move != null) flushMove(s);
    if (surfaces.get(token) == null) return;
    const ev: Object = .{ .value = event };
    _ = sendPointer(s, "up", point(self, event), pressedButtons() & ~buttonBit(ev), modFlags(ev.msgSend(c_ulong, "modifierFlags", .{})));
}

/// An event's own button as a `buttons` bit (buttonNumber 0 left, 1 right,
/// 2 middle, 3 back, 4 forward).
fn buttonBit(ev: Object) u32 {
    const n = ev.msgSend(isize, "buttonNumber", .{});
    return if (n >= 0 and n < 5) @as(u32, 1) << @intCast(n) else 0;
}

fn mouseUp(self: id, _: SEL, event: id) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    const token = s.token;
    // A move still waiting goes first, then the up, then the click.
    if (s.move != null) flushMove(s);
    if (surfaces.get(token) == null) return;
    const p = point(self, event);
    _ = sendPointer(s, "up", p, pressedButtons() & ~@as(u32, 1), modFlags((Object{ .value = event }).msgSend(c_ulong, "modifierFlags", .{})));
    if (surfaces.get(token) == null) return;
    _ = s.engine.event(0, "release", "null");
    if (surfaces.get(token) == null) return;
    const under = underPointer(s, p);
    if (std.c.getenv("ORIEL_NUI_TRACE") != null) log.info("native ui: click at {d:.0},{d:.0} on node {d}", .{ p[0], p[1], under.id });
    const n = under.node orelse return;
    const flags = (Object{ .value = event }).msgSend(c_ulong, "modifierFlags", .{});
    if (!under.link and disabledUp(n)) return;
    var buf: [16]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "{d}", .{modFlags(flags)}) catch return;
    _ = s.engine.event(under.id, "click", json);
}

/// The page's contextmenu: [x, y, button, buttons, modifiers].
fn contextMenu(s: *Surface, target: i64, p: [2]f32, button: u32, buttons: u32, mods: u32) void {
    var buf: [64]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "[{d:.0},{d:.0},{d},{d},{d}]", .{ p[0], p[1], button, buttons, mods }) catch return;
    _ = s.engine.event(target, "contextmenu", json);
}

/// What the pointer at `p` is over, for the page: the node there, or the
/// link amid its text under the pointer (Run.k: that element's id, as
/// android's linkAt finds it), 0 for nothing.
const Under = struct { node: ?*Node, id: i64, link: bool };
fn underPointer(s: *Surface, p: [2]f32) Under {
    const n = s.engine.tree.hit(p[0], p[1]) orelse return .{ .node = null, .id = 0, .link = false };
    if (n.kind == .text) if (draw.linkAt("NSFont", n, p[0], p[1])) |k| return .{ .node = n, .id = k, .link = true };
    return .{ .node = n, .id = n.id, .link = false };
}

const disabledUp = Node.disabledUp;
const clickableUp = Node.clickableUp;

fn mouseDragged(self: id, _: SEL, event: id) callconv(.c) void {
    pointerMoved(self, event, pressedButtons());
}

fn mouseMoved(self: id, _: SEL, event: id) callconv(.c) void {
    pointerMoved(self, event, 0);
}

/// The mouse moved (`buttons` 1: dragging): the page's pointer move, then
/// the cursor and :hover under it.
fn pointerMoved(self: id, event: id, buttons: u32) void {
    const s = by_view.get(key(self)) orelse return;
    const token = s.token;
    const p = point(self, event);
    queueMove(s, p, buttons, modFlags((Object{ .value = event }).msgSend(c_ulong, "modifierFlags", .{})));
    // Sent at once (no display link): the page may have closed its window.
    if (surfaces.get(token) == null) return;
    const under = underPointer(s, p);
    const hand = under.link or (under.node != null and clickableUp(under.node.?));
    if (hand != s.pointer_hand) {
        s.pointer_hand = hand;
        apple.class("NSCursor").msgSend(Object, if (hand) "pointingHandCursor" else "arrowCursor", .{}).msgSend(void, "set", .{});
    }
    // :hover: the page hears when the node (or link) under the pointer changes.
    const nid: i64 = under.id;
    if (nid != s.hovered) {
        s.hovered = nid;
        _ = s.engine.event(nid, "hover", "null");
    }
}

fn mouseExited(self: id, _: SEL, _: id) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    if (s.pointer_hand) {
        s.pointer_hand = false;
        apple.class("NSCursor").msgSend(Object, "arrowCursor", .{}).msgSend(void, "set", .{});
    }
    if (s.hovered == 0) return;
    s.hovered = 0;
    _ = s.engine.event(0, "hover", "null");
}

fn scrollWheel(self: id, _: SEL, event: id) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    const ev: Object = .{ .value = event };
    const precise = apple.isTrue(ev.msgSend(BOOL, "hasPreciseScrollingDeltas", .{}));
    const k: f64 = if (precise) 1 else 16;
    // Positive deltas move the content down/right: the page's d is the opposite.
    var dy: f32 = @floatCast(-ev.msgSend(f64, "scrollingDeltaY", .{}) * k);
    var dx: f32 = @floatCast(-ev.msgSend(f64, "scrollingDeltaX", .{}) * k);
    // Shift with a mouse wheel scrolls sideways, as in browsers.
    const shift = ev.msgSend(c_ulong, "modifierFlags", .{}) & (1 << 17) != 0;
    if (shift and !precise and dx == 0) {
        dx = dy;
        dy = 0;
    }
    if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return;
    const p = point(self, event);
    const under = s.engine.tree.hit(p[0], p[1]);
    if (dy != 0) {
        var target = s.engine.tree.scroller(under);
        while (target) |t| {
            if (s.engine.scrollBy(t, dy)) {
                flash(s, t);
                break;
            }
            target = s.engine.tree.scroller(t.parent);
        }
    }
    if (dx != 0) {
        var target = s.engine.tree.scrollerX(under);
        while (target) |t| {
            if (s.engine.scrollByX(t, dx)) {
                flash(s, t);
                break;
            }
            target = s.engine.tree.scrollerX(t.parent);
        }
    }
}

const PendingMove = struct { at: [2]f32, buttons: u32, mods: u32 };

/// A pointer event for the page (main.js pointerEvent): `phase` down, move,
/// up or cancel at `p` (the view's points: CSS px), on the node there.
/// True when the page prevented the default.
fn sendPointer(s: *Surface, phase: []const u8, p: [2]f32, buttons: u32, mods: u32) bool {
    if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return false;
    const nid: i64 = underPointer(s, p).id;
    var buf: [96]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "[\"{s}\",{d:.2},{d:.2},{d},1,\"mouse\",{d}]", .{ phase, p[0], p[1], buttons, mods }) catch return false;
    return s.engine.event(nid, "pointer", json);
}

/// A mouse move waits for the next display frame (the latest one wins);
/// without a display link (before macOS 14) it goes at once.
fn queueMove(s: *Surface, p: [2]f32, buttons: u32, mods: u32) void {
    if (!hasDisplayLink(s.view)) {
        _ = sendPointer(s, "move", p, buttons, mods);
        return;
    }
    s.move = .{ .at = p, .buttons = buttons, .mods = mods };
    runDisplayLink(s);
}

/// A layout that dropped many nodes (a list that went): the tree's emptied
/// pool slabs go back 2 s later, if the window is still there (a list
/// rebuilt at once reuses them first).
/// The user scrolled `n`: its overlay indicator shows (apple_draw
/// paintIndicators), the view redrawn each frame until it has faded.
fn flash(s: *Surface, n: *Node) void {
    const now = draw.nowMs();
    n.flashed_at = now;
    s.flash_until = now + draw.indicator.hold_ms + draw.indicator.fade_ms;
    if (s.flash_queued) return;
    const t = std.heap.smp_allocator.create(u64) catch return;
    t.* = s.token;
    s.flash_queued = true;
    apple.afterMain(16, t, onFlash);
}

fn onFlash(p: ?*anyopaque) callconv(.c) void {
    const t: *u64 = @ptrCast(@alignCast(p.?));
    const s = surfaces.get(t.*) orelse {
        std.heap.smp_allocator.destroy(t);
        return; // the window is gone
    };
    s.view.msgSend(void, "setNeedsDisplay:", .{apple.boolean(true)});
    if (draw.nowMs() < s.flash_until + 16) return apple.afterMain(16, t, onFlash);
    std.heap.smp_allocator.destroy(t);
    s.flash_queued = false;
}

fn queueTrim(s: *Surface) void {
    const count = s.engine.tree.nodes.count();
    defer s.node_count = count;
    if (s.node_count <= count + 1000 or s.trim_queued) return;
    const t = std.heap.smp_allocator.create(u64) catch return;
    t.* = s.token;
    s.trim_queued = true;
    apple.afterMain(2000, t, onTrim);
}

fn onTrim(p: ?*anyopaque) callconv(.c) void {
    const t: *u64 = @ptrCast(@alignCast(p.?));
    const token = t.*;
    std.heap.smp_allocator.destroy(t);
    const s = surfaces.get(token) orelse return; // the window is gone
    s.trim_queued = false;
    const freed = s.engine.tree.trimPools();
    if (std.c.getenv("ORIEL_NUI_TRACE") != null) log.info("native ui: trim freed {d} pool slabs", .{freed});
}

fn flushMove(s: *Surface) void {
    const m = s.move orelse return;
    s.move = null;
    _ = sendPointer(s, "move", m.at, m.buttons, m.mods);
}

fn keyName(event: Object) ?[]const u8 {
    const code = event.msgSend(c_ushort, "keyCode", .{});
    return switch (code) {
        36, 76 => "Enter",
        53 => "Escape",
        48 => "Tab",
        51 => "Backspace",
        117 => "Delete",
        126 => "ArrowUp",
        125 => "ArrowDown",
        123 => "ArrowLeft",
        124 => "ArrowRight",
        115 => "Home",
        119 => "End",
        116 => "PageUp",
        121 => "PageDown",
        49 => " ",
        else => blk: {
            const chars = apple.utf8(event.msgSend(Object, "charactersIgnoringModifiers", .{})) orelse break :blk null;
            if (chars.len == 0 or chars.len > 4) break :blk null;
            break :blk chars;
        },
    };
}

fn keyDown(self: id, _: SEL, event: id) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    // A Tab the monitor already gave the page (onKeyEvent).
    if (event == tab_sent) {
        holdEvent(&tab_sent, null);
        return;
    }
    _ = sendKeyDown(s, 0, event);
}

/// A key down for the page ("key", on node `nid` or the focused element):
/// true when the page prevented its default.
fn sendKeyDown(s: *Surface, nid: i64, event: id) bool {
    return sendKey(s, nid, event, "key");
}

/// The last Tab key down the monitor sent the page (keyDown skips it).
var tab_sent: id = null;

/// Keep `event` (+1) in `slot`, letting go of the one it held: compared by
/// address, a freed event's could come back as another's.
fn holdEvent(slot: *id, event: id) void {
    if (slot.* == event) return;
    if (slot.* != null) (Object{ .value = slot.* }).release();
    slot.* = if (event != null) (Object{ .value = event }).retain().value else null;
}

// Key releases: AppKit doesn't send keyUp: to the page's view (the key
// window's first responder) here, so a local event monitor, one for the
// process, hands each key up to the view that has the keyboard. The
// handler is a global block (no captures), as the runtime's blocks are laid out.
extern var _NSConcreteGlobalBlock: anyopaque;
const BlockDescriptor = extern struct { reserved: c_ulong, size: c_ulong };
const MonitorBlock = extern struct {
    isa: *anyopaque,
    flags: c_int,
    reserved: c_int,
    invoke: *const fn (*MonitorBlock, id) callconv(.c) id,
    descriptor: *const BlockDescriptor,
};
const block_is_global: c_int = 1 << 28;
const key_up_mask: c_ulonglong = 1 << 11; // NSEventMaskKeyUp
const key_down_mask: c_ulonglong = 1 << 10; // NSEventMaskKeyDown
const flags_changed_mask: c_ulonglong = 1 << 12; // NSEventMaskFlagsChanged
const tab_key_code: c_ushort = 48;
const key_up_descriptor: BlockDescriptor = .{ .reserved = 0, .size = @sizeOf(MonitorBlock) };
var key_up_block: MonitorBlock = undefined;
var key_up_monitor: bool = false;

fn installKeyUpMonitor() void {
    if (key_up_monitor) return;
    key_up_monitor = true;
    key_up_block = .{ .isa = &_NSConcreteGlobalBlock, .flags = block_is_global, .reserved = 0, .invoke = onKeyEvent, .descriptor = &key_up_descriptor };
    // The monitor lives as long as the process (never removed).
    _ = apple.class("NSEvent").msgSend(Object, "addLocalMonitorForEventsMatchingMask:handler:", .{ key_up_mask | key_down_mask | flags_changed_mask, @as(*anyopaque, @ptrCast(&key_up_block)) });
}

fn onKeyEvent(_: *MonitorBlock, event: id) callconv(.c) id {
    const ev: Object = .{ .value = event };
    const window = ev.msgSend(Object, "window", .{});
    if (window.value == null) return event;
    const responder = window.msgSend(Object, "firstResponder", .{});
    if (responder.value == null) return event;
    const page = by_view.get(key(responder.value));
    var s: *Surface = undefined;
    var nid: i64 = 0;
    if (page) |p| {
        s = p;
    } else {
        // A field: its control (a text field's is the field editor's delegate).
        var control = responder;
        if (apple.isTrue(control.msgSend(BOOL, "isKindOfClass:", .{apple.class("NSTextView").value})) and
            apple.isTrue(control.msgSend(BOOL, "isFieldEditor", .{}))) control = control.msgSend(Object, "delegate", .{});
        const o = by_control.get(key(control.value)) orelse return event;
        s = surfaces.get(o.token) orelse return event;
        nid = o.node;
    }
    // While an input method composes (marked text) in a field, its keys
    // are the field's alone: the page hears none of them.
    const composing = page == null and apple.isTrue(responder.msgSend(BOOL, "respondsToSelector:", .{apple.objc.sel("hasMarkedText").value})) and
        apple.isTrue(responder.msgSend(BOOL, "hasMarkedText", .{}));
    // The page may close its window in a handler: nothing of it is used
    // after, and the event goes nowhere.
    const token = s.token;
    switch (ev.msgSend(c_ulong, "type", .{})) {
        // NSEventTypeFlagsChanged 12: Shift, Control, Option or Command
        // went down or up, its own keydown and keyup, as in browsers.
        12 => {
            if (!composing) sendModifier(s, nid, ev);
            return if (surfaces.get(token) == null) null else event;
        },
        // NSEventTypeKeyUp 11 (AppKit sends the page's view no keyUp:). Not
        // a key let go while Command is down: WebKit fires no keyup for it.
        11 => {
            if (!composing and ev.msgSend(c_ulong, "modifierFlags", .{}) & (1 << 20) == 0) _ = sendKey(s, nid, event, "keyup");
            if (surfaces.get(token) == null) return null;
            return if (page == null and activationKey(s, nid, ev)) null else event;
        },
        else => {},
    }
    // A key down. Tab (and Shift+Tab): AppKit's key-view loop takes it
    // before any keyDown:, from the page and from its fields. The page
    // hears it first (its focus navigation); the loop only gets what it
    // doesn't handle. The page's other keys come to its keyDown:.
    const tab = ev.msgSend(c_ushort, "keyCode", .{}) == tab_key_code;
    holdEvent(&field_key, null);
    if (page != null and !tab) {
        holdEvent(&tab_sent, null);
        return event;
    }
    if (page != null) holdEvent(&tab_sent, event);
    // A field's keys reach the page before the field acts on them, and one
    // it prevents never reaches the field (no character, no caret move, no
    // select-all).
    if (composing) return event;
    if (page == null) holdEvent(&field_key, event);
    const prevented = sendKeyDown(s, nid, event);
    if (surfaces.get(token) == null) return null;
    // A native check: Space and Return are the page's (its activation,
    // main.js keyEvent), never the button's own click.
    if (page == null and activationKey(s, nid, ev)) return null;
    return if (prevented) null else event;
}

/// Space, Return or Enter on a native check or button (kind check or
/// button): the page activates them (main.js), the control doesn't.
fn activationKey(s: *Surface, nid: i64, ev: Object) bool {
    const n = s.engine.tree.get(nid) orelse return false;
    if (n.kind != .check and n.kind != .button) return false;
    const code = ev.msgSend(c_ushort, "keyCode", .{});
    return code == 49 or code == 36 or code == 76;
}

/// Shift, Control, Option or Command (either side) as the page's key down
/// or up.
fn sendModifier(s: *Surface, nid: i64, ev: Object) void {
    const code = ev.msgSend(c_ushort, "keyCode", .{});
    // Down when its own side's (device-dependent) flag is now set: with
    // both Shifts held, letting one go is its key up. An event without the
    // side flags (a synthesized one): the modifier's own flag.
    const name: []const u8, const bit: c_ulong, const sides: c_ulong, const any: c_ulong = switch (code) {
        56 => .{ "Shift", 0x2, 0x6, 1 << 17 },
        60 => .{ "Shift", 0x4, 0x6, 1 << 17 },
        59 => .{ "Control", 0x1, 0x2001, 1 << 18 },
        62 => .{ "Control", 0x2000, 0x2001, 1 << 18 },
        58 => .{ "Alt", 0x20, 0x60, 1 << 19 },
        61 => .{ "Alt", 0x40, 0x60, 1 << 19 },
        55 => .{ "Meta", 0x8, 0x18, 1 << 20 },
        54 => .{ "Meta", 0x10, 0x18, 1 << 20 },
        else => return,
    };
    const flags = ev.msgSend(c_ulong, "modifierFlags", .{});
    const down = if (flags & sides != 0) flags & bit != 0 else flags & any != 0;
    var buf: [48]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "[\"{s}\",{d},false]", .{ name, modFlags(flags) }) catch return;
    _ = s.engine.event(nid, if (down) "key" else "keyup", json);
}

/// The key down a field's keys last sent the page (commandKey doesn't
/// send it again).
var field_key: id = null;

/// A key's "key" (down) or "keyup" for the page, on node `nid` (0: the
/// focused element): true when the page prevented its default.
fn sendKey(s: *Surface, nid: i64, event: id, kind: []const u8) bool {
    const ev: Object = .{ .value = event };
    const name = keyName(ev) orelse return false;
    const gpa = s.gpa; // not read from the surface after the event (see sendValue)
    const k = std.json.Stringify.valueAlloc(gpa, name, .{}) catch return false;
    defer gpa.free(k);
    var buf: [64]u8 = undefined;
    const repeat = apple.isTrue(ev.msgSend(BOOL, "isARepeat", .{}));
    const json = std.fmt.bufPrint(&buf, "[{s},{d},{}]", .{ k, modFlags(ev.msgSend(c_ulong, "modifierFlags", .{})), repeat }) catch return false;
    return s.engine.event(nid, kind, json);
}

test {
    _ = log;
}

// ---------------------------------------------------------------------------
// Drag and drop (docs/design/drag-and-drop-design.md, sections 1 and 5): drops
// into the page. The page answers each enter and update with an effect
// mask (Engine.dragEvent), which AppKit gets as one NSDragOperation. A
// drop's data is on the pasteboard already: performDragOperation opens
// the files (while the drag's sandbox extension holds) into the engine's
// table (drop.zig), sends "drop", and returns the page's own answer.

/// At most this many items in a drop, and this long a string (larger
/// ones are left out and logged).
const drag_max_items = 4096;
const drag_max_string = 16 * 1024 * 1024;

const pb_file_url = "public.file-url"; // NSPasteboardTypeFileURL
const pb_string = "public.utf8-plain-text"; // NSPasteboardTypeString
const pb_url = "public.url"; // NSPasteboardTypeURL
const pb_html = "public.html"; // NSPasteboardTypeHTML

fn registerDragTypes(view: Object) void {
    var types: [4]apple.id = undefined;
    var n: usize = 0;
    inline for (.{ pb_file_url, pb_string, pb_url, pb_html }) |t| {
        const str = apple.nsString(t) orelse unreachable; // ASCII
        types[n] = str.value;
        n += 1;
    }
    defer for (types[0..n]) |t| (Object{ .value = t }).release();
    const array = apple.class("NSArray").msgSend(Object, "arrayWithObjects:count:", .{ @as([*]const apple.id, &types), @as(c_ulong, n) });
    view.msgSend(void, "registerForDraggedTypes:", .{array});
}

const DragKinds = drop_mod.DragKinds;

fn dragKindsOf(pb: Object) DragKinds {
    return .{
        .files = fileURLs(pb).msgSend(c_ulong, "count", .{}) > 0,
        .plain = hasType(pb, pb_string),
        .uri_list = hasType(pb, pb_url),
        .html = hasType(pb, pb_html),
    };
}

fn hasType(pb: Object, comptime t: []const u8) bool {
    const str = apple.nsString(t) orelse unreachable; // ASCII
    defer str.release();
    const array = apple.class("NSArray").msgSend(Object, "arrayWithObject:", .{str});
    return pb.msgSend(Object, "availableTypeFromArray:", .{array}).value != null;
}

/// The pasteboard's file URLs (an autoreleased NSArray, maybe empty).
fn fileURLs(pb: Object) Object {
    const classes_ = apple.class("NSArray").msgSend(Object, "arrayWithObject:", .{apple.class("NSURL")});
    const key_ = apple.nsString("NSPasteboardURLReadingFileURLsOnlyKey") orelse unreachable; // ASCII
    defer key_.release();
    const yes_ = apple.class("NSNumber").msgSend(Object, "numberWithBool:", .{apple.boolean(true)});
    const options = apple.class("NSDictionary").msgSend(Object, "dictionaryWithObject:forKey:", .{ yes_, key_ });
    const urls = pb.msgSend(Object, "readObjectsForClasses:options:", .{ classes_, options });
    if (urls.value == null) return apple.class("NSArray").msgSend(Object, "array", .{});
    return urls;
}

/// NSDragOperation's bits as the page's: Copy 1 → copy 1, Link 2 → link 4,
/// Generic 4 and Move 16 → move 2.
fn opsToMask(ops: c_ulong) u8 {
    var m: u8 = 0;
    if (ops & 1 != 0) m |= 1;
    if (ops & 2 != 0) m |= 4;
    if (ops & (4 | 16) != 0) m |= 2;
    return m;
}

/// The page's action as one of the source's operations (move: Move if
/// it offers that, else Generic, as a Command-drag narrows to).
fn maskToOp(action: u8, ops: c_ulong) c_ulong {
    return switch (action) {
        1 => 1,
        2 => if (ops & 16 != 0) 16 else 4,
        4 => 2,
        else => 0,
    };
}

/// The OS's preferred operation: the one allowed (the source narrows its
/// mask with the modifiers: Option copy, Command move, both link), else
/// copy, move, link in that order.
fn suggestedAction(allowed: u8) u8 {
    return firstAction(allowed);
}

fn firstAction(mask: u8) u8 {
    inline for (.{ 1, 2, 4 }) |a| if (mask & a != 0) return a;
    return 0;
}

/// The page's effect mask as the one action AppKit is told: the suggested
/// one if the page allows it, else its first (0: no drop here).
fn pickAction(mask: u8, allowed: u8, suggested: u8) u8 {
    const m = mask & allowed;
    if (m & suggested != 0) return suggested;
    return firstAction(m);
}

fn dragPoint(self: id, info: Object) [2]f32 {
    const p = info.msgSend(NSPoint, "draggingLocation", .{});
    const q = (Object{ .value = self }).msgSend(NSPoint, "convertPoint:fromView:", .{ p, apple.nil });
    return .{ @floatCast(q.x), @floatCast(q.y) };
}

fn dragMods() u32 {
    return modFlags(apple.class("NSEvent").msgSend(c_ulong, "modifierFlags", .{}));
}

fn draggingEntered(self: id, _: SEL, info_id: id) callconv(.c) c_ulong {
    const s = by_view.get(key(self)) orelse return 0;
    const info: Object = .{ .value = info_id };
    s.drag_session +%= 1;
    s.drag_inside = true;
    s.drag_kinds = dragKindsOf(info.msgSend(Object, "draggingPasteboard", .{}));
    return dragOver(s, self, info, true);
}

fn draggingUpdated(self: id, _: SEL, info_id: id) callconv(.c) c_ulong {
    const s = by_view.get(key(self)) orelse return 0;
    const info: Object = .{ .value = info_id };
    if (!s.drag_inside) return draggingEntered(self, undefined, info_id);
    return dragOver(s, self, info, false);
}

/// "enter" or "over" on the node under the pointer: the page's answer as
/// AppKit's operation (none when it doesn't take the drag there).
fn dragOver(s: *Surface, self: id, info: Object, enter: bool) c_ulong {
    const token = s.token;
    const p = dragPoint(self, info);
    const ops = info.msgSend(c_ulong, "draggingSourceOperationMask", .{});
    const allowed = opsToMask(ops);
    const suggested = suggestedAction(allowed);
    const mods = dragMods();
    const nid: i64 = if (s.engine.tree.hit(p[0], p[1])) |n| n.id else 0;
    const gpa = s.gpa; // not read from the surface after the event (it may close)
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(gpa);
    json.print(gpa, "[\"{s}\",{d:.2},{d:.2},{d},{d},{d},{d}", .{ if (enter) "enter" else "over", p[0], p[1], allowed, suggested, mods, s.drag_session }) catch return 0;
    if (enter) {
        json.append(gpa, ',') catch return 0;
        s.drag_kinds.writeItems(gpa, &json) catch return 0;
    }
    json.append(gpa, ']') catch return 0;
    const mask = s.engine.dragEvent(nid, json.items);
    if (surfaces.get(token) == null) return 0; // the page closed its window
    s.drag_op = maskToOp(pickAction(mask, allowed, suggested), ops);
    return s.drag_op;
}

fn draggingExited(self: id, _: SEL, _: id) callconv(.c) void {
    const s = by_view.get(key(self)) orelse return;
    if (!s.drag_inside) return;
    s.drag_inside = false;
    s.drag_op = 0;
    sendDragLeave(s, s.drag_session);
}

fn sendDragLeave(s: *Surface, session: u32) void {
    drop_mod.sendDragLeave(s.engine, session);
}

fn prepareForDragOperation(self: id, _: SEL, _: id) callconv(.c) apple.c.BOOL {
    const s = by_view.get(key(self)) orelse return apple.boolean(false);
    return apple.boolean(s.drag_inside and s.drag_op != 0);
}

/// The drop: its items read now (AppKit's are synchronous), "drop" on the
/// node under it, and the page's own answer is AppKit's.
fn performDragOperation(self: id, _: SEL, info_id: id) callconv(.c) apple.c.BOOL {
    const s = by_view.get(key(self)) orelse return apple.boolean(false);
    if (!s.drag_inside) return apple.boolean(false);
    s.drag_inside = false;
    const op = s.drag_op;
    s.drag_op = 0;
    const session = s.drag_session;
    if (op == 0) {
        sendDragLeave(s, session);
        return apple.boolean(false);
    }
    const pool = apple.objc.AutoreleasePool.init();
    defer pool.deinit();
    const info: Object = .{ .value = info_id };
    const token = s.token;
    const p = dragPoint(self, info);
    const allowed = opsToMask(info.msgSend(c_ulong, "draggingSourceOperationMask", .{}));
    const gpa = s.gpa; // not read from the surface after the event (it may close)
    var items: DropItems = .{ .gpa = gpa };
    defer items.deinit();
    const pb = info.msgSend(Object, "draggingPasteboard", .{});
    if (s.drag_kinds.files) dropFiles(s, pb, &items) else dropStrings(s.drag_kinds, pb, &items);
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(gpa);
    json.print(gpa, "[\"drop\",{d:.2},{d:.2},{d},{d},{d},{d},[{s}]]", .{ p[0], p[1], allowed, suggestedAction(allowed), dragMods(), session, items.json.items }) catch {
        items.releaseAll(s);
        sendDragLeave(s, session);
        return apple.boolean(false);
    };
    const nid: i64 = if (s.engine.tree.hit(p[0], p[1])) |n| n.id else 0;
    const mask = s.engine.dragEvent(nid, json.items);
    if (surfaces.get(token) == null) return apple.boolean(false);
    return apple.boolean(mask & allowed != 0);
}

/// A drop's items' JSON (comma-separated) and the handles in it.
const DropItems = struct {
    gpa: std.mem.Allocator,
    json: std.ArrayList(u8) = .empty,
    count: usize = 0,
    handles: std.ArrayList(u32) = .empty,

    fn deinit(d: *DropItems) void {
        d.json.deinit(d.gpa);
        d.handles.deinit(d.gpa);
    }

    /// Room for one more item (a comma before it).
    fn start(d: *DropItems) !bool {
        if (d.count >= drag_max_items) {
            if (d.count == drag_max_items) log.warn("native ui: a drop of more than {d} items: the rest left out", .{drag_max_items});
            d.count = drag_max_items + 1;
            return false;
        }
        if (d.count > 0) try d.json.append(d.gpa, ',');
        d.count += 1;
        return true;
    }

    /// The JSON couldn't be sent: its files are let go.
    fn releaseAll(d: *DropItems, s: *Surface) void {
        for (d.handles.items) |h| s.engine.drops.release(h);
    }
};

/// Each file URL (a folder's too) opened into the engine's table:
/// ["file", mime, name, size, lastModifiedMs, handle] and, for a folder, a
/// trailing 1 (drop.zig `writeFileItem`). Only the name reaches the page,
/// never the path.
fn dropFiles(s: *Surface, pb: Object, items: *DropItems) void {
    const urls = fileURLs(pb);
    const n = urls.msgSend(c_ulong, "count", .{});
    var i: c_ulong = 0;
    while (i < n and items.count <= drag_max_items) : (i += 1) {
        const url = urls.msgSend(Object, "objectAtIndex:", .{i});
        const path_c = url.msgSend(?[*:0]const u8, "fileSystemRepresentation", .{}) orelse continue;
        const path = std.mem.span(path_c);
        const handle = (s.engine.drops.addDroppedPath(path) catch |err| {
            log.warn("native ui: a dropped file: {s}", .{@errorName(err)});
            continue;
        }) orelse continue; // neither a file nor a folder (a FIFO, a device)
        const info = s.engine.drops.info(handle).?;
        // The name as Finder shows it (composed, as WebKit's File.name), not
        // the file system's decomposed bytes.
        const last = url.msgSend(Object, "lastPathComponent", .{});
        const name = (if (last.value != null) apple.utf8(last) else null) orelse std.fs.path.basename(path);
        const added = fileItem(items, name, info, handle) catch false;
        if (added) items.handles.append(items.gpa, handle) catch {} else s.engine.drops.release(handle);
    }
}

fn fileItem(items: *DropItems, name: []const u8, info: engine_mod.drop.Entry, handle: u32) !bool {
    if (!try items.start()) return false;
    try drop_mod.writeFileItem(items.gpa, &items.json, if (info.dir) "" else mimeOf(name), name, info, handle);
    return true;
}

/// A file's MIME type from its extension, as WebKit gives File.type
/// (UTType's preferred one; "" when unknown).
fn mimeOf(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    if (dot == 0 or dot + 1 == name.len) return "";
    // (UniformTypeIdentifiers: loaded with AppKit, but not to be counted on.)
    const ut = apple.objc.getClass("UTType") orelse return "";
    const ext = apple.nsString(name[dot + 1 ..]) orelse return "";
    defer ext.release();
    const t = ut.msgSend(Object, "typeWithFilenameExtension:", .{ext});
    if (t.value == null) return "";
    const mime = t.msgSend(Object, "preferredMIMEType", .{});
    if (mime.value == null) return "";
    return apple.utf8(mime) orelse "";
}

/// The drag's strings: ["string", type, value] each.
fn dropStrings(kinds: DragKinds, pb: Object, items: *DropItems) void {
    const types = [_][]const u8{ pb_string, pb_url, pb_html };
    for (kinds.strings(), types) |mime, t| if (mime) |m| {
        const str = apple.nsString(t) orelse continue;
        defer str.release();
        const value = pb.msgSend(Object, "stringForType:", .{str});
        if (value.value == null) continue;
        const text = apple.utf8(value) orelse continue;
        if (text.len > drag_max_string) {
            log.warn("native ui: a dropped {s} over {d} MiB left out", .{ m, drag_max_string >> 20 });
            continue;
        }
        stringItem(items, m, text) catch {};
    };
}

fn stringItem(items: *DropItems, mime: []const u8, text: []const u8) !void {
    if (!try items.start()) return;
    try items.json.appendSlice(items.gpa, "[\"string\",");
    try appendJsonString(items.gpa, &items.json, mime);
    try items.json.append(items.gpa, ',');
    try appendJsonString(items.gpa, &items.json, text);
    try items.json.append(items.gpa, ']');
}

/// `s` as a JSON string (NSString's UTF-8 is valid).
fn appendJsonString(gpa: std.mem.Allocator, out: *std.ArrayList(u8), str: []const u8) !void {
    const quoted = try std.json.Stringify.valueAlloc(gpa, str, .{});
    defer gpa.free(quoted);
    try out.appendSlice(gpa, quoted);
}

// ---------------------------------------------------------------------------
// Accessibility (docs/design/native-controls-a11y-design.md 2.1, AppKit): the page
// view's children are the page's elements in reading order, one flat list
// (node order): an element per node with an accessibility entry (Tree.ax,
// the "a" op), static text per text node with the links in it (their
// runs' k), and the native fields and checks as themselves. The first
// query turns the page's tree on (Engine.setA11y: the whole tree comes
// inside that call). Elements hold only (surface token, id) and read the
// tree on every query: one whose node is gone reads as empty.

extern fn NSAccessibilityPostNotification(element: apple.id, notification: apple.id) void;
extern fn NSAccessibilityUnignoredDescendant(element: apple.id) apple.id;
var ns_layout_changed: apple.id = null;

var ax_class: ?apple.objc.Class = null;
const AxRef = struct { token: u64, id: i64, text: bool };
var ax_refs: std.AutoHashMapUnmanaged(usize, AxRef) = .empty;

fn no(_: id, _: SEL) callconv(.c) BOOL {
    return apple.boolean(false);
}

fn axChanged(ctx: *anyopaque, _: i64) void {
    const s = surfaceOf(ctx);
    s.ax_dirty = true;
}

/// The page's accessibility tree is on (the first query asks for it).
fn axOn(s: *Surface) void {
    if (s.a11y) return;
    s.a11y = true;
    if (ns_layout_changed == null) ns_layout_changed = (apple.nsString("AXLayoutChanged") orelse return).value;
    s.engine.setA11y(true);
}

/// The element for `id` (made once, kept while the surface lives).
fn axElement(s: *Surface, nid: i64, text: bool) ?Object {
    if (s.ax_elements.get(nid)) |e| return e;
    const e = ax_class.?.msgSend(Object, "alloc", .{}).msgSend(Object, "init", .{});
    if (e.value == null) return null;
    s.ax_elements.put(s.gpa, nid, e) catch {
        e.release();
        return null;
    };
    ax_refs.put(std.heap.smp_allocator, key(e.value), .{ .token = s.token, .id = nid, .text = text }) catch {};
    return e;
}

fn axChildren(self: id, _: SEL) callconv(.c) id {
    const s = by_view.get(key(self)) orelse return null;
    axOn(s);
    const arr = apple.class("NSMutableArray").msgSend(Object, "array", .{});
    if (s.engine.tree.root) |root| axCollect(s, root, arr, false);
    axSystemChildren(self, arr);
    return arr.value;
}

/// What AppKit shows over the page, after the page's elements: a popover
/// (oriel.share.send's NSSharingServicePicker) or a sheet lives in a
/// child window of the view's, which VoiceOver finds through the view
/// that showed it (as WKWebView's lists it); the page's own list would
/// leave it out.
fn axSystemChildren(self: id, arr: Object) void {
    const win = (Object{ .value = self }).msgSend(Object, "window", .{});
    if (win.value == null) return;
    const kids = win.msgSend(Object, "childWindows", .{});
    if (kids.value == null) return;
    const n = kids.msgSend(c_ulong, "count", .{});
    for (0..n) |i| {
        const w = kids.msgSend(Object, "objectAtIndex:", .{@as(c_ulong, i)});
        if (!apple.isTrue(w.msgSend(BOOL, "isVisible", .{}))) continue;
        const role = apple.utf8(w.msgSend(Object, "accessibilityRole", .{})) orelse continue;
        if (std.mem.eql(u8, role, "AXPopover") or std.mem.eql(u8, role, "AXSheet")) arr.msgSend(void, "addObject:", .{w});
    }
}

/// `n` and what's under it, in node order, into `arr`. `named`: inside an
/// element named by its content (a button, a link, a heading, a list
/// item): its text is that name, so no text of its own (nor a list's
/// markers), while what's interactive in it still is.
fn axCollect(s: *Surface, n: *Node, arr: Object, named: bool) void {
    if (n.props.vis == false) return;
    const t = &s.engine.tree;
    var inner = named;
    // A native control: its accessibility element (its role, value and
    // actions are its own; its name is the page's, Props.al).
    if (s.fields.get(n.id)) |f| {
        const el = NSAccessibilityUnignoredDescendant(f.outer.value);
        if (el != null) arr.msgSend(void, "addObject:", .{el});
        return;
    }
    if (t.ax.get(n.id)) |entry| {
        if (entry.h) return; // aria-hidden
        if (n.frame.w > 0 and n.frame.h > 0) if (axElement(s, n.id, false)) |e| arr.msgSend(void, "addObject:", .{e});
        if (entry.n != null) switch (entry.r) {
            .button, .link, .heading, .checkbox, .radio, .@"switch", .option, .tab, .menuitem, .treeitem, .listitem, .cell, .tooltip => inner = true,
            else => {},
        };
    } else if (n.kind == .text and !named) if (n.props.runs) |runs| {
        if (n.frame.w > 0 and n.frame.h > 0) if (axElement(s, n.id, true)) |e| arr.msgSend(void, "addObject:", .{e});
        // The links in it: theirs after it.
        var last: ?u32 = null;
        for (runs) |r| if (r.k) |k| if (k != last) {
            last = k;
            if (t.ax.get(k)) |le| if (!le.h) if (axElement(s, k, false)) |e| arr.msgSend(void, "addObject:", .{e});
        };
    };
    for (n.kids.items) |k| axCollect(s, k, arr, inner);
}

fn axHitTest(self: id, _: SEL, screen_point: NSPoint) callconv(.c) id {
    const s = by_view.get(key(self)) orelse return self;
    axOn(s);
    const view: Object = .{ .value = self };
    const window = view.msgSend(Object, "window", .{});
    if (window.value == null) return self;
    const in_window = window.msgSend(NSRect, "convertRectFromScreen:", .{NSRect{ .origin = screen_point, .size = .{ .width = 0, .height = 0 } }}).origin;
    const p = view.msgSend(NSPoint, "convertPoint:fromView:", .{ in_window, apple.nil });
    var n: ?*Node = s.engine.tree.hit(@floatCast(p.x), @floatCast(p.y));
    while (n) |x| : (n = x.parent) {
        if (s.fields.get(x.id)) |f| return f.outer.msgSend(Object, "accessibilityHitTest:", .{screen_point}).value;
        if (x.kind == .text) {
            if (draw.linkAt("NSFont", x, @floatCast(p.x), @floatCast(p.y))) |k| if (s.engine.tree.ax.get(k) != null) if (axElement(s, k, false)) |e| return e.value;
            if (axElement(s, x.id, true)) |e| return e.value;
        }
        if (s.engine.tree.ax.get(x.id)) |entry| if (!entry.h) if (axElement(s, x.id, false)) |e| return e.value;
    }
    return self;
}

const AxAt = struct { s: *Surface, ref: AxRef, entry: ?*tree_mod.Ax, node: ?*Node };
fn axAt(self: id) ?AxAt {
    const ref = ax_refs.get(key(self)) orelse return null;
    const s = surfaces.get(ref.token) orelse return null;
    return .{ .s = s, .ref = ref, .entry = s.engine.tree.ax.get(ref.id), .node = s.engine.tree.get(ref.id) };
}

fn nsAuto(text: []const u8) id {
    const str = apple.nsString(text) orelse return null;
    return str.msgSend(Object, "autorelease", .{}).value;
}

fn axRole(self: id, _: SEL) callconv(.c) id {
    const a = axAt(self) orelse return nsAuto("AXUnknown");
    if (a.ref.text) return nsAuto("AXStaticText");
    const e = a.entry orelse return nsAuto("AXGroup");
    return nsAuto(switch (e.r) {
        .button => "AXButton",
        .link => "AXLink",
        .checkbox, .@"switch" => "AXCheckBox",
        .radio => "AXRadioButton",
        .textbox, .searchbox => "AXTextField",
        .combobox => "AXPopUpButton",
        .listbox, .list, .tablist, .menu, .menubar, .tree => "AXList",
        .option, .tab, .menuitem, .treeitem, .listitem => "AXGroup",
        .slider => "AXSlider",
        .progressbar => "AXProgressIndicator",
        .heading => "AXHeading",
        .img => "AXImage",
        .separator => "AXSplitter",
        .table => "AXTable",
        .row => "AXRow",
        .cell, .columnheader => "AXCell",
        .text => "AXStaticText",
        else => "AXGroup",
    });
}

fn axSubrole(self: id, _: SEL) callconv(.c) id {
    const a = axAt(self) orelse return null;
    const e = a.entry orelse return null;
    return switch (e.r) {
        .@"switch" => nsAuto("AXSwitch"),
        .searchbox => nsAuto("AXSearchField"),
        .navigation => nsAuto("AXLandmarkNavigation"),
        .main => nsAuto("AXLandmarkMain"),
        .banner => nsAuto("AXLandmarkBanner"),
        .contentinfo => nsAuto("AXLandmarkContentInfo"),
        .region => nsAuto("AXLandmarkRegion"),
        .form => nsAuto("AXLandmarkForm"),
        .dialog => nsAuto("AXApplicationDialog"),
        .alertdialog => nsAuto("AXApplicationAlertDialog"),
        .alert => nsAuto("AXApplicationAlert"),
        .status => nsAuto("AXApplicationStatus"),
        .tab => nsAuto("AXTabButton"),
        else => null,
    };
}

/// A text node's text (its runs').
fn nodeText(n: *const Node, buf: *std.ArrayListUnmanaged(u8)) void {
    const runs = n.props.runs orelse return;
    for (runs) |r| buf.appendSlice(std.heap.smp_allocator, r.t) catch return;
}

fn axLabel(self: id, _: SEL) callconv(.c) id {
    const a = axAt(self) orelse return null;
    if (a.ref.text) return null;
    const e = a.entry orelse return null;
    return if (e.n) |t| nsAuto(t) else null;
}

fn axHelp(self: id, _: SEL) callconv(.c) id {
    const a = axAt(self) orelse return null;
    const e = a.entry orelse return null;
    return if (e.d) |t| nsAuto(t) else null;
}

fn axValue(self: id, _: SEL) callconv(.c) id {
    const a = axAt(self) orelse return null;
    if (a.ref.text) {
        const n = a.node orelse return null;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(std.heap.smp_allocator);
        nodeText(n, &buf);
        return nsAuto(buf.items);
    }
    const e = a.entry orelse return null;
    const num = apple.class("NSNumber");
    switch (e.r) {
        .checkbox, .radio, .@"switch" => return num.msgSend(Object, "numberWithInt:", .{@as(c_int, if (e.s & tree_mod.Ax.mixed != 0) 2 else if (e.s & tree_mod.Ax.checked != 0) 1 else 0)}).value,
        .heading => return num.msgSend(Object, "numberWithInt:", .{@as(c_int, e.l)}).value,
        .slider, .progressbar => if (e.rv) |rv| return num.msgSend(Object, "numberWithDouble:", .{rv[2]}).value,
        else => {},
    }
    return if (e.v) |t| nsAuto(t) else null;
}

fn axFrame(self: id, _: SEL) callconv(.c) NSRect {
    const zero: NSRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 0, .height = 0 } };
    const a = axAt(self) orelse return zero;
    // Its box: the node's frame, or (a link amid text) its runs' fragments.
    var r: [4]f32 = undefined;
    if (a.node) |n| {
        r = .{ n.frame.x, n.frame.y, n.frame.w, n.frame.h };
    } else blk: {
        // The text node whose runs carry this link: its line fragments' union.
        var it = a.s.engine.tree.nodes.valueIterator();
        while (it.next()) |np| {
            const n = np.*;
            if (n.kind != .text) continue;
            const runs = n.props.runs orelse continue;
            var first: ?usize = null;
            var last: usize = 0;
            for (runs, 0..) |run, i| if (run.k == @as(?u32, @intCast(@max(0, a.ref.id)))) {
                if (first == null) first = i;
                last = i;
            };
            const f0 = first orelse continue;
            var rects: [64][4]f32 = undefined;
            const k = draw.runRects("NSFont", n, f0, last, &rects);
            if (k == 0) continue;
            var x0 = rects[0][0];
            var y0 = rects[0][1];
            var x1 = rects[0][0] + rects[0][2];
            var y1 = rects[0][1] + rects[0][3];
            for (rects[1..k]) |q| {
                x0 = @min(x0, q[0]);
                y0 = @min(y0, q[1]);
                x1 = @max(x1, q[0] + q[2]);
                y1 = @max(y1, q[1] + q[3]);
            }
            r = .{ x0, y0, x1 - x0, y1 - y0 };
            break :blk;
        }
        return zero;
    }
    const view = a.s.view;
    const window = view.msgSend(Object, "window", .{});
    if (window.value == null) return zero;
    const in_view: NSRect = .{ .origin = .{ .x = r[0], .y = r[1] }, .size = .{ .width = r[2], .height = r[3] } };
    const in_window = view.msgSend(NSRect, "convertRect:toView:", .{ in_view, apple.nil });
    return window.msgSend(NSRect, "convertRectToScreen:", .{in_window});
}

fn axParent(self: id, _: SEL) callconv(.c) id {
    const a = axAt(self) orelse return null;
    return a.s.view.value;
}

fn axEnabled(self: id, _: SEL) callconv(.c) BOOL {
    const a = axAt(self) orelse return apple.boolean(false);
    const e = a.entry orelse return apple.boolean(true);
    return apple.boolean(e.s & tree_mod.Ax.disabled == 0);
}

/// VoiceOver's press (VO-Space): the element's click, as the mouse's.
fn axPress(self: id, _: SEL) callconv(.c) BOOL {
    const a = axAt(self) orelse return apple.boolean(false);
    if (a.ref.text) return apple.boolean(false);
    _ = a.s.engine.event(a.ref.id, "click", "0");
    return apple.boolean(true);
}

fn axFocused(self: id, _: SEL) callconv(.c) BOOL {
    const a = axAt(self) orelse return apple.boolean(false);
    return apple.boolean(a.s.focused != 0 and a.s.focused == a.ref.id);
}

fn axSetFocused(self: id, _: SEL, on: BOOL) callconv(.c) void {
    if (!apple.isTrue(on)) return;
    const a = axAt(self) orelse return;
    if (a.entry) |e| if (e.s & tree_mod.Ax.focusable != 0) {
        _ = a.s.engine.event(a.ref.id, "focus", "null");
    };
}
