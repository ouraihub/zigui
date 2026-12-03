//! VT decoder coverage through screen snapshots and the PTY output queue.
const std = @import("std");
const terminal = @import("autocode_terminal_contract");
const Engine = @import("terminal_vt.zig").Engine;

test "screen attributes, cursor shape, movement and status reply" {
    var engine = try Engine.init(.{ .cols = 8, .rows = 3 });
    defer engine.deinit();
    try engine.feed("\x1b[2;3H\x1b[1;4;7;8;9;38;2;1;2;3;44mX\x1b[5 q\x1b[6n");
    var cells: [24]terminal.Cell = undefined;
    const view_ = engine.snapshot(&cells, null);
    const cell = view_.cells[10];
    try std.testing.expectEqual(@as(u21, 'X'), cell.chars[0]);
    try std.testing.expectEqual(@as(terminal.Color, @fromBackingInt(@as(u32, 0x010203))), cell.fg);
    try std.testing.expectEqual(@as(terminal.Color, @fromBackingInt(@as(u32, 0x20000e0))), cell.bg);
    try std.testing.expect(cell.bold and cell.underline and cell.reverse and cell.strike and cell.conceal);
    try std.testing.expectEqual(terminal.Color.default_foreground, view_.cells[0].fg);
    try std.testing.expectEqual(terminal.Color.default_background, view_.cells[0].bg);
    try std.testing.expectEqual(terminal.Cursor{ .row = 1, .col = 3, .shape = .bar, .blink = true }, view_.cursor.?);
    try std.testing.expectEqualStrings("\x1b[2;4R", engine.output());
    try engine.feed("\x1b[?25l");
    try std.testing.expect(engine.snapshot(&cells, null).cursor == null);
}

test "terminal palette keeps RGB and xterm colors exact across scrollback" {
    const t = std.testing;
    var engine = try Engine.init(.{ .cols = 8, .rows = 2 });
    defer engine.deinit();
    try engine.feed("\x1b[38;2;0;0;224mA\x1b[34mB\x1b[38;5;17mC\x1b[38;5;232mD\x1b[0m\r\n\r\n");
    var cells: [16]terminal.Cell = undefined;
    _ = engine.snapshot(&cells, 1);
    for (cells[0..4], [_]u32{ 0x0000e0, 0x20000e0, 0x00005f, 0x080808 }, 0..) |cell, expected, i| {
        try t.expectEqual(@as(u21, 'A') + @as(u21, @intCast(i)), cell.chars[0]);
        try t.expectEqual(expected, @backingInt(cell.fg));
        try t.expectEqual(i != 1, cell.fg.isExact());
    }
}

test "mode-aware keys, UTF-8 paste and clipboard OSC isolation" {
    var engine = try Engine.init(.{ .cols = 8, .rows = 3 });
    defer engine.deinit();
    const up: terminal.Input = .{ .key = .{ .value = .up, .mods = .{} } };
    try engine.input(up);
    try std.testing.expectEqualStrings("\x1b[A", engine.output());
    engine.consumeOutput(3);
    try engine.feed("\x1b[?1h\x1b[?2004h\x1b[20h");
    try engine.input(up);
    try engine.input(.{ .key = .{ .value = .left, .mods = .{ .ctrl = true } } });
    try engine.input(.{ .key = .{ .value = .enter, .mods = .{} } });
    try engine.input(.{ .key = .{ .value = .f12, .mods = .{} } });
    try engine.input(.{ .character = .{ .value = 0xe9, .mods = .{ .alt = true } } });
    try engine.input(.{ .paste = "界é" });
    try engine.feed("\x1b]52;c;SGVsbG8=\x07\x1b]52;c;?\x1b");
    try engine.feed("\\");
    try std.testing.expectEqualStrings("\x1bOA\x1b[1;5D\r\n\x1b[24~\x1bé\x1b[200~界é\x1b[201~", engine.output());
}

