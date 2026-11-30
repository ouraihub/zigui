//! Editing, selection, clipboard, IME, and password acceptance using isolated UI frames.
const std = @import("std");
const ui = @import("zigui_ui");
const testing = std.testing;
const ctrl: ui.input.Mods = .{ .ctrl = true };
const extending: ui.input.Mods = .{ .shift = true };

const Scene = struct {
    value: ui.EditBuffer,
    options: ui.TextFieldOptions = .{},
    label: []const u8 = "Field",
    sibling: ?*ui.EditBuffer = null,
    submits: usize = 0,
    failed: bool = false,
    count: usize = 0,

    fn draw(s: *Scene, c: *ui.Context) void {
        if (s.sibling) |value| _ = ui.textField(c, s.label, value, .{ .key = "other" });
        const r = ui.textField(c, s.label, &s.value, s.options);
        s.count = r.selections.len;
        if (r.failure != null) s.failed = true;
        if (r.submitted) s.submits += 1;
    }
};

test "text field replaces UTF-8 selections and undoes cut and paste" {
    var scene: Scene = .{ .value = .init(testing.allocator) };
    defer scene.value.deinit();
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    t.frame(ui.View.init(&scene, Scene.draw));
    t.key(.tab, .{});
    t.typeText("one 中😀");
    t.key(.left, extending);
    t.key(.x, ctrl);
    try testing.expectEqualStrings("one 中", scene.value.text());
    t.key(.home, .{});
    t.key(.right, ctrl);
    t.key(.v, ctrl);
    try testing.expectEqualStrings("one 😀中", scene.value.text());
    t.key(.z, ctrl);
    try testing.expectEqualStrings("one 中", scene.value.text());
    t.key(.z, ctrl);
    try testing.expectEqualStrings("one 中😀", scene.value.text());
    t.typeText("二");
    try testing.expectEqualStrings("one 中二", scene.value.text());
    t.key(.enter, .{});
    try testing.expectEqual(@as(usize, 1), scene.submits);
    try testing.expect(!scene.failed);
}

test "multiline movement and newline insertion use the current row" {
    var scene: Scene = .{ .value = .init(testing.allocator), .options = .{ .rows = 3 } };
    defer scene.value.deinit();
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    t.frame(ui.View.init(&scene, Scene.draw));
    t.key(.tab, .{});
    t.typeText("abc");
    t.key(.enter, .{});
    t.typeText("xy");
    t.key(.up, .{});
    t.typeText("!");
    try testing.expectEqualStrings("ab!c\nxy", scene.value.text());
    t.key(.enter, ctrl);
    try testing.expectEqual(@as(usize, 1), scene.submits);
}

test "preedit changes the field pixels and not the committed selection" {
    var scene: Scene = .{ .value = .init(testing.allocator) };
    defer scene.value.deinit();
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    t.frame(view);
    t.key(.tab, .{});
    t.typeText("X");
    t.key(.a, ctrl);
    var before = try t.render(.white);
    defer before.deinit(testing.allocator);
    t.ctx.input.preedit = .{ .owner = t.ctx.focus, .text = "zhong", .caret = 5 };
    t.frame(view);
    var marked = try t.render(.white);
    defer marked.deinit(testing.allocator);
    try testing.expect(!std.mem.eql(u32, before.data, marked.data));
    t.key(.enter, ctrl);
    try testing.expectEqual(@as(usize, 0), scene.submits);
    try testing.expectEqualStrings("X", scene.value.text());
    t.ctx.input.preedit = null;
    t.ctx.input.ime_commit = "中";
    t.frame(view);
    try testing.expectEqualStrings("中", scene.value.text());
}

test "translated fields keep their selection and composition when a same-name sibling appears" {
    var other = ui.EditBuffer.init(testing.allocator);
    defer other.deinit();
    var scene: Scene = .{ .value = .init(testing.allocator), .options = .{ .key = "primary" } };
    defer scene.value.deinit();
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    t.frame(view);
    t.key(.tab, .{});
    t.typeText("A😀Z");
    t.key(.left, .{});
    t.key(.left, extending);
    const owner = t.ctx.focus;
    t.ctx.input.preedit = .{ .owner = owner, .text = "zhong", .caret = 5 };

    scene.label = "输入";
    scene.sibling = &other;
    t.frame(view);
    try testing.expectEqual(owner, t.ctx.focus);
    try testing.expectEqual(owner, t.ctx.ime_caret.?.owner);
    try testing.expectEqual(@as(u32, 0), t.ctx.duplicates);
    t.key(.enter, ctrl);
    try testing.expectEqualStrings("A😀Z", scene.value.text());
    try testing.expectEqual(@as(usize, 0), scene.submits);
    t.ctx.input.preedit = null;
    t.ctx.input.ime_commit = "中";
    t.frame(view);
    try testing.expectEqualStrings("A中Z", scene.value.text());
    try testing.expectEqualStrings("", other.text());
}

