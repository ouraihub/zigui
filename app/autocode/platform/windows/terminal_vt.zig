//! VT screen state and input encoding. The transport serializes access and
//! drains the shared output FIFO to the PTY; no callbacks perform host actions.
const std = @import("std");
const terminal = @import("autocode_terminal_contract");
const settings = @import("autocode_settings_contract");
const c = @import("vterm_c");
const allocator = std.heap.c_allocator;

pub fn normalizeSize(size: terminal.Size) terminal.Size {
    return .{
        .cols = std.math.clamp(size.cols, 1, terminal.max_cols),
        .rows = std.math.clamp(size.rows, 1, terminal.max_rows),
    };
}

pub const Engine = struct {
    const max_history_lines = 100_000;
    const Line = struct { cells: *anyopaque, cols: c_int };
    const Prefs = struct {
        history_limit: usize,
        cursor_shape: settings.Terminal.CursorShape,
        blinking: settings.Terminal.Blink,
        alternate_scroll: bool,
    };
    pub const output_capacity = 1024 * 1024;
    const OutputError = error{ OutputFull, OutOfMemory };

    const Context = struct {
        vt: *c.VTerm,
        callbacks: c.ZigVtHistoryCallbacks,
        prefs: Prefs,
        history: std.Deque(Line) = .empty,
        offset: usize = 0,
        title: terminal.Title = .{},
        pending_title: terminal.Title = .{},
        bell_count: u64 = 0,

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

    pub fn init(requested: terminal.Size) !Engine {
        return initWithPrefs(requested, .{});
    }

    /// Can be moved by value, but must not be copied as a second owner.
    pub fn initWithPrefs(requested: terminal.Size, prefs: settings.Terminal) !Engine {
        const size = normalizeSize(requested);
        const ctx = try allocator.create(Context);
        errdefer allocator.destroy(ctx);
        const vt = c.zig_vt_new(size.rows, size.cols) orelse return error.OutOfMemory;
        errdefer c.vterm_free(vt);
        ctx.* = .{
            .vt = vt,
            .prefs = decoderPrefs(prefs),
            .callbacks = .{
                .push = pushLine,
                .pop = popLine,
                .clear = clearHistory,
                .title = setTitle,
                .bell = bell,
                .user = ctx,
            },
        };
        c.vterm_set_utf8(vt, 1);
        const screen = c.vterm_obtain_screen(vt) orelse return error.OutOfMemory;
        c.zig_vt_setup(screen, &ctx.callbacks);
        c.vterm_output_set_callback(vt, emit, ctx);
        return .{ .ctx = ctx, .screen = screen, .size = size };
    }

    pub fn deinit(self: *Engine) void {
        const ctx = self.ctx;
        c.vterm_free(ctx.vt);
        _ = clearHistory(ctx);
        ctx.pending.deinit(allocator);
        allocator.destroy(ctx);
        self.* = undefined;
    }

    /// On an error, decoding has occurred but history could not be retained or
    /// replies could not be queued. The transport should stop the session.
    pub fn feed(self: *Engine, raw: []const u8) OutputError!void {
        self.ctx.output_error = null;
        _ = c.vterm_input_write(self.ctx.vt, raw.ptr, raw.len);
        if (self.ctx.output_error) |err| return err;
    }

    pub fn resize(self: *Engine, requested: terminal.Size) OutputError!void {
        const size = normalizeSize(requested);
        if (size.cols == self.size.cols and size.rows == self.size.rows) return;
        self.ctx.output_error = null;
        c.vterm_set_size(self.ctx.vt, size.rows, size.cols);
        self.size = size;
        if (self.ctx.output_error) |err| return err;
    }

    fn decoderPrefs(prefs: settings.Terminal) Prefs {
        return .{
            .history_limit = @min(max_history_lines, prefs.max_scroll_history_lines),
            .cursor_shape = prefs.cursor_shape,
            .blinking = prefs.blinking,
            .alternate_scroll = prefs.alternate_scroll == .on,
        };
    }

    pub fn setPrefs(self: *Engine, prefs: settings.Terminal) bool {
        const ctx = self.ctx;
        const next = decoderPrefs(prefs);
        if (std.meta.eql(ctx.prefs, next)) return false;
        if (ctx.prefs.history_limit != next.history_limit) {
            if (next.history_limit == 0) {
                _ = clearHistory(ctx);
            } else {
                while (ctx.history.len > next.history_limit) c.free(ctx.history.popFront().?.cells);
                ctx.offset = @min(ctx.offset, ctx.history.len);
            }
        }
        ctx.prefs = next;
        return true;
    }

    /// Positive deltas move backward through history, negative toward live output.
    /// The alternate buffer is always shown live and leaves primary history alone.
    pub fn scroll(self: *Engine, delta: i32) void {
        if (self.view().alternate) return;
        const ctx = self.ctx;
        ctx.offset = @intCast(std.math.clamp(@as(i64, @intCast(ctx.offset)) + delta, 0, @as(i64, @intCast(ctx.history.len))));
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
                const stored = ctx.history.at(ctx.history.len - offset + row);
                const count = @min(cols, @as(usize, @intCast(stored.cols)));
                for (line[0..count], 0..) |*cell, col| {
                    var raw: c.ZigVtCell = undefined;
                    c.zig_vt_history_cell(ctx.vt, self.screen, stored.cells, col, &raw);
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
            .history_len = @intCast(ctx.history.len),
            .scroll_offset = @intCast(offset),
            .alternate = vt_view.alternate,
            .mouse_reporting = vt_view.mouse_reporting,
            .title = ctx.title,
            .bell_count = ctx.bell_count,
            .cursor = if (offset == 0 and vt_view.visible and
                vt_view.pos.row >= 0 and vt_view.pos.row < self.size.rows and
                vt_view.pos.col >= 0 and vt_view.pos.col < self.size.cols) .{
                .row = @intCast(vt_view.pos.row),
                .col = @intCast(vt_view.pos.col),
                .shape = switch (vt_view.shape) {
                    c.VTERM_PROP_CURSORSHAPE_BLOCK => .block,
                    c.VTERM_PROP_CURSORSHAPE_UNDERLINE => .underline,
                    c.VTERM_PROP_CURSORSHAPE_BAR_LEFT => .bar,
                    else => switch (ctx.prefs.cursor_shape) {
                        .block => .block,
                        .underline => .underline,
                        .bar => .bar,
                        .hollow => .hollow,
                    },
                },
                .blink = switch (ctx.prefs.blinking) {
                    .on => true,
                    .off => false,
                    .terminal_controlled => vt_view.blink,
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
            .mouse => |mouse| try self.mouseInput(mouse),
        }
        if (ctx.output_error) |err| return err;
    }

    fn mouseInput(self: *Engine, mouse: terminal.Mouse) OutputError!void {
        const ctx = self.ctx;
        const vt_view = self.view();
        const mods = modifiers(mouse.mods);
        if (!vt_view.mouse_reporting or
            (!vt_view.alternate and ctx.offset != 0 and mouse.action != .release))
        {
            if (mouse.action != .wheel) return;
            const delta = mouse.action.wheel.y;
            if (!vt_view.alternate) return self.scroll(delta);
            if (!ctx.prefs.alternate_scroll) return;
            for (0..@abs(delta)) |_| {
                // A wheel event must fit the FIFO as a unit. Check for error
                // after each report so extreme deltas cannot keep iterating.
                c.vterm_keyboard_key(ctx.vt, if (delta > 0) c.VTERM_KEY_UP else c.VTERM_KEY_DOWN, mods);
                if (ctx.output_error) |err| return err;
            }
            return;
        }
        if (mouse.row >= self.size.rows or mouse.col >= self.size.cols) return;
        errdefer c.zig_vt_mouse_restore(ctx.vt, vt_view.mouse_pos.row, vt_view.mouse_pos.col, vt_view.mouse_buttons);
        if (mouse.action != .move) c.zig_vt_mouse_position(ctx.vt, mouse.row, mouse.col);
        switch (mouse.action) {
            .move => c.vterm_mouse_move(ctx.vt, mouse.row, mouse.col, mods),
            .press => |button| c.vterm_mouse_button(ctx.vt, buttonCode(button), true, mods),
            .release => |button| c.vterm_mouse_button(ctx.vt, buttonCode(button), false, mods),
            .wheel => |delta| {
                for (0..@abs(delta.y)) |_| {
                    c.vterm_mouse_button(ctx.vt, if (delta.y > 0) 4 else 5, true, mods);
                    if (ctx.output_error) |err| return err;
                }
                for (0..@abs(delta.x)) |_| {
                    c.vterm_mouse_button(ctx.vt, if (delta.x < 0) 6 else 7, true, mods);
                    if (ctx.output_error) |err| return err;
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
        if (ctx.prefs.history_limit == 0 or ctx.output_error != null) return 0;
        const full = ctx.history.len == ctx.prefs.history_limit;
        const reuse = full and ctx.history.front().?.cols == cols;
        if (!full and ctx.history.len == ctx.history.buffer.len) {
            const capacity = @min(ctx.prefs.history_limit, @max(8, ctx.history.len * 2));
            ctx.history.ensureTotalCapacityPrecise(allocator, capacity) catch |err| {
                ctx.output_error = err;
                return 0;
            };
        }
        const line = if (reuse) ctx.history.popFront().?.cells else c.zig_vt_alloc_line(cols) orelse {
            ctx.output_error = error.OutOfMemory;
            return 0;
        };
        if (full and !reuse) c.free(ctx.history.popFront().?.cells);
        c.zig_vt_store_line(ctx.vt, line, cols, cells);
        ctx.history.pushBackAssumeCapacity(.{ .cols = cols, .cells = line });
        if (ctx.offset != 0) ctx.offset = @min(ctx.offset + 1, ctx.history.len);
        return 1;
    }

    fn popLine(cols: c_int, cells: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        const ctx: *Context = @ptrCast(@alignCast(user.?));
        const line = ctx.history.popBack() orelse return 0;
        c.zig_vt_restore_line(ctx.vt, line.cells, line.cols, cols, cells);
        c.free(line.cells);
        ctx.offset -|= 1;
        return 1;
    }

    fn clearHistory(user: ?*anyopaque) callconv(.c) c_int {
        const ctx: *Context = @ptrCast(@alignCast(user.?));
        while (ctx.history.popBack()) |line| c.free(line.cells);
        ctx.history.deinit(allocator);
        ctx.history = .empty;
        ctx.offset = 0;
        return 1;
    }

    fn setTitle(data: [*c]const u8, len: usize, initial: bool, final: bool, user: ?*anyopaque) callconv(.c) void {
        const ctx: *Context = @ptrCast(@alignCast(user.?));
        const title = &ctx.pending_title;
        if (initial) title.len = 0;
        const n = @min(len, title.bytes.len - title.len);
        if (n != 0) @memcpy(title.bytes[title.len..][0..n], data[0..n]);
        title.len += @intCast(n);
        if (!final) return;

        // Commit only complete OSCs. Keep valid UTF-8 and exclude invisible
        // controls (including bidi controls) from the untrusted display label.
        var result: terminal.Title = .{};
        const bytes = title.slice();
        var i: usize = 0;
        while (i < bytes.len) {
            const count = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
                i += 1;
                continue;
            };
            if (count > bytes.len - i) break;
            const next = bytes[i..][0..count];
            const cp = std.unicode.utf8Decode(next) catch {
                i += 1;
                continue;
            };
            i += count;
            if (terminal.isControl(cp)) continue;
            @memcpy(result.bytes[result.len..][0..count], next);
            result.len += count;
        }
        ctx.title = result;
    }

    fn bell(user: ?*anyopaque) callconv(.c) void {
        const ctx: *Context = @ptrCast(@alignCast(user.?));
        ctx.bell_count +|= 1;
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

fn buttonCode(button: terminal.Mouse.Button) c_int {
    return switch (button) {
        .left => 1,
        .middle => 2,
        .right => 3,
    };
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

test "history stays lazy, trims oldest lines, and can be disabled or grown live" {
    const t = std.testing;
    var engine = try Engine.initWithPrefs(.{ .cols = 4, .rows = 1 }, .{ .max_scroll_history_lines = std.math.maxInt(u32) });
    defer engine.deinit();
    try t.expectEqual(100_000, engine.ctx.prefs.history_limit);
    try t.expectEqual(0, engine.ctx.history.buffer.len);
    try engine.feed("1\r\n2\r\n3\r\n4\r\n");
    try t.expect(engine.ctx.history.buffer.len < 100_000);

    var cells: [4]terminal.Cell = undefined;
    var screen = engine.snapshot(&cells, std.math.maxInt(i32));
    try t.expectEqual(4, screen.history_len);
    try t.expectEqual(4, screen.scroll_offset);
    try t.expect(engine.setPrefs(.{ .max_scroll_history_lines = 2 }));
    screen = engine.snapshot(&cells, null);
    try t.expectEqual(2, screen.history_len);
    try t.expectEqual(2, screen.scroll_offset);
    try t.expectEqual(@as(u21, '3'), screen.cells[0].chars[0]);

    try t.expect(engine.setPrefs(.{ .max_scroll_history_lines = 0 }));
    try engine.feed("5\r\n6");
    screen = engine.snapshot(&cells, 10);
    try t.expectEqual(0, screen.history_len);
    try t.expectEqual(0, screen.scroll_offset);
    try t.expectEqual(0, engine.ctx.history.buffer.len);
    try t.expect(!engine.setPrefs(.{ .max_scroll_history_lines = 0 }));
    try t.expect(engine.setPrefs(.{ .max_scroll_history_lines = 1 }));
    try engine.feed("\r\n7\r\n");
    screen = engine.snapshot(&cells, 10);
    try t.expectEqual(1, screen.history_len);
    try t.expectEqual(1, screen.scroll_offset);
    try t.expectEqual(@as(u21, '7'), screen.cells[0].chars[0]);
}

test {
    _ = @import("terminal_vt_test.zig");
}
