//! Tester itself: typed text reaches the view in one frame, the wheel scrolls through it, and
//! a snapshot taken after a style change fails and leaves a diff picture.
const std = @import("std");
const ui = @import("zigui_ui");
const snapshot = @import("snapshot.zig");
const testing = std.testing;

test "typeText hands the view the text in one frame, then none" {
    const S = struct {
        buf: [64]u8 = undefined,
        len: usize = 0,
        frames_with_text: u32 = 0,
        fn view(s: *@This(), c: *ui.Context) void {
            const typed = c.input.text();
            if (typed.len > 0) {
                s.frames_with_text += 1;
                @memcpy(s.buf[s.len..][0..typed.len], typed);
                s.len += typed.len;
            }
            ui.text(c, s.buf[0..s.len], .{});
        }
    };
    var st: S = .{};
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    t.frame(ui.View.init(&st, S.view));
    t.typeText("hi 中");
    t.frame(t.view.?);
    try testing.expectEqualStrings("hi 中", st.buf[0..st.len]);
    try testing.expectEqual(@as(u32, 1), st.frames_with_text);
    try t.expectText("hi 中");
}

test "scroll by name moves the box under the pointer" {
    const S = struct {
        fn view(_: *const u8, c: *ui.Context) void {
            const list = ui.div(c).column().scrollY().w(100).h(40);
            c.node(list.index).name = "list";
            defer list.end();
            for (0..5) |i| {
                c.keyInt(i);
                const r = ui.div(c).h(20);
                c.node(r.index).name = if (i == 4) "last" else null;
                r.end();
            }
        }
    };
    const z: u8 = 0;
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 100, .h = 100 } });
    defer t.deinit();
    t.frame(ui.View.init(&z, S.view));
    try testing.expectEqual(@as(f32, 80), (try t.find("last")).y);
    try t.scroll("list", .{ .y = 60 });
    try testing.expectEqual(@as(f32, 20), (try t.find("last")).y);
}

const Card = struct {
    accent: bool,
    fn view(s: *const Card, c: *ui.Context) void {
        const col = ui.div(c).column().sizeFull().p(8).bg(c.theme.background);
        defer col.end();
        const bg = if (s.accent) c.theme.accent else c.theme.surface;
        ui.div(c).size(40, 20).bg(bg).rounded(4).end();
    }
};

fn cardPixels(accent: bool) !ui.Pixmap {
    var t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = 56, .h = 36 } });
    defer t.deinit();
    const card: Card = .{ .accent = accent };
    t.frame(ui.View.init(&card, Card.view));
    return t.render(.white);
}

test "snapshot: a changed style fails against the baseline and writes a diff" {
    var pm = try cardPixels(false);
    defer pm.deinit(testing.allocator);
    try snapshot.expect(pm, "style_card");
    if (snapshot.updating) return;

    var changed = try cardPixels(true);
    defer changed.deinit(testing.allocator);
    try testing.expectError(error.SnapshotMismatch, snapshot.expect(changed, "style_card"));
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, snapshot.dir_path, .{});
    defer dir.close(io);
    const gpa = testing.allocator;
    const diff_bytes = try dir.readFileAlloc(io, "style_card.diff.png", gpa, .limited(1 << 20));
    defer gpa.free(diff_bytes);
    var diff = try ui.png.decode(gpa, diff_bytes);
    defer diff.deinit(gpa);
    // Red inside the card, where the fill changed; faint outside it.
    try testing.expectEqual(@as(u32, 0xffff0000), diff.at(28, 18));
    try testing.expect(diff.at(2, 2) != 0xffff0000);
    // Leave no stray pictures behind for the next run.
    try dir.deleteFile(io, "style_card.diff.png");
    try dir.deleteFile(io, "style_card.actual.png");
}

test "scoped focus chooses a control in the specified subtree" {
    const Scene = struct {
        value: ui.EditBuffer,

        fn draw(s: *@This(), c: *ui.Context) void {
            _ = ui.button(c, "Outside", .{});
            const group = ui.div(c).wFull();
            defer group.end();
            _ = ui.button(c, "Inside", .{ .selected = true });
            _ = ui.textField(c, "Field", &s.value, .{});
            if (c.input.keyPressed(.f10, .{})) {
                c.setFocus(c.preferredFocusWithin(group.id()) orelse 0);
            }
        }
    };
    var scene: Scene = .{ .value = .init(testing.allocator) };
    defer scene.value.deinit();
    var tester = try ui.Tester.init(testing.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&scene, Scene.draw));
    try tester.click("Outside");
    tester.key(.f10, .{});
    tester.typeText("inside only");
    try testing.expectEqualStrings("inside only", scene.value.text());
}