test "wide and combining glyphs, alternate screen and live line reflow" {
    var engine = try Engine.init(.{ .cols = 4, .rows = 3 });
    defer engine.deinit();
    var cells: [24]terminal.Cell = undefined;
    try engine.feed("\xe7\x95");
    try engine.feed("\x8ce");
    try engine.feed("\u{0301}");
    _ = engine.snapshot(&cells, null);
    try std.testing.expectEqual(@as(u21, 0x754c), cells[0].chars[0]);
    try std.testing.expectEqual(@as(u2, 2), cells[0].width);
    try std.testing.expectEqual(@as(u2, 0), cells[1].width);
    try std.testing.expectEqual(@as(u21, 'e'), cells[2].chars[0]);
    try std.testing.expectEqual(@as(u21, 0x301), cells[2].chars[1]);
    try engine.feed("\x1b[?1049h\x1b[Halt\x1b[?1049l");
    _ = engine.snapshot(&cells, null);
    try std.testing.expectEqual(@as(u21, 0x754c), cells[0].chars[0]);
    try engine.feed("\x1b[2J\x1b[Habcdef");
    try engine.resize(.{ .cols = 6, .rows = 3 });
    _ = engine.snapshot(&cells, null);
    for ("abcdef", cells[0..6]) |byte, cell| try std.testing.expectEqual(@as(u21, byte), cell.chars[0]);
}

test "wide glyph stays intact across a new wrap boundary" {
    var engine = try Engine.init(.{ .cols = 6, .rows = 3 });
    defer engine.deinit();
    try engine.feed("ab界c");
    try engine.resize(.{ .cols = 3, .rows = 3 });
    var cells: [9]terminal.Cell = undefined;
    const screen = engine.snapshot(&cells, null);
    try std.testing.expectEqual(@as(u21, 'b'), cells[1].chars[0]);
    try std.testing.expectEqual(@as(u21, 0), cells[2].chars[0]);
    try std.testing.expectEqual(@as(u21, 0x754c), cells[3].chars[0]);
    try std.testing.expectEqual(@as(u2, 2), cells[3].width);
    try std.testing.expectEqual(@as(u2, 0), cells[4].width);
    try std.testing.expectEqual(@as(u21, 'c'), cells[5].chars[0]);
    try std.testing.expectEqual(@as(u16, 1), screen.cursor.?.row);
}

test "alternate wheel uses keyboard mode only when mouse is not requested" {
    const t = std.testing;
    var engine = try Engine.init(.{ .cols = 4, .rows = 1 });
    defer engine.deinit();
    var cells: [4]terminal.Cell = undefined;
    const up: terminal.Input = .{ .mouse = .{ .row = 0, .col = 0, .action = .{ .wheel = .{ .y = 2 } } } };
    const down: terminal.Input = .{ .mouse = .{ .row = 0, .col = 0, .action = .{ .wheel = .{ .y = -1 } } } };
    try engine.feed("one\r\ntwo\r\n");
    try engine.input(up);
    try t.expectEqual(2, engine.snapshot(&cells, null).scroll_offset);
    try t.expectEqualStrings("", engine.output());
    try engine.feed("\x1b[?1049h\x1b[?1h");
    const alt = engine.snapshot(&cells, null);
    try t.expect(alt.alternate and !alt.mouse_reporting);
    try t.expectEqual(0, alt.scroll_offset);
    try engine.input(up);
    try engine.input(down);
    try t.expectEqualStrings("\x1bOA\x1bOA\x1bOB", engine.output());
    engine.consumeOutput(engine.output().len);
    try t.expect(engine.setPrefs(.{ .alternate_scroll = .off }));
    try engine.input(up);
    try t.expectEqualStrings("", engine.output());
    try t.expect(engine.setPrefs(.{ .alternate_scroll = .on }));
    try engine.feed("\x1b[?1000h\x1b[?1006h");
    try t.expect(engine.snapshot(&cells, null).mouse_reporting);
    try engine.input(down);
    try t.expectEqualStrings("\x1b[<65;1;1M", engine.output());
    engine.consumeOutput(engine.output().len);
    try engine.feed("\x1b[?1049l");
    try engine.input(down);
    try t.expectEqual(1, engine.snapshot(&cells, null).scroll_offset);
    try t.expectEqualStrings("", engine.output());
}

