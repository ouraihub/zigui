//! Adapted from zigui/app/autocode/shell/editor/markdown_mermaid.zig.
//! Passive flowcharts only. Parse a whole fence or leave it to the literal code view.
const std = @import("std");
const Cursor = @import("parse_text.zig").Cursor;
const Text = []const u8;

pub const Direction = enum { TB, BT, LR, RL };
pub const Shape = enum { box, rounded, stadium, circle, diamond, cylinder };
pub const Node = struct { label: Text, shape: Shape, group: ?usize };
pub const Edge = struct {
    from: usize,
    to: usize,
    label: Text,
    arrow: bool,
    back: bool,
    dashed: bool,
    thick: bool,
};
pub const Graph = struct {
    direction: Direction,
    nodes: []const Node,
    edges: []const Edge,
    groups: []const Text,
};

pub const max_source_bytes = 32 * 1024;
pub const max_nodes = 64;
pub const max_edges = 128;

/// Invalid, unsupported or over-limit input and allocation failure all yield null.
/// Use an arena: reset it after use even on failure. The graph borrows the arena
/// and the original bytes; neither may change during use. Node indices stay
/// stable through forward references, shape changes, cycles and fan-out expansion.
pub fn parse(arena: std.mem.Allocator, bytes: Text) ?Graph {
    if (bytes.len > max_source_bytes or !std.unicode.utf8ValidateSlice(bytes)) return null;
    for (bytes) |c| {
        if ((c < ' ' and c != '\n' and c != '\r' and c != '\t') or c == 127) return null;
    }
    var parser = Parser{ .arena = arena };
    return parser.graph(bytes) catch null;
}

const Parser = struct {
    arena: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    groups: std.ArrayList(Text) = .empty,
    ids: [max_nodes]Text = undefined,
    group_ids: [max_nodes]Text = undefined,
    group: ?usize = null,

    fn graph(p: *Parser, bytes: Text) !Graph {
        var direction: ?Direction = null;
        var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
        while (lines.next()) |line| {
            var c = Cursor{ .rest = line, .arena = p.arena };
            c.space();
            while (c.rest.len > 0) {
                if (c.take("%%")) {
                    c.space();
                    if (c.take("{")) return error.Unsupported; // Mermaid directives
                    break;
                }
                if (direction == null) {
                    if (!c.keyword("flowchart") and !c.keyword("graph")) return error.Invalid;
                    const dir = try c.id();
                    direction = if (eq(dir, "TD")) .TB else std.meta.stringToEnum(Direction, dir) orelse
                        return error.Invalid;
                } else if (c.keyword("subgraph")) {
                    try p.openGroup(&c);
                } else if (c.keyword("end")) {
                    const group = p.group orelse return error.Invalid;
                    for (p.nodes.items) |node| {
                        if (node.group == group) break;
                    } else return error.Invalid;
                    p.group = null;
                } else {
                    try p.chain(&c);
                }
                c.space();
                if (c.take(";")) c.space() else if (!c.done()) return error.Invalid;
            }
        }
        if (p.group != null or p.nodes.items.len == 0) return error.Invalid;
        return .{
            .direction = direction orelse return error.Invalid,
            .nodes = p.nodes.items,
            .edges = p.edges.items,
            .groups = p.groups.items,
        };
    }

    fn openGroup(p: *Parser, c: *Cursor) !void {
        if (p.group != null or p.groups.items.len == max_nodes) return error.Unsupported;
        var id: Text = "";
        var title: Text = undefined;
        if (c.quoted()) {
            title = try c.quote();
        } else {
            const start = c.rest;
            id = try c.id();
            c.space();
            if (c.take("[")) {
                title = try c.enclosed("]");
            } else {
                // A multi-word bare title has no separate group identifier.
                while (!c.done()) {
                    _ = try c.id();
                    id = "";
                    c.space();
                }
                title = std.mem.trimEnd(u8, start[0 .. start.len - c.rest.len], " \t");
                if (title.len > 2048) return error.TooLarge;
            }
        }
        if (id.len != 0 and (lookup(p.ids[0..p.nodes.items.len], id) != null or
            lookup(p.group_ids[0..p.groups.items.len], id) != null)) return error.Invalid;
        p.group = p.groups.items.len;
        p.group_ids[p.groups.items.len] = id;
        try p.groups.append(p.arena, title);
    }

    fn chain(p: *Parser, c: *Cursor) !void {
        // Alternate the two endpoint lists: A & B --> C & D --> E connects each
        // adjacent pair of lists, not A and B directly to E.
        var lists: [2][max_nodes]usize = undefined;
        var side: usize = 0;
        var left = try p.endpoints(c, &lists[side]);
        while (!c.done()) {
            var edge = try link(c);
            side = 1 - side;
            const right = try p.endpoints(c, &lists[side]);
            if (left.len * right.len > max_edges - p.edges.items.len) return error.TooLarge;
            for (left) |from| {
                for (right) |to| {
                    edge.from = from;
                    edge.to = to;
                    try p.edges.append(p.arena, edge);
                }
            }
            left = right;
        }
    }

    fn endpoints(p: *Parser, c: *Cursor, list: *[max_nodes]usize) ![]const usize {
        var n: usize = 0;
        while (true) {
            if (n == list.len) return error.TooLarge;
            list[n] = try p.readNode(c);
            n += 1;
            c.space();
            if (!c.take("&")) return list[0..n];
            c.space();
        }
    }

    fn readNode(p: *Parser, c: *Cursor) !usize {
        const id = try c.id();
        const reserved = [_]Text{
            "click",    "style",     "class", "classDef", "linkStyle", "direction", "subgraph",
            "end",      "flowchart", "graph", "href",     "call",      "callback",  "accTitle",
            "accDescr",
        };
        for (reserved) |word| if (eq(id, word)) return error.Unsupported;
        // Edges to a subgraph are not edges to an implicitly created box.
        if (lookup(p.group_ids[0..p.groups.items.len], id) != null) return error.Unsupported;
        const index = lookup(p.ids[0..p.nodes.items.len], id) orelse blk: {
            const i = p.nodes.items.len;
            if (i == max_nodes) return error.TooLarge;
            p.ids[i] = id;
            try p.nodes.append(p.arena, .{ .label = id, .shape = .box, .group = p.group });
            break :blk i;
        };
        const node = &p.nodes.items[index];
        if (node.group == null) node.group = p.group;
        c.space();
        const shapes = [_]struct { Text, Text, Shape }{
            .{ "([", "])", .stadium }, .{ "((", "))", .circle }, .{ "[(", ")]", .cylinder },
            .{ "[", "]", .box },       .{ "(", ")", .rounded },  .{ "{", "}", .diamond },
        };
        for (shapes) |shape| {
            if (!c.take(shape[0])) continue;
            if (p.group != null and node.group != p.group) return error.Unsupported;
            if (shape[2] == .box and (c.starts("/") or c.starts("\\"))) return error.Unsupported;
            node.label = try c.enclosed(shape[1]);
            node.shape = shape[2];
            break;
        }
        return index;
    }
};

fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

fn lookup(ids: []const Text, id: Text) ?usize {
    for (ids, 0..) |key, i| if (eq(key, id)) return i;
    return null;
}

fn link(c: *Cursor) !Edge {
    const back = c.take("<");
    const thick = c.take("==");
    const dashed = !thick and c.take("-.");
    if (!thick and !dashed and !c.take("--")) return error.Invalid;
    // Never swallow an unsupported cross/circle endpoint into the text of
    // the next link, e.g. A --x B --> C.
    if (c.starts("x") or c.starts("o")) return error.Unsupported;
    var label: Text = "";
    const extra: Text = if (thick) "=" else "-";
    if (!c.starts(extra) and !c.starts(if (dashed) "." else ">")) {
        const tail: Text = if (thick) "==" else if (dashed) ".-" else "--";
        c.space();
        label = if (c.quoted()) try c.quote() else try c.inlineLabel(tail);
        c.space();
        if (!c.take(tail)) return error.Invalid;
    } else if (dashed) {
        while (c.take(".")) {}
        if (!c.take("-")) return error.Invalid;
    }
    // Dotted links already include the closing dash. For other styles a
    // headless link needs at least three shaft bytes.
    if (!dashed and !c.starts(">")) {
        if (!c.take(extra)) return error.Invalid;
        while (c.take(extra)) {}
    }
    const arrow = c.take(">");
    if (back and !arrow) return error.Unsupported;
    if (!arrow and (c.starts("o") or c.starts("x"))) return error.Unsupported;
    c.space();
    if (label.len == 0 and c.take("|")) {
        label = try c.enclosed("|");
        c.space();
    }
    return .{
        .from = undefined,
        .to = undefined,
        .label = label,
        .arrow = arrow,
        .back = back,
        .dashed = dashed,
        .thick = thick,
    };
}
