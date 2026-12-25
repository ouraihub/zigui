//! Terminal settings page interactions with the read-only snapshot.
const ui = @import("zigui_ui");
const std = @import("std");
const settings = @import("autocode_settings_contract");
const page_module = @import("../../settings_page.zig");
const Page = page_module.Page;

test "terminal settings display custom values and request changes without mutating the snapshot" {
    const t = std.testing;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.drawWindow(c, .en, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{
        .terminal_settings = .{
            .shell = .{ .program = .{ .program = "pwsh.exe", .args = &.{"-NoProfile"} } },
            .working_directory = .{ .always = "C:/work" },
        },
        .terminal_buffer_font_size = 18,
        .terminal_save_failed = true,
        .terminal_families = &.{ "Consolas", "Cascadia Mono", "Segoe UI" },
    };
    defer page.deinit();
    page.show(.terminal);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    const view = ui.View.init(&page, View.draw);
    tester.frame(view);
    try tester.click("Expand Terminal");
    try tester.click("Environment");
    try tester.expectText("pwsh.exe");
    try tester.expectText("C:/work");
    try t.expect(!tester.has("Increase terminal font size"));

    try tester.click("Shell");
    try tester.click("Windows PowerShell");
    try t.expectEqualStrings("powershell.exe", page.requested.?.terminal.shell.program.program);
    try t.expectEqualStrings("pwsh.exe", page.terminal_settings.shell.program.program);
    try tester.click("Working directory");
    try tester.click("Home Directory");
    try t.expect(page.requested.?.terminal.working_directory == .always_home);
    try tester.click("Edit in settings.json");
    try t.expect(page.requested.? == .edit_terminal_json);
    page.requested = null;
    try tester.click("Edit in settings.json: Environment variables");
    try t.expect(page.requested.? == .edit_terminal_json);
    try tester.click("Reload terminal settings from JSON");
    try t.expect(page.requested.? == .reload_terminal_json);
    try tester.click("Edit in settings.json: Detect Virtual Environment");
    try t.expect(page.requested.? == .edit_terminal_json);

    try tester.click("Font");
    try tester.expectText("Could not save or reload terminal settings.");
    try tester.expectText("18.00");
    try t.expect(!tester.has("Shell"));
    const reset = "Reset terminal font size";
    const increase = "Increase terminal font size";
    const fallback = "Edit in settings.json: Fallback fonts";
    const stepper_end = try tester.find(increase);
    const json_action = try tester.find(fallback);
    const reset_icon = try tester.find(reset);
    const family_picker = try tester.find("Terminal font family");
    try t.expectApproxEqAbs(@as(f32, 75), family_picker.y - stepper_end.y, 1);
    try t.expectApproxEqAbs(@as(f32, 28), family_picker.h, 0.5);
    try t.expectApproxEqAbs(@as(f32, 868), family_picker.x + family_picker.w, 0.5);
    try t.expectApproxEqAbs(json_action.x + json_action.w, stepper_end.x + stepper_end.w, 1);
    try t.expect(reset_icon.x + reset_icon.w < stepper_end.x);
    try t.expect((try tester.node(reset)).semantic.button.disabled);
    try tester.click(increase);
    try t.expectEqual(@as(?f32, 19), page.requested.?.terminal.font_size);
    try tester.click("Decrease terminal font size");
    try t.expectEqual(@as(?f32, 17), page.requested.?.terminal.font_size);
    page.terminal_settings.font_size = settings.Terminal.max_font_size;
    tester.frame(view);
    try t.expect((try tester.node(increase)).semantic.button.disabled);
    try tester.click(reset);
    try t.expectEqual(@as(?f32, null), page.requested.?.terminal.font_size);
    try tester.click("Terminal font family");
    tester.typeText("cascadia");
    try t.expect(!tester.has("Segoe UI"));
    tester.key(.enter, .{});
    try t.expectEqualStrings("Cascadia Mono", page.requested.?.terminal.font_family.?);
    try t.expect(!tester.has("Search fonts"));
    page.terminal_settings.font_family = "Cascadia Mono";
    tester.frame(view);
    try tester.click("Reset font family");
    try t.expect(page.requested.? == .terminal and page.requested.?.terminal == .font_family);
    try t.expectEqual(@as(?[]const u8, null), page.requested.?.terminal.font_family);
    try tester.click(fallback);
    try t.expect(page.requested.? == .edit_terminal_json);

    tester.ctx.size.w = 520;
    tester.frame(view);
    const narrow_title = try tester.find("Font size");
    const narrow_stepper = try tester.find(increase);
    try t.expect(narrow_stepper.y >= narrow_title.y + narrow_title.h);
    page.requested = null;
    try tester.click(fallback);
    const narrow_action = try tester.find(fallback);
    try t.expect(narrow_action.x + narrow_action.w < tester.ctx.size.w);
    try t.expect(page.requested.? == .edit_terminal_json);

    tester.ctx.size.w = 900;
    tester.frame(view);
    try tester.click("Increase Font Weight");
    try t.expectEqual(@as(u16, 500), page.requested.?.terminal.font_weight);
    try tester.click("Display Settings");
    try tester.click("Cursor Shape");
    try tester.click("Hollow");
    try t.expectEqual(settings.Terminal.CursorShape.hollow, page.requested.?.terminal.cursor_shape);
    try tester.click("Behavior Settings");
    try tester.click("Copy on Select");
    try t.expect(page.requested.?.terminal.copy_on_select);
    try tester.click("Layout Settings");
    try tester.click("Dock Position");
    try tester.click("Right");
    try t.expectEqual(settings.Terminal.Dock.right, page.requested.?.terminal.dock);
    try tester.click("Advanced Settings");
    try tester.click("Decrease Max Scroll History Lines");
    try t.expectEqual(@as(u32, 9000), page.requested.?.terminal.max_scroll_history_lines);
    try tester.click("Edit Max Scroll History Lines");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("1234");
    tester.key(.enter, .{});
    try t.expectEqual(@as(u32, 1234), page.requested.?.terminal.max_scroll_history_lines);
    try tester.scroll("Settings Navigation", .{ .y = 170 });
    try tester.click("Toolbar");
    try tester.click("Breadcrumbs");
    try t.expect(page.requested.?.terminal.breadcrumbs);
    try tester.click("Scrollbar");
    try tester.click("Show Scrollbar");
    try tester.click("Always");
    try t.expectEqual(settings.Terminal.Scrollbar.always, page.requested.?.terminal.scrollbar);
}
