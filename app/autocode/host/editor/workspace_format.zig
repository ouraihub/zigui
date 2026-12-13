//! Validates and applies LSP UTF-16 text edits as one allocation.
const std = @import("std");
const State = @import("autocode_language_contract").State;
const Allocator = std.mem.Allocator;
const max_bytes = @import("autocode_project").editor_file.max_bytes;

const Offset = struct { start: usize, end: usize, edit: usize };

fn utf16Offset(text: []const u8, position: State.Position) !usize {
    var line: u32 = 0;
    var line_start: usize = 0;
    var i: usize = 0;
    while (line < position.line) : (line += 1) {
        const newline = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse return error.InvalidRange;
        i = newline + 1;
        line_start = i;
    }
    i = line_start;
    var units: u32 = 0;
    while (i < text.len and text[i] != '\n') {
        const width = std.unicode.utf8ByteSequenceLength(text[i]) catch return error.InvalidUtf8;
        if (i + width > text.len) return error.InvalidUtf8;
        const cp = std.unicode.utf8Decode(text[i .. i + width]) catch return error.InvalidUtf8;
        const next = units + @as(u32, if (cp > 0xffff) 2 else 1);
        if (position.character == units) return i;
        if (position.character < next) return error.InvalidRange;
        units = next;
        i += width;
    }
    if (position.character == units) return i;
    return error.InvalidRange;
}

/// Applies all edits against the same original text. Ranges use LSP UTF-16
/// coordinates and are rejected when malformed, overlapping, or out of bounds.
pub fn apply(gpa: Allocator, text: []const u8, edits: []const State.TextEdit) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidUtf8;
    const offsets = try gpa.alloc(Offset, edits.len);
    defer gpa.free(offsets);
    for (edits, offsets, 0..) |edit, *offset, index| {
        if (!std.unicode.utf8ValidateSlice(edit.text) or std.mem.indexOfScalar(u8, edit.text, 0) != null) return error.InvalidUtf8;
        const start = try utf16Offset(text, edit.range.start);
        const end = try utf16Offset(text, edit.range.end);
        if (end < start) return error.InvalidRange;
        offset.* = .{ .start = start, .end = end, .edit = index };
    }
    std.sort.heap(Offset, offsets, {}, struct {
        fn lessThan(_: void, a: Offset, b: Offset) bool {
            return a.start < b.start or (a.start == b.start and (a.end < b.end or (a.end == b.end and a.edit < b.edit)));
        }
    }.lessThan);
    var previous: usize = 0;
    var size: usize = text.len;
    for (offsets) |offset| {
        if (offset.start < previous) return error.OverlappingEdits;
        previous = offset.end;
        const insertion = edits[offset.edit].text;
        size = std.math.add(usize, size - (offset.end - offset.start), insertion.len - std.mem.count(u8, insertion, "\r\n")) catch return error.TooLarge;
    }
    if (size > max_bytes) return error.TooLarge;
    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    var source: usize = 0;
    var dest: usize = 0;
    for (offsets) |offset| {
        const edit = edits[offset.edit];
        @memcpy(out[dest..][0 .. offset.start - source], text[source..offset.start]);
        dest += offset.start - source;
        for (edit.text, 0..) |ch, i| {
            if (ch == '\r' and i + 1 < edit.text.len and edit.text[i + 1] == '\n') continue;
            out[dest] = if (ch == '\r') '\n' else ch;
            dest += 1;
        }
        source = offset.end;
    }
    @memcpy(out[dest..], text[source..]);
    return out;
}

test "format edits use UTF-16 and reject overlap" {
    const t = std.testing;
    const edits = [_]State.TextEdit{.{
        .range = .{ .start = .{ .line = 0, .character = 1 }, .end = .{ .line = 0, .character = 3 } },
        .text = "X\r\nY\rZ",
    }};
    const got = try apply(t.allocator, "a😀b\n", &edits);
    defer t.allocator.free(got);
    try t.expectEqualStrings("aX\nY\nZb\n", got);
    const overlap = [_]State.TextEdit{
        .{ .range = .{ .start = .{}, .end = .{ .line = 0, .character = 2 } }, .text = "x" },
        .{ .range = .{ .start = .{ .line = 0, .character = 1 }, .end = .{ .line = 0, .character = 3 } }, .text = "y" },
    };
    try t.expectError(error.OverlappingEdits, apply(t.allocator, "abc", &overlap));
    var split = edits[0];
    split.range.end.character = 2;
    try t.expectError(error.InvalidRange, apply(t.allocator, "a😀b\n", &.{split}));
}
