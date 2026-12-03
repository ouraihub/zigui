//! 测试用：依次让第 0、1、2…… 次分配失败，要求函数返回 `OutOfMemory` 且不泄漏。
//! 与 `std.testing.checkAllAllocationFailures` 不同，不让 resize 失败：`Writer.Allocating`
//! 在 resize 失败后会改用新分配并成功，标准版会把这种正常回退误报为吞掉了内存错误。

const std = @import("std");

pub fn check(comptime f: fn (std.mem.Allocator) anyerror!void) !void {
    const backing = std.testing.allocator;
    var probe = std.testing.FailingAllocator.init(backing, .{});
    try f(probe.allocator());
    for (0..probe.alloc_index) |i| {
        var fa = std.testing.FailingAllocator.init(backing, .{ .fail_index = i });
        if (f(fa.allocator())) |_| {
            return error.SwallowedOutOfMemoryError;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
        }
    }
}
