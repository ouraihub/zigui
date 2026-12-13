//! Terminal pane behavior through the same input and layout as the workbench.
const std = @import("std");
const ui = @import("zigui_ui");
const vt = @import("autocode_terminal_contract");
const grid = @import("terminal_grid.zig");
const TerminalPane = @import("terminal_pane.zig").TerminalPane;

test "terminal sends text before Enter and owns Tab without a command textbox" {
    const t = std.testing;
    const View = TestView;
    var pane: TerminalPane = .{ .status = .running, .focus_input = true };
    const cells = [_]vt.Cell{
        .{ .chars = .{ '>', 0, 0, 0, 0, 0 }, .fg = @fromBackingInt(@as(u32, 0x40cc80)) },
        .{},
    };
    pane.screen = .{ .size = .{ .cols = 2, .rows = 1 }, .cells = &cells, .cursor = .{ .col = 1 } };
    pane.font = .{ .family = "Consolas", .fallbacks = &.{"Segoe UI Symbol"} };
    pane.prefs = .{
        .font_weight = 550,
        .font_features = &.{.{ .tag = "liga".*, .value = 0 }},
        .line_height = 2,
        .minimum_contrast = 0,
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 300 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&pane, View.draw));
    const control = try tester.node("Terminal screen");
    try t.expectEqual(control.id, tester.ctx.focus);
    try t.expect(tester.ctx.ime_caret.?.rect.x > control.rect.x);
    try t.expectEqual(@as(f32, 2 * tester.ctx.theme.font_size), tester.ctx.ime_caret.?.rect.h);
    var glyph_seen = false;
    for (tester.ctx.nodes.items) |node| {
        if (node.content != .canvas) continue;
        for (node.content.canvas.shapes.items) |shape| {
            if (shape != .text or !std.mem.eql(u8, shape.text.str, ">")) continue;
            try t.expectEqual(ui.Color.hex(0x40cc80), shape.text.color);
            try t.expectEqualStrings("Consolas", shape.text.style.font.family.?);
            try t.expectEqual(@as(u16, 550), @backingInt(shape.text.style.weight));
            try t.expectEqual(@as(usize, 1), shape.text.style.font.features.len);
            try t.expectEqual(pane.prefs.font_features[0], shape.text.style.font.features[0]);
            glyph_seen = true;
        }
    }
    try t.expect(glyph_seen);
    try t.expect(!tester.has("Run command"));
    tester.typeText("echo 中");
    try t.expectEqual(@as(usize, 1), pane.request_count);
    try t.expectEqualStrings("echo 中", pane.requests[0].send.text);
    tester.key(.tab, .{});
    try t.expectEqual(control.id, tester.ctx.focus);
    try t.expectEqual(vt.Key.tab, pane.requests[1].send.key.value);
    tester.key(.enter, .{});
    try t.expectEqual(vt.Key.enter, pane.requests[2].send.key.value);
    tester.key(.tab, .{ .ctrl = true });
    try t.expect(tester.ctx.focus != control.id);
    try t.expectEqual(@as(usize, 3), pane.request_count);
}

const TestView = struct {
    fn draw(pane: *TerminalPane, c: *ui.Context) void {
        var tabs: @import("terminal_tabs.zig").State = .{};
        _ = pane.view(c, .en, 280, &tabs);
    }

    fn point(tester: *ui.Tester, row: f32, col: f32) !ui.Point {
        const rect = try tester.find("Terminal screen");
        const th = tester.ctx.theme;
        const w = tester.ctx.text.width("m", .{ .size = th.font_size, .mono = true });
        return .{ .x = rect.x + th.controls.gap + (col + 0.5) * w, .y = rect.y + th.controls.gap + (row + 0.5) * th.font_size * 1.3 };
    }

    fn drag(tester: *ui.Tester, from: ui.Point, to: ui.Point) void {
        tester.ctx.input.pressed = true;
        tester.ctx.input.pointer_down = true;
        tester.moveTo(from);
        tester.moveTo(to);
        tester.ctx.input.released = true;
        tester.ctx.input.pointer_down = false;
        tester.moveTo(to);
    }
};

test "terminal copies reverse multiline selection including wide and combining glyphs" {
    const t = std.testing;
    const cells: [8]vt.Cell = .{
        .{ .chars = .{ 'a', 0, 0, 0, 0, 0 } },
        .{ .chars = .{ 0x4e2d, 0, 0, 0, 0, 0 }, .width = 2 },
        .{ .width = 0 },
        .{},
        .{ .chars = .{ 'e', 0x301, 0, 0, 0, 0 } },
        .{},
        .{},
        .{},
    };
    var pane: TerminalPane = .{ .status = .running, .screen = .{ .size = .{ .rows = 2, .cols = 4 }, .cells = &cells } };
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&pane, TestView.draw));
    const first = try TestView.point(&tester, 0, 2);
    const last = try TestView.point(&tester, 1, 0);
    TestView.drag(&tester, last, first);
    try t.expectEqual(grid.Selection{ .start = 1, .end = 4 }, pane.selection.?);
    try t.expect(tester.clip.text == null);
    tester.key(.c, .{ .ctrl = true, .shift = true });
    try t.expectEqualStrings("中\ne\u{0301}", tester.clip.text.?);
    try t.expect(pane.selection != null);
    try t.expectEqual(@as(usize, 0), pane.request_count);

    pane.prefs.copy_on_select = true;
    pane.prefs.keep_selection_on_copy = false;
    TestView.drag(&tester, try TestView.point(&tester, 0, 0), first);
    try t.expectEqualStrings("a中", tester.clip.text.?);
    try t.expect(pane.selection == null);
    tester.key(.c, .{ .ctrl = true }); // Ctrl+C still interrupts the PTY.
    try t.expect(pane.requests[0].send.character.mods.ctrl);
}

