//! Exercises scrolling and overlay behavior through the same input path as a window.
const std = @import("std");
const ui = @import("zigui_ui");
const testing = std.testing;

const Rows = struct {
    count: usize = 100_000,
    first: usize = 0,
    stop: usize = 0,
    reveal: ?usize = null,

    fn view(s: *Rows, c: *ui.Context) void {
        const list = ui.virtualListReveal(c, "Rows", s.count, 20, 100, s.reveal);
        defer list.end();
        s.first = list.first;
        s.stop = list.stop;
        for (list.first..list.stop) |i| {
            c.keyInt(i);
            const row = ui.div(c).h(20);
            defer row.end();
            ui.textf(c, .{}, "Row {d}", .{i});
        }
    }
};

test "virtual rows follow wheel, thumb drag and shrinking data" {
    var s: Rows = .{};
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&s, Rows.view);
    t.frame(view);
    try testing.expectEqual(@as(usize, 0), s.first);
    try testing.expect(s.stop <= 7);
    try t.scroll("Rows", .{ .y = 460 });
    try testing.expectEqual(@as(usize, 23), s.first);
    try t.expectText("Row 23");
    try testing.expect(!t.has("Row 0"));

    const thumb = (try t.find("Scroll thumb")).center();
    t.ctx.input.pointer = thumb;
    t.ctx.input.pointer_down = true;
    t.ctx.input.pressed = true;
    t.frame(view);
    t.moveTo(.{ .x = thumb.x, .y = 148 });
    try testing.expectEqual(@as(usize, 99_995), s.first);
    try t.expectText("Row 99999");
    t.ctx.input.pointer_down = false;
    t.ctx.input.released = true;
    t.frame(view);

    s.count = 2;
    t.frame(view);
    try testing.expectEqual(@as(usize, 0), s.first);
    try testing.expectEqual(@as(usize, 2), s.stop);
    try testing.expect(!t.has("Scroll thumb"));
    try testing.expectApproxEqAbs(@as(f32, 0), (try t.find("Row 0")).y, 0.01);
}

test "virtual list reveals a row before paint and does not trap wheel scrolling" {
    var s: Rows = .{ .reveal = 49_999 };
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    t.frame(ui.View.init(&s, Rows.view));
    const viewport = try t.find("Rows");
    const row = try t.find("Row 49999");
    try testing.expect(row.y >= viewport.y and row.y + row.h <= viewport.y + viewport.h);
    s.reveal = null;
    try t.scroll("Rows", .{ .y = -100 });
    try testing.expect(!t.has("Row 49999"));
}

const Dialog = struct {
    open: bool = false,
    background_clicks: usize = 0,

    fn view(s: *Dialog, c: *ui.Context) void {
        const host = ui.div(c).wFull().p(12).gap(8);
        defer host.end();
        if (ui.button(c, "Open", .{}).clicked) s.open = true;
        if (ui.button(c, "Background", .{}).clicked) s.background_clicks += 1;
        if (ui.dialog(c, "Confirm", &s.open, .{ .w = 140, .h = 80 })) |p| {
            defer p.end();
            if (ui.button(c, "Close", .{}).clicked) p.dismiss();
        }
    }
};

test "dialog centers in the window and restores focus after light dismissal" {
    var s: Dialog = .{};
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    t.frame(ui.View.init(&s, Dialog.view));
    const open_id = (try t.node("Open")).id;
    const outside = (try t.find("Background")).center();
    try t.click("Open");
    try testing.expect(s.open);
    const close = (try t.node("Close")).id;
    const panel = try t.find("Confirm");
    try testing.expectEqual(ui.Point{ .x = 160, .y = 120 }, panel.center());
    t.key(.tab, .{});
    try testing.expectEqual(close, t.ctx.focus);
    t.key(.tab, .{ .shift = true });
    try testing.expectEqual(close, t.ctx.focus);
    t.clickAt(.{ .x = panel.x + 2, .y = panel.y + 2 });
    try testing.expect(s.open);
    t.clickAt(outside);
    try testing.expect(!s.open);
    try testing.expectEqual(@as(usize, 0), s.background_clicks);
    try testing.expectEqual(open_id, t.ctx.focus);
    t.key(.enter, .{});
    try testing.expect(s.open);
    t.key(.escape, .{});
    try testing.expect(!s.open);
    try testing.expectEqual(open_id, t.ctx.focus);
    t.key(.enter, .{});
    t.key(.tab, .{});
    t.key(.enter, .{});
    try testing.expect(!s.open);
}

const Menu = struct {
    opened: bool = false,
    toast: ui.Toast = .{},
    now: u64 = 0,
    anchor: ui.Id = 0,

    fn view(s: *Menu, c: *ui.Context) void {
        const row = ui.div(c).p(12);
        defer row.end();
        {
            const anchor = ui.div(c).size(90, 24);
            defer anchor.end();
            s.anchor = anchor.id();
            if (anchor.interact(.{ .name = "Actions" }).clicked) s.opened = true;
            ui.text(c, "Actions", .{});
        }
        if (ui.menu(c, "Action menu", &s.opened, s.anchor, .{ .w = 120, .h = 48 })) |p| {
            defer p.end();
            if (ui.button(c, "Save", .{}).clicked) {
                s.toast.show("Saved", s.now, 500);
                p.dismiss();
            }
        } else ui.tooltip(c, s.anchor, "Available actions");
        s.toast.view(c, s.now);
    }
};

test "anchored menu selects an action and toast expires on the supplied clock" {
    var s: Menu = .{};
    var t = try ui.Tester.init(testing.allocator, .{});
    defer t.deinit();
    const view = ui.View.init(&s, Menu.view);
    t.frame(view);
    const anchor = try t.find("Actions");
    t.moveTo(anchor.center());
    try t.expectText("Available actions");
    try t.click("Actions");
    try testing.expectEqual(anchor.y + anchor.h, (try t.find("Action menu")).y);
    try t.click("Save");
    try testing.expect(!s.opened);
    try t.expectText("Saved");
    try testing.expect(t.ctx.animating);
    s.now = 500;
    t.frame(view);
    try testing.expect(!t.has("Saved"));
    try testing.expect(!t.ctx.animating);
}

test "reduced motion toast requests only its expiry frame" {
    var s: Menu = .{};
    s.toast.show("Saved", 100, 500);
    s.now = 250;
    var theme: ui.Theme = .light;
    theme.reduce_motion = true;
    var t = try ui.Tester.init(testing.allocator, .{ .theme = theme });
    defer t.deinit();
    const view = ui.View.init(&s, Menu.view);
    t.frame(view);
    try t.expectText("Saved");
    try testing.expect(!t.ctx.animating);
    try testing.expectEqual(@as(?u32, 350), t.ctx.frame_after_ms);
    s.now = 600;
    t.frame(view);
    try testing.expect(!t.has("Saved") and t.ctx.frame_after_ms == null);
}
