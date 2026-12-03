//! 失败说明。返回错误值的同时写入一句给 agent 看的文字，内容与参照引擎的错误文本一致。
//! 归调用方所有，`deinit` 释放；每次 `set` 覆盖上一次的内容。

const std = @import("std");
const Diagnostic = @This();

/// 最近一次失败的说明；没有时为空。`set` 或 `deinit` 后失效。
message: []const u8 = "",

pub const empty: Diagnostic = .{};

pub fn deinit(self: *Diagnostic, gpa: std.mem.Allocator) void {
    gpa.free(self.message);
    self.* = undefined;
}

/// 改写说明。参数可以引用当前说明本身。
pub fn set(
    self: *Diagnostic,
    gpa: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) std.mem.Allocator.Error!void {
    const text = try std.fmt.allocPrint(gpa, fmt, args);
    gpa.free(self.message);
    self.message = text;
}

/// 在说明前加 `<context>: `。
pub fn prefix(
    self: *Diagnostic,
    gpa: std.mem.Allocator,
    context: []const u8,
) std.mem.Allocator.Error!void {
    try self.set(gpa, "{s}: {s}", .{ context, self.message });
}

test "set replaces and prefix wraps the message" {
    const gpa = std.testing.allocator;
    var d: Diagnostic = .empty;
    defer d.deinit(gpa);
    try d.set(gpa, "unknown part '{s}'", .{"a"});
    try d.prefix(gpa, "line 2: del()");
    try std.testing.expectEqualStrings("line 2: del(): unknown part 'a'", d.message);
}
