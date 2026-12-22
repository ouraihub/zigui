//! Native, passive Markdown flowcharts. Measure text with the same theme face used by
//! the canvas; layout owns only geometry, never glyphs or frame-borrowed source text.
const std = @import("std");
const ui = @import("zigui_ui");
const mermaid = @import("autocode_diagram").mermaid;
const layout = @import("autocode_diagram").layout;
const Style = ui.text_system.TextStyle;
const Point = ui.Point;
const Rect = ui.Rect;
const oom = "out of memory drawing a flowchart";

/// Draw one parsed fence in the caller's horizontal viewport. Source and graph
/// strings must remain valid for this frame, including painting and accessibility.
/// On layout failure leave the viewport untouched for the literal code fallback.
pub fn draw(c: *ui.Context, graph: mermaid.Graph, source: []const u8, size: f32) bool {
    const arena = c.alloc();
    const th = c.theme;
    const body = th.textStyle(.{ .size = size });
    const tag = th.textStyle(.{ .size = @max(11, size * 0.88), .weight = .medium });
    const groups = arena.alloc(Label, graph.groups.len) catch @panic(oom);
    for (groups, graph.groups) |*g, title| g.* = measure(c, title, tag, 18);
    const titles = arena.alloc(Label, graph.nodes.len) catch @panic(oom);
    const nodes = arena.alloc(layout.Node, graph.nodes.len) catch @panic(oom);
    for (graph.nodes, titles, nodes) |node, *title, *n| {
        title.* = measure(c, node.label, body, if (node.shape == .diamond) 12 else 19);
        const group: Label = if (node.group) |i| groups[i] else .{};
        n.* = .{ .box = bounds(node.shape, title.*, group) };
    }
    const captions = arena.alloc(Label, graph.edges.len) catch @panic(oom);
    const routes = arena.alloc(layout.Route, graph.edges.len) catch @panic(oom);
    for (graph.edges, captions, routes) |edge, *label, *r| {
        label.* = measure(c, edge.label, tag, 14);
        r.* = .{ .label = if (edge.label.len == 0) .{} else .{
            .w = label.w + 14,
            .h = label.h + 6,
        } };
    }
    const extent = layout.arrange(arena, graph, nodes, routes) catch return false;
    const index: u32 = @intCast(c.nodes.items.len);
    const cv = ui.canvas(c, .{
        .width = .{ .px = @ceil(extent.w) },
        .height = .{ .px = @ceil(extent.h) },
        .shrink = 0,
    });
    c.node(index).name = source;
    c.node(index).semantic = .text;

    // Paint wires first, then opaque label plates, then the nodes. The separate
    // routing bands leave room for heads and stems on both sides of each plate.
    for (graph.edges, routes) |edge, r| {
        const color = if (nodes[edge.to].rank <= nodes[edge.from].rank) th.accent else th.muted;
        var points: [r.points.len]Point = undefined;
        const path = points[0..r.len];
        for (path, r.points[0..r.len]) |*dst, p| dst.* = .{ .x = p.x, .y = p.y };
        cv.polyline(path, .{
            .width = if (edge.thick) 2.75 else 1.5,
            .color = color,
            .dash = if (edge.dashed) .{ 5, 4 } else null,
        });
        if (edge.back) arrow(cv, path[1], path[0], color);
        if (edge.arrow) arrow(cv, path[path.len - 2], path[path.len - 1], color);
    }
    for (routes, captions) |r, caption| {
        if (caption.lines.len == 0) continue;
        const label = canvasRect(r.label);
        cv.rect(label, th.border, th.radius);
        cv.rect(inset(label, 1), th.background, th.radius);
        caption.drawAt(cv, label.center(), tag, th.text);
    }
    for (graph.nodes, nodes, titles) |node, n, title| {
        const box = canvasRect(n.box);
        shape(cv, box, node.shape);
        var center = box.center();
        if (node.shape == .cylinder) center.y += cap / 2;
        if (node.group) |i| {
            const group = groups[i];
            const badge: Rect = .{
                .x = center.x - group.w / 2 - 7,
                .y = center.y - (group.h + badge_gap + title.h) / 2,
                .w = group.w + 14,
                .h = group.h + 4,
            };
            cv.rect(badge, th.accent.withAlpha(0.15), th.radius);
            group.drawAt(cv, badge.center(), tag, th.text);
            center.y += (group.h + badge_gap) / 2;
        }
        title.drawAt(cv, center, body, th.text);
    }
    return true;
}

/// Convert geometry by value; diagram and canvas types need not share a memory layout.
pub fn canvasRect(r: layout.Rect) Rect {
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
}

const Label = struct {
    bytes: []const u8 = "",
    lines: []const ui.text_system.Line = &.{},
    w: f32 = 0,
    h: f32 = 0,

    fn drawAt(l: Label, cv: *ui.Canvas, at: Point, style: Style, color: ui.Color) void {
        const height = cv.c.text.lineHeight(style);
        var y = at.y - l.h / 2;
        for (l.lines) |line| {
            const p: Point = .{ .x = at.x - line.width / 2, .y = y };
            if (line.end > line.start) cv.text(p, l.bytes[line.start..line.end], style, color);
            y += height;
        }
    }
};

