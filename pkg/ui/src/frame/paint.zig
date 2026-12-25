//! The laid-out tree as the renderers' instances, in paint order, and the interactive boxes
//! in the same order for hit testing. Per box: shadow, background and border, content, then
//! children. Overlay boxes paint after the main layer and escape their ancestors' clips.
//! Everything here becomes physical pixels: logical points × `scale`.
const std = @import("std");
const types = @import("../core/types.zig");
const context = @import("context.zig");
const inst = @import("../render/instance.zig");
const canvas_mod = @import("canvas.zig");
const text_mod = @import("../text/system.zig");
const Context = context.Context;
const Instance = inst.Instance;
const none = context.none;

const Clip = struct {
    /// Logical points.
    rect: types.Rect,
    radius: f32 = 0,
};

const unclipped: Clip = .{ .rect = .{ .x = -1e9, .y = -1e9, .w = 2e9, .h = 2e9 } };

pub fn run(c: *Context) void {
    c.instances.clearRetainingCapacity();
    c.images.clearRetainingCapacity();
    c.hits.clearRetainingCapacity();
    c.focus_order.clearRetainingCapacity();
    c.scrollers.clearRetainingCapacity();
    c.wheel_scope_start = 0;
    c.modal_scope = none;
    var overlays: std.ArrayList(u32) = .empty;
    paintNode(c, 0, unclipped, none, &overlays, .main);
    // An overlay may open overlays of its own: they follow it.
    var i: usize = 0;
    while (i < overlays.items.len) : (i += 1) {
        paintNode(c, overlays.items[i], unclipped, none, &overlays, .overlay);
    }
}

fn paintNode(
    c: *Context,
    index: u32,
    clip: Clip,
    hit_parent: u32,
    overlays: *std.ArrayList(u32),
    layer: types.Layer,
) void {
    const n = c.node(index);
    if (n.style.layer == .overlay and layer == .main) {
        overlays.append(c.alloc(), index) catch context.oom();
        return;
    }
    const r = n.rect;
    const visible = clip.rect.intersect(r);
    if (n.focus_scope and !visible.isEmpty()) {
        c.focus_order.clearRetainingCapacity();
        c.wheel_scope_start = c.scrollers.items.len;
        if (n.modal_scope) c.modal_scope = index;
    }
    var my_hit = hit_parent;
    if (n.interactive and !visible.isEmpty()) {
        my_hit = @intCast(c.hits.items.len);
        c.hits.append(c.gpa, .{
            .id = n.id,
            .rect = visible,
            .parent = hit_parent,
            .focusable = n.focusable,
            .preserve_focus = n.preserve_focus,
            .cursor = n.cursor,
        }) catch context.oom();
    }
    if (n.focusable and !visible.isEmpty()) c.focus_order.append(c.gpa, n.id) catch context.oom();

    const st = n.style;
    if (st.shadow) |sh| shadow(c, r, st.radius, sh, clip);
    if (st.background != null or st.border != null) {
        push(c, clip, .{
            .rect = px(c, r),
            .color = (st.background orelse types.Color.transparent).premul(),
            .border_color = if (st.border) |b| b.premul() else .{ 0, 0, 0, 0 },
            .border_width = if (st.border != null) st.border_width * c.scale else 0,
            .radii = @splat(st.radius * c.scale),
            .kind = .quad,
        });
    }
    const inner = contentBox(r, st.padding);
    switch (n.content) {
        .none => {},
        .text => |t| textLines(c, t, inner, clip),
        .canvas => |cv| canvasShapes(c, cv, r, clip.rect.intersect(r)),
        .image => |img| if (!inner.isEmpty() and !clip.rect.intersect(inner).isEmpty()) {
            const index_as_float: f32 = @floatFromInt(c.images.items.len);
            c.images.append(c.gpa, img) catch context.oom();
            push(c, clip, .{
                .rect = px(c, inner),
                .color = @splat(1),
                .extra = .{ index_as_float, 0, 0, 0 },
                .kind = .image,
            });
        },
    }
    var child_clip = clip;
    if (st.clip or st.scroll != .none) {
        child_clip = .{ .rect = clip.rect.intersect(r), .radius = st.radius };
    }
    if (st.scroll != .none and !visible.isEmpty()) c.scrollers.append(c.gpa, .{
        .id = n.id,
        .rect = visible,
        .max = n.scroll_max,
    }) catch context.oom();
    var ch = n.first_child;
    while (ch != none) : (ch = c.node(ch).next) {
        // Only the root receives `.overlay`; nested overlays queue and escape its clip.
        paintNode(c, ch, child_clip, my_hit, overlays, .main);
    }
}

