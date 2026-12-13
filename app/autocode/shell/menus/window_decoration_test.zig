//! Window caption controls and title-bar pickers under both decoration modes.
const std = @import("std");
const ui = @import("zigui_ui");
const shell_module = @import("../root.zig");
const settings = @import("autocode_settings_contract");
const t = std.testing;

test "system decoration keeps application menus without client caption controls" {
    var shell: shell_module.Shell = .{ .locale = .en, .native_caption = true };
    defer shell.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 600 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try t.expect(!tester.has("Minimize") and !tester.has("Maximize") and !tester.has("Close"));
    try t.expectEqual(@as(usize, 0), tester.ctx.regions.items.len);
    try tester.click("Application menu");
    try tester.click("Settings…");
    try t.expect(shell.preferences.open);
}

test "client decoration places project, worktree and branch pickers beside the menu" {
    const E = settings.editor;
    var app: shell_module.Shell = .{ .locale = .en, .project_name = "layout-fixture", .git_worktree = "main", .git_branch = "release" };
    app.security.mode = .trusted;
    app.recent_projects = &.{"D:/other-project"};
    defer app.deinit(t.allocator);
    app.workspace.editor_settings.global[@backingInt(E.Id.title_bar_button_layout)] =
        .{ .text = "close:minimize,maximize" };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&app, shell_module.Shell.view);
    tester.frame(view);
    const menu_button = try tester.find("Application menu");
    const recent = try tester.find("Recent Projects");
    const worktree = try tester.find("Worktree");
    const slash = try tester.find("/");
    const branch = try tester.find("Local Branches");
    try t.expect(recent.x >= menu_button.x + menu_button.w);
    try t.expect(recent.x + recent.w <= worktree.x and worktree.x + worktree.w <= slash.x and slash.x + slash.w <= branch.x);
    for ([_][]const u8{ "layout-fixture", "main", "release" }) |name| {
        const text = (try tester.node(name)).content.text;
        try t.expectEqual(@as(usize, 1), text.lines.len);
        try t.expect(!text.lines[0].ellipsis);
    }
    try t.expect(!tester.has("Autocode  /  layout-fixture"));

    try tester.click("Recent Projects");
    const recent_popup = try tester.find(app.locale.text(.open_recent));
    try t.expectApproxEqAbs(recent.x, recent_popup.x, 0.5);
    tester.key(.enter, .{});
    try t.expectEqualStrings("D:/other-project", app.recent_request.?);

    try tester.click("Worktree");
    app.title_worktrees.entries = &.{
        .{ .name = "main", .path = "D:/layout-fixture" },
        .{ .name = "feature", .path = "D:/feature", .branch = "feature-branch" },
    };
    tester.frame(view);
    const tree_popup = try tester.find("Local Worktrees");
    try t.expectApproxEqAbs(worktree.x, tree_popup.x, 0.5);
    try tester.click("D:/feature");
    try t.expectEqualStrings("D:/feature", app.title_worktrees.picked.?);
    try t.expect(!app.navigation.open);

    try tester.click("Local Branches");
    try t.expect(app.git_history.open and app.git_history.view == .branches);
    tester.key(.escape, .{});
    try t.expect(!app.git_history.open);
    app.workspace.editor_settings.global[@backingInt(E.Id.title_bar_show_worktree_name)] = .{ .flag = false };
    tester.frame(view);
    try t.expect(!tester.has("Worktree") and !tester.has("/") and tester.has("Local Branches"));
}
