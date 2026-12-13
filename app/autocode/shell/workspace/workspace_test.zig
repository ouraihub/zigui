//! Document navigation, masking, and source rendering through the workspace view.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const Workspace = @import("workspace.zig").Workspace;

test "source navigation clamps scalar positions and invalidates on replacement" {
    var space: Workspace = .{
        .selection = "notes.md",
        .preview = .{ .lines = &.{ "a😀é", "尾" } },
    };
    space.jumpTo(0, 2);
    try std.testing.expect(space.show_source);
    try std.testing.expectEqual(@as(usize, 5), space.navigation.?.start);
    space.jumpTo(99, 99);
    try std.testing.expectEqual(@as(usize, 1), space.navigation.?.line);
    try std.testing.expectEqual(@as(usize, 3), space.navigation.?.start);
    const snapshot = space.documentSnapshot();
    space.clearNavigation();
    try std.testing.expect(space.navigation == null);
    try std.testing.expect(!std.meta.eql(snapshot, space.documentSnapshot()));
}

test "source navigation reveals a row outside the initial viewport" {
    const t = std.testing;
    var lines: [100][]const u8 = @splat("ordinary row");
    lines[99] = "distant target";
    var space: Workspace = .{
        .status = .ready,
        .selection = "notes.txt",
        .preview = .{ .lines = &lines },
    };
    defer space.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 320 } });
    defer tester.deinit();
    const view = ui.View.init(&space, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 200);
        }
    }.draw);
    tester.frame(view);
    try t.expect(!tester.has("distant target"));
    space.jumpTo(99, 4);
    tester.frame(view);
    try tester.expectText("distant target");
    try t.expect(!space.navigation.?.reveal);
}

test "private preview and edit never publish a textbox, secret text, or a clipboard value" {
    const t = std.testing;
    var value = ui.EditBuffer.init(t.allocator);
    defer value.deinit();
    try value.setText("secret-editor-value");
    var space: Workspace = .{
        .status = .ready,
        .selection = ".env",
        .preview = .{ .lines = &.{"secret-preview-value"} },
        .edit = &value,
        .edit_dirty = true,
        .edit_private = true,
    };
    defer space.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 320 } });
    defer tester.deinit();
    const view = ui.View.init(&space, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 200);
        }
    }.draw);
    tester.frame(view);
    try t.expectEqualStrings(
        "secret-editor-value",
        (try tester.node("Document editor")).semantic.textbox.value.?,
    );
    try tester.click("Document editor");
    try t.expectEqual((try tester.node("Document editor")).id, tester.ctx.focus);
    space.masked = true;
    tester.frame(view);
    try tester.expectText("Private file content is hidden.");
    try t.expect(!tester.has("Document editor"));
    try t.expect(!tester.has("secret-preview-value"));
    try t.expect(!tester.has("secret-editor-value"));
    try t.expect(space.documentLines() == null);
    tester.ctx.input.pushKey(.{ .key = .a, .mods = .{ .ctrl = true } });
    tester.ctx.input.pushKey(.{ .key = .c, .mods = .{ .ctrl = true } });
    tester.frame(view);
    try t.expect(tester.clip.text == null);
}

