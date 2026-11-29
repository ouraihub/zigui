//! Operations on ordered lists of inventory strings.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn indexOf(strings: []const []const u8, target: []const u8) ?usize {
    for (strings, 0..) |value, i| if (std.mem.eql(u8, value, target)) return i;
    return null;
}

pub fn clone(a: Allocator, strings: []const []const u8) ![]const []const u8 {
    const cloned = try a.alloc([]const u8, strings.len);
    for (cloned, strings) |*dest, src| dest.* = try a.dupe(u8, src);
    return cloned;
}

pub fn equal(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}
