//! Diagram edits keep Markdown fences and the document's line endings intact.
const std = @import("std");
const paragraphs = @import("paragraph_actions.zig");
const position = @import("../position.zig");

pub fn insert(a: std.mem.Allocator, doc: []const u8, range: position.Range, crlf: bool, body: []const u8) !?paragraphs.Edit {
    // Reuse the block insertion policy: append after prose, replace an empty line.
    const plan = (try paragraphs.plan(a, doc, range.start, range.end, .formula, crlf)) orelse return null;
    defer a.free(plan.text);
    const eol = lineEnding(crlf);
    const opening = plan.start - plan.from - (2 + eol.len);
    const closing = opening + 4 + 2 * eol.len;
    const suffix = plan.text[closing..];
    const text = try std.mem.concat(a, u8, &.{ plan.text[0..opening], "```mermaid", eol, body, eol, "```", suffix });
    const caret = plan.from + text.len + if (suffix.len == 0) position.next(doc, plan.to) - plan.to else 0;
    return .{ .from = plan.from, .to = plan.to, .text = text, .start = caret, .end = caret };
}

pub fn lineEnding(crlf: bool) []const u8 {
    return if (crlf) "\r\n" else "\n";
}

/// Returns bytes borrowed from input or allocated from the supplied frame arena.
pub fn normalize(arena: std.mem.Allocator, input: []const u8, crlf: bool) ![]const u8 {
    const lf = if (std.mem.indexOf(u8, input, "\r\n") != null)
        try std.mem.replaceOwned(u8, arena, input, "\r\n", "\n")
    else
        input;
    return if (crlf and std.mem.indexOfScalar(u8, lf, '\n') != null)
        try std.mem.replaceOwned(u8, arena, lf, "\n", "\r\n")
    else
        lf;
}
