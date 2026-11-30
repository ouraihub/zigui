//! VT screen state and keyboard encoding. The transport serializes access and
//! drains the shared output FIFO to the PTY; no callbacks perform host actions.
const std = @import("std");
const terminal = @import("autocode_terminal_contract");
const c = @import("vterm_c");
const allocator = std.heap.c_allocator;

pub fn normalizeSize(size: terminal.Size) terminal.Size {
    return .{
        .cols = std.math.clamp(size.cols, 1, terminal.max_cols),
        .rows = std.math.clamp(size.rows, 1, terminal.max_rows),
    };
}

pub const Engine = struct {
    const history_capacity = 1000;
    pub const output_capacity = 1024 * 1024;
    const OutputError = error{ OutputFull, OutOfMemory };

    const Context = struct {
        vt: *c.VTerm,
        callbacks: c.ZigVtHistoryCallbacks,
        history: *anyopaque,
        widths: [history_capacity]u16 = undefined,
        first: usize = 0,
        len: usize = 0,
        offset: usize = 0,

        pending: std.ArrayList(u8) = .empty,
        head: usize = 0,
        output_error: ?OutputError = null,

        fn append(ctx: *Context, bytes: []const u8) OutputError!void {
            const len = ctx.pending.items.len - ctx.head;
            if (bytes.len > output_capacity - len) return error.OutputFull;
            if (ctx.head != 0 and ctx.pending.unusedCapacitySlice().len < bytes.len) {
                @memmove(ctx.pending.items[0..len], ctx.pending.items[ctx.head..]);
                ctx.pending.shrinkRetainingCapacity(len);
                ctx.head = 0;
            }
            const required = ctx.pending.items.len + bytes.len;
            if (required > ctx.pending.capacity) {
                const capacity = @min(output_capacity, @max(required, ctx.pending.capacity * 2 + 256));
                try ctx.pending.ensureTotalCapacityPrecise(allocator, capacity);
            }
            ctx.pending.appendSliceAssumeCapacity(bytes);
        }
    };

    ctx: *Context,
    screen: *c.VTermScreen,
    size: terminal.Size,

    /// Can be moved by value, but must not be copied as a second owner.
    pub fn init(requested: terminal.Size) !Engine {
        const size = normalizeSize(requested);
        const ctx = try allocator.create(Context);
        errdefer allocator.destroy(ctx);
        const history = c.zig_vt_alloc_history(history_capacity * terminal.max_cols) orelse return error.OutOfMemory;
        const vt = c.zig_vt_new(size.rows, size.cols).?;
        ctx.* = .{
            .vt = vt,
            .history = history,
            .callbacks = .{ .push = pushLine, .pop = popLine, .clear = clearHistory, .user = ctx },
        };
        c.vterm_set_utf8(vt, 1);
        const screen = c.vterm_obtain_screen(vt).?;
        c.zig_vt_setup(screen, &ctx.callbacks);
        c.vterm_output_set_callback(vt, emit, ctx);
        return .{ .ctx = ctx, .screen = screen, .size = size };
    }

    pub fn deinit(self: *Engine) void {
        const ctx = self.ctx;
        c.vterm_free(ctx.vt);
        c.free(ctx.history);
        ctx.pending.deinit(allocator);
        allocator.destroy(ctx);
        self.* = undefined;
    }

    /// Decode PTY data. On an output error, decoding has occurred but not all
    /// replies could be queued; the caller should stop the session.
    pub fn feed(self: *Engine, raw: []const u8) OutputError!void {
        self.ctx.output_error = null;
        _ = c.vterm_input_write(self.ctx.vt, raw.ptr, raw.len);
        if (self.ctx.output_error) |err| return err;
    }

    pub fn resize(self: *Engine, requested: terminal.Size) void {
        const size = normalizeSize(requested);
        if (size.cols == self.size.cols and size.rows == self.size.rows) return;
        c.vterm_set_size(self.ctx.vt, size.rows, size.cols);
        self.size = size;
    }

    /// Positive deltas move backward through history, negative toward live output.
    /// The alternate buffer is always shown live and leaves primary history alone.
    pub fn scroll(self: *Engine, delta: i32) void {
        if (self.view().alternate) return;
        const ctx = self.ctx;
        ctx.offset = @intCast(std.math.clamp(@as(i64, @intCast(ctx.offset)) + delta, 0, @as(i64, @intCast(ctx.len))));
    }

    /// Write a row-major viewport into caller-owned storage. Pass null to keep
    /// the current scroll position. The live cursor is hidden while scrolled.
    pub fn snapshot(self: *Engine, cells: []terminal.Cell, scroll_delta: ?i32) terminal.Screen {
        if (scroll_delta) |delta| self.scroll(delta);
        const vt_view = self.view();
        const ctx = self.ctx;
        const offset = if (vt_view.alternate) 0 else ctx.offset;
        const cols: usize = self.size.cols;
        const rows: usize = self.size.rows;
        const dest = cells[0 .. cols * rows];
        for (0..rows) |row| {
            const line = dest[row * cols ..][0..cols];
            if (row < offset) {
                const slot = (ctx.first + (ctx.len - offset) + row) % history_capacity;
                const count = @min(cols, ctx.widths[slot]);
                for (line[0..count], 0..) |*cell, col| {
                    var raw: c.ZigVtCell = undefined;
                    c.zig_vt_history_cell(ctx.vt, self.screen, ctx.history, slot * terminal.max_cols + col, &raw);
                    cell.* = convertCell(raw);
                }
                if (count != 0 and line[count - 1].width == 2) line[count - 1] = .{};
                @memset(line[count..], .{});
            } else {
                for (line, 0..) |*cell, col| {
                    var raw: c.ZigVtCell = undefined;
                    c.zig_vt_get_cell(self.screen, .{ .row = @intCast(row - offset), .col = @intCast(col) }, &raw);
                    cell.* = convertCell(raw);
                }
            }
        }
        return .{
            .size = self.size,
            .cells = dest,
            .scrolled = offset != 0,
            .cursor = if (offset == 0 and vt_view.visible and
                vt_view.pos.row >= 0 and vt_view.pos.row < self.size.rows and
                vt_view.pos.col >= 0 and vt_view.pos.col < self.size.cols) .{
                .row = @intCast(vt_view.pos.row),
                .col = @intCast(vt_view.pos.col),
                .shape = switch (vt_view.shape) {
                    c.VTERM_PROP_CURSORSHAPE_UNDERLINE => .underline,
                    c.VTERM_PROP_CURSORSHAPE_BAR_LEFT => .bar,
                    else => .block,
                },
            } else null,
        };
    }

    /// Queue an entire event or none of it. Text and paste are UTF-8 bytes
    /// already validated by the host. libvterm handles active keyboard modes.
    pub fn input(self: *Engine, event: terminal.Input) OutputError!void {
        const ctx = self.ctx;
        const previous_len = self.output().len;
        ctx.output_error = null;
        errdefer ctx.pending.shrinkRetainingCapacity(ctx.head + previous_len);
        switch (event) {
            .text => |text| try ctx.append(text),
            .paste => |text| {
                c.vterm_keyboard_start_paste(ctx.vt);
                if (ctx.output_error) |err| return err;
                try ctx.append(text);
                c.vterm_keyboard_end_paste(ctx.vt);
            },
            .key => |key| c.vterm_keyboard_key(ctx.vt, keyCode(key.value), modifiers(key.mods)),
            .character => |ch| {
                const cp: u21 = if (std.unicode.utf8ValidCodepoint(ch.value)) ch.value else 0xfffd;
                // The upstream Alt-only character path formats a single byte.
                if (cp >= 0x80 and ch.mods.alt and !ch.mods.ctrl) {
                    try ctx.append("\x1b");
                    c.vterm_keyboard_unichar(ctx.vt, cp, c.VTERM_MOD_NONE);
                } else {
                    c.vterm_keyboard_unichar(ctx.vt, cp, modifiers(ch.mods));
                }
            },
        }
        if (ctx.output_error) |err| return err;
    }

    /// Borrow pending PTY bytes; invalidated by subsequent mutations.
    pub fn output(self: *Engine) []const u8 {
        return self.ctx.pending.items[self.ctx.head..];
    }

    pub fn consumeOutput(self: *Engine, count: usize) void {
        const ctx = self.ctx;
        std.debug.assert(count <= self.output().len);
        ctx.head += count;
        if (ctx.head == ctx.pending.items.len) {
            ctx.pending.clearRetainingCapacity();
            ctx.head = 0;
        }
    }

    fn view(self: *Engine) c.ZigVtView {
        var result: c.ZigVtView = undefined;
        c.zig_vt_view(self.ctx.vt, &result);
        return result;
    }

    fn emit(bytes: [*c]const u8, len: usize, user: ?*anyopaque) callconv(.c) void {
        const ctx: *Context = @ptrCast(@alignCast(user.?));
        if (ctx.output_error != null) return;
        ctx.append(bytes[0..len]) catch |err| {
            ctx.output_error = err;
        };
    }

    fn pushLine(cols: c_int, cells: ?*const anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        const ctx: *Context = @ptrCast(@alignCast(user.?));
        const slot = (ctx.first + ctx.len) % history_capacity;
        c.zig_vt_store_line(ctx.vt, ctx.history, slot * terminal.max_cols, cols, cells);
        ctx.widths[slot] = @intCast(cols);
        if (ctx.len == history_capacity) {
            ctx.first = (ctx.first + 1) % history_capacity;
        } else {
            ctx.len += 1;
        }
        if (ctx.offset != 0) ctx.offset = @min(ctx.offset + 1, ctx.len);
        return 1;
    }

    fn popLine(cols: c_int, cells: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        const ctx: *Context = @ptrCast(@alignCast(user.?));
        if (ctx.len == 0) return 0;
        ctx.len -= 1;
        const slot = (ctx.first + ctx.len) % history_capacity;
        // The C callback restores physical rows, not logical wrapped lines.
        c.zig_vt_restore_line(ctx.vt, ctx.history, slot * terminal.max_cols, ctx.widths[slot], cols, cells);
        ctx.offset -|= 1;
        return 1;
    }

    fn clearHistory(user: ?*anyopaque) callconv(.c) c_int {
        const ctx: *Context = @ptrCast(@alignCast(user.?));
        ctx.first = 0;
        ctx.len = 0;
        ctx.offset = 0;
        return 1;
    }
};

