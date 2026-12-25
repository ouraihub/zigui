//! Bounded decoders for same-document language-service results.
const std = @import("std");
const rpc = @import("../protocol/protocol.zig");
const State = @import("autocode_language_contract").State;
const Allocator = std.mem.Allocator;
const get = rpc.get;
const max_ranges = 128;

pub const token_types = [_][]const u8{ "namespace", "type", "class", "enum", "interface", "struct", "typeParameter", "parameter", "variable", "property", "enumMember", "event", "function", "method", "macro", "keyword", "modifier", "comment", "string", "number", "regexp", "operator", "decorator" };
pub const Legend = struct {
    types: [128]State.TokenKind = undefined,
    len: usize = 0,

    pub fn init(provider: rpc.Value) Legend {
        const full = get(provider, "full") orelse return .{};
        if (full != .object and !(full == .bool and full.bool)) return .{};
        const legend = get(provider, "legend") orelse return .{};
        const types = array(get(legend, "tokenTypes"));
        if (types.len > 128) return .{};
        var out: Legend = .{ .len = types.len };
        for (types, out.types[0..out.len]) |v, *kind| kind.* = tokenKind(rpc.string(v) orelse return .{});
        return out;
    }
};

fn tokenKind(name: []const u8) State.TokenKind {
    const mapping = .{
        .{ "namespace", .namespace }, .{ "class", .type },          .{ "enum", .type },       .{ "interface", .type }, .{ "struct", .type },
        .{ "typeParameter", .type },  .{ "enumMember", .property }, .{ "method", .function }, .{ "macro", .function }, .{ "regexp", .string },
    };
    inline for (mapping) |entry| if (std.mem.eql(u8, name, entry[0])) return entry[1];
    return std.meta.stringToEnum(State.TokenKind, name) orelse .other;
}

pub fn decode(a: Allocator, kind: State.AssistKind, payload: rpc.Value, legend: *const Legend) ![]const State.Annotation {
    switch (kind) {
        .semantic => return semantic(a, payload, legend),
        .symbols => {
            var out: std.ArrayList(State.Annotation) = .empty;
            try symbols(a, &out, array(payload), null, 0);
            return out.items;
        },
        .linked, .folds, .highlights => {},
        else => unreachable,
    }
    const linked = kind == .linked;
    // The editor only mirrors identifier edits it can validate locally; no server regex is executed.
    const items = if (linked) array(get(payload, "ranges")) else array(payload);
    if (linked and (items.len < 2 or items.len > 32)) return &.{};
    const out = try a.alloc(State.Annotation, @min(items.len, max_ranges));
    var used: usize = 0;
    for (items[0..out.len]) |item| {
        const range = if (linked) parseRange(item) else if (kind == .folds) folding(item) else parseRange(get(item, "range"));
        if (range) |r| {
            out[used] = .{ .range = r };
            used += 1;
        } else if (linked) return &.{};
    }
    return out[0..used];
}

