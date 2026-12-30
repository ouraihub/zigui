//! The host measures the formula first, then fits it under the middle node's caption.
const std = @import("std");
const diagram = @import("zigui_diagram");
const math = @import("zigui_math");
const measure = @import("formula.zig").measure;
const layout = diagram.layout;

const chart = "flowchart LR\nA[输入] --> B[处理] --> C[输出]";
const expression = "y=\\frac{x^2}{2}";
const padding = 10;
const caption_height = 20;
const gap = 6;

// Only owned geometry survives the parse arena. The source stays with the host.
const Scene = struct {
    size: layout.Size,
    nodes: [3]layout.Node,
    routes: [2]layout.Route,
    formula: math.Layout,
    origin: layout.Point,
};

fn compose(out: *Scene, allocator: std.mem.Allocator, source: []const u8, latex: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const graph = diagram.mermaid.parse(arena.allocator(), source) orelse return error.InvalidDiagram;
    if (graph.nodes.len != out.nodes.len or graph.edges.len != out.routes.len) return error.UnexpectedShape;

    try math.layout(&out.formula, latex, measure, null);
    for (graph.nodes, &out.nodes) |node, *placed| {
        // One em per Chinese character for this fixed-metric example.
        const width: f32 = @floatFromInt(try std.unicode.utf8CountCodepoints(node.label));
        placed.* = .{ .box = .{ .w = width * caption_height + 2 * padding, .h = caption_height + 2 * padding } };
    }
    const box = &out.nodes[1].box;
    box.w = @max(box.w, out.formula.box.width + 2 * padding);
    box.h += gap + out.formula.height;
    out.routes = @splat(.{ .label = .{} });
    out.size = try layout.arrange(allocator, graph, &out.nodes, &out.routes);
    out.origin = .{
        .x = box.x + (box.w - out.formula.box.width) / 2,
        .y = box.y + padding + caption_height + gap,
    };
}

pub fn main() !void {
    var scene: Scene = undefined;
    try compose(&scene, std.heap.page_allocator, chart, expression);
    std.debug.print("输入 → 处理 → 输出：{s}\ncanvas {d} x {d}\n", .{ expression, scene.size.w, scene.size.h });
    for (scene.nodes, 0..) |node, i| {
        const b = node.box;
        std.debug.print("node {d}: ({d}, {d}) {d} x {d}\n", .{ i, b.x, b.y, b.w, b.h });
    }
    std.debug.print("formula origin ({d}, {d}), baseline {d}, ops {d}\n", .{
        scene.origin.x, scene.origin.y, scene.origin.y + scene.formula.baseline, scene.formula.count,
    });
}

const t = std.testing;

test "rebuilding after arena teardown preserves visible geometry" {
    var a: Scene = undefined;
    var b: Scene = undefined;
    try compose(&a, t.allocator, chart, expression);
    try compose(&b, t.allocator, chart, expression);
    try t.expectEqual(a.size, b.size);
    try t.expectEqual(a.origin, b.origin);
    for (a.nodes, b.nodes) |left, right| try t.expectEqual(left.box, right.box);
    for (a.routes, b.routes) |left, right| {
        try t.expect(left.len >= 2);
        try t.expectEqualSlices(layout.Point, left.points[0..left.len], right.points[0..right.len]);
    }
    try t.expectEqual(a.formula.baseline, b.formula.baseline);
    try t.expectEqualDeep(a.formula.operations(), b.formula.operations());
}

test "longer math expands the middle node and moves the outgoing route" {
    var scene: Scene = undefined;
    try compose(&scene, t.allocator, chart, "x");
    const previous = scene.nodes[2].box.x;
    const start = scene.routes[1].points[0].x;
    try compose(&scene, t.allocator, chart, "y=\\frac{x^2+123456789}{2}");
    const box = scene.nodes[1].box;
    try t.expect(scene.nodes[2].box.x > previous and scene.routes[1].points[0].x > start);
    try t.expect(scene.origin.x >= box.x and scene.origin.x + scene.formula.box.width <= box.x + box.w);
    try t.expect(scene.origin.y >= box.y + padding + caption_height);
    try t.expect(scene.origin.y + scene.formula.height <= box.y + box.h);
    try t.expect(box.x + box.w < scene.nodes[2].box.x);
}

test "failed parse and failed formula release the scene's temporary storage" {
    var scene: Scene = undefined;
    try t.expectError(error.InvalidDiagram, compose(&scene, t.allocator, "graph LR\nA -->", expression));
    try t.expectError(error.Invalid, compose(&scene, t.allocator, chart, "x^"));
    try compose(&scene, t.allocator, chart, expression);
    try t.expect(scene.formula.height > 0 and scene.size.h > scene.formula.height);
}
