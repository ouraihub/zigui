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