fn measure(c: *ui.Context, bytes: []const u8, style: Style, ems: f32) Label {
    if (bytes.len == 0) return .{};
    var wrapping = style;
    wrapping.wrap = true;
    const lines = c.text.wrap(c.alloc(), bytes, wrapping, style.size * ems) catch @panic(oom);
    var width: f32 = 0;
    for (lines) |line| width = @max(width, line.width);
    return .{
        .bytes = bytes,
        .lines = lines,
        .w = width,
        .h = c.text.lineHeight(style) * @as(f32, @floatFromInt(lines.len)),
    };
}

const badge_gap = 10;
const cap = 12;

fn bounds(kind: mermaid.Shape, title: Label, group: Label) layout.Rect {
    const w = @max(24, title.w, group.w + 14);
    const h = title.h + if (group.h > 0) group.h + badge_gap else 0;
    return switch (kind) {
        .box, .rounded => .{ .w = w + 28, .h = h + 18 },
        // A rectangle of half the diamond's width and height touches all four sides.
        .diamond => .{ .w = 2 * (w + 12), .h = 2 * (h + 9) },
        .circle => blk: {
            const diameter = std.math.hypot(w, h) + 22;
            break :blk .{ .w = diameter, .h = diameter };
        },
        .stadium => .{ .w = w + h + 18, .h = h + 18 },
        .cylinder => .{ .w = w + 28, .h = h + 18 + 2 * cap },
    };
}

fn inset(r: Rect, d: f32) Rect {
    return .{ .x = r.x + d, .y = r.y + d, .w = r.w - 2 * d, .h = r.h - 2 * d };
}

fn shape(cv: *ui.Canvas, r: Rect, kind: mermaid.Shape) void {
    const th = cv.c.theme;
    switch (kind) {
        .diamond => {
            diamond(cv, r, th.accent);
            diamond(cv, inset(r, 2.5), th.background);
            diamond(cv, inset(r, 2.5), th.accent.withAlpha(0.09));
        },
        .cylinder => cylinder(cv, r),
        else => {
            const radius: f32 = switch (kind) {
                .box => 3,
                .rounded => @min(r.h / 2, @max(10, 2 * th.radius)),
                .circle, .stadium => r.h / 2,
                else => unreachable,
            };
            cv.rect(r, th.accent, radius);
            cv.rect(inset(r, 1.25), th.background, radius - 1.25);
        },
    }
}

fn diamond(cv: *ui.Canvas, r: Rect, color: ui.Color) void {
    const mid = r.center();
    cv.fill(&.{
        .{ .x = mid.x, .y = r.y },
        .{ .x = r.x + r.w, .y = mid.y },
        .{ .x = mid.x, .y = r.y + r.h },
        .{ .x = r.x, .y = mid.y },
    }, color);
}

// Two half ellipses joined by vertical sides, plus the visible front of the lid.
fn cylinder(cv: *ui.Canvas, r: Rect) void {
    const th = cv.c.theme;
    const steps = 16;
    var outline: [2 * (steps + 1) + 1]Point = undefined;
    var lid: [steps + 1]Point = undefined;
    for (0..steps + 1) |i| {
        const angle = @as(f32, @floatFromInt(i)) * std.math.pi / steps;
        const dx = @cos(angle) * r.w / 2;
        const dy = @sin(angle) * (cap / 2);
        const y = r.y + cap / 2;
        outline[i] = .{ .x = r.center().x - dx, .y = y - dy };
        outline[i + steps + 1] = .{ .x = r.center().x + dx, .y = y + r.h - cap + dy };
        lid[i] = .{ .x = r.center().x - dx, .y = y + dy };
    }
    outline[outline.len - 1] = outline[0];
    cv.fill(outline[0 .. outline.len - 1], th.background);
    const stroke: ui.Stroke = .{ .width = 1.4, .color = th.accent };
    cv.polyline(&outline, stroke);
    cv.polyline(&lid, stroke);
}

fn arrow(cv: *ui.Canvas, prev: Point, tip: Point, color: ui.Color) void {
    const length = @abs(tip.x - prev.x) + @abs(tip.y - prev.y);
    const dx = (tip.x - prev.x) / length;
    const dy = (tip.y - prev.y) / length;
    const x = tip.x - 9 * dx;
    const y = tip.y - 9 * dy;
    const a: Point = .{ .x = x - 4 * dy, .y = y + 4 * dx };
    const b: Point = .{ .x = x + 4 * dy, .y = y - 4 * dx };
    cv.triangle(a, b, tip, color);
}

test {
    _ = @import("markdown_mermaid_parse_test.zig");
    _ = @import("markdown_flow_test.zig");
}