fn contentBox(r: types.Rect, p: types.Edges) types.Rect {
    return .{
        .x = r.x + p.left,
        .y = r.y + p.top,
        .w = @max(0, r.w - p.horizontal()),
        .h = @max(0, r.h - p.vertical()),
    };
}

fn px(c: *const Context, r: types.Rect) [4]f32 {
    const s = c.scale;
    return .{ r.x * s, r.y * s, r.w * s, r.h * s };
}

fn push(c: *Context, clip: Clip, i: Instance) void {
    var v = i;
    const s = c.scale;
    v.clip = .{
        clip.rect.x * s,
        clip.rect.y * s,
        (clip.rect.x + clip.rect.w) * s,
        (clip.rect.y + clip.rect.h) * s,
    };
    v.clip_radius = clip.radius * s;
    c.instances.append(c.gpa, v) catch context.oom();
}

fn shadow(c: *Context, r: types.Rect, radius: f32, sh: types.Shadow, clip: Clip) void {
    const box: types.Rect = .{ .x = r.x + sh.x, .y = r.y + sh.y, .w = r.w, .h = r.h };
    const reach = sh.blur * 3;
    const bounds: types.Rect = .{
        .x = box.x - reach,
        .y = box.y - reach,
        .w = box.w + 2 * reach,
        .h = box.h + 2 * reach,
    };
    push(c, clip, .{
        .rect = px(c, bounds),
        .color = sh.color.premul(),
        .uv = px(c, box),
        .radii = @splat(radius * c.scale),
        .extra = .{ sh.blur * c.scale, 0, 0, 0 },
        .kind = .shadow,
    });
}

fn textLines(c: *Context, t: context.TextContent, box: types.Rect, clip: Clip) void {
    const lh = c.text.lineHeight(t.style);
    const color = t.color.premul();
    for (t.lines, 0..) |line, li| {
        const top = box.y + lh * @as(f32, @floatFromInt(li));
        const s = t.str[line.start..line.end];
        glyphRun(c, s, t.style, .{ .x = box.x, .y = top }, color, clip);
        if (line.ellipsis) {
            const x = box.x + c.text.width(s, t.style);
            glyphRun(c, text_mod.ellipsis, t.style, .{ .x = x, .y = top }, color, clip);
        }
    }
}

/// One line's glyphs with its top-left corner at `at` (logical), snapped to whole pixels.
fn glyphRun(
    c: *Context,
    str: []const u8,
    style: @import("../text/system.zig").TextStyle,
    at: types.Point,
    color: [4]f32,
    clip: Clip,
) void {
    if (str.len == 0) return;
    const glyphs = c.text.shapeLine(c.alloc(), str, style, c.scale) catch |err| switch (err) {
        // The text system reset its atlas: instances made before now point at lost
        // bitmaps. Build the frame again, from an empty atlas.
        error.AtlasFull => {
            c.changed = true;
            c.log.debug("ui.paint.atlas_reset", .{});
            return;
        },
        error.OutOfMemory => context.oom(),
    };
    const ox = @round(at.x * c.scale);
    const oy = @round(at.y * c.scale);
    for (glyphs) |g| {
        const x = ox + @as(f32, @floatFromInt(g.x));
        const y = oy + @as(f32, @floatFromInt(g.y));
        const w: f32 = @floatFromInt(g.pixelWidth());
        const h: f32 = @floatFromInt(g.slot.h);
        push(c, clip, .{
            .rect = .{ x, y, w, h },
            .color = color,
            .uv = .{ @floatFromInt(g.slot.x), @floatFromInt(g.slot.y), w, h },
            .kind = if (g.subpixel) .glyph_subpixel else .glyph,
        });
    }
}