test "mouse reporting honors click, drag, motion, coordinates and modifiers" {
    const t = std.testing;
    var engine = try Engine.init(.{ .cols = 8, .rows = 3 });
    defer engine.deinit();
    var event: terminal.Input = .{ .mouse = .{ .row = 0, .col = 1, .action = .{ .press = .left } } };
    try engine.input(event);
    try t.expectEqualStrings("", engine.output());
    try engine.feed("\x1b[?1000h\x1b[?1006h");
    try engine.input(event);
    event.mouse = .{ .row = 1, .col = 2, .action = .move };
    try engine.input(event);
    event.mouse.action = .{ .release = .left };
    try engine.input(event);
    try t.expectEqualStrings("\x1b[<0;2;1M\x1b[<0;3;2m", engine.output());
    engine.consumeOutput(engine.output().len);

    try engine.feed("\x1b[?1002h");
    event.mouse = .{ .row = 0, .col = 1, .mods = .{ .ctrl = true }, .action = .{ .press = .right } };
    try engine.input(event);
    event.mouse.col = 4;
    event.mouse.action = .move;
    try engine.input(event);
    event.mouse.action = .{ .release = .right };
    try engine.input(event);
    event.mouse.action = .{ .wheel = .{ .x = 1, .y = 1 } };
    try engine.input(event);
    event.mouse.action = .move;
    event.mouse.col = 5;
    try engine.input(event);
    try engine.feed("\x1b[?1003h");
    event.mouse.col = 6;
    try engine.input(event);
    event.mouse.col = 8;
    try engine.input(event);
    try t.expectEqualStrings("\x1b[<18;2;1M\x1b[<50;5;1M\x1b[<18;5;1m\x1b[<80;5;1M\x1b[<83;5;1M\x1b[<51;7;1M", engine.output());
    try engine.feed("\x1b[?1003l");
    var cells: [24]terminal.Cell = undefined;
    try t.expect(!engine.snapshot(&cells, null).mouse_reporting);
}

test "mouse queue overflow rolls back a button change" {
    const t = std.testing;
    var engine = try Engine.init(.{ .cols = 8, .rows = 3 });
    defer engine.deinit();
    try engine.feed("\x1b[?1002h\x1b[?1006h");
    const large = try t.allocator.alloc(u8, Engine.output_capacity);
    defer t.allocator.free(large);
    @memset(large, 'x');
    try engine.input(.{ .text = large });
    const press: terminal.Input = .{ .mouse = .{ .row = 1, .col = 1, .action = .{ .press = .middle } } };
    try t.expectError(error.OutputFull, engine.input(press));
    try t.expectEqual(large.len, engine.output().len);
    engine.consumeOutput(large.len);
    try engine.input(press);
    try t.expectEqualStrings("\x1b[<1;2;2M", engine.output());
}

test "configured cursor default yields to application shape and blink modes" {
    const t = std.testing;
    var engine = try Engine.initWithPrefs(.{ .cols = 8, .rows = 3 }, .{ .cursor_shape = .hollow, .blinking = .off });
    defer engine.deinit();
    var cells: [24]terminal.Cell = undefined;
    try t.expectEqual(terminal.Cursor{ .shape = .hollow }, engine.snapshot(&cells, null).cursor.?);
    try engine.feed("\x1b[2 q\x1b[?12h");
    try t.expectEqual(terminal.Cursor{}, engine.snapshot(&cells, null).cursor.?);
    try t.expect(engine.setPrefs(.{ .cursor_shape = .underline }));
    try t.expectEqual(terminal.Cursor{ .blink = true }, engine.snapshot(&cells, null).cursor.?);
    try engine.feed("\x1b[?1049h\x1b[6 q");
    try t.expectEqual(terminal.Cursor{ .shape = .bar }, engine.snapshot(&cells, null).cursor.?);
    try engine.feed("\x1b[?1049l");
    try t.expectEqual(terminal.Cursor{ .blink = true }, engine.snapshot(&cells, null).cursor.?);
    try engine.feed("\x1b[0 q");
    try t.expectEqual(terminal.Cursor{ .shape = .underline, .blink = true }, engine.snapshot(&cells, null).cursor.?);
    try t.expect(engine.setPrefs(.{ .blinking = .on }));
    try engine.feed("\x1b[4 q");
    try t.expectEqual(terminal.Cursor{ .shape = .underline, .blink = true }, engine.snapshot(&cells, null).cursor.?);
}

