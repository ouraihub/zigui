//! LSP annotations and same-document edits. Commands are never executed here.
const std = @import("std");
const rpc = @import("../protocol/protocol.zig");
const State = @import("autocode_language_contract").State;
const Allocator = std.mem.Allocator;
const get = rpc.get;
const limit = 128;

pub fn capabilities(payload: rpc.Value) std.EnumSet(State.AssistKind) {
    const caps = get(payload, "capabilities") orelse return .{};
    var supported: std.EnumSet(State.AssistKind) = .{};
    const names = .{
        .hoverProvider,             .signatureHelpProvider,      .completionProvider,         .inlayHintProvider,
        .codeLensProvider,          .colorProvider,              .documentFormattingProvider, .codeActionProvider,
        .documentHighlightProvider, .linkedEditingRangeProvider, .foldingRangeProvider,       .documentSymbolProvider,
        .semanticTokensProvider,    .diagnosticProvider,
    };
    inline for (std.enums.values(State.AssistKind), names) |kind, name| {
        if (get(caps, @tagName(name))) |value| {
            if (value == .object or (value == .bool and value.bool)) supported.insert(kind);
        }
    }
    return supported;
}

fn point(v: ?rpc.Value) ?State.Position {
    const p = rpc.position(v orelse return null) orelse return null;
    return .{ .line = p.line, .character = p.character };
}

fn span(v: ?rpc.Value) ?State.Range {
    const r = rpc.range(v orelse return null) orelse return null;
    return .{ .start = .{ .line = r.start.line, .character = r.start.character }, .end = .{ .line = r.end.line, .character = r.end.character } };
}

fn channel(v: ?rpc.Value) ?f32 {
    const n: f64 = switch (v orelse return null) {
        .float => |x| x,
        .integer => |x| @floatFromInt(x),
        else => return null,
    };
    return if (std.math.isFinite(n) and n >= 0 and n <= 1) @floatCast(n) else null;
}

fn label(a: Allocator, v: rpc.Value) ![]const u8 {
    if (rpc.string(v)) |s| return a.dupe(u8, rpc.textPrefix(s, 256));
    if (v != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (v.array.items[0..@min(32, v.array.items.len)]) |part| {
        const s = rpc.string(get(part, "value")) orelse continue;
        try out.appendSlice(a, rpc.textPrefix(s, 256 - out.items.len));
    }
    return out.items;
}

pub fn annotations(a: Allocator, kind: State.AssistKind, value: rpc.Value) ![]const State.Annotation {
    if (value != .array) return &.{};
    var out: std.ArrayList(State.Annotation) = .empty;
    for (value.array.items[0..@min(limit, value.array.items.len)]) |v| {
        const item: State.Annotation = switch (kind) {
            .hints => blk: {
                const p = point(get(v, "position")) orelse continue;
                const text = try label(a, get(v, "label") orelse continue);
                if (text.len == 0) continue;
                break :blk .{ .range = .{ .start = p, .end = p }, .text = text, .hint = switch (rpc.integer(get(v, "kind")) orelse 0) {
                    1 => .type,
                    2 => .parameter,
                    else => .other,
                } };
            },
            .lenses => .{
                .range = span(get(v, "range")) orelse continue,
                .text = try label(a, get(get(v, "command") orelse continue, "title") orelse continue),
            },
            .colors => blk: {
                const color = get(v, "color") orelse continue;
                break :blk .{ .range = span(get(v, "range")) orelse continue, .color = .{
                    channel(get(color, "red")) orelse continue,
                    channel(get(color, "green")) orelse continue,
                    channel(get(color, "blue")) orelse continue,
                    channel(get(color, "alpha")) orelse continue,
                } };
            },
            else => unreachable,
        };
        try out.append(a, item);
    }
    return out.items;
}

pub fn textEdits(a: Allocator, value: rpc.Value) !?[]const State.TextEdit {
    if (value != .array or value.array.items.len > 4096) return null;
    const out = try a.alloc(State.TextEdit, value.array.items.len);
    var total: usize = 0;
    for (out, value.array.items) |*entry, v| {
        const s = rpc.string(get(v, "newText")) orelse return null;
        if (s.len > 256 * 1024 - total or std.mem.indexOfScalar(u8, s, 0) != null) return null;
        total += s.len;
        entry.* = .{ .range = span(get(v, "range")) orelse return null, .text = try a.dupe(u8, s) };
    }
    return out;
}

pub fn actions(a: Allocator, value: rpc.Value) ![]const State.CodeAction {
    if (value != .array) return &.{};
    var out: std.ArrayList(State.CodeAction) = .empty;
    for (value.array.items[0..@min(16, value.array.items.len)]) |v| {
        if (get(v, "disabled") != null or get(v, "command") != null) continue;
        const title = rpc.string(get(v, "title")) orelse continue;
        const edit = get(v, "edit") orelse continue;
        if (get(edit, "documentChanges") != null) continue;
        const changes = get(edit, "changes") orelse continue;
        if (changes != .object or changes.object.count() != 1) continue;
        const uri = changes.object.keys()[0];
        if (uri.len == 0 or uri.len > rpc.max_uri_bytes) continue;
        const edits = (try textEdits(a, changes.object.values()[0])) orelse continue;
        if (edits.len == 0) continue;
        try out.append(a, .{ .title = try a.dupe(u8, rpc.textPrefix(title, 256)), .uri = try a.dupe(u8, uri), .edits = edits });
    }
    return out.items;
}

test "code actions reject commands, file operations and edits to multiple documents" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(rpc.Value, a,
        \\[{"title":"run","command":"server.run"},
        \\ {"title":"rename","edit":{"documentChanges":[{"kind":"rename"}]}},
        \\ {"title":"multi","edit":{"changes":{"file:///a":[],"file:///b":[]}}},
        \\ {"title":"fix","edit":{"changes":{"file:///a":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"newText":"x"}]}}}]
    , .{});
    const decoded = try actions(a, value);
    try t.expectEqual(@as(usize, 1), decoded.len);
    try t.expectEqualStrings("fix", decoded[0].title);
    try t.expectEqualStrings("x", decoded[0].edits[0].text);
}
