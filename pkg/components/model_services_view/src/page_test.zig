const std = @import("std");
const Page = @import("page.zig").Page;

test "queued provider switch waits for a saved inline endpoint" {
    var page = Page.init(std.testing.allocator);
    defer page.deinit();
    page.providers = &.{
        .{ .id = 1, .name = "First", .lines = &.{"https://first.test/v1"} },
        .{ .id = 2, .name = "Second" },
    };
    page.selected = 1;
    page.inline_target = .{ .id = 1, .index = 0 };
    try page.inline_endpoint.setText("  https://edited.test/v1  ");

    try std.testing.expect(page.commitInline());
    page.pending_provider = 2;
    const url = page.action.?.edit_line.url;
    try std.testing.expectEqualStrings("https://edited.test/v1", url);
    try std.testing.expect(url.ptr == page.inline_endpoint.text()[2..].ptr);
    page.status = .invalid_url;
    page.clearAction();
    try std.testing.expectEqual(@as(?u32, 1), page.selected);
    try std.testing.expect(page.inline_failed);
    try std.testing.expect(page.pending_provider == null);

    page.inline_failed = false;
    try std.testing.expect(page.commitInline());
    page.pending_provider = 2;
    page.status = .saved;
    page.clearAction();
    try std.testing.expectEqual(@as(?u32, 2), page.selected);
    try std.testing.expect(page.inline_target == null and !page.inline_failed);
}

test "successful test key wipes the draft after the host consumes it" {
    var page = Page.init(std.testing.allocator);
    defer page.deinit();
    const key = "synthetic-test-key";
    @memcpy(page.secret.bytes[0..key.len], key);
    page.secret.len = key.len;
    page.action = .{ .test_key = .{ .id = 1, .index = 0, .key = page.secret.value() } };
    try std.testing.expectEqualStrings(key, page.action.?.test_key.key);
    page.busy = true;
    page.clearAction();
    try std.testing.expect(page.action == null);
    try std.testing.expectEqual(@as(usize, 0), page.secret.value().len);
    const zeroes: [key.len]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &zeroes, page.secret.bytes[0..key.len]);
}
