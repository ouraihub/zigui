//! Copy only the assistance fields the editor can display or insert safely.
const features = @import("features.zig");
const doc_edits = @import("annotations.zig");
const std = @import("std");
const rpc = @import("../protocol/protocol.zig");
const State = @import("autocode_language_contract").State;
const Allocator = std.mem.Allocator;
const get = rpc.get;
const string = rpc.string;

const max_text_bytes = 8 * 1024;
const max_hover_parts = 32;
const max_completions = 64;
const max_insert_bytes = 1024;
const max_label_bytes = 256;
const max_detail_bytes = 512;
const max_documentation_bytes = 1024;

pub fn decode(
    a: Allocator,
    request: State.AssistRequest,
    payload: rpc.Value,
    legend: *const features.Legend,
) !State.AssistResult {
    var result: State.AssistResult = .{ .request = request };
    switch (request.kind) {
        .hover => result.text = try hover(a, payload),
        .signature => result.text = try signature(a, payload),
        .completion => result.items = try completions(a, payload),
        .hints, .lenses, .colors => {
            result.annotations = try doc_edits.annotations(a, request.kind, payload);
        },
        .format => result.edits = try doc_edits.textEdits(a, payload),
        .actions => result.actions = try doc_edits.actions(a, payload),
        .highlights, .linked, .folds, .symbols, .semantic => {
            result.annotations = try features.decode(a, request.kind, payload, legend);
        },
        .pull => unreachable,
    }
    return result;
}

fn array(value: ?rpc.Value) []const rpc.Value {
    const v = value orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn content(value: ?rpc.Value, marked: bool) []const u8 {
    if (string(value)) |text| return text;
    const v = value orelse return "";
    if (string(get(v, "kind"))) |kind| {
        if (!std.mem.eql(u8, kind, "plaintext") and !std.mem.eql(u8, kind, "markdown")) return "";
    } else if (!marked or string(get(v, "language")) == null) return "";
    return string(get(v, "value")) orelse "";
}

fn display(text: []const u8, limit: usize) []const u8 {
    const prefix = rpc.textPrefix(text, limit);
    return prefix[0 .. std.mem.indexOfScalar(u8, prefix, 0) orelse prefix.len];
}

fn copyText(a: Allocator, text: []const u8) ![]const u8 {
    return if (text.len == 0) "" else try a.dupe(u8, text);
}

const Text = struct {
    const separator = "\n\n";
    parts: [max_hover_parts][]const u8 = undefined,
    len: usize = 0,
    bytes: usize = 0,

    fn append(self: *Text, text: []const u8) void {
        const sep = if (self.len == 0) 0 else separator.len;
        const part = display(text, max_text_bytes -| (self.bytes + sep));
        if (part.len == 0) return;
        self.parts[self.len] = part;
        self.len += 1;
        self.bytes += part.len + sep;
    }

    fn copy(self: *const Text, a: Allocator) ![]const u8 {
        return if (self.len == 0) "" else try std.mem.join(a, separator, self.parts[0..self.len]);
    }
};

fn hover(a: Allocator, payload: rpc.Value) ![]const u8 {
    const contents = get(payload, "contents") orelse return "";
    if (contents != .array) return copyText(a, display(content(contents, true), max_text_bytes));
    var text: Text = .{};
    const parts = contents.array.items;
    for (parts[0..@min(parts.len, max_hover_parts)]) |part| text.append(content(part, true));
    return text.copy(a);
}

fn signature(a: Allocator, payload: rpc.Value) ![]const u8 {
    const signatures = array(get(payload, "signatures"));
    if (signatures.len == 0) return "";
    const index = std.math.cast(usize, rpc.integer(get(payload, "activeSignature")) orelse 0) orelse 0;
    const active = signatures[if (index < signatures.len) index else 0];
    const label = string(get(active, "label")) orelse return "";
    if (label.len == 0) return "";
    var text: Text = .{};
    text.append(label);
    text.append(content(get(active, "documentation"), false));
    return text.copy(a);
}

fn field(value: rpc.Value, key: []const u8) ?rpc.Value {
    const v = get(value, key) orelse return null;
    return if (v == .null) null else v;
}

fn completions(a: Allocator, payload: rpc.Value) ![]const State.Completion {
    const items = if (payload == .array) payload.array.items else array(get(payload, "items"));
    const defaults = field(payload, "itemDefaults") orelse .null;
    // The editor only replaces its current token; a list-wide edit range can't be honored.
    if (items.len == 0 or field(defaults, "editRange") != null) return &.{};
    const inspected = items[0..@min(items.len, max_completions)];
    var out: []State.Completion = &.{};
    var count: usize = 0;
    for (inspected) |item| {
        const label = string(get(item, "label")) orelse continue;
        if (label.len == 0 or label.len > max_label_bytes or std.mem.indexOfScalar(u8, label, 0) != null) continue;
        // Don't fall back to a label or insertText when the server specified a different edit.
        if (field(item, "textEdit") != null or field(item, "textEditText") != null) continue;
        if (field(item, "additionalTextEdits")) |edits| {
            if (edits != .array or edits.array.items.len != 0) continue;
        }
        const format: rpc.Value = field(item, "insertTextFormat") orelse field(defaults, "insertTextFormat") orelse .{ .integer = 1 };
        if (rpc.integer(format) != 1) continue;
        const mode: rpc.Value = field(item, "insertTextMode") orelse field(defaults, "insertTextMode") orelse .{ .integer = 1 };
        if (rpc.integer(mode) != 1) continue;
        const insertion = field(item, "insertText");
        const insert = if (insertion) |v| string(v) orelse continue else label;
        // Truncating source text would change the edit. Commands are never copied.
        if (insert.len == 0 or insert.len > max_insert_bytes or std.mem.indexOfScalar(u8, insert, 0) != null) continue;
        if (out.len == 0) out = try a.alloc(State.Completion, inspected.len);
        const owned_label = try a.dupe(u8, label);
        const kind = rpc.integer(get(item, "kind"));
        out[count] = .{
            .label = owned_label,
            .insert = if (insertion != null) try a.dupe(u8, insert) else owned_label,
            .detail = try copyText(a, display(string(get(item, "detail")) orelse "", max_detail_bytes)),
            .documentation = try copyText(a, display(content(get(item, "documentation"), false), max_documentation_bytes)),
            .kind = if (kind) |k| std.math.cast(u8, k) else null,
        };
        count += 1;
    }
    return out[0..count];
}

test "hover and signature decode legacy and markup text within UTF-8 limits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var req: State.AssistRequest = .{ .kind = .hover, .position = .{ .line = 0, .character = 0 }, .revision = 2, .token = 3 };
    const marked = try std.json.parseFromSliceLeaky(rpc.Value, a,
        \\{"contents":[null,"description",{"language":"zig","value":"fn f()"},{"kind":"markdown","value":"**docs**"}]}
    , .{});
    try t.expectEqualStrings("description\n\nfn f()\n\n**docs**", (try decode(a, req, marked, &.{})).text);
    const padding: [max_text_bytes - 1]u8 = @splat('x');
    const utf8 = padding ++ "🚀".*;
    const markup = try std.json.parseFromSliceLeaky(rpc.Value, a, "{\"contents\":{\"kind\":\"plaintext\",\"value\":\"" ++ utf8 ++ "\"}}", .{});
    try t.expectEqualStrings(utf8[0 .. max_text_bytes - 1], (try decode(a, req, markup, &.{})).text);
    req.kind = .signature;
    const signatures = try std.json.parseFromSliceLeaky(rpc.Value, a,
        \\{"signatures":[{"label":"first"},{"label":"active(x)","documentation":{"kind":"plaintext","value":"explains x"}}],"activeSignature":1}
    , .{});
    try t.expectEqualStrings("active(x)\n\nexplains x", (try decode(a, req, signatures, &.{})).text);
    try t.expectEqualStrings("", (try decode(a, req, .null, &.{})).text);
}

