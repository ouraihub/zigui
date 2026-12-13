//! EXT07 page through the workbench view: entry, filters, search, confirmation and the tab.
const std = @import("std");
const ui = @import("zigui_ui");
const shell_module = @import("../root.zig");
const Row = shell_module.extensions_page.Row;
const t = std.testing;

const rows = [_]Row{
    .{ .id = "moon", .name = "Moon", .version = "1.0.0", .enabled = true, .authors = "A" },
    .{ .id = "sun", .name = "Sun", .version = "2.0.0", .enabled = false, .description = "Day colors" },
    .{ .id = "bad", .name = "Broken", .version = "0.1.0", .enabled = true, .failure = "InvalidPackage" },
    .{
        .id = "available",
        .name = "Available theme",
        .version = "1.0.0",
        .enabled = false,
        .installed = false,
        .bundled = true,
    },
};

test "both menus open one extensions tab; filters, search and uninstall confirmation work" {
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(t.allocator);
    shell.extensions.rows = &rows;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 640 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, shell_module.Shell.view);
    tester.frame(view);

    try tester.click("Manage");
    try tester.click("Extensions");
    try t.expectEqual(shell_module.Tab.extensions, shell.active_tab);
    try t.expectEqual((try tester.node("Search extensions…")).id, tester.ctx.focus);
    for ([_][]const u8{ "Moon", "Sun", "Broken", "Failed to load" }) |name| try t.expect(shown(&tester, name));
    // A failed package is listed first.
    try t.expect(firstY(&tester, "Broken") < firstY(&tester, "Moon"));

    try tester.click("Installed");
    try t.expect(shown(&tester, "Moon") and shown(&tester, "Sun"));
    try t.expect(!shown(&tester, "Available theme"));
    try tester.click("Not installed");
    try t.expect(shown(&tester, "Available theme") and !shown(&tester, "Moon"));
    try tester.click("Install");
    try t.expectEqualStrings("available", shell.extensions.requested.?.install);
    shell.extensions.requested = null;
    // Both filter rows have an "All" button; reset the status one through its state.
    shell.extensions.status = .all;
    try tester.click("Search extensions…");
    tester.typeText("day");
    try t.expect(shown(&tester, "Sun") and !shown(&tester, "Moon") and !shown(&tester, "Broken"));
    try shell.extensions.query.?.setText("");
    tester.frame(view);
    try t.expect(shown(&tester, "Moon"));

    shell.extensions.rows = rows[0..1];
    tester.frame(view);
    try tester.click("Disable");
    try t.expectEqualStrings("moon", shell.extensions.requested.?.disable);
    shell.extensions.requested = null;
    // Opening again reuses the tab; closing returns to the companion tab.
    shell.showExtensions();
    tester.frame(view);
    try t.expectEqual(@as(usize, 1), countNamed(&tester, "Extensions"));
    try tester.click("Close extensions tab");
    try t.expect(!shell.extensions_open and shell.active_tab != .extensions);
}

test "language category precedes themes and filters available language packs" {
    const catalog: []const Row = &.{ rows[3], .{
        .id = "zig",
        .name = "Zig",
        .version = "0.4.2",
        .enabled = false,
        .installed = false,
        .bundled = true,
        .languages = true,
        .themes = false,
    } };
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(t.allocator);
    shell.extensions.rows = catalog;
    shell.showExtensions();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 640 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try t.expect((try tester.find("Languages")).x < (try tester.find("Themes")).x);
    try tester.click("Languages");
    try t.expect(shown(&tester, "Zig") and !shown(&tester, "Available theme"));
    try tester.click("Install");
    try t.expectEqualStrings("zig", shell.extensions.requested.?.install);
}

fn countNamed(tester: *ui.Tester, name: []const u8) usize {
    var n: usize = 0;
    for (tester.ctx.nodes.items) |node| {
        if (node.interactive and std.mem.eql(u8, node.name orelse continue, name)) n += 1;
    }
    return n;
}

test "uninstall asks for confirmation on the same card" {
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(t.allocator);
    shell.extensions.rows = rows[0..1];
    shell.showExtensions();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 640 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try tester.click("Uninstall");
    try t.expect(shell.extensions.requested == null);
    try tester.click("Confirm uninstall?");
    try t.expectEqualStrings("moon", shell.extensions.requested.?.uninstall);
}

test "without a config directory the page disables extension import" {
    var shell: shell_module.Shell = .{ .locale = .zh_cn };
    defer shell.deinit(t.allocator);
    shell.extensions.unavailable = true;
    shell.showExtensions();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 480, .h = 480 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try t.expect((try tester.node("导入扩展…")).semantic.button.disabled);
}

fn shown(tester: *ui.Tester, name: []const u8) bool {
    for (tester.ctx.nodes.items) |node| {
        if (std.mem.eql(u8, node.name orelse continue, name)) return true;
    }
    return false;
}

fn firstY(tester: *ui.Tester, name: []const u8) f32 {
    for (tester.ctx.nodes.items) |node| {
        if (std.mem.eql(u8, node.name orelse continue, name)) return node.rect.y;
    }
    return std.math.inf(f32);
}
