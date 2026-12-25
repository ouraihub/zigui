const std = @import("std");
const Writer = std.Io.Writer;
const graph = @import("graph.zig");

fn escape(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |c| switch (c) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        else => try w.writeByte(c),
    };
}
fn quoted(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    try escape(w, text);
    try w.writeByte('"');
}
fn nodeLabel(d: anytype, w: *Writer, s: @TypeOf(d.initial), cluster: bool) Writer.Error!void {
    try escape(w, @tagName(s));
    const hooks = d.hooks.items();
    var first = true;
    for ([_]?usize{ d.node(s).enter, d.node(s).exit }, 0..) |head, phase| {
        var cursor = head;
        while (cursor) |i| : (cursor = hooks[i].next) {
            const hook = &hooks[i];
            if (hook.trigger != null) continue;
            if (first) {
                try w.writeAll(if (cluster) "\\n----------\\n" else "|");
            } else try w.writeAll("\\n");
            first = false;
            try w.writeAll(if (phase == 0) "entry / " else "exit / ");
            try escape(w, hook.label());
        }
    }
}
fn Renderer(comptime S: type) type {
    return struct {
        const Self = @This();
        w: *Writer,
        layout: *const graph.Graph(S),

        fn state(self: Self, d: anytype, s: S) Writer.Error!void {
            const w = self.w;
            if (!self.layout.cluster(s)) {
                try quoted(w, @tagName(s));
                try w.writeAll(" [label=\"");
                try nodeLabel(d, w, s, false);
                return w.writeAll("\"];\n");
            }
            try w.writeAll("\nsubgraph \"cluster");
            try escape(w, @tagName(s));
            try w.writeAll("\"\n\t{\n\tlabel = \"");
            try nodeLabel(d, w, s, true);
            try w.writeAll("\"\n");
            for (self.layout.states()) |child| {
                if (d.node(child).parent == s) try self.state(d, child);
            }
            try w.writeAll("}\n");
        }
        pub fn contains(self: Self, id: []const u8) bool {
            for (self.layout.states()) |s| if (std.mem.eql(u8, @tagName(s), id)) return true;
            return false;
        }
        pub fn decision(self: Self, id: usize, name: []const u8) Writer.Error!void {
            try self.w.print("\"Decision{d}\" [shape = \"diamond\", label = ", .{id});
            try quoted(self.w, name);
            try self.w.writeAll("];\n");
        }
        pub fn initialChild(self: Self, from: S, to: S) Writer.Error!void {
            try self.w.writeByte('\n');
            try quoted(self.w, @tagName(from));
            try self.w.writeAll(" -> ");
            try quoted(self.w, @tagName(to));
            try self.w.writeAll(" [style=\"dashed\", label=\"initial\"];");
        }
        pub fn edge(self: Self, d: anytype, r: anytype, id: usize, dest: ?usize) Writer.Error!void {
            const w = self.w;
            try w.writeByte('\n');
            if (dest) |j| {
                try w.print("\"Decision{d}\" -> ", .{id});
                try quoted(w, @tagName(r.destinations[j].state));
            } else {
                try quoted(w, @tagName(r.from));
                try w.writeAll(" -> ");
                switch (r.effect) {
                    .dynamic => try w.print("\"Decision{d}\"", .{id}),
                    .external => |to| try quoted(w, @tagName(to)),
                    else => try quoted(w, @tagName(r.from)),
                }
            }
            try w.writeAll(" [style=\"solid\", label=\"");
            try graph.label(d, r, dest, w, escape);
            try w.writeAll("\"];");
        }
    };
}

pub fn write(d: anytype, w: *Writer) Writer.Error!void {
    const S = @TypeOf(d.initial);
    const layout = graph.Graph(S).init(d);
    const renderer: Renderer(S) = .{ .w = w, .layout = &layout };
    try w.writeAll("digraph {\ncompound=true;\nnode [shape=Mrecord]\nrankdir=\"LR\"\n");
    for (layout.states()) |s| {
        if (d.node(s).parent == null) try renderer.state(d, s);
    }
    try graph.transitions(d, renderer);
    var start: []const u8 = "init";
    var buf: [32]u8 = undefined;
    var i: usize = 1;
    while (renderer.contains(start)) : (i += 1) {
        // "init_" and a decimal usize fit in 32 bytes.
        start = std.fmt.bufPrint(&buf, "init_{d}", .{i}) catch unreachable;
    }
    try w.print("\n {s} [label=\"\", shape=point];\n {s} -> ", .{ start, start });
    try quoted(w, @tagName(d.initial));
    try w.writeAll("[style = \"solid\"]\n}");
}