test "completion decodes bounded plain items without applying commands or edits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req: State.AssistRequest = .{ .kind = .completion, .position = .{ .line = 0, .character = 0 }, .revision = 2, .token = 3 };
    const list = try std.json.parseFromSliceLeaky(rpc.Value, a,
        \\{"isIncomplete":true,"itemDefaults":{"insertTextFormat":2},"items":[
        \\ {"label":"snippet","insertText":"${1:x}"},
        \\ {"label":"edit","insertTextFormat":1,"textEdit":{"newText":"wrong range"}},
        \\ {"label":"additional","insertTextFormat":1,"additionalTextEdits":[{}]},
        \\ {"label":"broken","insertTextFormat":1,"insertText":42},
        \\ {"label":"valid","insertTextFormat":1,"insertText":"value","kind":6,"detail":"const","documentation":{"kind":"markdown","value":"docs"},"command":{"command":"ignored"}}
        \\]}
    , .{});
    const items = (try decode(a, req, list, &.{})).items;
    try t.expectEqual(@as(usize, 1), items.len);
    try t.expectEqualStrings("valid", items[0].label);
    try t.expectEqualStrings("value", items[0].insert);
    try t.expectEqualStrings("const", items[0].detail);
    try t.expectEqualStrings("docs", items[0].documentation);
    try t.expectEqual(@as(?u8, 6), items[0].kind);
    const range_defaults = try std.json.parseFromSliceLeaky(rpc.Value, a,
        \\{"itemDefaults":{"editRange":{}},"items":[{"label":"wrong range"}]}
    , .{});
    try t.expectEqual(@as(usize, 0), (try decode(a, req, range_defaults, &.{})).items.len);
    const padding: [max_insert_bytes + 1]u8 = @splat('x');
    const repeated: [max_completions]["{\"label\":\"simple\"},".len]u8 = @splat("{\"label\":\"simple\"},".*);
    const many = try std.json.parseFromSliceLeaky(rpc.Value, a, "[{\"label\":\"oversize\",\"insertText\":\"" ++
        padding ++ "\"}," ++ @as(*const [@sizeOf(@TypeOf(repeated))]u8, @ptrCast(&repeated)).* ++ "null]", .{});
    const bounded = (try decode(a, req, many, &.{})).items;
    try t.expectEqual(max_completions - 1, bounded.len);
    try t.expectEqualStrings("simple", bounded[0].insert);
}
