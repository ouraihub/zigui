//! A real Win32 window, never shown: messages sent to it reach the view as input, and wakes
//! from other threads are merged into one frame. Desktop input is never synthesized; messages
//! go to this window's procedure only.
const std = @import("std");
const ui = @import("zigui_ui");
const testing = std.testing;
const Window = ui.platform.Window;

const wm_lbuttondown = 0x0201;
const wm_lbuttonup = 0x0202;
const wm_char = 0x0102;
const wm_keydown = 0x0100;
const wm_mousemove = 0x0200;
const wm_mouseleave = 0x02A3;
const wm_nchittest = 0x0084;

extern "user32" fn SendMessageW(*anyopaque, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn GetDpiForWindow(*anyopaque) callconv(.winapi) u32;
const Point = extern struct { x: i32, y: i32 };
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
extern "user32" fn ClientToScreen(*anyopaque, *Point) callconv(.winapi) i32;
extern "user32" fn GetClientRect(*anyopaque, *Rect) callconv(.winapi) i32;
extern "user32" fn GetWindowRect(*anyopaque, *Rect) callconv(.winapi) i32;

const Counter = struct {
    n: u32 = 0,
    typed: [32]u8 = undefined,
    typed_len: usize = 0,
    builds: u32 = 0,

    fn view(s: *Counter, c: *ui.Context) void {
        s.builds += 1;
        const t = c.input.text();
        @memcpy(s.typed[s.typed_len..][0..t.len], t);
        s.typed_len += t.len;
        const col = ui.div(c).column().sizeFull().p(10).bg(c.theme.background);
        defer col.end();
        if (ui.button(c, "Add", .{}).clicked) s.n += 1;
    }
};

fn open(win: *Window, fake: *ui.FakeText, s: *Counter) !void {
    try win.init(testing.allocator, fake.system(), ui.View.init(s, Counter.view), .{
        .title = "zigui test 窗口",
        .size = .{ .w = 200, .h = 120 },
        .visible = false,
        .gpu = null,
    });
}

/// A mouse message's lParam for the center of `name`, in this window's physical pixels.
fn at(win: *Window, name: []const u8) !isize {
    for (win.ctx.nodes.items) |n| {
        const nm = n.name orelse continue;
        if (!n.interactive or !std.mem.eql(u8, nm, name)) continue;
        const ct = n.rect.center();
        const x: u16 = @intFromFloat(@round(ct.x * win.ctx.scale));
        const y: u16 = @intFromFloat(@round(ct.y * win.ctx.scale));
        return @bitCast(@as(usize, x) | @as(usize, y) << 16);
    }
    return error.NotFound;
}

test "messages sent to a hidden window click, type and key through the frame loop" {
    var fake = try ui.FakeText.init(testing.allocator);
    defer fake.deinit();
    var s: Counter = .{};
    var win: Window = undefined;
    try open(&win, &fake, &s);
    defer win.deinit();
    win.frame();
    try testing.expectEqual(@as(f32, @floatFromInt(GetDpiForWindow(win.hwnd))) / 96, win.ctx.scale);
    const hwnd: *anyopaque = win.hwnd;
    const p = try at(&win, "Add");
    _ = SendMessageW(hwnd, wm_mousemove, 0, p);
    try testing.expectEqual(ui.Cursor.hand, win.ctx.cursor);
    _ = SendMessageW(hwnd, wm_mouseleave, 0, 0);
    try testing.expectEqual(ui.Cursor.arrow, win.ctx.cursor);
    _ = SendMessageW(hwnd, wm_lbuttondown, 1, p);
    _ = SendMessageW(hwnd, wm_lbuttonup, 0, p);
    try testing.expectEqual(@as(u32, 1), s.n);
    // 中 then a surrogate pair for 😀.
    _ = SendMessageW(hwnd, wm_char, 0x4E2D, 0);
    _ = SendMessageW(hwnd, wm_char, 0xD83D, 0);
    _ = SendMessageW(hwnd, wm_char, 0xDE00, 0);
    try testing.expectEqualStrings("中😀", s.typed[0..s.typed_len]);
    // Tab focuses the button, Enter clicks it.
    _ = SendMessageW(hwnd, wm_keydown, 0x09, 0);
    _ = SendMessageW(hwnd, wm_keydown, 0x0D, 0);
    try testing.expectEqual(@as(u32, 2), s.n);
}

test "a thousand wakes from eight threads make one frame" {
    var fake = try ui.FakeText.init(testing.allocator);
    defer fake.deinit();
    var s: Counter = .{};
    var win: Window = undefined;
    try open(&win, &fake, &s);
    defer win.deinit();
    win.frame();
    win.pump();
    const before = win.frames;
    const waker = win.waker();
    const Worker = struct {
        fn run(wk: @TypeOf(waker)) void {
            for (0..125) |_| wk.wake();
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{waker});
    for (threads) |t| t.join();
    win.pump();
    try testing.expectEqual(before + 1, win.frames);
    // After that frame, the next wake makes another.
    waker.wake();
    win.pump();
    try testing.expectEqual(before + 2, win.frames);
}

test "custom caption retains the native side and bottom frame and its close button works" {
    var fake = try ui.FakeText.init(testing.allocator);
    defer fake.deinit();
    const View = struct {
        fn draw(_: *const u8, c: *ui.Context) void {
            ui.titleBar(c, "Hidden");
            c.animate();
        }
    };
    const state: u8 = 0;
    var win: Window = undefined;
    try win.init(testing.allocator, fake.system(), ui.View.init(&state, View.draw), .{
        .size = .{ .w = 320, .h = 120 },
        .visible = false,
        .frameless = true,
        .gpu = null,
        .io = testing.io,
    });
    defer win.deinit();
    try testing.expect(win.ticker != null);
    win.frame();
    try testing.expectApproxEqAbs(@as(f32, 320), win.ctx.size.w, 1);
    try testing.expectApproxEqAbs(@as(f32, 120), win.ctx.size.h, 1);
    try testing.expectEqual(@as(isize, 2), try nonClientHit(&win, .{ .x = 24, .y = 16 }));
    try testing.expectEqual(@as(isize, 12), try nonClientHit(&win, .{ .x = 24, .y = 2 }));
    var outer: Rect = undefined;
    var client: Rect = undefined;
    var origin: Point = .{ .x = 0, .y = 0 };
    try testing.expect(GetWindowRect(win.hwnd, &outer) != 0);
    try testing.expect(GetClientRect(win.hwnd, &client) != 0);
    try testing.expect(ClientToScreen(win.hwnd, &origin) != 0);
    try testing.expectEqual(outer.top, origin.y);
    try testing.expect(outer.left < origin.x);
    try testing.expect(outer.right > origin.x + client.right);
    try testing.expect(outer.bottom > origin.y + client.bottom);
    try testing.expectEqual(@as(isize, 10), screenHit(&win, .{ .x = origin.x - 1, .y = origin.y + @divTrunc(client.bottom, 2) }));
    try testing.expectEqual(@as(isize, 11), screenHit(&win, .{ .x = origin.x + client.right, .y = origin.y + @divTrunc(client.bottom, 2) }));
    try testing.expectEqual(@as(isize, 15), screenHit(&win, .{ .x = origin.x + @divTrunc(client.right, 2), .y = origin.y + client.bottom }));
    const p = try at(&win, "Close");
    const bits: usize = @bitCast(p);
    const scale = win.ctx.scale;
    const x: u16 = @truncate(bits);
    const y: u16 = @truncate(bits >> 16);
    const center: ui.Point = .{
        .x = @as(f32, @floatFromInt(x)) / scale,
        .y = @as(f32, @floatFromInt(y)) / scale,
    };
    try testing.expectEqual(@as(isize, 1), try nonClientHit(&win, center));
    _ = SendMessageW(win.hwnd, wm_lbuttondown, 1, p);
    _ = SendMessageW(win.hwnd, wm_lbuttonup, 0, p);
    win.pump();
    try testing.expect(win.closed);
    try testing.expect(win.ticker == null);
}

test "custom caption content receives input while empty caption still drags" {
    var fake = try ui.FakeText.init(testing.allocator);
    defer fake.deinit();
    const View = struct {
        fn draw(clicked: *bool, c: *ui.Context) void {
            const caption = ui.beginTitleBar(c, 30);
            defer caption.end();
            const slot = ui.div(c).row().w(caption.contentWidth()).hFull().itemsCenter();
            defer slot.end();
            if (ui.iconButton(c, "menu", "Open menu", .menu, .{ .size = 28 }).clicked) {
                clicked.* = true;
            }
        }
    };
    var clicked = false;
    var win: Window = undefined;
    try win.init(testing.allocator, fake.system(), ui.View.init(&clicked, View.draw), .{
        .size = .{ .w = 320, .h = 120 },
        .visible = false,
        .frameless = true,
        .gpu = null,
    });
    defer win.deinit();
    win.frame();
    try testing.expectEqual(@as(isize, 1), try nonClientHit(&win, .{ .x = 14, .y = 15 }));
    try testing.expectEqual(@as(isize, 2), try nonClientHit(&win, .{ .x = 100, .y = 15 }));
    const point = try at(&win, "Open menu");
    _ = SendMessageW(win.hwnd, wm_lbuttondown, 1, point);
    _ = SendMessageW(win.hwnd, wm_lbuttonup, 0, point);
    try testing.expect(clicked);
}

fn nonClientHit(win: *Window, p: ui.Point) !isize {
    var pt: Point = .{
        .x = @intFromFloat(@round(p.x * win.ctx.scale)),
        .y = @intFromFloat(@round(p.y * win.ctx.scale)),
    };
    try testing.expect(ClientToScreen(win.hwnd, &pt) != 0);
    return screenHit(win, pt);
}

fn screenHit(win: *Window, pt: Point) isize {
    const bits_x: u16 = @bitCast(@as(i16, @intCast(pt.x)));
    const bits_y: u16 = @bitCast(@as(i16, @intCast(pt.y)));
    const packed_pt: isize = @bitCast(@as(usize, bits_x) | @as(usize, bits_y) << 16);
    return SendMessageW(win.hwnd, wm_nchittest, 0, packed_pt);
}

test "hidden WARP window presents before and after a client resize" {
    var fake = try ui.FakeText.init(testing.allocator);
    defer fake.deinit();
    var state: Counter = .{};
    var win: Window = undefined;
    try win.init(testing.allocator, fake.system(), ui.View.init(&state, Counter.view), .{
        .size = .{ .w = 320, .h = 160 },
        .visible = false,
        .frameless = true,
        .gpu = .warp,
    });
    defer win.deinit();
    const test_api = struct {
        extern "user32" fn SetWindowPos(
            *anyopaque,
            ?*anyopaque,
            i32,
            i32,
            i32,
            i32,
            u32,
        ) callconv(.winapi) i32;
        const wm_paint = 0x000f;
        const keep_position = 0x0002 | 0x0004 | 0x0010;
    };
    const renderer = win.gpu orelse return error.WarpSwapchainUnavailable;
    try testing.expectEqual(ui.platform.d3d11.Driver.warp, renderer.activeDriver());
    // The initial hidden resize must not run the view with the temporary CPU backend.
    try testing.expectEqual(@as(u32, 0), state.builds);
    try testing.expectEqual(@as(u64, 0), win.frames);
    try testing.expect(win.pixmap == null);
    win.frame();
    try testing.expect(state.builds != 0);
    _ = try at(&win, "Add");
    _ = SendMessageW(win.hwnd, test_api.wm_paint, 0, 0);
    try testing.expect(win.gpu != null and win.pixmap == null);
    const before = win.ctx.size;
    const flags = test_api.keep_position;
    try testing.expect(test_api.SetWindowPos(win.hwnd, null, 0, 0, 384, 256, flags) != 0);
    try testing.expect(win.ctx.size.w != before.w or win.ctx.size.h != before.h);
    _ = SendMessageW(win.hwnd, test_api.wm_paint, 0, 0);
    const gpu = if (win.gpu) |*g| g else return error.WarpPresentFailed;
    try testing.expect(win.pixmap == null);
    var client: Rect = undefined;
    try testing.expect(GetClientRect(win.hwnd, &client) != 0);
    const width: u32 = @intCast(client.right);
    const height: u32 = @intCast(client.bottom);
    try testing.expectEqual(width, gpu.swap.?.width);
    try testing.expectEqual(height, gpu.swap.?.height);

    // An offscreen-only renderer cannot present. Exercise a real rendering error without
    // resetting the machine's graphics driver. The current frame must survive on the CPU.
    var offscreen = try ui.platform.d3d11.Renderer.init(.warp);
    gpu.deinit();
    win.gpu = offscreen;
    offscreen = undefined; // ownership moved into the window
    _ = SendMessageW(win.hwnd, test_api.wm_paint, 0, 0);
    try testing.expect(win.gpu == null);
    const cpu = if (win.pixmap) |*pm| pm else return error.CpuFallbackMissing;
    try testing.expectEqual(width, cpu.w);
    try testing.expectEqual(height, cpu.h);
    const bg = ui.raster.blend(0, win.ctx.theme.background.premul(), 1);
    for (cpu.data) |pixel| {
        if (pixel != bg) break;
    } else return error.CpuFallbackDidNotDraw;
}

test "IME composition isolates keys, accepts direct commits and follows the focused caret" {
    const wm_ime_start = 0x010d;
    const wm_ime_end = 0x010e;
    const wm_ime_char = 0x0286;
    const wm_ime_notify = 0x0282;
    const open_candidate = 5;
    const close_candidate = 4;
    const repeated: isize = 1 << 30;
    const wm_ime_request = 0x0288;
    const request_candidate = 2;
    const candidate_exclude = 0x0080;
    const Candidate = extern struct { index: u32, style: u32, pos: Point, area: Rect };
    const Field = struct {
        keys: usize = 0,
        text: [12]u8 = undefined,
        received: usize = 0,

        fn draw(self: *@This(), c: *ui.Context) void {
            const parent = ui.div(c).sizeFull().p(12);
            defer parent.end();
            const field = ui.div(c).size(100, 30);
            defer field.end();
            const hit = field.interact(.{ .name = "IME field", .cursor = .text });
            if (!hit.focused) return;
            c.reportCaret(field.index, .{ .x = 8, .y = 4, .w = 1, .h = 16 });
            self.keys += c.input.keys().len;
            const text = c.input.text();
            @memcpy(self.text[self.received..][0..text.len], text);
            self.received += text.len;
        }
    };
    var fake = try ui.FakeText.init(testing.allocator);
    defer fake.deinit();
    var field: Field = .{};
    var win: Window = undefined;
    try win.init(testing.allocator, fake.system(), ui.View.init(&field, Field.draw), .{
        .visible = false,
        .gpu = null,
    });
    defer win.deinit();
    win.frame();
    const p = try at(&win, "IME field");
    _ = SendMessageW(win.hwnd, wm_lbuttondown, 1, p);
    _ = SendMessageW(win.hwnd, wm_lbuttonup, 0, p);
    const owner = win.ctx.focus;
    try testing.expect(owner != 0);

    var candidate: Candidate = undefined;
    candidate.index = 3;
    const buf: isize = @bitCast(@intFromPtr(&candidate));
    const reply = SendMessageW(win.hwnd, wm_ime_request, request_candidate, buf);
    try testing.expectEqual(@as(isize, 1), reply);
    try testing.expectEqual(@as(u32, 3), candidate.index);
    try testing.expectEqual(@as(u32, candidate_exclude), candidate.style);
    try testing.expectEqual(@as(i32, @intFromFloat(@round(20 * win.ctx.scale))), candidate.pos.x);
    const y = @round(16 * win.ctx.scale) + @max(1, @round(16 * win.ctx.scale));
    try testing.expectEqual(@as(i32, @intFromFloat(y)), candidate.pos.y);

    _ = SendMessageW(win.hwnd, wm_ime_start, 0, 0);
    win.ctx.input.preedit = .{ .owner = owner, .text = "zhong", .caret = 5 };
    for ([_]u32{ 0x0d, 0x09, 0x25, 0x28 }) |key| {
        _ = SendMessageW(win.hwnd, wm_keydown, key, 0);
    }
    _ = SendMessageW(win.hwnd, wm_char, 'z', 0);
    try testing.expectEqual(owner, win.ctx.focus);
    try testing.expectEqual(@as(usize, 0), field.keys);
    try testing.expectEqual(@as(usize, 0), field.received);
    try testing.expectEqualStrings("zhong", win.ctx.preedit(owner).?.text);

    // A direct IME character is committed text, not a raw keystroke or marked text.
    _ = SendMessageW(win.hwnd, wm_ime_char, 0x4e2d, 0);
    _ = SendMessageW(win.hwnd, wm_ime_char, 0xd83d, 0);
    _ = SendMessageW(win.hwnd, wm_ime_char, 0xde00, 0);
    try testing.expectEqualStrings("中😀", field.text[0..field.received]);
    try testing.expectEqual(@as(usize, 0), field.keys);

    _ = SendMessageW(win.hwnd, wm_ime_end, 0, 0);
    try testing.expect(win.ctx.preedit(owner) == null);
    // Some IMEs show candidates without exposing marked text to the application.
    _ = SendMessageW(win.hwnd, wm_ime_notify, open_candidate, 0b11);
    _ = SendMessageW(win.hwnd, wm_keydown, 0x0d, 0);
    _ = SendMessageW(win.hwnd, wm_ime_notify, close_candidate, 0b01);
    _ = SendMessageW(win.hwnd, wm_keydown, 0x0d, 0);
    _ = SendMessageW(win.hwnd, wm_ime_notify, close_candidate, 0b10);
    _ = SendMessageW(win.hwnd, wm_keydown, 0x0d, repeated);
    try testing.expectEqual(@as(usize, 0), field.keys);

    _ = SendMessageW(win.hwnd, wm_keydown, 0x0d, 0);
    _ = SendMessageW(win.hwnd, wm_char, 'x', 0);
    try testing.expectEqual(@as(usize, 1), field.keys);
    try testing.expectEqualStrings("中😀x", field.text[0..field.received]);

    // An IME can end the composition without closing the candidate list separately.
    _ = SendMessageW(win.hwnd, wm_ime_start, 0, 0);
    _ = SendMessageW(win.hwnd, wm_ime_notify, open_candidate, 1);
    _ = SendMessageW(win.hwnd, wm_keydown, 0x0d, 0);
    _ = SendMessageW(win.hwnd, wm_ime_end, 0, 0);
    _ = SendMessageW(win.hwnd, wm_keydown, 0x0d, repeated);
    try testing.expectEqual(@as(usize, 1), field.keys);
    _ = SendMessageW(win.hwnd, wm_keydown, 0x0d, 0);
    try testing.expectEqual(@as(usize, 2), field.keys);
}
