const std = @import("std");
const Writer = std.Io.Writer;

/// Nodes are emitted tree-first. Edges follow each source's registration order,
/// grouping fixed transitions, decisions and ignored triggers as in Stateless.
pub fn Graph(comptime S: type) type {
    const Index = std.enums.EnumIndexer(S);
    return struct {
        const Self = @This();
        order: [Index.count]S = undefined,
        len: usize = 0,
        parents: [Index.count]bool = @splat(false),
        pub fn init(d: anytype) Self {
            var g: Self = .{};
            for (std.enums.values(S)) |s| {
                if (d.node(s).parent) |p| g.parents[Index.indexOf(p)] = true;
            }
            for ([_]bool{ true, false }) |clusters| {
                for (std.enums.values(S)) |s| {
                    const node = d.node(s);
                    if (node.parent != null or (!node.configured and s != d.initial)) continue;
                    if (g.cluster(s) == clusters) g.add(d, s);
                }
            }
            return g;
        }
        fn add(self: *Self, d: anytype, s: S) void {
            self.order[self.len] = s;
            self.len += 1;
            if (self.cluster(s)) {
                for (std.enums.values(S)) |child| {
                    if (d.node(child).parent == s) self.add(d, child);
                }
            }
        }
        pub fn states(self: *const Self) []const S {
            return self.order[0..self.len];
        }
        pub fn cluster(self: *const Self, s: S) bool {
            return self.parents[Index.indexOf(s)];
        }
    };
}

fn nextDecision(renderer: anytype, previous: usize) usize {
    var id = previous + 1;
    var buf: [32]u8 = undefined;
    while (true) : (id += 1) {
        // "Decision" plus a decimal usize fits the buffer on all supported targets.
        const name = std.fmt.bufPrint(&buf, "Decision{d}", .{id}) catch unreachable;
        if (!renderer.contains(name)) return id;
    }
}

pub fn transitions(d: anytype, renderer: anytype) Writer.Error!void {
    const S = @TypeOf(d.initial);
    const rules = d.rules();
    var decision: usize = 0;
    for (std.enums.values(S)) |s| {
        var next = d.node(s).first;
        while (next) |i| : (next = rules[i].next) {
            const rule = &rules[i];
            if (rule.effect != .dynamic) continue;
            decision = nextDecision(renderer, decision);
            try renderer.decision(decision, rule.label());
        }
    }
    decision = 0;
    for (std.enums.values(S)) |s| {
        const node = d.node(s);
        if (node.initial_child) |child| try renderer.initialChild(s, child);
        for (0..3) |phase| {
            var next = node.first;
            while (next) |i| : (next = rules[i].next) {
                const r = &rules[i];
                const group: usize = switch (r.effect) {
                    .dynamic => 1,
                    .ignore => 2,
                    else => 0,
                };
                if (group != phase) continue;
                if (r.effect == .dynamic) decision = nextDecision(renderer, decision);
                try renderer.edge(d, r, decision, null);
                for (r.destinations, 0..) |_, j| try renderer.edge(d, r, decision, j);
            }
        }
    }
}

pub fn label(
    d: anytype,
    r: anytype,
    dest: ?usize,
    w: *Writer,
    comptime escape: anytype,
) Writer.Error!void {
    try escape(w, @tagName(r.trigger));
    const target = if (dest) |j| r.destinations[j].state else switch (r.effect) {
        .external => |s| s,
        .reentry => r.from,
        else => null,
    };
    if (target) |s| {
        var cursor = d.node(s).enter;
        var first = true;
        const hooks = d.hooks.items();
        while (cursor) |i| : (cursor = hooks[i].next) {
            const hook = &hooks[i];
            if (hook.trigger) |tag| {
                if (tag != r.trigger) continue;
            } else if (r.effect != .reentry) continue;
            try w.writeAll(if (first) " / " else ", ");
            try escape(w, hook.label());
            first = false;
        }
    }
    if (dest) |j| {
        try bracket(w, r.destinations[j].criterion, escape);
        return;
    }
    for (0..r.guardCount()) |i| try bracket(w, r.guardAt(i).label(), escape);
    if (r.effect == .internal) try bracket(w, r.label(), escape);
}

fn bracket(w: *Writer, text: []const u8, comptime escape: anytype) Writer.Error!void {
    try w.writeAll(" [");
    try escape(w, text);
    try w.writeByte(']');
}
