//! UTF-8 rope operations and position conversion.
const std = @import("std");
const sum_tree = @import("sum_tree.zig");
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{ InvalidUtf8, InvalidOffset, InvalidRange, InvalidLine };
pub const Point = struct { line: usize, column: usize, utf16: usize };
pub const Summary = struct {
    bytes: usize = 0,
    lines: usize = 0,
    last_line_bytes: usize = 0,
    utf16: usize = 0,

    pub fn zero() Summary {
        return .{};
    }
    pub fn fromItem(item: Summary) Summary {
        return item;
    }
    pub fn add(a: Summary, b: Summary) Summary {
        return .{
            .bytes = a.bytes + b.bytes,
            .lines = a.lines + b.lines,
            .last_line_bytes = if (b.lines > 0) b.last_line_bytes else a.last_line_bytes + b.bytes,
            .utf16 = a.utf16 + b.utf16,
        };
    }
    pub fn measure(self: Summary, dim: sum_tree.Dimension) u64 {
        return @intCast(switch (dim) {
            .bytes => self.bytes,
            .lines => self.lines,
            .utf16 => self.utf16,
        });
    }
};

const ChunkSummary = struct {
    text: Summary = .{},
    last_line_columns: usize = 0,
    last_line_utf16: usize = 0,

    pub fn zero() ChunkSummary {
        return .{};
    }

    pub fn fromItem(item: Chunk) ChunkSummary {
        return item.summary;
    }

    pub fn add(a: ChunkSummary, b: ChunkSummary) ChunkSummary {
        return .{
            .text = Summary.add(a.text, b.text),
            .last_line_columns = if (b.text.lines == 0) a.last_line_columns + b.last_line_columns else b.last_line_columns,
            .last_line_utf16 = if (b.text.lines == 0) a.last_line_utf16 + b.last_line_utf16 else b.last_line_utf16,
        };
    }

    pub fn measure(self: ChunkSummary, dim: sum_tree.Dimension) u64 {
        return self.text.measure(dim);
    }

    fn ofText(text: []const u8) ChunkSummary {
        var result: ChunkSummary = .{ .text = .{ .bytes = text.len } };
        for (text) |byte| {
            if (byte == '\n') {
                result.text.lines += 1;
                result.text.utf16 += 1;
                result.text.last_line_bytes = 0;
                result.last_line_columns = 0;
                result.last_line_utf16 = 0;
            } else {
                result.text.last_line_bytes += 1;
                if (!continuation(byte)) {
                    const units: usize = if (byte >= 0xf0) 2 else 1;
                    result.text.utf16 += units;
                    result.last_line_columns += 1;
                    result.last_line_utf16 += units;
                }
            }
        }
        return result;
    }
};

const Chunk = struct {
    const capacity = 128;
    summary: ChunkSummary,
    data: [capacity]u8,

    fn bytes(self: *const Chunk) []const u8 {
        return self.data[0..self.summary.text.bytes];
    }
};
const Tree = sum_tree.SumTree(Chunk, ChunkSummary);

// Repack only the two edit edges and the replacement. All three parts are
// valid UTF-8, so no code point straddles two input parts.
const Chunker = struct {
    parts: [3][]const u8,
    part: usize = 0,

    fn take(self: *Chunker, output: ?*[Chunk.capacity]u8) usize {
        var filled: usize = 0;
        while (self.part < self.parts.len and filled < Chunk.capacity) {
            const text = self.parts[self.part];
            var size = @min(text.len, Chunk.capacity - filled);
            if (size < text.len) {
                while (continuation(text[size])) size -= 1;
                if (size == 0) break;
            }
            if (output) |data| @memcpy(data[filled..][0..size], text[0..size]);
            filled += size;
            if (size < text.len) {
                self.parts[self.part] = text[size..];
                break;
            }
            self.part += 1;
        }
        return filled;
    }

    fn count(self: Chunker) usize {
        var it = self;
        var total: usize = 0;
        while (it.take(null) != 0) total += 1;
        return total;
    }

    pub fn next(self: *Chunker) Chunk {
        var chunk: Chunk = undefined;
        const size = self.take(&chunk.data);
        chunk.summary = ChunkSummary.ofText(chunk.data[0..size]);
        return chunk;
    }
};

