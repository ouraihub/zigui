//! Geometry fixture adapted from zigui/app/autocode/shell/editor/markdown_flow_test.zig.
const std = @import("std");
const diagram = @import("root.zig");
const layout = diagram.layout;
const mermaid = diagram.mermaid;
const t = std.testing;

fn disjoint(a: layout.Rect, b: layout.Rect) bool {
    return a.x + a.w <= b.x or b.x + b.w <= a.x or a.y + a.h <= b.y or b.y + b.h <= a.y;
}

fn inside(rect: layout.Rect, extent: layout.Size) bool {
    return rect.x > 0 and rect.y > 0 and rect.x + rect.w < extent.w and rect.y + rect.h < extent.h;
}

test "all directions: skipped ranks, return links and self loops stay outside boxes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var graph = mermaid.parse(arena.allocator(),
        \\graph TB
        \\A --> B & C & D --> E
        \\A -->|skip| E
        \\C -->|retry| C
        \\E -->|again| A
    ) orelse return error.InvalidDiagram;
    var nodes: [5]layout.Node = @splat(.{ .box = .{ .w = 90, .h = 45 } });
    var routes: [9]layout.Route = undefined;
    for (graph.edges, &routes) |edge, *r| {
        r.* = .{ .label = if (edge.label.len > 0) .{ .w = 85, .h = 28 } else .{} };
    }
    // Reuse the same buffers, including previous ranks, tracks and path lengths.
    for (std.enums.values(mermaid.Direction)) |direction| {
        graph.direction = direction;
        const extent = try layout.arrange(t.allocator, graph, &nodes, &routes);
        const first = nodes[0].box.center();
        const next = nodes[1].box.center();
        try t.expect(switch (direction) {
            .TB => next.y > first.y,
            .BT => next.y < first.y,
            .LR => next.x > first.x,
            .RL => next.x < first.x,
        });
        for (nodes, 0..) |node, i| {
            try t.expect(node.box.w == 90 and node.box.h == 45);
            try t.expect(inside(node.box, extent));
            for (nodes[0..i]) |other| try t.expect(disjoint(node.box, other.box));
        }
        for (routes, 0..) |r, i| {
            try t.expect(r.outside == (i >= 6));
            try t.expect(r.len >= 2 and r.len <= r.points.len);
            const points = r.points[0..r.len];
            for (points) |p| {
                try t.expect(p.x > 0 and p.y > 0 and p.x < extent.w and p.y < extent.h);
            }
            for (points[1..], points[0 .. r.len - 1]) |p, q| {
                try t.expect((p.x == q.x) != (p.y == q.y));
                for (nodes) |n| {
                    const b = n.box;
                    try t.expect(@max(p.x, q.x) <= b.x or @min(p.x, q.x) >= b.x + b.w or
                        @max(p.y, q.y) <= b.y or @min(p.y, q.y) >= b.y + b.h);
                }
            }
            if (graph.edges[i].label.len == 0) continue;
            try t.expect(r.label.w == 85 and r.label.h == 28);
            try t.expect(inside(r.label, extent));
            for (nodes) |n| try t.expect(disjoint(r.label, n.box));
            for (routes[0..i]) |other| {
                if (other.label.w > 0) try t.expect(disjoint(r.label, other.label));
            }
        }
    }
}

test "parallel captions pack without overlap and isolated nodes stay off the path" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const graph = mermaid.parse(arena.allocator(), "graph TB; A-->|first|B; A-->|second|B; C") orelse
        return error.InvalidDiagram;
    var nodes: [3]layout.Node = @splat(.{ .box = .{ .w = 40, .h = 24 } });
    var routes: [2]layout.Route = @splat(.{ .label = .{ .w = 120, .h = 18 } });
    const extent = try layout.arrange(t.allocator, graph, &nodes, &routes);
    try t.expect(nodes[2].rank > nodes[1].rank);
    try t.expect(disjoint(routes[0].label, routes[1].label));
    for (routes) |route| {
        try t.expect(inside(route.label, extent));
        try t.expect(route.label.y >= nodes[0].box.y + nodes[0].box.h);
        try t.expect(route.label.y + route.label.h <= nodes[1].box.y);
        const start = route.points[0];
        const end = route.points[route.len - 1];
        try t.expect(start.x == nodes[0].box.center().x and start.y == nodes[0].box.y + 24);
        try t.expect(end.x == nodes[1].box.center().x and end.y == nodes[1].box.y);
    }
}

test "a single node needs no edge buffer" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const graph = mermaid.parse(arena.allocator(), "graph RL; A") orelse return error.InvalidDiagram;
    var nodes = [_]layout.Node{.{ .box = .{ .w = 70, .h = 30 } }};
    const extent = try layout.arrange(t.allocator, graph, &nodes, &.{});
    try t.expect(nodes[0].box.w == 70 and nodes[0].box.h == 30);
    try t.expect(inside(nodes[0].box, extent));
    try t.expectEqual(layout.Point{ .x = extent.w / 2, .y = extent.h / 2 }, nodes[0].box.center());
}

test "bad buffers, measurements, graph indices and OOM leave caller state intact" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const graph = mermaid.parse(arena.allocator(), "graph LR; A-->B") orelse
        return error.InvalidDiagram;
    const alloc = t.allocator;
    var nodes: [2]layout.Node = @splat(.{ .box = .{ .w = 40, .h = 24 }, .rank = 7 });
    var routes = [_]layout.Route{.{ .label = .{ .w = 32, .h = 12 }, .len = 5 }};
    try t.expectError(error.InvalidMeasurements, layout.arrange(alloc, graph, nodes[0..1], &routes));
    try t.expectError(error.InvalidMeasurements, layout.arrange(alloc, graph, &nodes, &.{}));
    for ([_]f32{ -1, 0, std.math.nan(f32), std.math.inf(f32) }) |bad| {
        nodes[1].box.h = bad;
        try t.expectError(error.InvalidMeasurements, layout.arrange(alloc, graph, &nodes, &routes));
    }
    nodes[1].box.h = 24;
    routes[0].label.w = -1;
    try t.expectError(error.InvalidMeasurements, layout.arrange(alloc, graph, &nodes, &routes));
    routes[0].label.w = 32;
    var invalid = graph;
    var edge = graph.edges[0];
    edge.to = nodes.len;
    invalid.edges = &.{edge};
    try t.expectError(error.InvalidGraph, layout.arrange(alloc, invalid, &nodes, &routes));
    invalid = graph;
    invalid.nodes = &.{};
    try t.expectError(error.InvalidGraph, layout.arrange(alloc, invalid, &.{}, &.{}));

    // Enough space for the index vector but not the layers. Repeat to check cleanup.
    var scratch: [2 * @sizeOf(usize)]u8 align(@alignOf(usize)) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    try t.expectError(error.OutOfMemory, layout.arrange(fixed.allocator(), graph, &nodes, &routes));
    const recovered = try fixed.allocator().alloc(usize, 2);
    defer fixed.allocator().free(recovered);
    try t.expect(nodes[0].rank == 7 and nodes[0].box.w == 40 and nodes[1].box.h == 24);
    try t.expect(routes[0].len == 5 and routes[0].label.w == 32);
    _ = try layout.arrange(alloc, graph, &nodes, &routes);
    try t.expect(nodes[0].rank == 0 and nodes[1].rank == 1 and routes[0].len == 2);
}
