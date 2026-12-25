//! Editor settings page: generated rows, language scoping and queued changes.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const E = settings.editor;
const Page = @import("../../settings_page.zig").Page;
const t = std.testing;

const View = struct {
    fn draw(page: *Page, c: *ui.Context) void {
        page.drawWindow(c, .en, .configured, settings.light_theme_name);
    }
};

test "editor page scopes language rows, queues saves and resets overrides" {
    var zig: E.Override = .{ .name = "Zig" };
    zig.values[@backingInt(E.Id.tab_size)] = .{ .number = 8 };
    var page: Page = .{
        .editor_settings = .{ .languages = &.{zig} },
        .editor_languages = &.{ "Rust", "Zig" },
    };
    defer page.deinit();
    page.show(.editor);
    page.topic_index = 10; // Indentation
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 900 } });
    defer tester.deinit();
    const view = ui.View.init(&page, View.draw);
    tester.frame(view);

    // All Languages shows the reference default and has no override to reset.
    try t.expect(!tester.has("Reset Tab Size"));
    try tester.click("Increase Tab Size");
    const global = page.requested.?.editor;
    try t.expectEqual(E.Id.tab_size, global.id);
    try t.expectEqual(null, global.language);
    try t.expectEqual(@as(f32, 5), global.value.?.number);

    // Choosing Zig edits its override; the inherited row shows the override value.
    page.requested = null;
    try tester.click("Language");
    tester.key(.down, .{});
    tester.key(.down, .{});
    tester.key(.enter, .{});
    try t.expectEqualStrings("Zig", page.editor_language.?);
    try tester.click("Hard Tabs");
    const scoped = page.requested.?.editor;
    try t.expectEqualStrings("Zig", scoped.language.?);
    try t.expect(scoped.value.?.flag);
    page.requested = null;
    try tester.click("Reset Tab Size");
    try t.expectEqual(null, page.requested.?.editor.value);

    // Variant payload rows appear only for their variant.
    page.topic_index = 0;
    tester.frame(view);
    try t.expect(!tester.has("Increase Delay (milliseconds)"));
    page.editor_settings.global[@backingInt(E.Id.autosave)] = .{ .choice = 1 };
    tester.frame(view);
    try t.expect(tester.has("Increase Delay (milliseconds)"));
}

test "every editor group renders all of its fields" {
    var page: Page = .{};
    defer page.deinit();
    page.show(.editor);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 900 } });
    defer tester.deinit();
    for (E.groups, 0..) |_, group| {
        page.topic_index = group;
        tester.frame(ui.View.init(&page, View.draw));
        for (E.fields) |f| if (f.group == group and f.when == null) {
            if (f.kind == .json) {
                const name = try std.fmt.allocPrint(t.allocator, "Edit in settings.json: {s}", .{f.title.en});
                defer t.allocator.free(name);
                try t.expect(tester.has(name));
            } else try t.expect(tester.has(f.title.en) or tester.has(try std.fmt.allocPrint(tester.ctx.alloc(), "Edit {s}", .{f.title.en})));
        };
    }
}

test "languages and tools topics support search and scoped changes through Configure" {
    var page: Page = .{ .editor_languages = &.{"Zig"} };
    defer page.deinit();
    page.show(.languages_tools);
    page.topic_index = @backingInt(E.language_tools.Group.languages);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 840 } });
    defer tester.deinit();
    const view = ui.View.init(&page, View.draw);
    tester.frame(view);
    try tester.click("Configure: Zig");
    try t.expectEqualStrings("Zig", page.editor_language.?);
    tester.frame(view);
    try tester.click("Enable Language Server");
    const edit = page.requested.?.editor;
    try t.expectEqual(E.Id.enable_language_server, edit.id);
    try t.expectEqualStrings("Zig", edit.language.?);
    try t.expect(!edit.value.?.flag);

    tester.key(.f, .{ .ctrl = true });
    tester.typeText("获取超时");
    try t.expect(tester.has("LSP Completions"));
    try tester.click("LSP Completions");
    try t.expect(tester.has("Insert Mode"));
    try t.expect(!tester.has("Enable Language Server"));
}

test "Debugger settings General shows all controls and queues a global change" {
    var page: Page = .{};
    defer page.deinit();
    page.show(.debugger);
    page.topic_index = 0;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 743 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, View.draw));
    for (E.debugger.fields) |field|
        try t.expect(tester.has(if (field.kind == .number) "Edit Timeout" else field.title.en));
    try tester.click("Save Breakpoints");
    const change = page.requested.?.editor;
    try t.expectEqual(E.Id.debugger_save_breakpoints, change.id);
    try t.expectEqual(null, change.language);
    try t.expect(!change.value.?.flag);
}