test "password values never reach semantics, pixels, or the clipboard" {
    var scene: Scene = .{ .value = .init(testing.allocator), .options = .{ .password = true } };
    defer scene.value.deinit();
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    try scene.value.setText("secret");
    t.frame(view);
    t.key(.tab, .{});
    t.key(.a, ctrl);
    t.key(.c, ctrl);
    t.key(.x, ctrl);
    try testing.expect(t.clip.text == null);
    try testing.expectEqualStrings("secret", scene.value.text());
    try testing.expect((try t.node("Field")).semantic.textbox.value == null);
    try testing.expect(!t.has("secret"));
    var first = try t.render(.white);
    defer first.deinit(testing.allocator);
    try scene.value.setText("密🗝abcd");
    t.frame(view);
    t.key(.a, ctrl);
    var second = try t.render(.white);
    defer second.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, first.data, second.data);
}

test "adaptive editor uses visual lines for caret, clicks, selection and IME" {
    var scene: Scene = .{
        .value = .init(testing.allocator),
        .options = .{ .max_rows = 3, .wrap = true, .submit = .enter },
    };
    defer scene.value.deinit();
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 68, .h = 180 } });
    defer t.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    t.frame(view);
    t.key(.tab, .{});
    const line = t.ctx.text.lineHeight(.{ .size = t.ctx.theme.font_size });
    const initial = try t.find("Field");
    t.typeText("1234567中😀");
    const wrapped = try t.find("Field");
    try testing.expectApproxEqAbs(initial.h + line, wrapped.h, 0.01);
    t.key(.home, .{});
    t.key(.up, .{});
    const first = t.ctx.ime_caret.?.rect;
    t.key(.down, .{});
    try testing.expectApproxEqAbs(first.y + line, t.ctx.ime_caret.?.rect.y, 0.01);
    const pad = t.ctx.theme.controls.gap;
    t.clickAt(.{ .x = wrapped.x + pad + 1, .y = wrapped.y + pad + line + 1 });
    t.key(.right, extending);
    t.ctx.input.preedit = .{ .owner = t.ctx.focus, .text = "新", .caret = "新".len };
    t.key(.enter, .{});
    try testing.expectEqual(@as(usize, 0), scene.submits);
    t.ctx.input.preedit = null;
    t.ctx.input.ime_commit = "新";
    t.key(.enter, .{});
    try testing.expectEqual(@as(usize, 0), scene.submits);
    try testing.expectEqualStrings("1234567新😀", scene.value.text());
    t.key(.end, ctrl);
    t.key(.enter, extending);
    t.typeText("more\nlast\nend");
    try testing.expectApproxEqAbs(initial.h + 2 * line, (try t.find("Field")).h, 0.01);
    try testing.expect(t.ctx.ime_caret.?.rect.y + line <= (try t.find("Field")).h);
    t.key(.enter, .{});
    try testing.expectEqual(@as(usize, 1), scene.submits);
    scene.options.submit = .modifier_enter;
    t.key(.enter, .{});
    try testing.expect(std.mem.endsWith(u8, scene.value.text(), "end\n"));
    t.key(.enter, ctrl);
    try testing.expectEqual(@as(usize, 2), scene.submits);
}

