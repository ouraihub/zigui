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

    fn draw(s: *Scene, c: *ui.Context) void {
        if (s.sibling) |value| _ = ui.textField(c, s.label, value, .{ .key = "other" });
        const r = ui.textField(c, s.label, &s.value, s.options);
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
