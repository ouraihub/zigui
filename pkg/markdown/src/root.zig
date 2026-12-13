//! Bounded Markdown block parsing with source ranges and incremental appends.
const std = @import("std");
const container = @import("container.zig");
const parser = @import("parser.zig");

const Allocator = std.mem.Allocator;

/// Errors returned while growing the document's owned source and block storage.
pub const Error = Allocator.Error;

/// A half-open byte range into `Document.source()`.
pub const Range = struct {
    start: usize,
    end: usize,

    /// Returns the borrowed bytes in this range. The range must belong to `bytes`.
    pub fn slice(self: Range, bytes: []const u8) []const u8 {
        return bytes[self.start..self.end];
    }
};

/// The block forms recognized by this deliberately bounded parser.
pub const Kind = enum {
    paragraph,
    heading,
    quote,
    list_item,
    code,
    table,
    thematic_break,
    math,
    footnote,
};

/// A parsed block. Its range is borrowed from the document and expires on mutation.
pub const Block = struct {
    /// The recognized block form.
    kind: Kind,
    /// Paragraph, heading, quote, and list ranges contain their content. Code excludes
    /// fences but retains the final payload newline. Tables include the separator.
    /// Interior lines may still contain container prefixes; see `content`.
    text: Range,
    /// Heading level (ATX or Setext), otherwise zero.
    level: u8 = 0,
    /// Ordered-list marker including its delimiter; null for unordered lists.
    marker: ?Range = null,
    /// Read-only task state, if present.
    checked: ?bool = null,
    /// Visual columns before the marker or content, excluding quote bars and their
    /// optional separator. Lazy continuations inherit their container's indentation.
    indent: u8 = 0,
    /// Number of enclosing quote bars, including the one introducing a `.quote`.
    quote_depth: u8 = 0,
    /// First language token of a fence info string, excluding attributes.
    language: ?Range = null,
    /// Definition label without `[^` or `]`. Definition text keeps the original marker.
    note_label: ?Range = null,

    /// Returns display bytes, removing container prefixes on subsequent lines. Borrows
    /// `source` when contiguous, otherwise uses `arena`. Keep both alive while reading.
    /// Use InlineIterator.init on the result for offsets relative to normalized text.
    pub fn content(self: Block, source: []const u8, arena: Allocator) Allocator.Error![]const u8 {
        return container.content(self, source, arena);
    }
};

const inl = @import("inline.zig");
/// Inline markup kinds, including emphasis, links and literal code.
pub const InlineKind = inl.Kind;
/// Borrowed source and content ranges of a complete inline expression.
pub const Span = inl.Span;
/// Inline expressions in source order.
pub const InlineIterator = inl.Iterator;
/// Borrowed cell iteration and column alignment for table blocks.
pub const tables = @import("table.zig");

/// An owned Markdown source and its borrowed block index.
///
/// This parser is single-threaded. `replace` and `append` copy their input; all slices returned
/// by `source`, `blocks`, `Range.slice`, and inline iterators expire at the next mutation.
pub const Document = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    parsed: std.ArrayList(Block) = .empty,
    tail: Checkpoint = .{},

    // One input line can emit several blocks, or extend just the preceding block.
    // Save the latter by value so even a speculative Setext conversion is reversible.
    const Checkpoint = struct {
        pos: usize = 0,
        count: usize = 0,
        previous: ?Block = null,
        state: parser.State = .{},
    };

    /// Creates an empty document using `allocator` for all owned storage.
    pub fn init(allocator: Allocator) Document {
        return .{ .allocator = allocator };
    }

    /// Releases source and parsed block storage. The document must not be used afterward.
    pub fn deinit(self: *Document) void {
        self.bytes.deinit(self.allocator);
        self.parsed.deinit(self.allocator);
        self.* = undefined;
    }

    /// Replaces the source and parses it as one complete document.
    pub fn replace(self: *Document, input: []const u8) Error!void {
        self.bytes.clearRetainingCapacity();
        self.parsed.clearRetainingCapacity();
        self.tail = .{};
        try self.append(input);
    }

    /// Appends bytes and reparses the undecided suffix rather than the entire document.
    pub fn append(self: *Document, input: []const u8) Error!void {
        if (input.len == 0) return;
        try self.bytes.appendSlice(self.allocator, input);
        self.parsed.items.len = self.tail.count;
        if (self.tail.previous) |last| self.parsed.items[self.tail.count - 1] = last;

        // Only a table header looks ahead. Commit every line with a complete successor;
        // keep at most one completed line and one partial line speculative. Long open
        // fences, tables and paragraphs resume without rereading their bodies.
        const bytes = self.bytes.items;
        var pos = self.tail.pos;
        const last_lf = pos + (std.mem.lastIndexOfScalar(u8, bytes[pos..], '\n') orelse 0);
        var state = self.tail.state;
        var saved = false;
        while (pos < bytes.len) {
            const line = container.Line.at(bytes, pos);
            if (!saved and line.next > last_lf) {
                const count = self.parsed.items.len;
                self.tail = .{
                    .pos = pos,
                    .count = count,
                    .previous = if (count > 0) self.parsed.items[count - 1] else null,
                    .state = state,
                };
                saved = true;
            }
            try state.feed(self, line);
            pos = line.next;
        }
    }

    /// Returns the owned source bytes. The slice expires at the next mutation.
    pub fn source(self: *const Document) []const u8 {
        return self.bytes.items;
    }

    /// Returns parsed blocks in source order. The slice expires at the next mutation.
    pub fn blocks(self: *const Document) []const Block {
        return self.parsed.items;
    }

    /// Iterate inline markup with document-relative ranges, excluding literal blocks.
    /// This scans the original range, including any interior container prefixes.
    pub fn inlines(self: *const Document, block: Block) InlineIterator {
        return .{
            .bytes = self.bytes.items,
            .start = block.text.start,
            .end = block.text.end,
            .cursor = switch (block.kind) {
                .code, .math => block.text.end,
                else => block.text.start,
            },
        };
    }
};

test {
    _ = Document;
    _ = InlineIterator;
}
