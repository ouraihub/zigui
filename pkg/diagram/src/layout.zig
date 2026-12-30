//! Adapted from zigui/app/autocode/shell/editor/markdown_flow_layout.zig.
//! Layout in a single coordinate system: x spans a rank, y advances along the flow.
//! Transpose/reflect the finished geometry, never the text. All indices refer to the
//! parser's bounded graph; scratch storage is released before return.
const std = @import("std");
const mermaid = @import("mermaid.zig");
const Graph = mermaid.Graph;
// Geometry uses canvas points, independent of the host's renderer.
pub const Point = struct { x: f32 = 0, y: f32 = 0 };
pub const Size = struct { w: f32 = 0, h: f32 = 0 };
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn center(r: Rect) Point {
        return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
    }
};

pub const Error = error{ InvalidGraph, InvalidMeasurements, OutOfMemory };

/// Measured node, then positioned box in canvas coordinates.
pub const Node = struct {
    box: Rect,
    rank: usize = 0,
    visit: enum { fresh, active, done } = .fresh,
    parents: usize = 0,
    children: usize = 0,
    order: f32 = 0,
    out_track: ?f32 = null,
    in_track: ?f32 = null,
};

/// The label's measured size is input. The positioned label and path are outputs.
pub const Route = struct {
    label: Rect,
    points: [6]Point = undefined,
    len: usize = 0,
    outside: bool = false,
    exit: f32 = 0,
    entry: f32 = 0,

    fn add(r: *Route, x: f32, y: f32) void {
        if (r.len != 0) {
            const last = r.points[r.len - 1];
            if (last.x == x and last.y == y) return;
            if (r.len >= 2) {
                const prev = r.points[r.len - 2];
                if ((prev.x == x and last.x == x) or (prev.y == y and last.y == y)) r.len -= 1;
            }
        }
        r.points[r.len] = .{ .x = x, .y = y };
        r.len += 1;
    }
};

const Layer = struct {
    width: f32 = 0,
    height: f32 = 0,
    top: f32 = 0,
    before: f32 = 0,
    after: f32 = 0,
    outgoing: f32 = 0,
    incoming: f32 = 0,
    labels: f32 = 0,
};

const spacing = 24;
const pitch = 10;
const lead = 16;
const margin = 12;

/// Borrow caller buffers in graph order. Only box and label sizes are inputs;
/// positions, ranks and routes are rebuilt on each call. On error neither slice
/// changes. On success the returned extent and points[0..len] are in canvas points.
pub fn arrange(
    arena: std.mem.Allocator,
    graph: Graph,
    nodes: []Node,
    routes: []Route,
) Error!Size {
    try validate(graph, nodes, routes);
    // Ranks cannot outnumber nodes. Reserve scratch before touching caller state;
    // DFS order, per-rank sorting and edge packing never need indices concurrently.
    const indices = try arena.alloc(usize, @max(nodes.len, routes.len));
    defer arena.free(indices);
    const storage = try arena.alloc(Layer, nodes.len);
    defer arena.free(storage);
    const horizontal = graph.direction == .LR or graph.direction == .RL;
    for (nodes) |*n| n.* = .{ .box = measured(n.box, horizontal) };
    for (routes) |*r| r.* = .{ .label = measured(r.label, horizontal) };
    const layers = storage[0..assignRanks(graph, nodes, indices)];
    @memset(layers, .{});
    placeRanks(graph, nodes, layers, indices);
    var half_width: f32 = 0;
    for (layers) |l| half_width = @max(half_width, l.width / 2);
    for (layers, 0..) |*layer, rank| {
        half_width = @max(half_width, planGap(graph, nodes, routes, layer, rank, indices));
    }
    var left = half_width;
    var right = half_width;
    for (graph.edges, routes) |e, *route| {
        if (!route.outside) continue;
        const a = nodes[e.from];
        const b = nodes[e.to];
        const start = &layers[a.rank];
        const end = &layers[b.rank];
        const negative = left + a.box.center().x + b.box.center().x <= right;
        const side = if (negative) &left else &right;
        side.* += spacing + route.label.w / 2;
        route.label.x = if (negative) -side.* else side.*;
        side.* += route.label.w / 2;
        // A return can leave and enter directly on the exposed side. Otherwise
        // use the free channel *between* ranks, including for a self loop.
        if (a.rank == b.rank or !exposed(a.box, start.width, negative)) {
            route.exit = lead + start.after;
            start.after += pitch;
        }
        if (a.rank == b.rank or !exposed(b.box, end.width, negative)) {
            route.entry = lead + end.before;
            end.before += pitch;
        }
        // A long jump can leave after one row and turn before another. Neither
        // endpoint's height then contributes to its clear, straight label span.
        if (route.label.h != 0) {
            if (a.rank == b.rank + 1) {
                end.labels = @max(end.labels, route.label.h + 12);
            } else {
                const middle = &layers[(a.rank + b.rank) / 2];
                middle.height = @max(middle.height, route.label.h + 8);
            }
        }
    }

    var y: f32 = margin;
    for (layers, 0..) |*l, rank| {
        l.top = y + l.before;
        y = l.top + l.height + l.after;
        if (rank + 1 < layers.len) {
            y += 2 * lead + l.outgoing + l.incoming + l.labels;
        }
    }
    const map: Transform = .{
        .direction = graph.direction,
        .shift = left + margin,
        .depth = y + margin,
    };
    for (nodes) |*n| n.box.y = layers[n.rank].top + (layers[n.rank].height - n.box.h) / 2;
    for (graph.edges, routes) |e, *r| {
        const a = nodes[e.from];
        const b = nodes[e.to];
        trace(a, b, layers[a.rank], layers[b.rank], r);
        if (r.label.h != 0) {
            const first = @min(a.rank, b.rank);
            if (@max(a.rank, b.rank) == first + 1) {
                const l = layers[first];
                r.label.y = l.top + l.height + l.after + lead + l.outgoing + l.labels / 2;
            } else {
                const middle = layers[(a.rank + b.rank) / 2];
                r.label.y = middle.top + middle.height / 2;
            }
        }
        for (r.points[0..r.len]) |*p| p.* = map.point(p.*);
        r.label.x -= r.label.w / 2;
        r.label.y -= r.label.h / 2;
        r.label = map.rect(r.label);
    }
    for (nodes) |*n| n.box = map.rect(n.box);
    const width = left + right + 2 * margin;
    return if (horizontal)
        .{ .w = map.depth, .h = width }
    else
        .{ .w = width, .h = map.depth };
}

