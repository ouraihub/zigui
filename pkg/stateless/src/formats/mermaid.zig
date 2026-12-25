const std = @import("std");
const Writer = std.Io.Writer;
const graph = @import("graph.zig");
const Direction = @import("../model/types.zig").MermaidDirection;

const reserved = [_][]const u8{
    "accDescr", "accTitle", "class", "classDef", "click",        "default",
    "href",     "note",     "scale", "state",    "stateDiagram", "style",
};
fn reservedName(name: []const u8) bool {
    for (reserved) |word| if (std.ascii.eqlIgnoreCase(name, word)) return true;
    return false;
}
fn escape(w: *Writer, text: []const u8) Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\r' => {
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            try w.writeAll("<br/>");
        },
        '\n' => try w.writeAll("<br/>"),
        '#' => try w.writeAll("#35;"),
        '&' => try w.writeAll("#amp;"),
        '<' => try w.writeAll("#lt;"),
        '>' => try w.writeAll("#gt;"),
        ':' => try w.writeAll("#58;"),
        '%' => try w.writeAll("#37;"),
        ';' => try w.writeAll("#59;"),
        else => try w.writeByte(text[i]),
    };
}

// The alias root is known at compile time. Only collisions depend on configured states.
fn root(comptime raw: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: [raw.len]u8 = undefined;
        var n: usize = 0;
        for (raw) |c| {
            if (std.ascii.isWhitespace(c) or std.mem.findScalar(u8, ":-%#;\"{}[]<>&", c) != null)
                continue;
            out[n] = c;
            n += 1;
        }
        if (n == 0) return "StateAlias";
        const bytes = out[0..n].*;
        return &bytes;
    }
}
fn Renderer(comptime S: type) type {
    const Index = std.enums.EnumIndexer(S);
    const width = comptime blk: {
        var max: usize = "StateAlias".len;
        for (@typeInfo(S).@"enum".field_names) |name| max = @max(max, name.len);
        break :blk max + 1 + std.fmt.count("{d}", .{Index.count + 1});
    };
    return struct {
        const Self = @This();
        w: *Writer,
        layout: *const graph.Graph(S),
        aliases: [Index.count][]const u8 = undefined,
        storage: [Index.count][width]u8 = undefined,

        fn name(self: *const Self, s: S) []const u8 {
            return self.aliases[Index.indexOf(s)];
        }
        fn occupied(self: *const Self, candidate: []const u8, before: usize) bool {
            if (reservedName(candidate)) return true;
            for (self.layout.states(), 0..) |s, i| {
                if (std.mem.eql(u8, candidate, @tagName(s))) return true;
                if (i < before and std.mem.eql(u8, candidate, self.name(s))) return true;
            }
            return false;
        }
        fn alias(self: *Self, s: S, i: usize) Writer.Error!void {
            const raw = @tagName(s);
            const base = switch (s) {
                inline else => |value| comptime root(@tagName(value)),
            };
            const index = Index.indexOf(s);
            if (base.len == raw.len and !reservedName(raw) and std.mem.eql(u8, base, raw)) {
                self.aliases[index] = raw;
                return;
            }
            var candidate = base;
            var suffix: usize = 0;
            while (self.occupied(candidate, i)) {
                suffix += 1;
                // At most one conflicting name per state, plus one reserved word.
                candidate = std.fmt.bufPrint(&self.storage[index], "{s}_{d}", .{
                    base, suffix,
                }) catch unreachable;
            }
            self.aliases[index] = candidate;
            try self.w.print("\n\t{s} : ", .{candidate});
            try escape(self.w, raw);
        }
        fn indent(self: *const Self, depth: usize) Writer.Error!void {
            try self.w.writeByte('\n');
            for (0..depth) |_| try self.w.writeByte('\t');
        }
        fn cluster(self: *const Self, d: anytype, s: S, depth: usize) Writer.Error!void {
            try self.indent(depth);
            try self.w.print("state {s} {{", .{self.name(s)});
            for (self.layout.states()) |child| {
                if (d.node(child).parent != s) continue;
                if (self.layout.cluster(child)) {
                    try self.cluster(d, child, depth + 1);
                } else {
                    try self.indent(depth + 1);
                    try self.w.writeAll(self.name(child));
                }
            }
            try self.indent(depth);
            try self.w.writeByte('}');
        }
        pub fn contains(self: *const Self, id: []const u8) bool {
            for (self.layout.states()) |s| if (std.mem.eql(u8, self.name(s), id)) return true;
            return false;
        }
        pub fn decision(self: *const Self, id: usize, _: []const u8) Writer.Error!void {
            try self.w.print("\n\tstate Decision{d} <<choice>>", .{id});
        }
        pub fn initialChild(self: *const Self, from: S, to: S) Writer.Error!void {
            try self.w.print("\n\t{s} --> {s} : initial", .{ self.name(from), self.name(to) });
        }
        pub fn edge(
            self: *const Self,
            d: anytype,
            rule: anytype,
            id: usize,
            dest: ?usize,
        ) Writer.Error!void {
            const w = self.w;
            if (dest) |j| {
                const target = self.name(rule.destinations[j].state);
                try w.print("\n\tDecision{d} --> {s}", .{ id, target });
            } else {
                try w.print("\n\t{s} --> ", .{self.name(rule.from)});
                switch (rule.effect) {
                    .dynamic => try w.print("Decision{d}", .{id}),
                    .external => |s| try w.writeAll(self.name(s)),
                    else => try w.writeAll(self.name(rule.from)),
                }
            }
            try w.writeAll(" : ");
            try graph.label(d, rule, dest, w, escape);
        }
    };
}

pub fn write(d: anytype, w: *Writer, direction: ?Direction) Writer.Error!void {
    const S = @TypeOf(d.initial);
    const layout = graph.Graph(S).init(d);
    var r: Renderer(S) = .{ .w = w, .layout = &layout };
    try w.writeAll("stateDiagram-v2");
    if (direction) |dir| try w.print("\n\tdirection {s}", .{@tagName(dir)});
    for (layout.states(), 0..) |s, i| try r.alias(s, i);
    for (layout.states()) |s| {
        if (layout.cluster(s) and d.node(s).parent == null) try r.cluster(d, s, 1);
    }
    try graph.transitions(d, &r);
    try w.print("\n[*] --> {s}", .{r.name(d.initial)});
}
