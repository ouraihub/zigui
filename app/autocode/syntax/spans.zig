const std = @import("std");
const Budget = @import("budget.zig").Budget;
const Allocator = std.mem.Allocator;

pub const Span = struct { start: u32, end: u32, scope: []const u8 };

pub const Capture = struct {
    start: u32,
    end: u32,
    scope_id: u32,
    pattern: u16,
    priority: i32,
};

/// Sweep start positions and the ends of winning captures. The heap lazily drops
/// inactive captures, so overlaps do not turn highlighting into a quadratic scan.
pub fn flatten(
    gpa: Allocator,
    budget: *Budget,
    captures: []Capture,
    names: []const []const u8,
) error{ OutOfMemory, Timeout }![]Span {
    if (captures.len == 0) return &.{};
    std.sort.heap(Capture, captures, {}, startsBefore);
    var active = std.PriorityQueue(usize, []const Capture, rank).initContext(captures);
    defer active.deinit(gpa);
    var result: std.ArrayList(Span) = .empty;
    errdefer result.deinit(gpa);
    var index: usize = 0;
    var at = captures[0].start;
    var last: ?usize = null;
    while (true) {
        if (budget.tick()) return error.Timeout;
        while (index < captures.len and captures[index].start == at) : (index += 1) {
            if (budget.tick()) return error.Timeout;
            try active.push(gpa, index);
        }
        while (active.peek()) |top| {
            if (captures[top].end > at) break;
            if (budget.tick()) return error.Timeout;
            _ = active.pop();
        }
        const next_start = if (index < captures.len) captures[index].start else null;
        if (active.peek()) |top| {
            const cap = captures[top];
            const end = @min(cap.end, next_start orelse cap.end);
            if (last == top) {
                result.items[result.items.len - 1].end = end;
            } else {
                try result.append(gpa, .{ .start = at, .end = end, .scope = names[cap.scope_id] });
            }
            last = top;
            at = end;
        } else if (next_start) |start| {
            last = null;
            at = start;
        } else break;
    }
    if (budget.expired()) return error.Timeout;
    return result.toOwnedSlice(gpa);
}

fn startsBefore(_: void, a: Capture, b: Capture) bool {
    return a.start < b.start;
}

fn rank(captures: []const Capture, ai: usize, bi: usize) std.math.Order {
    const a = captures[ai];
    const b = captures[bi];
    if (a.priority != b.priority) return std.math.order(b.priority, a.priority);
    if (a.end - a.start != b.end - b.start) return std.math.order(a.end - a.start, b.end - b.start);
    if (a.pattern != b.pattern) return std.math.order(b.pattern, a.pattern);
    if (a.scope_id != b.scope_id) return std.math.order(b.scope_id, a.scope_id);
    return std.math.order(a.start, b.start);
}

test "priority splits a capture and later equal captures win" {
    const gpa = std.testing.allocator;
    var budget = Budget.start(std.testing.io);
    var captures = [_]Capture{
        .{ .start = 0, .end = 10, .scope_id = 0, .pattern = 0, .priority = 100 },
        .{ .start = 1, .end = 9, .scope_id = 1, .pattern = 1, .priority = 99 },
        .{ .start = 3, .end = 7, .scope_id = 1, .pattern = 2, .priority = 100 },
        .{ .start = 3, .end = 7, .scope_id = 2, .pattern = 3, .priority = 100 },
    };
    const result = try flatten(gpa, &budget, &captures, &.{ "outer", "other", "later" });
    defer gpa.free(result);
    try std.testing.expectEqual(@as(usize, 3), result.len);
    const expected = [_]Span{
        .{ .start = 0, .end = 3, .scope = "outer" },
        .{ .start = 3, .end = 7, .scope = "later" },
        .{ .start = 7, .end = 10, .scope = "outer" },
    };
    for (result, expected) |actual, want| {
        try std.testing.expectEqual(want.start, actual.start);
        try std.testing.expectEqual(want.end, actual.end);
        try std.testing.expectEqualStrings(want.scope, actual.scope);
    }
}
