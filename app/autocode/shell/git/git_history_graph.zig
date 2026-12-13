//! Lane layout for descendants-before-parents local history.
const std = @import("std");
const ui = @import("zigui_ui");
const project = @import("autocode_project_contract");
const History = project.GitHistory;
const Oid = project.GitOid;

const Edge = struct { from: usize, to: usize };
const Row = struct { lane: usize, incoming: bool, edge_end: usize, missing_parent: bool };

pub const Graph = struct {
    rows: []const Row,
    edges: []const Edge,
    lanes: usize,

    // The allocator is the current frame's arena. Empty interior lanes are reused.
    pub fn init(a: std.mem.Allocator, commits: []const History.Commit) !Graph {
        var positions: std.AutoHashMapUnmanaged(Oid, usize) = .empty;
        defer positions.deinit(a);
        try positions.ensureTotalCapacity(a, @intCast(commits.len));
        for (commits, 0..) |commit, i| positions.putAssumeCapacity(commit.oid, i);
        var lanes: std.ArrayList(?Oid) = .empty;
        defer lanes.deinit(a);
        const rows = try a.alloc(Row, commits.len);
        var edges: std.ArrayList(Edge) = .empty;
        var widest: usize = 0;
        for (commits, rows, 0..) |commit, *row, i| {
            const incoming = laneFor(lanes.items, commit.oid);
            const node = incoming orelse try freeLane(a, &lanes);
            widest = @max(widest, node + 1);
            lanes.items[node] = null;
            for (lanes.items, 0..) |value, lane| {
                if (value != null) try edges.append(a, .{ .from = lane, .to = lane });
            }
            var missing = false;
            var used_node = false;
            for (commit.parents) |parent| {
                const parent_row = positions.get(parent) orelse {
                    missing = true;
                    continue;
                };
                if (parent_row <= i) {
                    missing = true;
                    continue;
                }
                const lane = laneFor(lanes.items, parent) orelse blk: {
                    const slot = if (!used_node) node else try freeLane(a, &lanes);
                    lanes.items[slot] = parent;
                    break :blk slot;
                };
                if (lane == node) used_node = true;
                try edges.append(a, .{ .from = node, .to = lane });
                widest = @max(widest, lane + 1);
            }
            row.* = .{ .lane = node, .incoming = incoming != null, .edge_end = edges.items.len, .missing_parent = missing };
        }
        return .{ .rows = rows, .edges = edges.items, .lanes = widest };
    }

    pub fn draw(self: Graph, c: *ui.Context, i: usize, width: f32, height: f32) void {
        const step = @min(15, width / @as(f32, @floatFromInt(@max(1, self.lanes))));
        const r = self.rows[i];
        const cv = ui.canvas(c, .{ .width = .{ .px = width }, .height = .{ .px = height }, .shrink = 0 });
        const mid = height / 2;
        const node: ui.Point = .{ .x = laneX(r.lane, step), .y = mid };
        const stroke: ui.Stroke = .{ .width = 1.25, .color = c.theme.muted };
        if (r.incoming) cv.line(.{ .x = node.x, .y = 0 }, node, stroke);
        for (self.rowEdges(i)) |edge| {
            const x = laneX(edge.to, step);
            if (edge.from == r.lane) {
                cv.line(node, .{ .x = x, .y = height }, stroke);
            } else {
                cv.line(.{ .x = x, .y = 0 }, .{ .x = x, .y = height }, stroke);
            }
        }
        if (r.missing_parent) cv.line(node, .{ .x = node.x, .y = height }, .{ .width = stroke.width, .color = stroke.color, .dash = .{ 2, 2 } });
        cv.circle(node, @min(3.25, step / 2), c.theme.accent);
    }

    fn rowEdges(self: Graph, i: usize) []const Edge {
        const start = if (i == 0) 0 else self.rows[i - 1].edge_end;
        return self.edges[start..self.rows[i].edge_end];
    }
};

fn laneX(lane: usize, step: f32) f32 {
    return (@as(f32, @floatFromInt(lane)) + 0.5) * step;
}

fn laneFor(lanes: []const ?Oid, oid: Oid) ?usize {
    for (lanes, 0..) |pending, i| if (pending) |value| {
        if (std.mem.eql(u8, &value, &oid)) return i;
    };
    return null;
}

fn freeLane(a: std.mem.Allocator, lanes: *std.ArrayList(?Oid)) !usize {
    for (lanes.items, 0..) |value, i| if (value == null) return i;
    try lanes.append(a, null);
    return lanes.items.len - 1;
}

test "Git graph connects merge parents and marks missing ancestors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ids: [5]Oid = .{ @splat(1), @splat(2), @splat(3), @splat(4), @splat(5) };
    const graph = try Graph.init(arena.allocator(), &.{
        .{ .oid = ids[0], .parents = &.{ ids[1], ids[2] }, .author = "", .timestamp = 0, .summary = "" },
        .{ .oid = ids[1], .parents = &.{ids[3]}, .author = "", .timestamp = 0, .summary = "" },
        .{ .oid = ids[2], .parents = &.{ ids[3], ids[4] }, .author = "", .timestamp = 0, .summary = "" },
        .{ .oid = ids[3], .parents = &.{}, .author = "", .timestamp = 0, .summary = "" },
    });
    try std.testing.expectEqual(@as(usize, 2), graph.lanes);
    try std.testing.expectEqualSlices(Edge, &.{ .{ .from = 0, .to = 0 }, .{ .from = 1, .to = 0 } }, graph.rowEdges(2));
    try std.testing.expect(graph.rows[2].missing_parent);
    try std.testing.expect(graph.rows[3].incoming);
}
