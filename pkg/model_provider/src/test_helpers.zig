const std = @import("std");
const provider = @import("root.zig");
const t = std.testing;

pub const primary = "https://api.example.test/v1";
pub const backup = "https://backup.example.test/v1";

pub fn last(snapshot: provider.Snapshot) provider.Provider {
    return snapshot.providers[snapshot.providers.len - 1];
}

pub fn expectModels(expected: []const []const u8, item: provider.Provider) !void {
    try t.expectEqual(expected.len, item.models.len);
    for (expected, item.models) |want, actual| try t.expectEqualStrings(want, actual);
}
