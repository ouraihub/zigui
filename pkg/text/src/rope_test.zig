const std = @import("std");
const testing = std.testing;
const rope_mod = @import("rope.zig");
const sum_tree = @import("sum_tree.zig");
const Rope = rope_mod.Rope;
const Point = rope_mod.Point;
const Summary = rope_mod.Summary;

const sample = repeat("ab中😀\n\néz", 72);
const initial = repeat(&sample, 16);

fn repeat(comptime pattern: []const u8, comptime count: usize) [pattern.len * count]u8 {
    var output: [pattern.len * count]u8 = undefined;
    for (0..count) |i| @memcpy(output[i * pattern.len ..][0..pattern.len], pattern);
    return output;
}

fn beforeBoundary(text: []const u8, offset: usize) usize {
    var result = offset;
    while (result < text.len and (text[result] & 0xc0) == 0x80) result -= 1;
    return result;
}

fn reference(text: []const u8) struct { summary: Summary, point: Point } {
    var summary: Summary = .{ .bytes = text.len };
    var point: Point = .{ .line = 0, .column = 0, .utf16 = 0 };
    var codepoints = (std.unicode.Utf8View.init(text) catch unreachable).iterator();
    while (codepoints.nextCodepointSlice()) |bytes| {
        const cp = std.unicode.utf8Decode(bytes) catch unreachable;
        const utf16: usize = if (cp > 0xffff) 2 else 1;
        summary.utf16 += utf16;
        if (cp == '\n') {
            summary.lines += 1;
            summary.last_line_bytes = 0;
            point = .{ .line = summary.lines, .column = 0, .utf16 = 0 };
        } else {
            summary.last_line_bytes += bytes.len;
            point.column += 1;
            point.utf16 += utf16;
        }
    }
    return .{ .summary = summary, .point = point };
}

fn referenceLine(text: []const u8, target: usize) usize {
    if (target == 0) return 0;
    var line: usize = 0;
    for (text, 0..) |byte, i| {
        if (byte == '\n') {
            line += 1;
            if (line == target) return i + 1;
        }
    }
    unreachable;
}

test "rope matches flat UTF-8 model over 10,000 edits" {
    const allocator = testing.allocator;
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(allocator);
    try model.appendSlice(allocator, &initial);
    var rope = try Rope.fromSlice(allocator, model.items);
    defer rope.deinit();
    var prng = std.Random.DefaultPrng.init(0x708e);
    const random = prng.random();

    for (0..10_000) |step| {
        // Mix short typing edits with edits spanning several tree nodes,
        // and repeatedly exercise both ends and complete root replacement.
        const start = if (step % 997 == 0) 0 else if (step % 29 == 0) model.items.len else beforeBoundary(model.items, random.uintAtMost(usize, model.items.len));
        const delete_limit: usize = if (step % 17 == 0) 4096 else 170;
        const remove = random.uintAtMost(usize, @min(model.items.len - start, delete_limit));
        const end = if (step % 997 == 0) model.items.len else beforeBoundary(model.items, start + remove);
        const insert_start = beforeBoundary(&sample, random.uintLessThan(usize, sample.len));
        const insert_limit: usize = if (step % 5 == 0) 700 else 130;
        const insert_len = random.uintAtMost(usize, @min(sample.len - insert_start, insert_limit));
        const insert_end = beforeBoundary(&sample, insert_start + insert_len);
        const replacement: []const u8 = if (step % 997 == 0) &initial else sample[insert_start..insert_end];

        switch (step % 4) {
            0 => {
                try rope.insert(start, replacement);
                try model.replaceRange(allocator, start, 0, replacement);
            },
            1 => {
                try rope.delete(start, end);
                try model.replaceRange(allocator, start, end - start, "");
            },
            else => {
                try rope.replace(start, end, replacement);
                try model.replaceRange(allocator, start, end - start, replacement);
            },
        }

        if (step % 31 == 0) {
            const expected = reference(model.items);
            try testing.expectEqual(expected.summary, rope.summary());
            const offset = beforeBoundary(model.items, random.uintAtMost(usize, model.items.len));
            const point = reference(model.items[0..offset]).point;
            try testing.expectEqual(point, try rope.offsetToPoint(offset));
            try testing.expectEqual(expected.point, try rope.offsetToPoint(model.items.len));
            try testing.expectEqual(referenceLine(model.items, point.line), try rope.lineToOffset(point.line));
            try testing.expectError(error.InvalidLine, rope.lineToOffset(expected.summary.lines + 1));
            const stop = beforeBoundary(model.items, offset + random.uintAtMost(usize, model.items.len - offset));
            const slice = try rope.slice(offset, stop);
            defer allocator.free(slice);
            try testing.expectEqualStrings(model.items[offset..stop], slice);
        }
        try testing.expectEqualStrings(model.items, rope.bytes());
    }
}

