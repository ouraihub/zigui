//! Editor page persistence: JSONC edits keep comments, variant shapes and language scopes.
const std = @import("std");
const settings = @import("../root.zig");
const E = @import("autocode_settings_contract").editor;
const t = std.testing;

fn save(tmp: *t.TmpDir, change: E.Change) !settings.Config {
    return settings.Config.saveEditor(t.allocator, t.io, tmp.dir, change, null);
}

test "editor saves keep JSONC, write variant payloads and clear language overrides" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = "// keep me\n{\"tab_size\": 2, /* also */ \"languages\": {\"Zig\": {}},}\n" });

    var a = try save(&tmp, .{ .id = .tab_size, .language = "Zig", .value = .{ .number = 8 } });
    a.deinit();
    var b = try save(&tmp, .{ .id = .autosave, .value = .{ .choice = 1 } });
    b.deinit();
    var c = try save(&tmp, .{ .id = .autosave_delay, .value = .{ .number = 400 } });
    c.deinit();
    // A language request for a global-only field writes the root value.
    var d = try save(&tmp, .{ .id = .gutter_line_numbers, .language = "Zig", .value = .{ .flag = false } });
    defer d.deinit();
    try t.expectEqual(@as(f32, 8), d.editor.number(.tab_size, "Zig"));
    try t.expectEqual(@as(f32, 2), d.editor.number(.tab_size, null));
    try t.expectEqual(E.Autosave.after_delay, d.editor.choice(E.Autosave, .autosave, null));
    try t.expectEqual(@as(f32, 400), d.editor.number(.autosave_delay, null));
    try t.expect(!d.editor.flag(.gutter_line_numbers, null));

    const text = try tmp.dir.readFileAlloc(t.io, "settings.json", t.allocator, .limited(4096));
    defer t.allocator.free(text);
    try t.expect(std.mem.indexOf(u8, text, "// keep me") != null);
    try t.expect(std.mem.indexOf(u8, text, "/* also */") != null);

    var e = try save(&tmp, .{ .id = .tab_size, .language = "Zig", .value = null });
    defer e.deinit();
    try t.expectEqual(@as(f32, 2), e.editor.number(.tab_size, "Zig"));
    try t.expectError(error.InvalidSettings, save(&tmp, .{ .id = .tab_size, .language = "a\"b", .value = .{ .number = 3 } }));
}

test "language overrides inherit the global value and then the reference default" {
    var s: E.Settings = .{};
    try t.expectEqual(@as(f32, 4), s.number(.tab_size, "Zig"));
    s.global[@backingInt(E.Id.tab_size)] = .{ .number = 2 };
    var zig: E.Override = .{ .name = "Zig" };
    zig.values[@backingInt(E.Id.hard_tabs)] = .{ .flag = true };
    s.languages = &.{zig};
    try t.expectEqual(@as(f32, 2), s.number(.tab_size, "Zig"));
    try t.expect(s.flag(.hard_tabs, "Zig"));
    try t.expect(!s.flag(.hard_tabs, null));
    try t.expectEqual(null, s.explicit(.tab_size, "Zig"));
    try t.expectEqual(E.Autosave.off, s.choice(E.Autosave, .autosave, null));
    for (E.fields) |entry| if (entry.when) |when| try t.expect(E.field(when.id).kind == .choice);
}

test "language tools settings survive JSONC writes and change server and file type resolution" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data =
        \\// Retain these manually maintained settings on GUI writes.
        \\{"file_type_associations":{"Zig":["*.zig.inc","Buildfile"]},
        \\ "language_servers":["missing","..."], "languages":{"Zig":{"completions":{"lsp":false}}},}
    });
    var installed = try settings.Config.changeExtensions(t.allocator, t.io, tmp.dir, .{ .install = .{ .path = "examples/extensions/zig" } });
    defer installed.deinit();
    try t.expectEqualStrings("Zig", installed.matchLanguage("sub/hello.ZIG.INC").?.definition.name);
    try t.expectEqualStrings("Zig", installed.matchLanguage("sub/Buildfile").?.definition.name);
    try t.expect(installed.matchLanguage("sub/notzig.inc") == null);
    try t.expectEqualStrings("zls", installed.languageServer("Zig").?.definition.id);
    try t.expect(!installed.editor.flag(.completions_lsp, "Zig"));
    try t.expect(installed.editor.flag(.completions_lsp, "Rust"));

    var disabled = try save(&tmp, .{ .id = .enable_language_server, .language = "Zig", .value = .{ .flag = false } });
    defer disabled.deinit();
    try t.expect(disabled.languageServer("Zig") == null);
    var reset = try save(&tmp, .{ .id = .enable_language_server, .language = "Zig", .value = null });
    defer reset.deinit();
    try t.expectEqualStrings("zls", reset.languageServer("Zig").?.definition.id);

    const text = try tmp.dir.readFileAlloc(t.io, "settings.json", t.allocator, .limited(4096));
    defer t.allocator.free(text);
    try t.expect(std.mem.indexOf(u8, text, "// Retain these manually maintained settings") != null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = "{\"language_servers\":[\"...\",\"!zls\"]}" });
    var excluded = try settings.Config.load(t.allocator, t.io, tmp.dir);
    defer excluded.deinit();
    try t.expect(excluded.languageServer("Zig") == null);
}

test "window decoration preference roundtrips without rewriting other settings" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = "// Keep\n{\"search_wrap\": false}\n" });
    var native = try save(&tmp, .{ .id = .window_decorations, .value = .{ .choice = @backingInt(E.WindowDecorations.server) } });
    defer native.deinit();
    var loaded = try settings.Config.load(t.allocator, t.io, tmp.dir);
    defer loaded.deinit();
    try t.expectEqual(E.WindowDecorations.server, loaded.editor.choice(E.WindowDecorations, .window_decorations, null));
    try t.expect(!loaded.editor.flag(.search_wrap, null));
}

test "window decoration preference preserves custom buttons and nested layout settings" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "settings.json",
        .data = "{\"title_bar\":{\"button_layout\":\"close:minimize,maximize\"}," ++
            "\"centered_layout\":{\"left_padding\":0.1}}",
    });
    var edited = try save(&tmp, .{ .id = .centered_layout_right_padding, .value = .{ .number = 0.3 } });
    defer edited.deinit();
    try t.expectEqualStrings("close:minimize,maximize", edited.editor.get(.title_bar_button_layout, null).?.text);
    try t.expectEqual(@as(f32, 0.1), edited.editor.number(.centered_layout_left_padding, null));
    try t.expectEqual(@as(f32, 0.3), edited.editor.number(.centered_layout_right_padding, null));
}
