const std = @import("std");
const ui = @import("zigui_ui");
const Workspace = @import("workspace.zig").Workspace;
const project_data = @import("autocode_project_contract");
const E = @import("autocode_settings_contract").editor;
const P = E.panels;
const draw = @import("outline_panel.zig").draw;
test "outline groups validated excerpts and applies file and folder settings" {
    const t = std.testing;
    const Model = struct {
        space: Workspace,
        git: project_data.GitPanelResult,

        fn frame(self: *@This(), c: *ui.Context) void {
            draw(c, .en, &self.space, 450, &self.git);
        }
    };
    var model: Model = .{
        .space = .{ .status = .ready, .definition_results = .{
            .arena = .init(t.allocator),
            .mode = .multi_buffer,
            .generation = 1,
            .references = true,
            .rows = &.{
                .{ .path = "src/deep/b.zig", .point = .{ .line = 2 }, .hash = @splat(0), .draft = false, .first_line = 2, .lines = &.{"second hit"} },
                .{ .path = "src/deep/a.zig", .point = .{}, .hash = @splat(0), .draft = false, .lines = &.{"first hit"} },
                .{ .path = "src/deep/b.zig", .point = .{ .line = 4 }, .hash = @splat(0), .draft = false, .first_line = 4, .lines = &.{"third hit"} },
            },
        } },
        .git = .{ .ready = .{ .arena = .init(t.allocator), .changes = &.{
            .{ .path = "src/deep/b.zig", .worktree = .untracked },
            .{ .path = "elsewhere.zig", .worktree = .deleted },
        } } },
    };
    defer model.space.deinit(t.allocator);
    defer model.git.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 500, .h = 500 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.frame);
    const prefs = &model.space.editor_settings.global;
    tester.frame(view);
    try tester.expectText("src/deep");
    try tester.expectText("?");
    try t.expect(!tester.has("D"));
    const file_x = tester.ctx.node((try tester.node("a.zig")).last_child).rect.x;
    const folder_x = (try tester.find("src/deep")).x;
    prefs[@backingInt(E.Id.outline_panel_file_icons)] = .{ .flag = false };
    prefs[@backingInt(E.Id.outline_panel_git_status)] = .{ .flag = false };
    prefs[@backingInt(E.Id.outline_panel_folder_indicator)] = .{ .choice = @backingInt(P.FolderIndicator.both) };
    tester.frame(view);
    try t.expect(tester.ctx.node((try tester.node("a.zig")).last_child).rect.x < file_x);
    try t.expect((try tester.find("src/deep")).x > folder_x);
    try t.expect(!tester.has("?"));
    prefs[@backingInt(E.Id.outline_panel_auto_fold_dirs)] = .{ .flag = false };
    prefs[@backingInt(E.Id.outline_panel_multi_buffer_hide_symbols)] = .{ .flag = true };
    tester.frame(view);
    try tester.expectText("src");
    try tester.expectText("deep");
    try tester.expectText("b.zig");
    try t.expect(!tester.has("src/deep"));
    try t.expect(!tester.has("3:1  second hit"));
    model.space.edit_private = true;
    tester.frame(view);
    try t.expect(!tester.has("b.zig"));
    model.space.edit_private = false;
    prefs[@backingInt(E.Id.outline_panel_multi_buffer_hide_symbols)] = null;
    tester.frame(view);
    try tester.click("5:1  third hit");
    try t.expectEqual(@as(?usize, 2), model.space.definition_results.?.picked);
}
