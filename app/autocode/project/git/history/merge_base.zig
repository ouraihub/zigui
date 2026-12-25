//! Exact merge bases for bounded, unmodified local commit graphs.
const std = @import("std");
const git = @import("../repository.zig");
const objects = @import("objects.zig");
const Directory = @import("../../links.zig").Directory;
const Oid = objects.Oid;
const Error = objects.Error;
const Dir = std.Io.Dir;

const Node = struct {
    parents: [objects.max_parents]usize = undefined,
    nparents: usize = 0,
    children: usize = 0,
    sides: u2 = 0,
    below_common: bool = false,
};
const Graph = std.AutoArrayHashMapUnmanaged(Oid, Node);

pub fn find(store: *objects.Store, head: Oid, tip: Oid) Error!?Oid {
    var graph = try walk(store, head, tip);
    defer graph.deinit(store.a);
    var base: ?Oid = null;
    for (graph.keys(), graph.values()) |oid, node| {
        if (node.sides != 3 or node.below_common) continue;
        if (base != null) return error.Unsupported; // Criss-cross: no unique base.
        base = oid;
    }
    return base;
}

pub fn divergence(store: *objects.Store, arena: std.mem.Allocator, head: Oid, tip: Oid) Error!@import("autocode_project_contract").git_remote.Divergence {
    if (std.mem.eql(u8, &head, &tip)) {
        try objects.check(store.cancel);
        return .{};
    }
    var graph = try walk(store, head, tip);
    defer graph.deinit(store.a);
    var ahead: std.ArrayList(Oid) = .empty;
    defer ahead.deinit(store.a);
    var behind: usize = 0;
    for (graph.keys(), graph.values()) |oid, node| {
        try objects.check(store.cancel);
        switch (node.sides) {
            1 => try ahead.append(store.a, oid),
            2 => behind += 1,
            else => {},
        }
    }
    return .{ .ahead = try arena.dupe(Oid, ahead.items), .behind = behind };
}

fn walk(store: *objects.Store, head: Oid, tip: Oid) Error!Graph {
    try checkLayout(store);
    const a = store.a;
    const limit = store.reads_left;
    var graph: Graph = .empty;
    errdefer graph.deinit(a);
    const left = try add(&graph, a, limit, head);
    const right = try add(&graph, a, limit, tip);
    graph.values()[left].sides |= 1;
    graph.values()[right].sides |= 2;

    // ponytail: require complete reachable history within the object budget.
    // A missing edge might hide a better base or another incomparable candidate.
    var i: usize = 0;
    while (i < graph.count()) : (i += 1) {
        var ids: [objects.max_parents]Oid = undefined;
        const parents = try store.commitParents(graph.keys()[i], &ids);
        for (parents, 0..) |oid, j| {
            const parent = try add(&graph, a, limit, oid);
            graph.values()[i].parents[j] = parent;
            graph.values()[parent].children += 1;
        }
        graph.values()[i].nparents = parents.len;
    }

    const nodes = graph.values();
    var queue: std.ArrayList(usize) = try .initCapacity(a, nodes.len);
    defer queue.deinit(a);
    for (nodes, 0..) |node, index| {
        if (node.children == 0) queue.appendAssumeCapacity(index);
    }

    // Propagate reachability in child-before-parent order. A common ancestor
    // reached from any newer common ancestor is not a best merge base.
    i = 0;
    while (i < queue.items.len) : (i += 1) {
        try objects.check(store.cancel);
        const index = queue.items[i];
        const node = &nodes[index];
        const common = node.sides == 3;
        for (node.parents[0..node.nparents]) |parent| {
            const next = &nodes[parent];
            next.sides |= node.sides;
            next.below_common = next.below_common or node.below_common or common;
            next.children -= 1;
            if (next.children == 0) queue.appendAssumeCapacity(parent);
        }
    }
    if (i != nodes.len) return error.Invalid;
    return graph;
}

fn add(graph: *Graph, a: std.mem.Allocator, limit: usize, oid: Oid) Error!usize {
    if (graph.getIndex(oid)) |index| return index;
    if (graph.count() == limit) return error.TooLarge;
    const entry = try graph.getOrPut(a, oid);
    entry.value_ptr.* = .{};
    return entry.index;
}

fn openOptional(store: *objects.Store, dir: Dir, name: []const u8, iterate: bool) Error!?Dir {
    return (Directory.open(store.io, dir, name, iterate) catch |err|
        return if (err == error.FileNotFound) null else error.Unsupported).dir;
}

fn requireAbsent(store: *objects.Store, dir: Dir, name: []const u8) Error!void {
    if (dir.statFile(store.io, name, .{ .follow_symlinks = false })) |_| return error.Unsupported else |err| {
        if (err != error.FileNotFound) return error.ReadFailed;
    }
}

fn checkLayout(store: *objects.Store) Error!void {
    try objects.check(store.cancel);
    // These features can change parent relationships without changing object IDs.
    try requireAbsent(store, store.dir, "shallow");
    if (try openOptional(store, store.dir, "info", false)) |info| {
        defer info.close(store.io);
        try requireAbsent(store, info, "grafts");
    }
    if (try openOptional(store, store.dir, "refs", false)) |refs| {
        defer refs.close(store.io);
        if (try openOptional(store, refs, "replace", true)) |replace| {
            defer replace.close(store.io);
            var it = replace.iterate();
            if ((it.next(store.io) catch return error.ReadFailed) != null) return error.Unsupported;
        }
    }
    const packed_refs = try git.readOptional(store.a, store.io, store.dir, "packed-refs", 2 * 1024 * 1024) orelse return;
    defer store.a.free(packed_refs);
    var lines = std.mem.splitScalar(u8, packed_refs, '\n');
    while (lines.next()) |raw| {
        try objects.check(store.cancel);
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse return error.Invalid;
        if (std.mem.startsWith(u8, line[space + 1 ..], "refs/replace/")) return error.Unsupported;
    }
}