test "scroll wheel fractions survive frames and the scrollbar thumb seeks history" {
    const t = std.testing;
    const cells: [4]vt.Cell = @splat(.{});
    var pane: TerminalPane = .{
        .status = .running,
        .prefs = .{ .scroll_multiplier = 0.5, .line_height = 1, .font_size = 16 },
        .screen = .{ .size = .{ .cols = 2, .rows = 2 }, .cells = &cells, .history_len = 100 },
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 300 } });
    defer tester.deinit();
    const view = ui.View.init(&pane, TestView.draw);
    tester.frame(view);
    try t.expect(!tester.has("Terminal scrollbar"));
    const cell = try TestView.point(&tester, 0, 0);
    for (0..3) |_| {
        tester.scrollAt(cell, .{ .y = -8 });
        try t.expectEqual(@as(usize, 0), pane.request_count);
    }
    tester.scrollAt(cell, .{ .y = -8 });
    try t.expectEqual(@as(i32, 1), pane.requests[0].send.mouse.action.wheel.y);
    const track = try tester.find("Terminal scrollbar");
    const bottom: ui.Point = .{ .x = track.center().x, .y = track.y + track.h - 10 };
    TestView.drag(&tester, bottom, .{ .x = bottom.x, .y = track.y });
    try t.expectEqual(@as(i32, 100), pane.scroll);

    tester.moveTo(.{});
    pane.prefs.scrollbar = .system;
    pane.system_auto_hide_scrollbars = false;
    tester.frame(view);
    try t.expect(tester.has("Terminal scrollbar"));
    pane.system_auto_hide_scrollbars = true;
    tester.frame(view);
    try t.expect(!tester.has("Terminal scrollbar"));
    pane.prefs.scrollbar = .always;
    tester.frame(view);
    try t.expect(tester.has("Terminal scrollbar"));
    pane.prefs.scrollbar = .never;
    tester.moveTo(cell);
    try t.expect(!tester.has("Terminal scrollbar"));

    pane.request_count = 0;
    pane.screen.alternate = true;
    pane.prefs.alternate_scroll = .off;
    tester.scrollAt(cell, .{ .y = -32 });
    try t.expectEqual(@as(usize, 0), pane.request_count);
    pane.prefs.alternate_scroll = .on;
    tester.scrollAt(cell, .{ .y = -32 });
    try t.expectEqual(@as(i32, 1), pane.requests[0].send.mouse.action.wheel.y);
}

test "only explicit link clicks queue HTTP(S), with Shift bypass in mouse mode" {
    const t = std.testing;
    const row = "(https://example.org/a(b)).";
    var cells: [row.len]vt.Cell = @splat(.{});
    for (&cells, row) |*cell, ch| cell.chars[0] = ch;
    var pane: TerminalPane = .{
        .status = .running,
        .screen = .{ .size = .{ .cols = row.len, .rows = 1 }, .cells = &cells },
    };
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&pane, TestView.draw);
    tester.frame(view);
    const point = try TestView.point(&tester, 0, 5);
    tester.clickAt(point);
    try t.expect(pane.link == null);

    tester.ctx.input.pointer_mods = .{ .ctrl = true };
    tester.clickAt(point);
    try t.expectEqualStrings("https://example.org/a(b)", pane.link.?);
    pane.link = null;
    pane.prefs.open_links_in_mouse_mode = false;
    pane.screen.mouse_reporting = true;
    tester.clickAt(point);
    try t.expect(pane.link == null);
    try t.expectEqual(vt.Mouse.Button.left, pane.requests[0].send.mouse.action.press);
    try t.expectEqual(vt.Mouse.Button.left, pane.requests[pane.request_count - 1].send.mouse.action.release);

    tester.ctx.input.pointer_mods = .{ .ctrl = true, .shift = true };
    tester.clickAt(point);
    try t.expectEqualStrings("https://example.org/a(b)", pane.link.?);
}