fn validate(graph: Graph, nodes: []const Node, routes: []const Route) Error!void {
    if (graph.nodes.len == 0 or graph.nodes.len > mermaid.max_nodes or
        graph.edges.len > mermaid.max_edges or graph.groups.len > mermaid.max_nodes)
        return error.InvalidGraph;
    for (graph.nodes) |node| {
        if (node.group) |i| if (i >= graph.groups.len) return error.InvalidGraph;
    }
    for (graph.edges) |edge| {
        if (edge.from >= graph.nodes.len or edge.to >= graph.nodes.len) return error.InvalidGraph;
    }
    if (nodes.len != graph.nodes.len or routes.len != graph.edges.len)
        return error.InvalidMeasurements;
    for (nodes) |n| if (!validSize(n.box)) return error.InvalidMeasurements;
    for (routes) |r| {
        if (r.label.w == 0 and r.label.h == 0) continue;
        if (!validSize(r.label)) return error.InvalidMeasurements;
    }
}

// Keep enough f32 precision for routing gaps even across a full graph.
fn validSize(r: Rect) bool {
    const limit = 65536;
    return r.w > 0 and r.w <= limit and r.h > 0 and r.h <= limit;
}

fn measured(r: Rect, horizontal: bool) Rect {
    return if (horizontal) .{ .w = r.h, .h = r.w } else .{ .w = r.w, .h = r.h };
}

fn exposed(box: Rect, width: f32, negative: bool) bool {
    return if (negative) box.x <= -width / 2 + 1 else box.x + box.w >= width / 2 - 1;
}

const Transform = struct {
    direction: mermaid.Direction,
    shift: f32,
    depth: f32,

    fn point(m: Transform, p: Point) Point {
        const x = p.x + m.shift;
        return switch (m.direction) {
            .TB => .{ .x = x, .y = p.y },
            .BT => .{ .x = x, .y = m.depth - p.y },
            .LR => .{ .x = p.y, .y = x },
            .RL => .{ .x = m.depth - p.y, .y = x },
        };
    }

    fn rect(m: Transform, r: Rect) Rect {
        const a = m.point(.{ .x = r.x, .y = r.y });
        const b = m.point(.{ .x = r.x + r.w, .y = r.y + r.h });
        return .{
            .x = @min(a.x, b.x),
            .y = @min(a.y, b.y),
            .w = @abs(a.x - b.x),
            .h = @abs(a.y - b.y),
        };
    }
};

// DFS postorder gives a topological order ignoring only edges back to ancestors.
// Start at real sources so a forward reference can't flip the main path of a cycle.
fn assignRanks(graph: Graph, nodes: []Node, order: []usize) usize {
    var len: usize = 0;
    for (graph.edges) |e| {
        nodes[e.to].parents += 1;
        nodes[e.from].children += 1;
    }
    for (nodes, 0..) |n, i| {
        if (n.parents == 0) visit(graph, nodes, i, order, &len);
    }
    for (nodes, 0..) |_, i| visit(graph, nodes, i, order, &len);
    var count: usize = 1;
    while (len > 0) {
        len -= 1;
        const i = order[len];
        nodes[i].visit = .done;
        for (graph.edges) |e| {
            if (e.from != i or nodes[e.to].visit == .done) continue;
            nodes[e.to].rank = @max(nodes[e.to].rank, nodes[i].rank + 1);
        }
        count = @max(count, nodes[i].rank + 1);
    }
    // Keep standalone declarations out of the fan-out of a connected diagram.
    if (count > 1) {
        var separate = false;
        for (nodes) |*n| {
            if (n.parents + n.children != 0) continue;
            n.rank = count;
            separate = true;
        }
        if (separate) count += 1;
    }
    return count;
}