test "rope validates UTF-8, borrows text and isolates cloned roots" {
    const allocator = testing.allocator;
    try testing.expectError(error.InvalidUtf8, Rope.fromSlice(allocator, "\xff"));
    // The four-byte code point straddles the nominal 128-byte split, and
    // the second line spans several leaves without a newline.
    const prefix = repeat("a", 127);
    const long_line = repeat("😀中", 600);
    const text = &prefix ++ "😀\n" ++ &long_line ++ "\n";
    var rope = try Rope.fromSlice(allocator, text);
    defer rope.deinit();
    var snapshot = try rope.clone();
    defer snapshot.deinit();
    const borrowed = snapshot.bytes();
    try testing.expect(borrowed.ptr == rope.bytes().ptr);
    try testing.expectError(error.InvalidOffset, rope.insert(128, "a"));
    try testing.expectError(error.InvalidRange, rope.delete(126, 128));
    try testing.expectError(error.InvalidUtf8, rope.replace(127, 131, "\xf0\x80"));
    try testing.expectError(error.InvalidOffset, rope.offsetToPoint(128));
    try testing.expectEqual(@as(usize, 132), try rope.lineToOffset(1));
    try testing.expectEqual(Point{ .line = 1, .column = 1200, .utf16 = 1800 }, try rope.offsetToPoint(132 + long_line.len));
    try testing.expectEqual(reference(text).summary, rope.summary());
    // The replacement can alias the rope's own borrowed view.
    try rope.replace(127, 131, rope.bytes()[132..139]);
    try testing.expectEqualStrings(&prefix ++ "😀中\n" ++ &long_line ++ "\n", rope.bytes());
    try testing.expectEqualStrings(text, borrowed);

    var lines = snapshot.lines();
    try testing.expectEqualStrings(&prefix ++ "😀", lines.next().?);
    try testing.expectEqualStrings(&long_line, lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expect(lines.next() == null);
    try rope.delete(0, rope.len());
    try testing.expectEqualStrings("", rope.bytes());
    try testing.expectEqual(Summary{}, rope.summary());
    try testing.expectEqual(Point{ .line = 0, .column = 0, .utf16 = 0 }, try rope.offsetToPoint(0));
    try testing.expectEqualStrings(text, snapshot.bytes());
}

fn allocationFailures(allocator: std.mem.Allocator) !void {
    const original = repeat(&sample, 32);
    const start = sample.len * 3 + 2;
    const end = sample.len * 25 - 1;
    var rope = try Rope.fromSlice(allocator, &original);
    defer rope.deinit();
    var snapshot = try rope.clone();
    defer snapshot.deinit();
    const borrowed = rope.bytes();
    const replacement = repeat(&sample, 4);
    rope.replace(start, end, &replacement) catch |err| {
        try testing.expectEqualStrings(&original, rope.bytes());
        try testing.expect(borrowed.ptr == rope.bytes().ptr);
        try testing.expectEqual(reference(&original).summary, rope.summary());
        return err;
    };
    const expected = original[0..start] ++ &replacement ++ original[end..];
    try testing.expectEqualStrings(expected, rope.bytes());
    try testing.expectEqualStrings(&original, snapshot.bytes());
}

test "rope edits are atomic across allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationFailures, .{});
}

const Tree = sum_tree.SumTree(Summary, Summary);
const Items = struct {
    index: usize = 0,

    fn at(index: usize) Summary {
        return .{
            .bytes = 5,
            .lines = @intFromBool(index % 7 == 1),
            .last_line_bytes = if (index % 7 == 1) 0 else 5,
            .utf16 = if (index % 2 == 0) 3 else 4,
        };
    }

    pub fn next(self: *Items) Summary {
        defer self.index += 1;
        return at(self.index);
    }
};

test "sum tree caches multi-level summaries, preserves seek bias and shares untouched leaves" {
    const allocator = testing.allocator;
    const count = 1729;
    var items: Items = .{};
    var tree = try Tree.fromIterator(allocator, count, &items);
    defer tree.deinit();
    var snapshot = tree.clone();
    defer snapshot.deinit();
    try testing.expect(tree.root == snapshot.root);
    const to_remove = 866;
    try testing.expectEqual(Items.at(to_remove), try tree.remove(to_remove));
    try tree.insert(3, .{ .bytes = 2, .lines = 2, .utf16 = 2 });
    try tree.append(.{ .bytes = 1, .last_line_bytes = 1, .utf16 = 1 });
    try testing.expectEqual(@as(usize, count + 1), tree.len());
    try testing.expectEqual(@as(usize, count), snapshot.len());
    const untouched = 1000;
    const original_location = snapshot.locate(.bytes, untouched * 5, .right);
    const edited_location = tree.locate(.bytes, untouched * 5 - 3, .right);
    try testing.expect(original_location.item.? == edited_location.item.?);
    try testing.expectEqual(Items.at(untouched), tree.at(untouched).?);

    inline for (.{ sum_tree.Dimension.bytes, .lines, .utf16 }) |dim| {
        var prefix = Summary.zero();
        for (0..count) |index| {
            const item = Items.at(index);
            const end = Summary.add(prefix, item);
            if (end.measure(dim) > prefix.measure(dim)) {
                const left = snapshot.locate(dim, end.measure(dim), .left);
                try testing.expectEqual(index, left.index);
                try testing.expectEqual(prefix, left.prefix);
                const right = snapshot.locate(dim, end.measure(dim), .right);
                try testing.expectEqual(index + 1, right.index);
                try testing.expectEqual(end, right.prefix);
            }
            prefix = end;
        }
        try testing.expectEqual(prefix, snapshot.summary());
        try testing.expectEqual(@as(usize, count), snapshot.seek(dim, prefix.measure(dim) + 1, .left).index);
    }
}