test "multicursor edits and undoes selected graphemes atomically, then yields to IME" {
    var scene: Scene = .{ .value = .init(testing.allocator), .options = .{ .rows = 4, .appearance = .{ .multi_cursor_modifier = .alt } } };
    defer scene.value.deinit();
    const first = "e\u{301}";
    const second = "👩🏽‍💻";
    try scene.value.setText(first ++ "\n" ++ second ++ "\nz");
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    t.frame(view);
    const r = try t.find("Field");
    const pad = t.ctx.theme.controls.gap;
    const h = t.ctx.text.lineHeight(.{ .size = t.ctx.theme.font_size });
    const p: ui.Point = .{ .x = r.x + pad, .y = r.y + pad + 1 };
    const q: ui.Point = .{ .x = p.x, .y = p.y + h };
    t.clickAt(p);
    t.ctx.input.pointer_mods = .{ .alt = true };
    t.clickAt(q);
    try testing.expectEqual(@as(usize, 2), scene.count);
    t.clickAt(q);
    try testing.expectEqual(@as(usize, 1), scene.count);
    t.clickAt(q);
    t.key(.right, extending);
    const rev = scene.value.revision;
    t.key(.x, ctrl);
    try testing.expectEqualStrings(first ++ "\n" ++ second, t.clip.text.?);
    try testing.expectEqualStrings("\n\nz", scene.value.text());
    try testing.expectEqual(rev + 1, scene.value.revision);
    t.key(.z, ctrl);
    try testing.expectEqual(@as(usize, 2), scene.count);
    try testing.expectEqualStrings(first ++ "\n" ++ second ++ "\nz", scene.value.text());
    t.typeText("!");
    try testing.expectEqualStrings("!\n!\nz", scene.value.text());
    t.key(.z, ctrl);
    t.key(.v, ctrl);
    try testing.expectEqualStrings(first ++ "\n" ++ second ++ "\n" ++ first ++ "\n" ++ second ++ "\nz", scene.value.text());
    t.key(.z, ctrl);
    t.ctx.input.preedit = .{ .owner = t.ctx.focus, .text = "中", .caret = "中".len };
    t.frame(view);
    try testing.expectEqual(@as(usize, 1), scene.count);
    t.ctx.input.preedit = null;
    t.ctx.input.ime_commit = "中";
    t.frame(view);
    try testing.expectEqualStrings("中\n" ++ second ++ "\nz", scene.value.text());
    try testing.expect(!scene.failed);
}

test "editor appearance paints, schedules motion and preserves logical caret" {
    var scene: Scene = .{ .value = .init(testing.allocator), .options = .{ .rows = 3 } };
    defer scene.value.deinit();
    try scene.value.setText("same same\nsame");
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    t.frame(view);
    t.key(.tab, .{});
    t.key(.left, .{ .ctrl = true, .shift = true });
    var plain = try t.render(.white);
    defer plain.deinit(testing.allocator);
    scene.options.appearance = .{
        .current_line_highlight = .all,
        .selection_highlight = true,
        .rounded_selection = true,
        .minimum_contrast_for_highlights = 90,
        .show_wrap_guides = true,
        .wrap_guides = &.{14},
        .cursor_shape = .hollow,
        .cursor_blink = true,
        .cursor_animation = true,
        .hide_mouse = .on_typing_and_action,
    };
    t.frame(view);
    try testing.expectEqual(@as(?u32, 500), t.ctx.frame_after_ms);
    var styled = try t.render(.white);
    defer styled.deinit(testing.allocator);
    try testing.expect(!std.mem.eql(u32, plain.data, styled.data));
    t.ctx.time_ms = 500;
    t.frame(view);
    var blink_off = try t.render(.white);
    defer blink_off.deinit(testing.allocator);
    try testing.expect(!std.mem.eql(u32, styled.data, blink_off.data));
    const initial = t.ctx.ime_caret.?.rect;
    t.key(.end, .{});
    try testing.expectEqual(@as(?u32, 16), t.ctx.frame_after_ms);
    try testing.expect(t.ctx.ime_caret.?.rect.x > initial.x);
    try testing.expectEqual(t.ctx.focus, t.ctx.pointer_hidden_owner);
    scene.options.appearance.reduce_motion = true;
    t.frame(view);
    try testing.expect(t.ctx.frame_after_ms == null);
    scene.options.appearance.hide_mouse = .never;
    t.frame(view);
    try testing.expectEqual(@as(ui.Id, 0), t.ctx.pointer_hidden_owner);
}

test "code field inserts tab stops, indents new lines and leaves focus with Ctrl Tab" {
    var sibling = ui.EditBuffer.init(testing.allocator);
    defer sibling.deinit();
    var scene: Scene = .{ .value = .init(testing.allocator), .sibling = &sibling, .options = .{ .rows = 4, .indent = .{ .tab_size = 2 } } };
    defer scene.value.deinit();
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    t.frame(ui.View.init(&scene, Scene.draw));
    t.key(.tab, .{});
    t.key(.tab, .{});
    t.typeText("a");
    t.key(.tab, .{});
    t.typeText("{");
    t.key(.enter, .{});
    try testing.expectEqualStrings("a {\n  ", scene.value.text());
    t.key(.tab, extending);
    try testing.expectEqualStrings("a {\n", scene.value.text());
    t.key(.z, ctrl);
    try testing.expectEqualStrings("a {\n  ", scene.value.text());
    scene.options.indent.?.hard_tabs = true;
    t.key(.tab, .{});
    try testing.expectEqualStrings("a {\n  \t", scene.value.text());
    t.key(.tab, ctrl);
    t.typeText("other");
    try testing.expectEqualStrings("other", sibling.text());
}

