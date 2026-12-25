//! IMM32 handling on the UI thread. Self-drawn preedit and candidate positioning follow
//! NanoUI's Windows IME reference; committed text enters zigui's normal frame input.
const std = @import("std");
const w = @import("../system/win32.zig");
const api = @import("ime_api.zig");
const Context = @import("../../../frame/context.zig").Context;
const types = @import("../../../core/types.zig");
const input = @import("../../../core/input.zig");
const Allocator = std.mem.Allocator;

const Reply = struct { result: ?w.LRESULT = 0, redraw: bool = false };
const ReadError = Allocator.Error || error{ InvalidImeString, InvalidImeUtf16 };

pub const Ime = struct {
    owner: ?types.Id = null,
    candidates: ?struct { owner: types.Id, lists: u32 } = null,
    blocked_enter: bool = false,
    calling_imm: bool = false,
    placed: ?w.RECT = null,
    wide: std.ArrayList(u16) = .empty,
    marked: std.ArrayList(u8) = .empty,
    commit: std.ArrayList(u8) = .empty,

    /// Releases the adapter's scratch buffers; the window owns the input context.
    pub fn deinit(self: *Ime, gpa: Allocator) void {
        self.wide.deinit(gpa);
        self.marked.deinit(gpa);
        self.commit.deinit(gpa);
        self.* = undefined;
    }

    /// Translate the key for Windows but keep it out of the view if the IME owns it.
    /// Translation may end the composition before the key reaches the window procedure.
    pub fn dispatch(self: *Ime, hwnd: w.HWND, msg: *const w.MSG) void {
        const blocked = msg.hwnd == hwnd and self.blocksKey(msg.message, msg.wParam, msg.lParam);
        _ = w.TranslateMessage(msg);
        if (blocked) {
            _ = w.DefWindowProcW(hwnd, msg.message, msg.wParam, msg.lParam);
        } else {
            _ = w.DispatchMessageW(msg);
        }
    }

    fn blocksKey(self: *Ime, msg: u32, key: w.WPARAM, flags: w.LPARAM) bool {
        if (msg != w.WM_KEYDOWN and msg != w.WM_SYSKEYDOWN) return false;
        const active = self.owner != null or self.candidates != null;
        if (key != w.VK_RETURN) return active;
        const was_down = @as(usize, @bitCast(flags)) & (1 << 30) != 0;
        // Holding the key that confirmed a candidate must not send on auto-repeat.
        self.blocked_enter = active or (was_down and self.blocked_enter);
        return self.blocked_enter;
    }

    /// Handles IME messages before ordinary keyboard translation. Redraw only after returning.
    pub fn handle(
        self: *Ime,
        hwnd: w.HWND,
        c: *Context,
        msg: u32,
        wp: w.WPARAM,
        lp: w.LPARAM,
    ) ?Reply {
        switch (msg) {
            w.WM_KEYDOWN, w.WM_SYSKEYDOWN => if (self.blocksKey(msg, wp, lp)) {
                return .{ .result = null };
            },
            // WM_CHAR may be raw keystroke text. WM_IME_CHAR is already an IME commit.
            w.WM_CHAR => if (self.owner != null) return .{},
            w.WM_KILLFOCUS, w.WM_INPUTLANGCHANGE => {
                return .{ .result = null, .redraw = self.reset(&c.input) };
            },
            api.set_context => {
                const redraw = if (wp == 0) self.reset(&c.input) else false;
                const flags: usize = @bitCast(lp);
                const masked = if (target(c) != null)
                    flags & ~@as(usize, api.show_composition)
                else
                    flags;
                return .{
                    .result = w.DefWindowProcW(hwnd, msg, wp, @bitCast(masked)),
                    .redraw = redraw,
                };
            },
            api.start => {
                if (self.calling_imm) return .{};
                const caret = target(c) orelse return null;
                _ = self.finish(&c.input);
                self.owner = caret.owner;
                self.place(hwnd, c, true);
                return .{};
            },
            api.composition => {
                if (self.calling_imm) return .{};
                const caret = target(c) orelse return null;
                if (self.owner != null and self.owner != caret.owner) return .{};
                const flags: usize = @bitCast(lp);
                const redraw = self.compose(hwnd, c, caret.owner, flags);
                // A commit need not have a matching start; only preedit opens a session.
                if (c.input.preedit != null) self.owner = caret.owner;
                return .{ .redraw = redraw };
            },
            api.end => {
                if (self.calling_imm) return .{};
                // Ending composition can dismiss candidates without a separate close notification.
                self.candidates = null;
                if (self.owner == null) return null;
                return .{ .redraw = self.finish(&c.input) };
            },
            api.notify => {
                if (self.calling_imm) return null;
                const lists: u32 = @truncate(@as(usize, @bitCast(lp)));
                if (wp == api.open_candidate or wp == api.change_candidate) {
                    if (target(c)) |caret| if (lists != 0) {
                        const old = if (self.candidates) |current| current.lists else 0;
                        self.candidates = .{ .owner = caret.owner, .lists = old | lists };
                    };
                    self.place(hwnd, c, true);
                } else if (wp == api.close_candidate) {
                    if (self.candidates) |*current| {
                        current.lists &= ~lists;
                        if (current.lists == 0) self.candidates = null;
                    }
                }
            },
            api.request => {
                const caret = target(c) orelse return null;
                return .{ .result = answer(wp, lp, pixels(caret.rect, c.scale)) };
            },
            else => {},
        }
        return null;
    }

    /// Applies layout's final caret position; a composition never transfers to a new field.
    pub fn afterFrame(self: *Ime, hwnd: w.HWND, c: *Context) void {
        const caret = target(c);
        if (self.candidates) |current| {
            if (caret == null or current.owner != caret.?.owner) self.candidates = null;
        }
        if (self.owner) |owner| if (caret == null or caret.?.owner != owner) {
            _ = self.finish(&c.input);
            if (!self.calling_imm) if (api.ImmGetContext(hwnd)) |himc| {
                self.calling_imm = true;
                defer self.calling_imm = false;
                defer _ = api.ImmReleaseContext(hwnd, himc);
                _ = api.ImmNotifyIME(himc, api.notify_composition, api.cancel, 0);
            };
        };
        self.place(hwnd, c, false);
    }

    fn reset(self: *Ime, in: *input.Input) bool {
        self.candidates = null;
        self.blocked_enter = false;
        return self.finish(in);
    }

    fn finish(self: *Ime, in: *input.Input) bool {
        const redraw = in.preedit != null;
        in.preedit = null;
        self.owner = null;
        self.placed = null;
        return redraw;
    }

    fn compose(self: *Ime, hwnd: w.HWND, c: *Context, owner: types.Id, flags: usize) bool {
        const himc = api.ImmGetContext(hwnd) orelse return false;
        self.calling_imm = true;
        defer self.calling_imm = false;
        defer _ = api.ImmReleaseContext(hwnd, himc);
        var redraw = false;
        if (flags & api.result_str != 0) {
            redraw = true;
            c.input.preedit = null;
            if (self.read(himc, c.gpa, api.result_str)) |text| {
                c.input.ime_commit = text;
            } else |err| {
                c.log.warn("ui.ime.commit_failed", .{ .kind = classify(err) });
            }
        }
        if (flags & (api.comp_str | api.cursor_pos) != 0) {
            redraw = true;
            c.input.preedit = null;
            if (self.read(himc, c.gpa, api.comp_str)) |text| {
                if (text.len != 0) {
                    const pos = api.ImmGetCompositionStringW(himc, api.cursor_pos, null, 0);
                    c.input.preedit = .{
                        .owner = owner,
                        .text = text,
                        .caret = byteOffset(self.wide.items, pos),
                    };
                }
            } else |err| {
                c.log.warn("ui.ime.preedit_failed", .{ .kind = classify(err) });
            }
        } else if (flags == 0) {
            redraw = c.input.preedit != null;
            c.input.preedit = null;
        }
        return redraw;
    }

    fn read(self: *Ime, himc: api.Himc, gpa: Allocator, index: u32) ReadError![]const u8 {
        const bytes = api.ImmGetCompositionStringW(himc, index, null, 0);
        if (bytes < 0 or @mod(bytes, 2) != 0) return error.InvalidImeString;
        if (bytes == 0) return "";
        try self.wide.resize(gpa, @intCast(@divExact(bytes, 2)));
        const n = api.ImmGetCompositionStringW(himc, index, self.wide.items.ptr, @intCast(bytes));
        if (n < 0 or n > bytes or @mod(n, 2) != 0) return error.InvalidImeString;
        self.wide.shrinkRetainingCapacity(@intCast(@divExact(n, 2)));
        const units = self.wide.items;
        const buf = if (index == api.comp_str) &self.marked else &self.commit;
        try buf.resize(gpa, units.len * 3);
        const len = std.unicode.utf16LeToUtf8(buf.items, units) catch return error.InvalidImeUtf16;
        buf.shrinkRetainingCapacity(len);
        return buf.items;
    }

    fn place(self: *Ime, hwnd: w.HWND, c: *const Context, force: bool) void {
        if (self.calling_imm or w.GetFocus() != hwnd) return;
        const caret = target(c) orelse {
            self.placed = null;
            return;
        };
        const r = pixels(caret.rect, c.scale);
        if (!force) if (self.placed) |old| if (std.meta.eql(old, r)) return;
        const himc = api.ImmGetContext(hwnd) orelse return;
        self.calling_imm = true;
        defer self.calling_imm = false;
        defer _ = api.ImmReleaseContext(hwnd, himc);
        const placed = api.ImmSetCompositionWindow(himc, &compositionForm(r));
        const candidate = api.ImmSetCandidateWindow(himc, &candidateForm(0, r));
        if (placed != 0 and candidate != 0) self.placed = r;
    }
};

