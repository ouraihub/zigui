//! A frameless window's own title bar: a caption region the window drags by, the title, and
//! minimize, maximize and close buttons that request window actions. Drawn with canvas
//! strokes, no icon font. Put it first in the view of a window opened with `.frameless`.
const types = @import("types.zig");
const context = @import("context.zig");
const widgets = @import("widgets.zig");
const canvas_mod = @import("canvas.zig");
const intent = @import("intent.zig");
const Context = context.Context;
const Color = types.Color;

pub const height: f32 = 32;
const button_w: f32 = 46;

pub fn titleBar(c: *Context, title: []const u8) void {
    titleBarSized(c, title, height);
}

/// Draws the native draggable caption at a host-selected logical height.
pub fn titleBarSized(c: *Context, title: []const u8, bar_height: f32) void {
    const bar = beginTitleBar(c, bar_height);
    defer bar.end();
    const label = widgets.div(c).row().wFull().px(12).itemsCenter().clip();
    widgets.text(c, title, .{ .size = 12, .color = c.theme.text, .truncate = true });
    label.end();
}

/// An open caption row. Emit the leading content before calling `end` once.
pub const TitleBar = struct {
    row: widgets.Div,

    /// Logical width available to the leading content, excluding the system controls.
    pub fn contentWidth(self: TitleBar) f32 {
        return @max(0, self.row.c.size.w - 3 * button_w);
    }

    /// Appends the standard system controls and closes the caption row.
    pub fn end(self: TitleBar) void {
        const c = self.row.c;
        defer self.row.end();
        if (chromeButton(c, "Minimize", .minimize)) c.request(.minimize);
        if (chromeButton(c, "Maximize", .maximize)) c.request(.toggle_maximize);
        if (chromeButton(c, "Close", .close)) c.request(.close);
    }
};

/// Opens a native caption with caller-drawn leading content. Interactive children
/// receive client input; uncovered space remains a window drag region.
pub fn beginTitleBar(c: *Context, bar_height: f32) TitleBar {
    const row = widgets.div(c).row().wFull().h(bar_height).shrink(0).itemsCenter()
        .bg(c.theme.title_background orelse c.theme.surface).clip();
    c.titleRegion(row.index, .caption);
    return .{ .row = row };
}

const Glyph = enum { minimize, maximize, close };

fn chromeButton(c: *Context, name: []const u8, glyph: Glyph) bool {
    c.key(name);
    const b = widgets.div(c).w(button_w).hFull().center();
    defer b.end();
    // Not in the Tab order: the system's own caption buttons are not either.
    const it = b.interact(.{ .name = name, .focusable = false, .cursor = .arrow });
    const close = glyph == .close;
    const red: Color = .hex(0xc42b1c);
    if (it.pressed) {
        _ = b.bg(if (close) red.withAlpha(0.8) else c.theme.surface_pressed);
    } else if (it.hovered) {
        _ = b.bg(if (close) red else c.theme.surface_hover);
    }
    const ink = if (close and (it.hovered or it.pressed)) Color.hex(0xffffff) else c.theme.text;
    const cv = canvas_mod.canvas(c, .{ .width = .{ .px = 10 }, .height = .{ .px = 10 } });
    const s: canvas_mod.Stroke = .{ .width = 1, .color = ink };
    switch (glyph) {
        .minimize => cv.line(.{ .x = 0, .y = 5 }, .{ .x = 10, .y = 5 }, s),
        .maximize => cv.polyline(&.{
            .{ .x = 0.5, .y = 0.5 }, .{ .x = 9.5, .y = 0.5 }, .{ .x = 9.5, .y = 9.5 },
            .{ .x = 0.5, .y = 9.5 }, .{ .x = 0.5, .y = 0.5 },
        }, s),
        .close => {
            cv.line(.{ .x = 0, .y = 0 }, .{ .x = 10, .y = 10 }, s);
            cv.line(.{ .x = 10, .y = 0 }, .{ .x = 0, .y = 10 }, s);
        },
    }
    return it.clicked;
}