test "a bounded column setting changes visual navigation without changing document bytes" {
    var scene: Scene = .{ .value = .init(testing.allocator), .options = .{ .rows = 4, .wrap = true, .wrap_column = 4 } };
    defer scene.value.deinit();
    try scene.value.setText("0123456789");
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    t.frame(ui.View.init(&scene, Scene.draw));
    t.key(.tab, .{});
    const bottom = t.ctx.ime_caret.?.rect.y;
    t.key(.up, .{});
    try testing.expect(t.ctx.ime_caret.?.rect.y < bottom);
    try testing.expectEqualStrings("0123456789", scene.value.text());
}

test "code field surrounds selection, skips its closer and continues line comments" {
    var scene: Scene = .{ .value = .init(testing.allocator), .options = .{
        .rows = 4,
        .indent = .{ .line_comment_prefix = "// " },
        .auto_close_brackets = true,
        .auto_surround = true,
        .middle_click_paste = true,
    } };
    defer scene.value.deinit();
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    t.frame(view);
    t.key(.tab, .{});
    t.typeText("one");
    t.key(.a, ctrl);
    t.typeText("[");
    try testing.expectEqualStrings("[one]", scene.value.text());
    t.key(.z, ctrl);
    try testing.expectEqualStrings("one", scene.value.text());
    t.key(.end, .{});
    t.typeText("(");
    t.typeText("x");
    t.typeText(")");
    try testing.expectEqualStrings("one(x)", scene.value.text());
    t.typeText("[");
    t.key(.backspace, .{});
    try testing.expectEqualStrings("one(x)", scene.value.text());
    try scene.value.setText("  // note");
    t.frame(view);
    t.key(.enter, .{});
    try testing.expectEqualStrings("  // note\n  // ", scene.value.text());
    try testing.expect(t.ctx.clipboard.?.write("pasted "));
    const r = try t.find("Field");
    t.moveTo(.{ .x = r.x + 1, .y = r.y + 1 });
    t.ctx.input.secondary_pressed = .middle;
    t.frame(view);
    try testing.expectEqualStrings("pasted   // note\n  // ", scene.value.text());
}

test "document gutter and scrollbars follow preferences without editing the buffer" {
    var scene: Scene = .{ .value = .init(testing.allocator), .options = .{
        .rows = 4,
        .mono = true,
        .viewport = .{ .line_numbers = .relative, .scroll = .{ .bars = .always } },
    } };
    defer scene.value.deinit();
    const src = "zero\none\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine";
    try scene.value.setText(src);
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    t.frame(view);
    try testing.expect(t.has("Vertical scrollbar"));
    try testing.expect(paintedText(&t, "1"));
    try t.scroll("Field", .{ .y = 1000 });
    try testing.expect(paintedText(&t, "nine"));
    try testing.expect(!paintedText(&t, "zero"));
    const track = try t.find("Vertical scrollbar");
    t.clickAt(.{ .x = track.center().x, .y = track.y + 1 });
    try testing.expect(paintedText(&t, "zero"));
    scene.options.viewport.scroll.?.wheel_zoom = true;
    t.ctx.input.pointer_mods = ctrl;
    const bounds = try t.find("Field");
    t.scrollAt(bounds.center(), .{ .y = ui.input.wheel_points_per_notch });
    try testing.expectEqual(bounds.h, (try t.find("Field")).h);
    try testing.expect(paintedText(&t, "zero"));
    var scaled = false;
    for (t.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| {
            if (shape == .text and std.mem.eql(u8, shape.text.str, "zero"))
                scaled = shape.text.style.size == t.ctx.theme.font_size + 1;
        }
    };
    try testing.expect(scaled);
    scene.options.viewport.line_numbers = null;
    scene.options.viewport.scroll.?.vertical = false;
    t.frame(view);
    try testing.expect(!t.has("Vertical scrollbar"));
    try testing.expect(!paintedText(&t, "1"));
    try testing.expectEqualStrings(src, scene.value.text());
}

fn paintedText(t: *ui.Tester, str: []const u8) bool {
    for (t.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| {
            if (shape == .text and std.mem.eql(u8, shape.text.str, str)) return true;
        }
    };
    return false;
}

test "bracket and whitespace paint does not change text or selection" {
    var scene: Scene = .{ .value = .init(testing.allocator), .options = .{ .rows = 3, .mono = true } };
    defer scene.value.deinit();
    const src = "    ( [ x ] )\t ";
    try scene.value.setText(src);
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&scene, Scene.draw);
    t.frame(view);
    try testing.expect(paintedText(&t, src));
    scene.options.decorations = .{ .brackets = true, .whitespace = .all, .indent = .{} };
    t.frame(view);
    try testing.expect(paintedText(&t, "("));
    try testing.expect(paintedText(&t, "["));
    try testing.expectEqualStrings(src, scene.value.text());
}