const ByteWriter = struct {
    remaining: []u8,
    skip: usize = 0,

    pub fn visit(self: *ByteWriter, chunk: *const Chunk) void {
        const text = chunk.bytes()[self.skip..];
        const count = @min(text.len, self.remaining.len);
        @memcpy(self.remaining[0..count], text[0..count]);
        self.remaining = self.remaining[count..];
        self.skip = 0;
    }
};

// `bytes` and `lines` need one infallibly borrowed contiguous view. Reserve
// backing space up front but only flatten this version if either is called.
const View = struct {
    refs: usize = 1,
    capacity: usize,
    filled: bool = false,

    fn create(allocator: Allocator, len: usize) Allocator.Error!*View {
        const limit = std.math.maxInt(usize) - @sizeOf(View);
        if (len > limit) return error.OutOfMemory;
        const capacity = @min(limit, len +| (len / 2));
        const memory = try allocator.alignedAlloc(u8, .of(View), @sizeOf(View) + capacity);
        const view: *View = @ptrCast(memory.ptr);
        view.* = .{ .capacity = capacity };
        return view;
    }

    fn storage(self: *View) []align(@alignOf(View)) u8 {
        const ptr: [*]align(@alignOf(View)) u8 = @ptrCast(self);
        return ptr[0 .. @sizeOf(View) + self.capacity];
    }

    fn release(self: *View, allocator: Allocator) void {
        self.refs -= 1;
        if (self.refs == 0) allocator.free(self.storage());
    }
};