test "Workspace projects the source typeface and fades only reported ranges" {
    const t = std.testing;
    const line = "keep 😀 fade";
    const font: ui.text_system.Font = .{
        .family = "Test code",
        .fallbacks = &.{"Test fallback"},
        .features = &.{.{ .tag = "liga".*, .value = 0 }},
    };
    const face: settings.Typeface = .{
        .font = font,
        .size = 20,
        .weight = .medium,
        .line_height = 1.7,
    };
    var space: Workspace = .{
        .status = .ready,
        .selection = "test.zig",
        .preview = .{ .lines = &.{line} },
        .buffer_typeface = face,
        .editor_appearance = .{ .unnecessary_code_fade = 0.25 },
        .lsp = .{ .status = .idle, .diagnostics = "unused binding" },
    };
    defer space.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 340 } });
    defer tester.deinit();
    const view = ui.View.init(&space, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 240);
        }
    }.draw);
    tester.frame(view);
    try t.expect(tester.has("1"));
    const plain = (try tester.node(line)).content.text.style;
    try t.expectEqualDeep(font, plain.font);
    try t.expectEqual(face.size, plain.size);
    try t.expectEqual(face.weight, plain.weight);
    space.lsp.status = .ready;
    space.lsp.unnecessary = &.{.{
        .start = .{ .line = 0, .character = 8 },
        .end = .{ .line = 0, .character = 12 },
    }};
    tester.frame(view);
    var kept = false;
    var faded = false;
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text) {
            const run = shape.text;
            if (std.mem.eql(u8, run.str, "keep 😀 ")) kept = run.color.a == tester.ctx.theme.text.a;
            if (std.mem.eql(u8, run.str, "fade")) {
                try t.expectEqualDeep(font, run.style.font);
                faded = run.color.a == tester.ctx.theme.text.a * 0.75;
            }
        };
    };
    try t.expect(kept and faded);
    space.editor_appearance.?.unnecessary_code_fade = 0;
    space.lsp.status = .idle;
    tester.frame(view);
    try t.expect((try tester.node(line)).content == .text);
    var edit = ui.EditBuffer.init(t.allocator);
    defer edit.deinit();
    try edit.setText(line);
    space.edit = &edit;
    space.edit_read_only = true;
    tester.frame(view);
    try t.expectEqualStrings(line, (try tester.node("Document editor")).semantic.textbox.value.?);
    try t.expect((try tester.node("Document editor")).style.border == null);
    var editor_run = false;
    var editor_number = false;
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text) {
            if (std.mem.eql(u8, shape.text.str, "1")) editor_number = true;
            if (!std.mem.eql(u8, shape.text.str, line)) continue;
            try t.expectEqualDeep(font, shape.text.style.font);
            try t.expectEqual(face.size, shape.text.style.size);
            try t.expectEqual(face.weight, shape.text.style.weight);
            editor_run = true;
        };
    };
    try t.expect(editor_run);
    try t.expect(editor_number);
    try tester.click("Document editor");
    tester.typeText("ignored");
    try t.expectEqualStrings(line, edit.text());
    var zig: settings.editor.Override = .{ .name = "Zig" };
    zig.values[@backingInt(settings.editor.Id.tab_size)] = .{ .number = 2 };
    zig.values[@backingInt(settings.editor.Id.hard_tabs)] = .{ .flag = true };
    space.editor_settings.languages = &.{zig};
    space.language_name = "Zig";
    space.edit_read_only = false;
    tester.frame(view);
    try tester.click("Document editor");
    try t.expect((try tester.node("Document editor")).style.border == null);
    tester.key(.end, .{ .ctrl = true });
    tester.key(.tab, .{});
    space.editor_settings.global[@backingInt(settings.editor.Id.gutter_line_numbers)] = .{
        .flag = false,
    };
    space.edit = null;
    tester.frame(view);
    try t.expect(!tester.has("1"));
    try t.expectEqualStrings(line ++ "\t", edit.text());
    space.clearProject(t.allocator);
    try t.expectEqualDeep(face, space.buffer_typeface.?);
}

test "live source positions reject partial scalars and clamp through the final empty line" {
    const t = std.testing;
    var edit = ui.EditBuffer.init(t.allocator);
    defer edit.deinit();
    try edit.setText("é\r\n😀\n");
    var space: Workspace = .{ .selection = "notes.md", .edit = &edit };
    defer space.deinit(t.allocator);
    space.markSource(0, 1, 2);
    space.markSource(1, 0, 3);
    space.markSource(1, 0, 5);
    space.markSource(3, 0, 0);
    try t.expect(space.navigation == null);
    space.markSource(1, 0, 4);
    try t.expectEqual(ui.EditRange{ .start = 4, .end = 8 }, space.navigation.?.editor_range.?);
    space.jumpTo(99, 99);
    try t.expectEqual(@as(usize, 2), space.navigation.?.line);
    try t.expectEqual(ui.EditRange{ .start = 9, .end = 9 }, space.navigation.?.editor_range.?);
    space.masked = true;
    try t.expect(space.documentSnapshot() == null);
    try t.expect(space.documentLines() == null);
}
