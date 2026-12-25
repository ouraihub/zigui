const std = @import("std");
const settings = @import("../root.zig");
const Config = settings.Config;
const t = std.testing;

test "appearance edits preserve sibling JSONC and reload both appearance sides" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const source =
        \\{
        \\  "theme": {"mode":"system", "light":"autocode Light", /* keep */ "dark":"autocode Dark Translucent",},
        \\  "markdown_preview": {"font_size":18, "open_markdown_files_in_preview":true,},
        \\  "terminal":{"font_size":17},
        \\}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = source });
    var themed = try Config.saveAppearance(t.allocator, t.io, tmp.dir, .{ .theme_mode = .dark });
    defer themed.deinit();
    try t.expectEqualStrings("autocode Dark Translucent", themed.configuredThemeName(.light));
    var markdown = try Config.saveAppearance(t.allocator, t.io, tmp.dir, .{ .markdown_code_font_family = "Consolas" });
    defer markdown.deinit();
    var lang = try Config.saveAppearance(t.allocator, t.io, tmp.dir, .{ .ui_language = .zh_cn });
    defer lang.deinit();
    var actual = try Config.load(t.allocator, t.io, tmp.dir);
    defer actual.deinit();
    try t.expectEqual(.zh_cn, actual.appearance.language.?);
    try t.expectEqual(@as(?f32, 18), actual.appearance.markdown_size);
    try t.expectEqualStrings("Consolas", actual.appearance.markdown_code_family.?);
    try t.expectEqual(@as(?f32, 17), actual.terminal.font_size);
    const saved = try tmp.dir.readFileAlloc(t.io, "settings.json", t.allocator, .limited(4096));
    defer t.allocator.free(saved);
    try t.expect(std.mem.indexOf(u8, saved, "/* keep */") != null);
    try t.expect(std.mem.indexOf(u8, saved, "\"open_markdown_files_in_preview\":true") != null);
    try t.expectError(error.InvalidSettings, Config.saveAppearance(t.allocator, t.io, tmp.dir, .{ .buffer_font_weight = 1000 }));
}

test "appearance JSONC retains editor font preferences independently of platform and theme" {
    var config = try Config.fromLayers(t.allocator, &.{.{ .settings =
        \\{"ui_language":"system", "ui_font_family":"Inter", "ui_font_weight":350, "ui_font_size":19,
        \\ "ui_font_features":{"calt":false}, "buffer_font_family":"Consolas", "buffer_font_size":17,
        \\ "buffer_line_height":{"custom":1.8}, "buffer_font_fallbacks":["A","B"],
        \\ "reduce_motion":"on", "text_rendering_mode":"grayscale", "multi_cursor_modifier":"cmd_or_ctrl",
        \\ "cursor_animation":{"enabled":true}, "wrap_guides":[80,120]}
    }});
    defer config.deinit();
    for ([_]settings.Appearance{ .light, .dark }) |side| {
        const theme = config.projectUi(side).theme;
        try t.expectEqualStrings("Inter", theme.font.family.?);
        try t.expectEqual(@as(u16, 350), @backingInt(theme.font_weight));
        try t.expectEqual(@as(f32, 19), theme.font_size);
        try t.expectEqual(@as(u32, 0), theme.font.features[0].value);
        try t.expectEqual(.grayscale, theme.text_rendering);
        try t.expect(theme.reduce_motion);
    }
    const a = config.appearance;
    try t.expectEqual(@as(f32, 1.8), a.buffer.line_height);
    try t.expectEqualStrings("B", a.buffer.font.fallbacks[1]);
    try t.expectEqualSlices(u16, &.{ 80, 120 }, a.editor.wrap_guides);
    try t.expectEqual(.ctrl_or_cmd, a.editor.multi_cursor_modifier);
    try t.expect(a.editor.cursor_animation);
}