test "BEL and fragmented OSC title publish bounded, owned metadata only" {
    const t = std.testing;
    var engine = try Engine.init(.{ .cols = 8, .rows = 3 });
    defer engine.deinit();
    var cells: [24]terminal.Cell = undefined;
    try engine.feed("\x07\x1b]0;one\x07\x07\x1b]1;icon ignored\x07");
    const first = engine.snapshot(&cells, null);
    try t.expectEqual(2, first.bell_count);
    try t.expectEqualStrings("one", first.title.slice());
    try engine.feed("\x1b]2;ab\xe7");
    try t.expectEqualStrings("one", engine.snapshot(&cells, null).title.slice());
    try engine.feed("\x95\x8c\u{202e}\xff\x1b");
    try engine.feed("\\");
    try t.expectEqualStrings("ab界", engine.snapshot(&cells, null).title.slice());
    try engine.feed("\x1b]2;canceled\x18");
    try t.expectEqualStrings("ab界", engine.snapshot(&cells, null).title.slice());
    const prefix: [terminal.Title.capacity - 1]u8 = @splat('x');
    try engine.feed("\x1b]2;" ++ prefix ++ "é and longer\x07");
    try t.expectEqualStrings(&prefix, engine.snapshot(&cells, null).title.slice());
    try engine.feed("\x1b]2;\x07");
    const last = engine.snapshot(&cells, null);
    try t.expectEqualStrings("", last.title.slice());
    try t.expectEqualStrings("one", first.title.slice());
    try t.expectEqual(2, last.bell_count);
    try t.expectEqualStrings("", engine.output());
}

test "paste queue overflow is atomic even after compaction" {
    var engine = try Engine.init(.{});
    defer engine.deinit();
    try engine.feed("\x1b[?2004h");
    const large = try std.testing.allocator.alloc(u8, Engine.output_capacity);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    try engine.input(.{ .text = large });
    engine.consumeOutput(large.len - 9);
    try std.testing.expectError(error.OutputFull, engine.input(.{ .paste = large[0 .. large.len - 15] }));
    try std.testing.expectEqualStrings("xxxxxxxxx", engine.output());
    engine.consumeOutput(5);
    try engine.input(.{ .paste = "ok" });
    try std.testing.expectEqualStrings("xxxx\x1b[200~ok\x1b[201~", engine.output());
}

test "bounded scrollback follows output and restores rows on growth" {
    var engine = try Engine.initWithPrefs(.{ .cols = 4, .rows = 1 }, .{ .max_scroll_history_lines = 10 });
    defer engine.deinit();
    for (0..12) |_| try engine.feed("x\r\n");
    try engine.feed("abcd\r\nefg");
    var cells: [16]terminal.Cell = undefined;
    try std.testing.expectEqual(10, engine.snapshot(&cells, null).history_len);
    var screen = engine.snapshot(&cells, 1);
    try std.testing.expect(screen.scrolled and screen.cursor == null);
    try std.testing.expectEqual(@as(u21, 'a'), cells[0].chars[0]);
    try engine.feed("\r\n");
    screen = engine.snapshot(&cells, null);
    try std.testing.expectEqual(@as(u21, 'a'), cells[0].chars[0]);
    try engine.feed("\x1b[?1049h\x1b[Halt");
    screen = engine.snapshot(&cells, 1);
    try std.testing.expect(!screen.scrolled);
    try engine.feed("\x1b[?1049l");
    try std.testing.expect(engine.snapshot(&cells, null).scrolled);
    engine.scroll(-10000);
    try engine.resize(.{ .cols = 4, .rows = 3 });
    _ = engine.snapshot(&cells, null);
    try std.testing.expectEqual(@as(u21, 'a'), cells[0].chars[0]);
    try std.testing.expectEqual(@as(u21, 'e'), cells[4].chars[0]);
    try engine.feed("\x1b[3J");
    try std.testing.expect(!engine.snapshot(&cells, 1).scrolled);
}
