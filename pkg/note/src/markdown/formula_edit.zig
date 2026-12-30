const std = @import("std");
const paragraphs = @import("paragraph_actions.zig");
const position = @import("../position.zig");
const mem = std.mem;

pub fn build(allocator: mem.Allocator, source: []const u8, start: usize, end: usize, crlf: bool, latex: []const u8) !?paragraphs.Edit {
    const edit = (try paragraphs.plan(allocator, source, start, end, .formula, crlf)) orelse return null;
    defer allocator.free(edit.text);
    const eol: []const u8 = if (crlf) "\r\n" else "\n";
    const empty = if (crlf) "$$\r\n\r\n$$" else "$$\n\n$$";
    const at = mem.lastIndexOf(u8, edit.text, empty) orelse return error.InvalidFormulaPlan;
    const suffix = edit.text[at + empty.len ..];
    const result = try mem.concat(allocator, u8, &.{
        edit.text[0..at], "$$", eol, latex, eol, "$$", suffix,
    });
    // The planner supplies a separator before existing prose, otherwise reuse the document EOL.
    const skip = if (suffix.len == 0) position.next(source, edit.to) - edit.to else 0;
    const caret = edit.from + result.len + skip;
    return .{
        .from = edit.from,
        .to = edit.to,
        .text = result,
        .start = caret,
        .end = caret,
    };
}

/// Use a temporary arena. The replacement borrows input or arena storage until committed.
pub fn blockReplacement(alloc: mem.Allocator, original: []const u8, input: []const u8, crlf: bool) ![]const u8 {
    const lf = if (mem.indexOf(u8, input, "\r\n") != null)
        try mem.replaceOwned(u8, alloc, input, "\r\n", "\n")
    else
        input;
    const multiline = mem.indexOfScalar(u8, original, '\n') != null;
    const eol: []const u8 = if (crlf) "\r\n" else "\n";
    const body = if (crlf and mem.indexOfScalar(u8, lf, '\n') != null)
        try mem.replaceOwned(u8, alloc, lf, "\n", eol)
    else
        lf;
    // A compact $$x$$ needs separate delimiter lines after Shift+Enter.
    if (!multiline and mem.indexOfScalar(u8, body, '\n') != null)
        return mem.concat(alloc, u8, &.{ eol, body, eol });
    const old = mem.trim(u8, original, " \t\r\n");
    if (old.len == 0) {
        if (!multiline) return body;
        return mem.concat(alloc, u8, &.{ eol, body, eol });
    }
    const at = @intFromPtr(old.ptr) - @intFromPtr(original.ptr);
    if (at == 0 and old.len == original.len) return body;
    return mem.concat(alloc, u8, &.{ original[0..at], body, original[at + old.len ..] });
}

test "formula editor builds empty and populated LF and CRLF blocks" {
    const allocator = std.testing.allocator;
    const lf = (try build(allocator, "正文", 0, 0, false, "E = mc^2")).?;
    defer allocator.free(lf.text);
    try std.testing.expectEqualStrings("\n\n$$\nE = mc^2\n$$", lf.text);
    const crlf = (try build(allocator, "前\r\n后", 3, 3, true, "x^2")).?;
    defer allocator.free(crlf.text);
    try std.testing.expectEqualStrings("\r\n\r\n$$\r\nx^2\r\n$$\r\n", crlf.text);
}
