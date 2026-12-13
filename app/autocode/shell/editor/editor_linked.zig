//! Linked editing uses a response only for the exact caret and committed revision.
const std = @import("std");
const ui = @import("zigui_ui");
const L = @import("autocode_language_contract").State;
const index = L.documentIndex(.linked).?;
const State = struct { request: ?L.AssistRequest = null, caret: ?usize = null };

fn slot(c: *ui.Context, parent: ui.Id) *State {
    return c.useState(State, parent ^ 0xda86_71e3_7c55_dd20);
}

pub fn options(c: *ui.Context, parent: ui.Id, buffer: *const ui.EditBuffer, enabled: bool, lsp: *const L, opts: *ui.TextFieldOptions) void {
    const state = slot(c, parent);
    if (!enabled or lsp.status != .ready or !c.window_active) {
        state.* = .{};
        return;
    }
    opts.linked_editing = true;
    const request = state.request orelse return;
    if (request.revision != buffer.revision) return;
    const result = lsp.document_results[index] orelse return;
    if (!std.meta.eql(request, result.request)) return;
    if (result.annotations.len == 0) {
        opts.linked_editing = false;
        return;
    }
    var ranges: [32]ui.EditRange = undefined;
    if (result.annotations.len > ranges.len) return;
    for (ranges[0..result.annotations.len], result.annotations) |*out, ann| {
        out.* = .{ .start = offset(buffer.text(), ann.range.start) orelse return, .end = offset(buffer.text(), ann.range.end) orelse return };
    }
    opts.linked_ranges = c.alloc().dupe(ui.EditRange, ranges[0..result.annotations.len]) catch @panic("out of memory");
}

pub fn afterField(c: *ui.Context, parent: ui.Id, field: ui.TextFieldResponse, buffer: *const ui.EditBuffer, enabled: bool, lsp: *L) void {
    const state = slot(c, parent);
    if (!enabled or lsp.status != .ready or !c.window_active or field.composing or field.selection == null or field.selections.len != 1) {
        state.* = .{};
        return;
    }
    const at = field.selection.?.end;
    if (state.caret == at and state.request != null and state.request.?.revision == buffer.revision) return;
    state.caret = at;
    const request: L.AssistRequest = .{ .kind = .linked, .position = position(buffer.text(), at), .revision = buffer.revision, .token = c.frame_no };
    state.request = request;
    lsp.document_requests[index] = request;
}

pub fn position(text: []const u8, offset_bytes: usize) L.Position {
    const prefix = text[0..@min(text.len, offset_bytes)];
    const start = if (std.mem.lastIndexOfScalar(u8, prefix, '\n')) |i| i + 1 else 0;
    return .{ .line = @intCast(std.mem.count(u8, prefix, "\n")), .character = @intCast(std.unicode.calcUtf16LeLen(prefix[start..]) catch 0) };
}

fn offset(text: []const u8, p: L.Position) ?usize {
    var start: usize = 0;
    for (0..p.line) |_| start = 1 + (std.mem.indexOfScalarPos(u8, text, start, '\n') orelse return null);
    const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
    var left = p.character;
    while (left > 0 and start < end) {
        const width = std.unicode.utf8ByteSequenceLength(text[start]) catch return null;
        if (width > end - start) return null;
        const units: u32 = if (width == 4) 2 else 1;
        if (left < units) return null;
        start += width;
        left -= units;
    }
    return if (left == 0) start else null;
}
