//! U11 keyboard, pointer, and pixel acceptance through the public UI API.
const std = @import("std");
const ui = @import("zigui_ui");
const Gallery = @import("gallery").Gallery;
const snapshot = @import("snapshot.zig");
const testing = std.testing;

const size: ui.Size = .{ .w = 240, .h = 220 };

test "gallery tab order, keyboard activation and pointer capture" {
    var gallery: Gallery = .{};
    var t = try ui.Tester.init(testing.allocator, .{ .size = size });
    defer t.deinit();
    const view = ui.View.init(&gallery, Gallery.view);
    t.frame(view);

    t.key(.tab, .{});
    try testing.expectEqual((try t.node("Enabled")).id, t.ctx.focus);
    t.key(.space, .{});
    try testing.expect(gallery.enabled);
    try testing.expect((try t.node("Enabled")).semantic.toggle);
    t.key(.enter, .{});
    try testing.expect(!gallery.enabled);
    try t.click("Enabled");
    try testing.expect(gallery.enabled);

    t.key(.tab, .{});
    try testing.expectEqual((try t.node("Level")).id, t.ctx.focus);
    t.key(.right, .{});
    try testing.expectApproxEqAbs(@as(f32, 0.45), gallery.level, 0.001);
    try testing.expectEqual(gallery.level, (try t.node("Level progress")).semantic.progress);
    t.key(.end, .{});
    try testing.expectEqual(@as(f32, 1), gallery.level);
    t.key(.home, .{});
    try testing.expectEqual(@as(f32, 0), gallery.level);

    const r = try t.find("Level");
    const p = r.center();
    t.clickAt(p);
    try testing.expectApproxEqAbs(@as(f32, 0.5), gallery.level, 0.001);
    t.ctx.input.pointer_down = true;
    t.ctx.input.pressed = true;
    t.frame(view);
    t.moveTo(.{ .x = r.x - 20, .y = p.y });
    try testing.expectEqual(@as(f32, 0), gallery.level);
    t.ctx.input.pointer = .{ .x = r.x + r.w + 20, .y = p.y };
    t.ctx.input.pointer_down = false;
    t.ctx.input.released = true;
    t.frame(view);
    try testing.expectEqual(@as(f32, 1), gallery.level);
    try testing.expectEqual(@as(f32, 1), (try t.node("Level progress")).semantic.progress);

    t.key(.tab, .{});
    try testing.expectEqual((try t.node("Auto")).id, t.ctx.focus);
    t.key(.tab, .{});
    try testing.expectEqual((try t.node("Manual")).id, t.ctx.focus);
    t.key(.enter, .{});
    try testing.expectEqual(@as(usize, 1), gallery.mode);
    try testing.expectEqual(@as(?bool, true), (try t.node("Manual")).semantic.button.selected);
    t.key(.tab, .{ .shift = true });
    t.key(.space, .{});
    try testing.expectEqual(@as(usize, 0), gallery.mode);
    try t.click("Manual");
    try testing.expectEqual(@as(usize, 1), gallery.mode);
}

test "gallery snapshots cover light and focused dark controls with images" {
    for ([_]bool{ false, true }) |dark| {
        const theme: ui.Theme = if (dark) .dark else .light;
        var gallery: Gallery = .{ .enabled = dark, .mode = @intFromBool(dark) };
        var t = try ui.Tester.init(testing.allocator, .{ .size = size, .theme = theme });
        defer t.deinit();
        t.frame(ui.View.init(&gallery, Gallery.view));
        if (dark) {
            t.key(.tab, .{});
            t.key(.tab, .{});
        }
        var pm = try t.render(theme.background);
        defer pm.deinit(testing.allocator);
        const tile = try t.find("Color tile");
        try testing.expectEqual(@as(u32, 0xff2563eb), pm.at(
            @intFromFloat(tile.x + 2),
            @intFromFloat(tile.y + 2),
        ));
        try snapshot.expect(pm, if (dark) "controls_dark" else "controls_light");
    }
}

test "image rejects a buffer whose length does not match its dimensions" {
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    try testing.expectError(error.InvalidImage, ui.image(
        &t.ctx,
        .{ .w = 2, .h = 2, .pixels = &.{0xffffffff} },
        "Broken image",
        .{},
    ));
}