const ReadFailure = enum { invalid_string, invalid_utf16, out_of_memory };

fn classify(err: ReadError) ReadFailure {
    return switch (err) {
        error.InvalidImeString => .invalid_string,
        error.InvalidImeUtf16 => .invalid_utf16,
        error.OutOfMemory => .out_of_memory,
    };
}

fn target(c: *const Context) @FieldType(Context, "ime_caret") {
    const caret = c.ime_caret orelse return null;
    return if (caret.owner == c.focus) caret else null;
}

fn byteOffset(units: []const u16, pos: i32) usize {
    const stop = 2 * (if (pos < 0) units.len else @min(units.len, @as(usize, @intCast(pos))));
    var iter = std.unicode.Utf16LeIterator.init(units);
    var len: usize = 0;
    while (iter.i < stop) {
        const cp = (iter.nextCodepoint() catch break) orelse break;
        if (iter.i > stop) break; // a position inside a surrogate pair snaps back
        len += std.unicode.utf8CodepointSequenceLength(cp) catch break;
    }
    return len;
}

fn pixels(r: types.Rect, scale: f32) w.RECT {
    const x: i32 = @intFromFloat(@round(r.x * scale));
    const y: i32 = @intFromFloat(@round(r.y * scale));
    return .{
        .left = x,
        .top = y,
        .right = x + @as(i32, @intFromFloat(@max(1, @round(r.w * scale)))),
        .bottom = y + @as(i32, @intFromFloat(@max(1, @round(r.h * scale)))),
    };
}

