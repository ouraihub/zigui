//! A frameless window's own title bar: a caption region the window drags by, the title, and
//! minimize, maximize and close buttons that request window actions. Drawn with canvas
//! strokes, no icon font. Put it first in the view of a window opened with `.frameless`.
const std = @import("std");
const types = @import("../core/types.zig");
const context = @import("../frame/context.zig");
const widgets = @import("primitives.zig");
const canvas_mod = @import("../frame/canvas.zig");
const intent = @import("../core/intent.zig");
const Context = context.Context;
const Color = types.Color;

pub const height: f32 = 32;
const button_w: f32 = 46;

const Glyph = enum { minimize, maximize, close };

pub const ButtonLayout = struct {
    // Each unique button appears at most once across the two sides.
    buttons: [3]Glyph = .{ .minimize, .maximize, .close },
    len: usize = 3,
    left_len: usize = 0,

    /// Parses GNOME-style `left:right` lists. Without a colon, buttons go on
    /// the right. An empty or unrecognized layout falls back to standard.
    pub fn parse(text: []const u8) ButtonLayout {
        var result: ButtonLayout = .{ .len = 0 };
        var seen: std.EnumSet(Glyph) = .empty;
        const colon = std.mem.indexOfScalar(u8, text, ':');
        const left = if (colon) |i| text[0..i] else "";
        const right = if (colon) |i| text[i + 1 ..] else text;
        for ([_][]const u8{ left, right }, 0..) |side, i| {
            var names = std.mem.splitScalar(u8, side, ',');
            while (names.next()) |name| {
                const glyph = std.meta.stringToEnum(Glyph, std.mem.trim(u8, name, " \t\r\n")) orelse continue;
                if (seen.contains(glyph)) continue;
                seen.insert(glyph);
                result.buttons[result.len] = glyph;
                result.len += 1;
            }
            if (i == 0) result.left_len = result.len;
        }
        return if (result.len == 0) .{} else result;
    }
};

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
    layout: ButtonLayout = .{},
    native: bool = false,

    pub fn contentStart(self: TitleBar) f32 {
        return if (self.native) 0 else @as(f32, @floatFromInt(self.layout.left_len)) * button_w;
    }

    /// Logical width available to the leading content, excluding the system controls.
    pub fn contentWidth(self: TitleBar) f32 {
        const controls = if (self.native) 0 else @as(f32, @floatFromInt(self.layout.len)) * button_w;
        return @max(0, self.row.c.size.w - controls);
    }

    /// Appends the trailing system controls and closes the caption row.
    pub fn end(self: TitleBar) void {
        const c = self.row.c;
        defer self.row.end();
        if (self.native) return;
        drawButtons(c, self.layout.buttons[self.layout.left_len..self.layout.len]);
    }
};

/// Opens a native caption with caller-drawn leading content. Interactive children
/// receive client input; uncovered space remains a window drag region.
pub fn beginTitleBar(c: *Context, bar_height: f32) TitleBar {
    return beginTitleBarWithLayout(c, bar_height, .{});
}

pub fn beginTitleBarWithLayout(c: *Context, bar_height: f32, layout: ButtonLayout) TitleBar {
    const bar = beginMenuBar(c, bar_height);
    c.titleRegion(bar.row.index, .caption);
    drawButtons(c, layout.buttons[0..layout.left_len]);
    return .{ .row = bar.row, .layout = layout };
}

/// An application menu row beneath a system-drawn caption.
pub fn beginMenuBar(c: *Context, bar_height: f32) TitleBar {
    return .{ .row = widgets.div(c).row().wFull().h(bar_height).shrink(0).itemsCenter()
        .bg(c.theme.title_background orelse c.theme.surface).clip(), .native = true };
}

fn drawButtons(c: *Context, glyphs: []const Glyph) void {
    for (glyphs) |glyph| switch (glyph) {
        .minimize => if (chromeButton(c, "Minimize", glyph)) c.request(.minimize),
        .maximize => if (chromeButton(c, "Maximize", glyph)) c.request(.toggle_maximize),
        .close => if (chromeButton(c, "Close", glyph)) c.request(.close),
    };
}

fn chromeButton(c: *Context, name: []const u8, glyph: Glyph) bool {
    c.key(name);
    const b = widgets.div(c).w(button_w).hFull().shrink(0).center();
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

test "custom caption buttons keep order and ignore duplicates across sides" {
    const layout = ButtonLayout.parse(" close, extra : minimize, close, maximize ");
    try std.testing.expectEqual(@as(usize, 1), layout.left_len);
    try std.testing.expectEqualSlices(Glyph, &.{ .close, .minimize, .maximize }, layout.buttons[0..layout.len]);
    try std.testing.expectEqual(ButtonLayout{}, ButtonLayout.parse("unknown"));
}
