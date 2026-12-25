//! Small vector icons and caller-owned raster images.
const Context = @import("../frame/context.zig").Context;
const types = @import("../core/types.zig");
const drawing = @import("../frame/canvas.zig");
const Image = @import("../render/image.zig").Image;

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
    arrow_down,
    menu,
    chevron_left,
    split_pane,
    merge_panes,
    expand_pane,
    shrink_pane,
    gear,
    server,
    search,
    filter,
    ellipsis,
    lock,
    refresh,
    chevrons,
    copy,
    key,
    pencil,
    trash,
    eye,
    eye_off,
    bolt,
    undo,
    ibeam,
    pin,
    git_branch,
    microphone,
    bookmark,
};

/// Draws a vector icon at the theme size. Pass null for a decorative icon.
pub fn icon(c: *Context, kind: Icon, name: ?[]const u8) void {
    iconColor(c, kind, name, c.theme.text);
}

/// Draws an icon with the caller's semantic foreground.
pub fn iconColor(c: *Context, kind: Icon, name: ?[]const u8, ink: types.Color) void {
    iconColorSized(c, kind, name, ink, c.theme.controls.icon_size);
}

pub fn iconColorSized(c: *Context, kind: Icon, name: ?[]const u8, ink: types.Color, size: f32) void {
    const box = c.open(.{ .width = .{ .px = size }, .height = .{ .px = size } });
    defer c.end();
    if (name) |label| {
        c.node(box).name = label;
        c.node(box).semantic = .image;
    }
    const cv = drawing.canvas(c, .{ .width = .{ .px = size }, .height = .{ .px = size } });
    const stroke: drawing.Stroke = .{ .width = c.theme.controls.focus_width, .color = ink };
    switch (kind) {
        .bookmark => cv.polyline(&.{
            .{ .x = size * 0.28, .y = size * 0.14 },
            .{ .x = size * 0.72, .y = size * 0.14 },
            .{ .x = size * 0.72, .y = size * 0.86 },
            .{ .x = size * 0.50, .y = size * 0.66 },
            .{ .x = size * 0.28, .y = size * 0.86 },
            .{ .x = size * 0.28, .y = size * 0.14 },
        }, stroke),
        .microphone => {
            cv.rect(.{ .x = size * 0.35, .y = size * 0.09, .w = size * 0.30, .h = size * 0.52 }, ink, size * 0.15);
            cv.polyline(&.{
                .{ .x = size * 0.23, .y = size * 0.44 },
                .{ .x = size * 0.23, .y = size * 0.59 },
                .{ .x = size * 0.32, .y = size * 0.72 },
                .{ .x = size * 0.43, .y = size * 0.77 },
                .{ .x = size * 0.57, .y = size * 0.77 },
                .{ .x = size * 0.68, .y = size * 0.72 },
                .{ .x = size * 0.77, .y = size * 0.59 },
                .{ .x = size * 0.77, .y = size * 0.44 },
            }, stroke);
            cv.line(.{ .x = size * 0.50, .y = size * 0.77 }, .{ .x = size * 0.50, .y = size * 0.90 }, stroke);
            cv.line(.{ .x = size * 0.34, .y = size * 0.90 }, .{ .x = size * 0.66, .y = size * 0.90 }, stroke);
        },
        .git_branch => {
            const x = 0.31 * size;
            const y1 = 0.22 * size;
            const y2 = 0.78 * size;
            const right = 0.73 * size;
            const middle = 0.41 * size;
            const r = 0.12 * size;
            cv.line(.{ .x = x, .y = y1 + r }, .{ .x = x, .y = y2 - r }, stroke);
            cv.polyline(&.{ .{ .x = x, .y = 0.64 * size }, .{ .x = right, .y = 0.59 * size }, .{ .x = right, .y = middle + r } }, stroke);
            cv.ring(.{ .x = x, .y = y1 }, r, stroke.width, ink);
            cv.ring(.{ .x = x, .y = y2 }, r, stroke.width, ink);
            cv.ring(.{ .x = right, .y = middle }, r, stroke.width, ink);
        },
        .pin => {
            cv.polyline(&.{
                .{ .x = size * 0.30, .y = size * 0.2 },
                .{ .x = size * 0.70, .y = size * 0.2 },
                .{ .x = size * 0.63, .y = size * 0.43 },
                .{ .x = size * 0.75, .y = size * 0.62 },
                .{ .x = size * 0.25, .y = size * 0.62 },
                .{ .x = size * 0.37, .y = size * 0.43 },
                .{ .x = size * 0.30, .y = size * 0.2 },
            }, stroke);
            cv.line(.{ .x = size * 0.5, .y = size * 0.62 }, .{ .x = size * 0.5, .y = size * 0.88 }, stroke);
        },
        .ibeam => {
            cv.line(.{ .x = size * 0.5, .y = size * 0.2 }, .{ .x = size * 0.5, .y = size * 0.8 }, stroke);
            for ([_]f32{ 0.2, 0.8 }) |y|
                cv.line(.{ .x = size * 0.31, .y = size * y }, .{ .x = size * 0.69, .y = size * y }, stroke);
        },
        .bolt => cv.polyline(&.{
            .{ .x = size * 0.57, .y = size * 0.12 },
            .{ .x = size * 0.21, .y = size * 0.56 },
            .{ .x = size * 0.47, .y = size * 0.56 },
            .{ .x = size * 0.41, .y = size * 0.88 },
            .{ .x = size * 0.79, .y = size * 0.43 },
            .{ .x = size * 0.52, .y = size * 0.43 },
            .{ .x = size * 0.57, .y = size * 0.12 },
        }, .{ .width = 1.25, .color = ink }),
        .check => cv.polyline(&.{
            .{ .x = size / 4, .y = size / 2 },
            .{ .x = size * 0.42, .y = size * 0.69 },
            .{ .x = size * 0.77, .y = size * 0.31 },
        }, stroke),
        .menu => for ([_]f32{ 0.28, 0.50, 0.72 }) |y| {
            cv.line(.{ .x = size * 0.2, .y = size * y }, .{ .x = size * 0.8, .y = size * y }, stroke);
        },
        .search => {
            cv.ring(.{ .x = size * 0.42, .y = size * 0.42 }, size * 0.29, 1.3, ink);
            cv.line(.{ .x = size * 0.64, .y = size * 0.64 }, .{ .x = size * 0.9, .y = size * 0.9 }, .{ .width = 1.3, .color = ink });
        },
        .filter => for ([_]f32{ 0.28, 0.72 }, [_]f32{ 0.39, 0.64 }) |y, x| {
            const s: drawing.Stroke = .{ .width = 1.2, .color = ink };
            cv.line(.{ .x = size * 0.08, .y = size * y }, .{ .x = size * (x - 0.12), .y = size * y }, s);
            cv.line(.{ .x = size * (x + 0.12), .y = size * y }, .{ .x = size * 0.92, .y = size * y }, s);
            cv.ring(.{ .x = size * x, .y = size * y }, size * 0.12, 1.2, ink);
        },
        .ellipsis => for ([_]f32{ 0.2, 0.5, 0.8 }) |x| {
            cv.circle(.{ .x = size * x, .y = size * 0.5 }, size * 0.07, ink);
        },
        .copy => {
            const s: drawing.Stroke = .{ .width = 1.25, .color = ink };
            cv.polyline(&.{ .{ .x = size * 0.23, .y = size * 0.70 }, .{ .x = size * 0.13, .y = size * 0.70 }, .{ .x = size * 0.13, .y = size * 0.13 }, .{ .x = size * 0.70, .y = size * 0.13 }, .{ .x = size * 0.70, .y = size * 0.23 } }, s);
            cv.polyline(&.{ .{ .x = size * 0.33, .y = size * 0.33 }, .{ .x = size * 0.87, .y = size * 0.33 }, .{ .x = size * 0.87, .y = size * 0.87 }, .{ .x = size * 0.33, .y = size * 0.87 }, .{ .x = size * 0.33, .y = size * 0.33 } }, s);
        },
        .lock => {
            const s: drawing.Stroke = .{ .width = 1.3, .color = ink };
            cv.polyline(&.{ .{ .x = size * 0.25, .y = size * 0.43 }, .{ .x = size * 0.25, .y = size * 0.87 }, .{ .x = size * 0.75, .y = size * 0.87 }, .{ .x = size * 0.75, .y = size * 0.43 }, .{ .x = size * 0.25, .y = size * 0.43 } }, s);
            cv.polyline(&.{ .{ .x = size * 0.34, .y = size * 0.43 }, .{ .x = size * 0.34, .y = size * 0.22 }, .{ .x = size * 0.5, .y = size * 0.13 }, .{ .x = size * 0.66, .y = size * 0.22 }, .{ .x = size * 0.66, .y = size * 0.43 } }, s);
            cv.circle(.{ .x = size * 0.5, .y = size * 0.64 }, size * 0.055, ink);
        },
        .key => {
            const s: drawing.Stroke = .{ .width = 1.3, .color = ink };
            cv.ring(.{ .x = size * 0.65, .y = size * 0.35 }, size * 0.25, s.width, ink);
            cv.polyline(&.{
                .{ .x = size * 0.48, .y = size * 0.53 },
                .{ .x = size * 0.1, .y = size * 0.9 },
                .{ .x = size * 0.29, .y = size * 0.9 },
                .{ .x = size * 0.29, .y = size * 0.78 },
                .{ .x = size * 0.41, .y = size * 0.78 },
                .{ .x = size * 0.41, .y = size * 0.66 },
                .{ .x = size * 0.54, .y = size * 0.66 },
                .{ .x = size * 0.62, .y = size * 0.6 },
            }, s);
        },
        .pencil => {
            const s: drawing.Stroke = .{ .width = 1.3, .color = ink };
            cv.polyline(&.{ .{ .x = size * 0.18, .y = size * 0.82 }, .{ .x = size * 0.23, .y = size * 0.58 }, .{ .x = size * 0.68, .y = size * 0.13 }, .{ .x = size * 0.87, .y = size * 0.32 }, .{ .x = size * 0.42, .y = size * 0.77 }, .{ .x = size * 0.18, .y = size * 0.82 } }, s);
            cv.line(.{ .x = size * 0.56, .y = size * 0.25 }, .{ .x = size * 0.75, .y = size * 0.44 }, s);
        },
        .trash => {
            const s: drawing.Stroke = .{ .width = 1.3, .color = ink };
            cv.line(.{ .x = size * 0.16, .y = size * 0.29 }, .{ .x = size * 0.84, .y = size * 0.29 }, s);
            cv.polyline(&.{ .{ .x = size * 0.33, .y = size * 0.29 }, .{ .x = size * 0.38, .y = size * 0.14 }, .{ .x = size * 0.62, .y = size * 0.14 }, .{ .x = size * 0.67, .y = size * 0.29 } }, s);
            cv.polyline(&.{ .{ .x = size * 0.24, .y = size * 0.29 }, .{ .x = size * 0.30, .y = size * 0.86 }, .{ .x = size * 0.70, .y = size * 0.86 }, .{ .x = size * 0.76, .y = size * 0.29 } }, s);
        },
        .eye, .eye_off => {
            const s: drawing.Stroke = .{ .width = 1.25, .color = ink };
            cv.polyline(&.{ .{ .x = size * 0.08, .y = size * 0.5 }, .{ .x = size * 0.28, .y = size * 0.31 }, .{ .x = size * 0.5, .y = size * 0.24 }, .{ .x = size * 0.72, .y = size * 0.31 }, .{ .x = size * 0.92, .y = size * 0.5 }, .{ .x = size * 0.72, .y = size * 0.69 }, .{ .x = size * 0.5, .y = size * 0.76 }, .{ .x = size * 0.28, .y = size * 0.69 }, .{ .x = size * 0.08, .y = size * 0.5 } }, s);
            cv.ring(.{ .x = size * 0.5, .y = size * 0.5 }, size * 0.13, s.width, ink);
            if (kind == .eye_off) cv.line(.{ .x = size * 0.14, .y = size * 0.12 }, .{ .x = size * 0.86, .y = size * 0.88 }, s);
        },
        .refresh => {
            const s: drawing.Stroke = .{ .width = 1.3, .color = ink };
            cv.polyline(&.{ .{ .x = size * 0.84, .y = size * 0.34 }, .{ .x = size * 0.67, .y = size * 0.17 }, .{ .x = size * 0.38, .y = size * 0.15 }, .{ .x = size * 0.15, .y = size * 0.38 }, .{ .x = size * 0.15, .y = size * 0.63 }, .{ .x = size * 0.37, .y = size * 0.85 }, .{ .x = size * 0.63, .y = size * 0.85 }, .{ .x = size * 0.85, .y = size * 0.61 } }, s);
            cv.polyline(&.{ .{ .x = size * 0.84, .y = size * 0.1 }, .{ .x = size * 0.84, .y = size * 0.34 }, .{ .x = size * 0.6, .y = size * 0.34 } }, s);
        },
        .undo => {
            const s: drawing.Stroke = .{ .width = 1.2, .color = ink };
            cv.polyline(&.{ .{ .x = size * 0.45, .y = size * 0.19 }, .{ .x = size * 0.22, .y = size * 0.4 }, .{ .x = size * 0.45, .y = size * 0.61 } }, s);
            cv.polyline(&.{ .{ .x = size * 0.22, .y = size * 0.4 }, .{ .x = size * 0.6, .y = size * 0.4 }, .{ .x = size * 0.78, .y = size * 0.52 }, .{ .x = size * 0.78, .y = size * 0.67 }, .{ .x = size * 0.62, .y = size * 0.79 }, .{ .x = size * 0.49, .y = size * 0.79 } }, s);
        },
        .chevrons => for ([_]f32{ 0.32, 0.68 }, [_]f32{ -1, 1 }) |y, d| {
            cv.polyline(&.{ .{ .x = size * 0.31, .y = size * y }, .{ .x = size * 0.5, .y = size * (y + d * 0.16) }, .{ .x = size * 0.69, .y = size * y } }, .{ .width = 1.2, .color = ink });
        },
        .server => for ([_]f32{ 0.18, 0.54 }) |y| {
            const x = size * 0.17;
            const r = size * 0.83;
            const top = size * y;
            const bottom = top + size * 0.27;
            cv.polyline(&.{ .{ .x = x, .y = top }, .{ .x = r, .y = top }, .{ .x = r, .y = bottom }, .{ .x = x, .y = bottom }, .{ .x = x, .y = top } }, stroke);
            cv.line(.{ .x = size * 0.29, .y = (top + bottom) / 2 }, .{ .x = size * 0.36, .y = (top + bottom) / 2 }, stroke);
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
        .arrow_down => {
            cv.polyline(&.{
                .{ .x = size * 0.25, .y = size * 0.54 },
                .{ .x = size * 0.5, .y = size * 0.77 },
                .{ .x = size * 0.75, .y = size * 0.54 },
            }, stroke);
            cv.line(.{ .x = size * 0.5, .y = size * 0.22 }, .{ .x = size * 0.5, .y = size * 0.75 }, stroke);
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