fn canvasShapes(c: *Context, cv: *canvas_mod.Canvas, box: types.Rect, visible: types.Rect) void {
    const clip: Clip = .{ .rect = visible };
    const s = c.scale;
    const o = types.Point{ .x = box.x, .y = box.y };
    for (cv.shapes.items) |shape| switch (shape) {
        .segment => |seg| {
            const a = seg.a;
            const b = seg.b;
            const e = seg.stroke.width / 2 + 1;
            const bounds: types.Rect = .{
                .x = o.x + @min(a.x, b.x) - e,
                .y = o.y + @min(a.y, b.y) - e,
                .w = @abs(b.x - a.x) + 2 * e,
                .h = @abs(b.y - a.y) + 2 * e,
            };
            const dash = seg.stroke.dash orelse .{ 0, 0 };
            push(c, clip, .{
                .rect = px(c, bounds),
                .color = seg.stroke.color.premul(),
                .uv = .{ (o.x + a.x) * s, (o.y + a.y) * s, (o.x + b.x) * s, (o.y + b.y) * s },
                .extra = .{ seg.stroke.width * s, dash[0] * s, dash[1] * s, seg.phase * s },
                .kind = .segment,
            });
        },
        .triangle => |t| {
            const x0 = @min(t.a.x, @min(t.b.x, t.p.x)) - 1;
            const y0 = @min(t.a.y, @min(t.b.y, t.p.y)) - 1;
            const x1 = @max(t.a.x, @max(t.b.x, t.p.x)) + 1;
            const y1 = @max(t.a.y, @max(t.b.y, t.p.y)) + 1;
            push(c, clip, .{
                .rect = px(c, .{ .x = o.x + x0, .y = o.y + y0, .w = x1 - x0, .h = y1 - y0 }),
                .color = t.color.premul(),
                .uv = .{
                    (o.x + t.a.x) * s, (o.y + t.a.y) * s,
                    (o.x + t.b.x) * s, (o.y + t.b.y) * s,
                },
                .extra = .{ (o.x + t.p.x) * s, (o.y + t.p.y) * s, @floatFromInt(t.smooth), 0 },
                .kind = .triangle,
            });
        },
        .rect => |rr| push(c, clip, .{
            .rect = px(c, .{ .x = o.x + rr.r.x, .y = o.y + rr.r.y, .w = rr.r.w, .h = rr.r.h }),
            .color = rr.color.premul(),
            .radii = @splat(rr.radius * s),
            .kind = .quad,
        }),
        .ring => |rg| push(c, clip, .{
            .rect = px(c, .{
                .x = o.x + rg.center.x - rg.r,
                .y = o.y + rg.center.y - rg.r,
                .w = 2 * rg.r,
                .h = 2 * rg.r,
            }),
            .color = .{ 0, 0, 0, 0 },
            .border_color = rg.color.premul(),
            .border_width = rg.width * s,
            .radii = @splat(rg.r * s),
            .kind = .quad,
        }),
        .text => |tx| {
            const at: types.Point = .{ .x = o.x + tx.at.x, .y = o.y + tx.at.y };
            glyphRun(c, tx.str, tx.style, at, tx.color.premul(), clip);
        },
        .glyph => |item| {
            const g = item.glyph;
            const x = @round((o.x + item.at.x) * s) + @as(f32, @floatFromInt(g.x));
            const y = @round((o.y + item.at.y) * s) + @as(f32, @floatFromInt(g.y));
            const w: f32 = @floatFromInt(g.pixelWidth());
            const h: f32 = @floatFromInt(g.slot.h);
            push(c, clip, .{
                .rect = .{ x, y, w, h },
                .color = item.color.premul(),
                .uv = .{ @floatFromInt(g.slot.x), @floatFromInt(g.slot.y), w, h },
                .kind = if (g.subpixel) .glyph_subpixel else .glyph,
            });
        },
    };
}