/// UI-thread-only UTF-8 text. Clones share immutable tree nodes; each successful
/// mutation swaps in a new root and leaves other handles unchanged.
pub const Rope = struct {
    allocator: Allocator,
    tree: Tree,
    view: ?*View = null,

    pub fn init(allocator: Allocator) Rope {
        return .{ .allocator = allocator, .tree = Tree.init(allocator) };
    }

    /// Creates a rope containing `text`; the input is copied.
    pub fn fromSlice(allocator: Allocator, text: []const u8) Error!Rope {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        var chunks: Chunker = .{ .parts = .{ text, "", "" } };
        var tree = try Tree.fromIterator(allocator, chunks.count(), &chunks);
        errdefer tree.deinit();
        return .{
            .allocator = allocator,
            .tree = tree,
            .view = if (text.len == 0) null else try View.create(allocator, text.len),
        };
    }

    pub fn deinit(self: *Rope) void {
        if (self.view) |view| view.release(self.allocator);
        self.tree.deinit();
        self.* = undefined;
    }

    /// Retains a snapshot without allocating.
    pub fn clone(self: *const Rope) Error!Rope {
        if (self.view) |view| view.refs += 1;
        return .{ .allocator = self.allocator, .tree = self.tree.clone(), .view = self.view };
    }

    /// Borrowed until this handle's next successful mutation or deinit.
    pub fn bytes(self: *const Rope) []const u8 {
        const view = self.view orelse return "";
        const text = view.storage()[@sizeOf(View)..][0..self.len()];
        if (!view.filled) {
            var writer: ByteWriter = .{ .remaining = text };
            self.tree.visitRange(0, self.tree.len(), &writer);
            view.filled = true;
        }
        return text;
    }

    pub fn len(self: *const Rope) usize {
        return self.summary().bytes;
    }

    pub fn summary(self: *const Rope) Summary {
        return self.tree.summary().text;
    }

    pub fn insert(self: *Rope, offset: usize, text: []const u8) Error!void {
        self.replace(offset, offset, text) catch |err| switch (err) {
            error.InvalidRange => return error.InvalidOffset,
            else => |other| return other,
        };
    }

    pub fn delete(self: *Rope, start: usize, end: usize) Error!void {
        try self.replace(start, end, "");
    }

    /// Does not invalidate borrowed text or change the root if validation or allocation fails.
    pub fn replace(self: *Rope, start: usize, end: usize, replacement: []const u8) Error!void {
        if (start > end or end > self.len()) return error.InvalidRange;
        const first = self.tree.locate(.bytes, @intCast(start), .left);
        const last = self.tree.locate(.bytes, @intCast(end), .right);
        if (!isBoundary(first, start) or !isBoundary(last, end)) return error.InvalidRange;
        if (!std.unicode.utf8ValidateSlice(replacement)) return error.InvalidUtf8;
        if (start == end and replacement.len == 0) return;

        var chunks: Chunker = .{ .parts = .{
            if (first.item) |item| item.bytes()[0 .. start - first.prefix.text.bytes] else "",
            replacement,
            if (last.item) |item| item.bytes()[end - last.prefix.text.bytes ..] else "",
        } };
        const allocator = self.allocator;
        const new_len = std.math.add(usize, self.len() - (end - start), replacement.len) catch return error.OutOfMemory;
        const reusable = if (self.view) |view| view.refs == 1 and new_len <= view.capacity else false;
        const new_view = if (new_len != 0 and !reusable) try View.create(allocator, new_len) else null;
        errdefer if (new_view) |view| view.release(allocator);

        self.tree.replaceRange(first.index, last.index + @intFromBool(last.item != null), chunks.count(), &chunks) catch |err| switch (err) {
            error.InvalidIndex => unreachable,
            error.OutOfMemory => return error.OutOfMemory,
        };

        if (reusable and new_len != 0) {
            self.view.?.filled = false;
        } else {
            if (self.view) |view| view.release(allocator);
            self.view = new_view;
        }
    }

    /// Returns an owned copy of the UTF-8 byte range without flattening the rope.
    pub fn slice(self: *const Rope, start: usize, end: usize) Error![]u8 {
        if (start > end or end > self.len()) return error.InvalidRange;
        const first = self.tree.locate(.bytes, @intCast(start), .right);
        const last = self.tree.locate(.bytes, @intCast(end), .left);
        if (!isBoundary(first, start) or !isBoundary(last, end)) return error.InvalidRange;
        const output = try self.allocator.alloc(u8, end - start);
        if (output.len != 0) {
            var writer: ByteWriter = .{ .remaining = output, .skip = start - first.prefix.text.bytes };
            self.tree.visitRange(first.index, last.index + 1, &writer);
        }
        return output;
    }

    pub fn lineToOffset(self: *const Rope, line: usize) Error!usize {
        if (line == 0) return 0;
        const location = self.tree.locate(.lines, @intCast(line), .left);
        const chunk = location.item orelse return error.InvalidLine;
        var remaining = line - location.prefix.text.lines;
        for (chunk.bytes(), 0..) |byte, i| {
            if (byte == '\n') {
                remaining -= 1;
                if (remaining == 0) return location.prefix.text.bytes + i + 1;
            }
        }
        unreachable;
    }

    pub fn offsetToPoint(self: *const Rope, offset: usize) Error!Point {
        if (offset > self.len()) return error.InvalidOffset;
        const location = self.tree.locate(.bytes, @intCast(offset), .right);
        if (!isBoundary(location, offset)) return error.InvalidOffset;
        var prefix = location.prefix;
        if (location.item) |chunk|
            prefix = ChunkSummary.add(prefix, ChunkSummary.ofText(chunk.bytes()[0 .. offset - prefix.text.bytes]));
        return .{ .line = prefix.text.lines, .column = prefix.last_line_columns, .utf16 = prefix.last_line_utf16 };
    }

    pub const LineIterator = struct {
        text: []const u8,
        offset: usize = 0,

        pub fn next(self: *LineIterator) ?[]const u8 {
            if (self.offset > self.text.len) return null;
            const start = self.offset;
            const end = std.mem.indexOfScalarPos(u8, self.text, start, '\n') orelse self.text.len;
            self.offset = end + 1;
            return self.text[start..end];
        }
    };

    pub fn lines(self: *const Rope) LineIterator {
        return .{ .text = self.bytes() };
    }

    fn isBoundary(location: Tree.Location, offset: usize) bool {
        const chunk = location.item orelse return offset == location.prefix.text.bytes;
        const text = chunk.bytes();
        const index = offset - location.prefix.text.bytes;
        return index == text.len or !continuation(text[index]);
    }
};

fn continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

test {
    _ = @import("rope_test.zig");
}