fn array(value: ?rpc.Value) []const rpc.Value {
    const v = value orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn number(v: ?rpc.Value) ?u32 {
    const n = rpc.integer(v) orelse return null;
    return @as(u32, std.math.cast(u31, n) orelse return null);
}

fn parseRange(v: ?rpc.Value) ?State.Range {
    const r = rpc.range(v orelse return null) orelse return null;
    return .{ .start = .{ .line = r.start.line, .character = r.start.character }, .end = .{ .line = r.end.line, .character = r.end.character } };
}

fn folding(v: rpc.Value) ?State.Range {
    const start = number(get(v, "startLine")) orelse return null;
    const end = number(get(v, "endLine")) orelse return null;
    if (end <= start) return null;
    return .{ .start = .{ .line = start }, .end = .{ .line = end } };
}

fn symbols(a: Allocator, out: *std.ArrayList(State.Annotation), items: []const rpc.Value, parent: ?u8, depth: usize) Allocator.Error!void {
    // Accept DocumentSymbol, not SymbolInformation with a potentially foreign URI.
    if (depth >= 16) return;
    for (items[0..@min(items.len, State.max_document_symbols)]) |item| {
        const index = out.items.len;
        if (index == State.max_document_symbols) break;
        if (get(item, "location") != null or get(item, "uri") != null) continue;
        const raw = rpc.string(get(item, "name")) orelse continue;
        const selection = parseRange(get(item, "selectionRange")) orelse continue;
        const extent = parseRange(get(item, "range")) orelse continue;
        if (before(selection.start, extent.start) or before(extent.end, selection.end)) continue;
        const label = rpc.textPrefix(raw[0 .. std.mem.indexOfAny(u8, raw, "\x00\r\n") orelse raw.len], 192);
        if (label.len == 0) continue;
        try out.append(a, .{ .range = selection, .text = try a.dupe(u8, label), .symbol = .{ .parent = parent, .extent = extent } });
        try symbols(a, out, array(get(item, "children")), @intCast(index), depth + 1);
    }
}

fn before(a: State.Position, b: State.Position) bool {
    return a.line < b.line or (a.line == b.line and a.character < b.character);
}

fn semantic(a: Allocator, payload: rpc.Value, legend: *const Legend) Allocator.Error![]const State.Annotation {
    const data = array(get(payload, "data"));
    if (legend.len == 0 or data.len % 5 != 0 or data.len > 8192 * 5) return &.{};
    const out = try a.alloc(State.Annotation, data.len / 5);
    var line: u32 = 0;
    var column: u32 = 0;
    var previous_end: u32 = 0;
    for (out, 0..) |*item, i| {
        const group = data[i * 5 ..][0..5];
        const delta = number(group[0]) orelse return &.{};
        const offset = number(group[1]) orelse return &.{};
        const len = number(group[2]) orelse return &.{};
        const index = number(group[3]) orelse return &.{};
        if (len == 0 or index >= legend.len) return &.{};
        if (delta == 0) {
            column = std.math.add(u32, column, offset) catch return &.{};
            if (column < previous_end) return &.{};
        } else {
            line = std.math.add(u32, line, delta) catch return &.{};
            column = offset;
        }
        previous_end = std.math.add(u32, column, len) catch return &.{};
        item.* = .{ .range = .{ .start = .{ .line = line, .character = column }, .end = .{ .line = line, .character = previous_end } }, .semantic = legend.types[index] };
    }
    return out;
}

test "semantic tokens follow the server legend and reject overlapping wire offsets" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = std.json.parseFromSliceLeaky;
    const legend = Legend.init(try parse(rpc.Value, a, "{\"full\":true,\"legend\":{\"tokenTypes\":[\"method\",\"comment\"]}}", .{}));
    const data = try parse(rpc.Value, a, "{\"data\":[0,1,2,0,0,1,0,4,1,0]}", .{});
    const spans = try decode(a, .semantic, data, &legend);
    try std.testing.expectEqual(State.TokenKind.comment, spans[1].semantic.?);
    try std.testing.expectEqual(State.Position{ .line = 1, .character = 4 }, spans[1].range.end);
    const overlap = try parse(rpc.Value, a, "{\"data\":[0,1,2,0,0,0,1,4,1,0]}", .{});
    try std.testing.expectEqual(@as(usize, 0), (try decode(a, .semantic, overlap, &legend)).len);
}

test "document symbols retain same-document ancestry and both ranges" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const payload = try std.json.parseFromSliceLeaky(rpc.Value, a,
        \\[
        \\  {"name":"outer","range":{"start":{"line":0,"character":0},"end":{"line":2,"character":4}},
        \\   "selectionRange":{"start":{"line":0,"character":1},"end":{"line":0,"character":3}},"children":[
        \\    {"name":"foreign","location":{"uri":"file:///other.zig"},
        \\     "range":{"start":{"line":1,"character":0},"end":{"line":1,"character":5}},
        \\     "selectionRange":{"start":{"line":1,"character":2},"end":{"line":1,"character":4}}},
        \\    {"name":"invalid","range":{"start":{"line":1,"character":2},"end":{"line":1,"character":4}},
        \\     "selectionRange":{"start":{"line":1,"character":0},"end":{"line":1,"character":1}}},
        \\    {"name":"inner\nignored","range":{"start":{"line":1,"character":0},"end":{"line":1,"character":5}},
        \\     "selectionRange":{"start":{"line":1,"character":2},"end":{"line":1,"character":4}}}]},
        \\  {"name":"sibling","range":{"start":{"line":2,"character":0},"end":{"line":2,"character":4}},
        \\   "selectionRange":{"start":{"line":2,"character":0},"end":{"line":2,"character":4}}}
        \\]
    , .{});
    const items = try decode(a, .symbols, payload, &.{});
    try t.expectEqual(@as(usize, 3), items.len);
    try t.expectEqualStrings("outer", items[0].text);
    try t.expectEqualStrings("inner", items[1].text);
    try t.expectEqualStrings("sibling", items[2].text);
    try t.expectEqual(@as(?u8, null), items[0].symbol.?.parent);
    try t.expectEqual(@as(?u8, 0), items[1].symbol.?.parent);
    try t.expectEqual(@as(?u8, null), items[2].symbol.?.parent);
    try t.expectEqual(State.Position{ .line = 1, .character = 2 }, items[1].range.start);
    try t.expectEqual(State.Position{ .line = 1, .character = 0 }, items[1].symbol.?.extent.start);
    try t.expectEqual(State.Position{ .line = 2, .character = 4 }, items[0].symbol.?.extent.end);
}
