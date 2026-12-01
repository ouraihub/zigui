const std = @import("std");
const ui = @import("zigui_ui");
const t = std.testing;
const ctrl: ui.input.Mods = .{ .ctrl = true };
const shift: ui.input.Mods = .{ .shift = true };

const Scene = struct {
    value: ui.EditBuffer = .init(t.allocator),
    options: ui.TextFieldOptions = .{ .rows = 3, .linked_editing = true },
    response: ui.TextFieldResponse = .{},

    fn draw(s: *Scene, c: *ui.Context) void {
        s.response = ui.textField(c, "Linked", &s.value, s.options);
    }

    fn expectSelection(s: *const Scene, anchor: usize, caret: usize) !void {
        try t.expectEqual(ui.EditRange{ .start = anchor, .end = caret }, s.response.selection.?);
        try t.expectEqual(@as(usize, 1), s.response.selections.len);
    }
};

const links: []const ui.EditRange = &.{ .{ .start = 4, .end = 7 }, .{ .start = 0, .end = 3 } };

test "linked replacement keeps the primary caret and undoes the whole batch" {
    var s: Scene = .{};
    defer s.value.deinit();
    try s.value.setText("foo\nfoo");
    s.options.linked_ranges = links;
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&s, Scene.draw));
    tester.key(.tab, .{});
    tester.key(.left, shift);
    tester.key(.left, shift);
    try s.expectSelection(7, 5);

    const revision = s.value.revision;
    tester.typeText("BAR");
    try t.expectEqualStrings("fBAR\nfBAR", s.value.text());
    try t.expectEqual(revision + 1, s.value.revision);
    try s.expectSelection(9, 9);

    s.options.linked_ranges = &.{};
    tester.key(.z, ctrl);
    try t.expectEqualStrings("foo\nfoo", s.value.text());
    try s.expectSelection(7, 5);
    tester.typeText("x");
    try t.expectEqualStrings("foo\nfx", s.value.text());
}

test "linked typing and deletion keep using rebased ranges until the caret leaves" {
    var s: Scene = .{};
    defer s.value.deinit();
    try s.value.setText("foo\nfoo");
    s.options.linked_ranges = links;
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&s, Scene.draw));
    tester.key(.tab, .{});
    tester.key(.backspace, .{});
    try t.expectEqualStrings("fo\nfo", s.value.text());
    try s.expectSelection(5, 5);

    s.options.linked_ranges = &.{};
    tester.typeText("xy");
    try t.expectEqualStrings("foxy\nfoxy", s.value.text());
    tester.key(.left, .{});
    tester.key(.delete, .{});
    try t.expectEqualStrings("fox\nfox", s.value.text());
    try s.expectSelection(7, 7);
    tester.key(.home, .{ .ctrl = true });
    tester.key(.end, .{ .ctrl = true });
    tester.typeText("z");
    try t.expectEqualStrings("fox\nfoxz", s.value.text());
}

test "linked deletion can replace a name from empty rebased ranges until disabled" {
    var s: Scene = .{};
    defer s.value.deinit();
    try s.value.setText("foo\nfoo");
    s.options.linked_ranges = links;
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&s, Scene.draw));
    tester.key(.tab, .{});
    tester.key(.home, shift);
    tester.key(.delete, .{});
    try t.expectEqualStrings("\n", s.value.text());
    try s.expectSelection(1, 1);

    s.options.linked_ranges = &.{};
    tester.typeText("bar");
    try t.expectEqualStrings("bar\nbar", s.value.text());
    s.options.linked_editing = false;
    tester.key(.backspace, .{});
    try t.expectEqualStrings("bar\nba", s.value.text());
}

test "linked edits ignore invalid ranges, non-word text, IME, and clipboard" {
    var s: Scene = .{};
    defer s.value.deinit();
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&s, Scene.draw);
    tester.frame(view);
    tester.key(.tab, .{});

    const invalid = [_][]const ui.EditRange{
        &.{ .{ .start = 1, .end = 3 }, .{ .start = 4, .end = 7 } }, // unequal bytes
        &.{ .{ .start = 4, .end = 7 }, .{ .start = 4, .end = 7 } }, // duplicate ranges
        &.{ .{ .start = 0, .end = 3 }, .{ .start = 4, .end = 8 } }, // outside the value
        &.{ .{ .start = 2, .end = 0 }, .{ .start = 4, .end = 7 } }, // inverted range
    };
    for (invalid) |ranges| {
        try s.value.setText("foo\nfoo");
        s.options.linked_ranges = ranges;
        tester.typeText("x");
        try t.expectEqualStrings("foo\nfoox", s.value.text());
        try t.expect(s.response.failure == null);
    }

    try s.value.setText("e\u{301}\ne");
    s.options.linked_ranges = &.{ .{ .start = 0, .end = 1 }, .{ .start = 4, .end = 5 } };
    tester.typeText("x");
    try t.expectEqualStrings("e\u{301}\nex", s.value.text());

    try s.value.setText("foo\nfoo");
    s.options.linked_ranges = links;
    tester.typeText(".");
    try t.expectEqualStrings("foo\nfoo.", s.value.text());
    try s.value.setText("foo\nfoo");
    tester.ctx.input.ime_commit = "x";
    tester.frame(view);
    try t.expectEqualStrings("foo\nfoox", s.value.text());
    try s.value.setText("foo\nfoo");
    try t.expect(tester.clip.clipboard().write("z"));
    tester.key(.v, ctrl);
    try t.expectEqualStrings("foo\nfooz", s.value.text());
}

test "linked keys use rebased offsets but not stale options in the same frame" {
    var s: Scene = .{};
    defer s.value.deinit();
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&s, Scene.draw);
    try s.value.setText("foo\nfoo");
    s.options.linked_ranges = links;
    tester.frame(view);
    tester.key(.tab, .{});

    tester.ctx.input.pushKey(.{ .key = .backspace });
    tester.ctx.input.pushKey(.{ .key = .backspace });
    tester.frame(view);
    try t.expectEqualStrings("f\nf", s.value.text());

    try s.value.setText("foo\nfoo");
    tester.ctx.input.pushText(".");
    tester.ctx.input.pushKey(.{ .key = .left });
    tester.ctx.input.pushKey(.{ .key = .backspace });
    tester.frame(view);
    try t.expectEqualStrings("foo\nfo.", s.value.text());
}

test "linked batch failure preserves the text, revision, and primary selection" {
    var s: Scene = .{};
    defer s.value.deinit();
    try s.value.setText("foo\nfoo");
    s.value.max_bytes = 8;
    s.options.linked_ranges = links;
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&s, Scene.draw));
    tester.key(.tab, .{});
    const revision = s.value.revision;
    tester.typeText("x");
    try t.expect(s.response.failure != null and s.response.failure.? == error.TooLarge);
    try t.expectEqualStrings("foo\nfoo", s.value.text());
    try t.expectEqual(revision, s.value.revision);
    try s.expectSelection(7, 7);
}