fn convertCell(raw: c.ZigVtCell) terminal.Cell {
    var result: terminal.Cell = .{
        .width = @intCast(raw.width),
        .fg = @fromBackingInt(raw.fg),
        .bg = @fromBackingInt(raw.bg),
        .bold = raw.bold,
        .underline = raw.underline,
        .reverse = raw.reverse,
        .strike = raw.strike,
        .conceal = raw.conceal,
    };
    for (raw.chars, &result.chars) |cp, *dest| {
        dest.* = if (cp <= 0x10ffff and !(cp >= 0xd800 and cp <= 0xdfff)) @intCast(cp) else 0xfffd;
    }
    return result;
}

fn modifiers(mods: terminal.Mods) c.VTermModifier {
    return (if (mods.shift) @as(c.VTermModifier, c.VTERM_MOD_SHIFT) else 0) |
        (if (mods.alt) @as(c.VTermModifier, c.VTERM_MOD_ALT) else 0) |
        (if (mods.ctrl) @as(c.VTermModifier, c.VTERM_MOD_CTRL) else 0);
}

fn keyCode(key: terminal.Key) c.VTermKey {
    return switch (key) {
        .enter => c.VTERM_KEY_ENTER,
        .tab => c.VTERM_KEY_TAB,
        .backspace => c.VTERM_KEY_BACKSPACE,
        .escape => c.VTERM_KEY_ESCAPE,
        .insert => c.VTERM_KEY_INS,
        .delete => c.VTERM_KEY_DEL,
        .home => c.VTERM_KEY_HOME,
        .end => c.VTERM_KEY_END,
        .page_up => c.VTERM_KEY_PAGEUP,
        .page_down => c.VTERM_KEY_PAGEDOWN,
        .up => c.VTERM_KEY_UP,
        .down => c.VTERM_KEY_DOWN,
        .left => c.VTERM_KEY_LEFT,
        .right => c.VTERM_KEY_RIGHT,
        .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => @as(c.VTermKey, c.VTERM_KEY_FUNCTION_0) + 1 +
            @as(c.VTermKey, @backingInt(key) - @backingInt(terminal.Key.f1)),
    };
}