fn compositionForm(r: w.RECT) api.CompositionForm {
    return .{ .style = api.force_position, .pos = .{ .x = r.left, .y = r.top }, .area = r };
}

fn candidateForm(index: u32, r: w.RECT) api.CandidateForm {
    return .{
        .index = index,
        .style = api.exclude,
        .pos = .{ .x = r.left, .y = r.bottom },
        .area = r,
    };
}

fn answer(command: w.WPARAM, buffer: w.LPARAM, r: w.RECT) ?w.LRESULT {
    if (buffer == 0) return null;
    const addr: usize = @bitCast(buffer);
    switch (command) {
        api.request_composition => {
            const form: *api.CompositionForm = @ptrFromInt(addr);
            form.* = compositionForm(r);
        },
        api.request_candidate => {
            const form: *api.CandidateForm = @ptrFromInt(addr);
            form.* = candidateForm(form.index, r);
        },
        else => return null,
    }
    return 1;
}

test "UTF-16 preedit cursor does not bisect an emoji" {
    const units = std.unicode.utf8ToUtf16LeStringLiteral("中😀a");
    try std.testing.expectEqual(@as(usize, 3), byteOffset(units, 2));
    try std.testing.expectEqual(@as(usize, 7), byteOffset(units, 3));
    try std.testing.expectEqual(@as(usize, 8), byteOffset(units, -1));
}
