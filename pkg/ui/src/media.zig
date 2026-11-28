//! Small vector icons and caller-owned raster images.
const Context = @import("context.zig").Context;
const types = @import("types.zig");
const drawing = @import("canvas.zig");
const Image = @import("image.zig").Image;

pub const Icon = enum {
    check,
    plus,
    minus,
    folder,
    file,
    chat,
    terminal,
    close,
    chevron_right,
    chevron_down,
    arrow_up,
    menu,
    chevron_left,
    split_pane,
    merge_panes,
    expand_pane,
    shrink_pane,
    gear,
};

/// Draws a vector icon at the theme size. Pass null for a decorative icon.
pub fn icon(c: *Context, kind: Icon, name: ?[]const u8) void {
    iconColor(c, kind, name, c.theme.text);
}

/// Draws an icon with the caller's semantic foreground.
pub fn iconColor(c: *Context, kind: Icon, name: ?[]const u8, ink: types.Color) void {
    const size = c.theme.controls.icon_size;
    const box = c.open(.{ .width = .{ .px = size }, .height = .{ .px = size } });
    defer c.end();
    if (name) |label| {
        c.node(box).name = label;
        c.node(box).semantic = .image;
    }
    const cv = drawing.canvas(c, .{ .width = .{ .px = size }, .height = .{ .px = size } });
    const stroke: drawing.Stroke = .{ .width = c.theme.controls.focus_width, .color = ink };
    switch (kind) {
        .check => cv.polyline(&.{
            .{ .x = size / 4, .y = size / 2 },
            .{ .x = size * 0.42, .y = size * 0.69 },
            .{ .x = size * 0.77, .y = size * 0.31 },
        }, stroke),
        .menu => for ([_]f32{ 0.28, 0.50, 0.72 }) |y| {
            cv.line(.{ .x = size * 0.2, .y = size * y }, .{ .x = size * 0.8, .y = size * y }, stroke);
        },
        .gear => {
            const center: types.Point = .{ .x = size / 2, .y = size / 2 };
            cv.ring(center, size * 0.29, stroke.width, ink);
            cv.ring(center, size * 0.11, stroke.width * 0.75, ink);
            for (0..8) |i| {
                const a = @as(f32, @floatFromInt(i)) * @as(f32, @import("std").math.pi / 4.0);
                const dx = @cos(a) * size;
                const dy = @sin(a) * size;
                cv.line(
                    .{ .x = center.x + dx * 0.29, .y = center.y + dy * 0.29 },
                    .{ .x = center.x + dx * 0.42, .y = center.y + dy * 0.42 },
                    stroke,
                );
            }
        },
        .plus => {
            cv.line(.{ .x = size / 4, .y = size / 2 }, .{ .x = size * 0.75, .y = size / 2 }, stroke);
            const x = size / 2;
            cv.line(.{ .x = x, .y = size / 4 }, .{ .x = x, .y = size * 0.75 }, stroke);
        },
        .minus => cv.line(.{ .x = size / 4, .y = size / 2 }, .{ .x = size * 0.75, .y = size / 2 }, stroke),
        .close => {
            cv.line(.{ .x = size / 4, .y = size / 4 }, .{ .x = size * 0.75, .y = size * 0.75 }, stroke);
            cv.line(.{ .x = size * 0.75, .y = size / 4 }, .{ .x = size / 4, .y = size * 0.75 }, stroke);
        },
        .chevron_right => cv.polyline(&.{
            .{ .x = size * 0.38, .y = size / 4 },
            .{ .x = size * 0.63, .y = size / 2 },
            .{ .x = size * 0.38, .y = size * 0.75 },
        }, stroke),
        .chevron_down => cv.polyline(&.{
            .{ .x = size / 4, .y = size * 0.38 },
            .{ .x = size / 2, .y = size * 0.63 },
            .{ .x = size * 0.75, .y = size * 0.38 },
        }, stroke),
        .folder => {
            const p = [_]types.Point{
                .{ .x = size * 0.16, .y = size * 0.3 },
                .{ .x = size * 0.42, .y = size * 0.3 },
                .{ .x = size * 0.5, .y = size * 0.4 },
                .{ .x = size * 0.84, .y = size * 0.4 },
                .{ .x = size * 0.78, .y = size * 0.77 },
                .{ .x = size * 0.16, .y = size * 0.77 },
            };
            cv.fill(&p, ink);
        },
        .file => {
            const p = [_]types.Point{
                .{ .x = size * 0.25, .y = size * 0.16 },
                .{ .x = size * 0.59, .y = size * 0.16 },
                .{ .x = size * 0.78, .y = size * 0.35 },
                .{ .x = size * 0.78, .y = size * 0.84 },
                .{ .x = size * 0.25, .y = size * 0.84 },
            };
            cv.polyline(&.{ p[0], p[1], p[2], p[3], p[4], p[0] }, stroke);
            cv.polyline(&.{ p[1], .{ .x = p[1].x, .y = p[2].y }, p[2] }, stroke);
        },
        .chat => {
            cv.polyline(&.{
                .{ .x = size * 0.12, .y = size * 0.23 },
                .{ .x = size * 0.88, .y = size * 0.23 },
                .{ .x = size * 0.88, .y = size * 0.69 },
                .{ .x = size * 0.46, .y = size * 0.69 },
                .{ .x = size * 0.25, .y = size * 0.87 },
                .{ .x = size * 0.25, .y = size * 0.69 },
                .{ .x = size * 0.12, .y = size * 0.69 },
                .{ .x = size * 0.12, .y = size * 0.23 },
            }, stroke);
        },
        .terminal => {
            cv.polyline(&.{
                .{ .x = size * 0.12, .y = size * 0.2 },
                .{ .x = size * 0.88, .y = size * 0.2 },
                .{ .x = size * 0.88, .y = size * 0.8 },
                .{ .x = size * 0.12, .y = size * 0.8 },
                .{ .x = size * 0.12, .y = size * 0.2 },
            }, stroke);
            cv.polyline(&.{
                .{ .x = size * 0.27, .y = size * 0.4 },
                .{ .x = size * 0.4, .y = size * 0.5 },
                .{ .x = size * 0.27, .y = size * 0.6 },
            }, stroke);
            cv.line(.{ .x = size * 0.5, .y = size * 0.62 }, .{ .x = size * 0.72, .y = size * 0.62 }, stroke);
        },
        .arrow_up => {
            cv.polyline(&.{
                .{ .x = size * 0.25, .y = size * 0.46 },
                .{ .x = size * 0.5, .y = size * 0.23 },
                .{ .x = size * 0.75, .y = size * 0.46 },
            }, stroke);
            cv.line(.{ .x = size * 0.5, .y = size * 0.25 }, .{ .x = size * 0.5, .y = size * 0.78 }, stroke);
        },
        .chevron_left => cv.polyline(&.{
            .{ .x = size * 0.62, .y = size * 0.25 },
            .{ .x = size * 0.37, .y = size * 0.5 },
            .{ .x = size * 0.62, .y = size * 0.75 },
        }, stroke),
        .split_pane, .merge_panes, .expand_pane, .shrink_pane => {
            const lo = size * 0.18;
            const hi = size * 0.82;
            const mid = size * 0.5;
            const inset = size * 0.39;
            const far = size - inset;
            if (kind == .split_pane or kind == .merge_panes) {
                cv.polyline(&.{
                    .{ .x = lo, .y = lo }, .{ .x = hi, .y = lo }, .{ .x = hi, .y = hi },
                    .{ .x = lo, .y = hi }, .{ .x = lo, .y = lo },
                }, stroke);
                if (kind == .split_pane) {
                    cv.line(.{ .x = mid, .y = lo }, .{ .x = mid, .y = hi }, stroke);
                } else cv.line(.{ .x = inset, .y = mid }, .{ .x = far, .y = mid }, stroke);
            } else {
                const corner = if (kind == .expand_pane) lo else inset;
                const leg = if (kind == .expand_pane) inset else lo;
                cv.polyline(&.{
                    .{ .x = corner, .y = leg }, .{ .x = corner, .y = corner },
                    .{ .x = leg, .y = corner },
                }, stroke);
                cv.polyline(&.{
                    .{ .x = size - corner, .y = size - leg },
                    .{ .x = size - corner, .y = size - corner },
                    .{ .x = size - leg, .y = size - corner },
                }, stroke);
            }
        },
    }
}

/// Draws `src` at its natural size unless `style` overrides it. Nearest-neighbor scaling.
/// Pixels and label must outlive presentation. Invalid images add no node.
pub fn image(
    c: *Context,
    src: Image,
    label: ?[]const u8,
    style: types.Style,
) error{InvalidImage}!void {
    if (!src.valid()) return error.InvalidImage;
    const n = c.node(c.leaf(style, .{ .image = src }));
    n.name = label;
    if (label != null) n.semantic = .image;
}