test "screen attributes, cursor shape, movement and status reply" {
    var engine = try Engine.init(.{ .cols = 8, .rows = 3 });
    defer engine.deinit();
    try engine.feed("\x1b[2;3H\x1b[1;4;7;8;9;38;2;1;2;3;44mX\x1b[5 q\x1b[6n");
    var cells: [24]terminal.Cell = undefined;
    const view_ = engine.snapshot(&cells, null);
    const cell = view_.cells[10];
    try std.testing.expectEqual(@as(u21, 'X'), cell.chars[0]);
    try std.testing.expectEqual(@as(terminal.Color, @fromBackingInt(@as(u32, 0x010203))), cell.fg);
    try std.testing.expectEqual(@as(terminal.Color, @fromBackingInt(@as(u32, 0x0000e0))), cell.bg);
    try std.testing.expect(cell.bold and cell.underline and cell.reverse and cell.strike and cell.conceal);
    try std.testing.expectEqual(terminal.Color.default_foreground, view_.cells[0].fg);
    try std.testing.expectEqual(terminal.Color.default_background, view_.cells[0].bg);
    try std.testing.expectEqual(terminal.Cursor{ .row = 1, .col = 3, .shape = .bar }, view_.cursor.?);
    try std.testing.expectEqualStrings("\x1b[2;4R", engine.output());
    try engine.feed("\x1b[?25l");
    try std.testing.expect(engine.snapshot(&cells, null).cursor == null);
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
    engine.resize(.{ .cols = 6, .rows = 3 });
    _ = engine.snapshot(&cells, null);
    for ("abcdef", cells[0..6]) |byte, cell| try std.testing.expectEqual(@as(u21, byte), cell.chars[0]);
}

test "wide glyph stays intact across a new wrap boundary" {
    var engine = try Engine.init(.{ .cols = 6, .rows = 3 });
    defer engine.deinit();
    try engine.feed("ab界c");
    engine.resize(.{ .cols = 3, .rows = 3 });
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

test "bounded scrollback follows output and restores rows on growth" {
    var engine = try Engine.init(.{ .cols = 4, .rows = 1 });
    defer engine.deinit();
    for (0..Engine.history_capacity + 2) |_| try engine.feed("x\r\n");
    try std.testing.expectEqual(Engine.history_capacity, engine.ctx.len);
    try engine.feed("abcd\r\nefg");
    var cells: [16]terminal.Cell = undefined;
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
    engine.resize(.{ .cols = 4, .rows = 3 });
    _ = engine.snapshot(&cells, null);
    try std.testing.expectEqual(@as(u21, 'a'), cells[0].chars[0]);
    try std.testing.expectEqual(@as(u21, 'e'), cells[4].chars[0]);
    try engine.feed("\x1b[3J");
    try std.testing.expect(!engine.snapshot(&cells, 1).scrolled);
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
