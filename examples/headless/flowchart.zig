const std = @import("std");
const diagram = @import("zigui_diagram");
const layout = diagram.layout;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const graph = diagram.mermaid.parse(arena.allocator(),
        \\flowchart LR
        \\A[Draft] --> B[Review] --> C[Export]
        \\B -->|Revise| A
    ) orelse return error.InvalidChart;
    if (graph.nodes.len != 3 or graph.edges.len != 3) return error.MissingElements;

    var nodes: [3]layout.Node = @splat(.{ .box = .{ .w = 80, .h = 36 } });
    var routes: [3]layout.Route = @splat(.{ .label = .{} });
    routes[2].label = .{ .w = 54, .h = 20 };
    const size = try layout.arrange(arena.allocator(), graph, &nodes, &routes);
    const back = &routes[2];
    if (!back.outside or back.len < 2 or back.points[0].x <= back.points[back.len - 1].x)
        return error.InvalidReturnRoute;
    std.debug.print("canvas {d} x {d}\n", .{ size.w, size.h });
    var right: f32 = 0;
    for (graph.nodes, nodes) |node, placed| {
        const box = placed.box;
        if (box.x < right or box.x + box.w > size.w or box.y < 0 or box.y + box.h > size.h)
            return error.InvalidNodePosition;
        right = box.x + box.w;
        std.debug.print("{s}: ({d}, {d})\n", .{ node.label, box.x, box.y });
    }
}