fn visit(graph: Graph, nodes: []Node, i: usize, order: []usize, len: *usize) void {
    if (nodes[i].visit != .fresh) return;
    nodes[i].visit = .active;
    for (graph.edges) |e| {
        if (e.from == i) visit(graph, nodes, e.to, order, len);
    }
    order[len.*] = i;
    len.* += 1;
}

fn placeRanks(graph: Graph, nodes: []Node, layers: []Layer, row: []usize) void {
    for (layers, 0..) |*l, rank| {
        var len: usize = 0;
        for (nodes, 0..) |*n, i| {
            if (n.rank != rank) continue;
            // Stable barycentric order keeps siblings together even if declarations
            // for a branch's grandchildren preceded the branch itself.
            var parents: f32 = 0;
            for (graph.edges) |e| {
                if (e.to != i or nodes[e.from].rank >= rank) continue;
                n.order += nodes[e.from].box.center().x;
                parents += 1;
            }
            if (parents > 0) n.order /= parents;
            row[len] = i;
            len += 1;
            l.width += n.box.w + spacing;
            l.height = @max(l.height, n.box.h);
        }
        l.width -= spacing;
        std.mem.sort(usize, row[0..len], nodes, struct {
            fn less(ns: []Node, a: usize, b: usize) bool {
                return ns[a].order < ns[b].order;
            }
        }.less);
        var x = -l.width / 2;
        for (row[0..len]) |i| {
            nodes[i].box.x = x;
            x += nodes[i].box.w + spacing;
        }
    }
}

// Each adjacent link gets a clear stem in the label band between two banks of
// bends. Share tracks only at a common endpoint (fan-out or fan-in).
fn planGap(
    graph: Graph,
    nodes: []Node,
    routes: []Route,
    layer: *Layer,
    rank: usize,
    slots: []usize,
) f32 {
    var len: usize = 0;
    for (graph.edges, routes, 0..) |e, *r, i| {
        const a = nodes[e.from];
        const b = nodes[e.to];
        if (a.rank != rank) continue;
        if (b.rank != rank + 1) {
            r.outside = true;
            continue;
        }
        const x = a.box.center().x;
        const target = b.box.center().x;
        r.label.x = if (b.parents == 1)
            target
        else if (a.children == 1)
            x
        else
            (x + target) / 2;
        slots[len] = i;
        len += 1;
        if (r.label.h > 0) layer.labels = @max(layer.labels, r.label.h + 12);
    }
    const row = slots[0..len];
    if (layer.labels > 0 and len > 1) {
        std.mem.sort(usize, row, routes, struct {
            fn less(rs: []Route, a: usize, b: usize) bool {
                return rs[a].label.x < rs[b].label.x;
            }
        }.less);
        // Pack collisions to the right, then distribute the displacement equally.
        var limit = -std.math.inf(f32);
        var drift: f32 = 0;
        for (row) |i| {
            const label = &routes[i].label;
            const x = @max(label.x, limit + label.w / 2);
            drift = @max(drift, x - label.x);
            label.x = x;
            limit = x + label.w / 2 + pitch;
        }
        for (row) |i| routes[i].label.x -= drift / 2;
    }
    var extent: f32 = 0;
    for (row) |i| {
        const label = routes[i].label;
        extent = @max(extent, @abs(label.x) + label.w / 2);
        const a = &nodes[graph.edges[i].from];
        const b = &nodes[graph.edges[i].to];
        if (label.x != a.box.center().x and a.out_track == null) {
            a.out_track = layer.outgoing;
            layer.outgoing += pitch;
        }
        if (label.x != b.box.center().x and b.in_track == null) {
            b.in_track = layer.incoming;
            layer.incoming += pitch;
        }
    }
    return extent;
}

fn trace(a: Node, b: Node, start: Layer, end: Layer, route: *Route) void {
    const from = a.box.center();
    const to = b.box.center();
    const via = route.label.x;
    var y0: f32 = undefined;
    var y1: f32 = undefined;
    if (route.outside) {
        y0 = if (route.exit == 0) from.y else start.top + start.height + route.exit;
        y1 = if (route.entry == 0) to.y else end.top - route.entry;
    } else {
        y0 = start.top + start.height + start.after + lead + (a.out_track orelse 0);
        y1 = end.top - end.before - lead - (b.in_track orelse 0);
    }
    if (route.outside and route.exit == 0) {
        route.add(if (via < 0) a.box.x else a.box.x + a.box.w, from.y);
    } else {
        route.add(from.x, a.box.y + a.box.h);
        route.add(from.x, y0);
    }
    route.add(via, y0);
    route.add(via, y1);
    if (route.outside and route.entry == 0) {
        route.add(if (via < 0) b.box.x else b.box.x + b.box.w, to.y);
    } else {
        route.add(to.x, y1);
        route.add(to.x, b.box.y);
    }
}