test "terminal sends right-button presses, drags and captured releases in grid coordinates" {
    const t = std.testing;
    const cells: [4]vt.Cell = @splat(.{});
    var pane: TerminalPane = .{ .status = .running, .screen = .{ .size = .{ .cols = 2, .rows = 2 }, .cells = &cells, .mouse_reporting = true } };
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&pane, TestView.draw));
    tester.ctx.input.secondary_down.right = true;
    tester.ctx.input.secondary_pressed = .right;
    tester.moveTo(try TestView.point(&tester, 0, 0));
    try t.expectEqual(vt.Mouse.Button.right, pane.requests[0].send.mouse.action.press);
    tester.moveTo(try TestView.point(&tester, 1, 1));
    const motion = pane.requests[pane.request_count - 1].send.mouse;
    try t.expect(motion.action == .move and motion.row == 1 and motion.col == 1);
    tester.ctx.input.secondary_down.right = false;
    tester.ctx.input.secondary_released = .right;
    tester.moveTo(.{ .x = -1, .y = -1 });
    const release = pane.requests[pane.request_count - 1].send.mouse;
    try t.expectEqual(vt.Mouse.Button.right, release.action.release);
    try t.expect(release.row == 0 and release.col == 0);
}

test "Windows Meta opt-in does not consume AltGr text or IME" {
    const t = std.testing;
    var pane: TerminalPane = .{ .status = .running, .focus_input = true };
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&pane, TestView.draw);
    tester.frame(view);
    const alt: ui.input.Mods = .{ .alt = true };
    tester.key(.e, alt);
    try t.expectEqual(@as(usize, 0), pane.request_count);
    tester.key(.left, alt);
    try t.expect(pane.requests[0].send.key.mods.alt);
    pane.prefs.option_as_meta = true;
    tester.frame(view);
    tester.key(.e, alt);
    try t.expect(pane.requests[1].send.character.mods.alt);
    tester.ctx.input.pushKey(.{ .key = .e, .mods = .{ .alt = true, .ctrl = true, .alt_gr = true } });
    tester.typeText("€");
    try t.expectEqual(@as(usize, 3), pane.request_count);
    try t.expectEqualStrings("€", pane.requests[2].send.text);
    tester.ctx.input.ime_commit = "中";
    tester.key(.enter, alt);
    try t.expectEqual(@as(usize, 4), pane.request_count);
    try t.expectEqualStrings("中", pane.requests[3].send.text);
}

test "terminal prompt preserves separators, paints shades and keeps adjustable text legible" {
    const t = std.testing;
    const exact: vt.Color = @fromBackingInt(@as(u32, 0x213447));
    const ansi: vt.Color = @fromBackingInt(@as(u32, 0x2213447));
    const rgb = ui.Color.hex(0x213447);
    const cells = [_]vt.Cell{
        .{ .chars = .{ 0x2592, 0, 0, 0, 0, 0 }, .fg = ansi },
        .{ .chars = .{ 0xe0b4, 0, 0, 0, 0, 0 }, .fg = ansi, .bg = .default_background },
        .{ .chars = .{ 'A', 0, 0, 0, 0, 0 }, .bg = exact, .fg = .default_background, .reverse = true },
        .{ .chars = .{ 'B', 0, 0, 0, 0, 0 }, .fg = exact },
        .{ .chars = .{ 'C', 0, 0, 0, 0, 0 }, .fg = ansi },
    };
    var pane: TerminalPane = .{ .status = .running, .prefs = .{ .font_size = 16, .minimum_contrast = 45 } };
    pane.screen = .{ .size = .{ .cols = cells.len, .rows = 1 }, .cells = &cells };
    var tester = try ui.Tester.init(t.allocator, .{ .theme = .dark });
    defer tester.deinit();
    tester.frame(ui.View.init(&pane, TestView.draw));
    const bg = tester.ctx.theme.content_background orelse tester.ctx.theme.background;
    var shade = false;
    var separator = false;
    var exact_run = false;
    var adjusted = false;
    for (tester.ctx.nodes.items) |node| {
        if (node.content != .canvas) continue;
        for (node.content.canvas.shapes.items) |shape| switch (shape) {
            .rect => |r| {
                if (std.meta.eql(r.color, rgb.withAlpha(0.5))) {
                    try t.expectApproxEqAbs(@as(f32, 8), r.r.w, 0.001);
                    try t.expectApproxEqAbs(@as(f32, 20.8), r.r.h, 0.001);
                    shade = true;
                }
            },
            .text => |glyph| {
                try t.expect(!std.mem.eql(u8, glyph.str, "▒"));
                if (std.mem.eql(u8, glyph.str, "\u{e0b4}")) {
                    try t.expectEqual(rgb, glyph.color);
                    separator = true;
                } else if (std.mem.eql(u8, glyph.str, "AB")) {
                    try t.expectEqual(rgb, glyph.color);
                    exact_run = true;
                } else if (std.mem.eql(u8, glyph.str, "C")) {
                    try t.expect(ui.contrast.apca(glyph.color, bg) >= 45);
                    try t.expect(glyph.color.b > glyph.color.r);
                    adjusted = true;
                }
            },
            else => {},
        };
    }
    try t.expect(shade and separator and exact_run and adjusted);
}
