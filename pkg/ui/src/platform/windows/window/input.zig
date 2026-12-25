//! Native pointer capture, cursor selection and keyboard input after IME processing.
const std = @import("std");
const w = @import("../system/win32.zig");
const ime_api = @import("../input/ime_api.zig");
const input = @import("../../../core/input.zig");
const intent = @import("../../../core/intent.zig");
const types = @import("../../../core/types.zig");

extern "user32" fn WindowFromPoint(w.POINT) callconv(.winapi) ?w.HWND;

/// Bind input processing to the owning window's synchronous frame callback.
pub fn Input(comptime Window: type) type {
    return struct {
        /// Load shared system cursors before the first frame.
        pub fn loadCursors(self: *Window) void {
            for (&self.cursors, 0..) |*cur, i| {
                cur.* = w.LoadCursorW(null, cursorId(@fromBackingInt(@intCast(i))));
            }
        }

        /// Drop stale hide requests and update the cursor over the topmost hit.
        pub fn afterView(self: *Window) void {
            const c = &self.ctx;
            if (c.pointer_hidden_owner != c.focus or !c.window_active or
                !c.hasNode(c.pointer_hidden_owner))
            {
                c.pointer_hidden_owner = 0;
            }
            if (c.pointer_hidden_owner != 0 or self.pointer_hidden) syncPointer(self);
        }

        /// A null result leaves the message to DefWindowProcW.
        pub fn handle(self: *Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
            switch (msg) {
                w.WM_SETCURSOR => {
                    // Only over the client area: borders keep the system's resize arrows.
                    if (w.loword(lp) != w.HTCLIENT) return null;
                    var pt: w.POINT = undefined;
                    if (w.GetCursorPos(&pt) == 0 or
                        w.ScreenToClient(self.hwnd, &pt) == 0)
                    {
                        return null;
                    }
                    const s = self.ctx.scale;
                    const p: types.Point = .{
                        .x = @as(f32, @floatFromInt(pt.x)) / s,
                        .y = @as(f32, @floatFromInt(pt.y)) / s,
                    };
                    setPointer(self, p);
                    return 1;
                },
                w.WM_LBUTTONDOWN, w.WM_LBUTTONDBLCLK, w.WM_RBUTTONDOWN, w.WM_MBUTTONDOWN => {
                    showPointer(self);
                    _ = w.SetCapture(self.hwnd);
                    return inputMessage(self, msg, wp, lp);
                },
                w.WM_LBUTTONUP, w.WM_RBUTTONUP, w.WM_MBUTTONUP => {
                    const r = inputMessage(self, msg, wp, lp);
                    const in = &self.ctx.input;
                    if (!in.pointer_down and in.secondary_down == (input.SecondaryButtons{})) {
                        _ = w.ReleaseCapture();
                    }
                    return r;
                },
                w.WM_MOUSEMOVE => {
                    showPointer(self);
                    if (!self.tracking_leave) {
                        var tme: w.TRACKMOUSEEVENT = .{
                            .dwFlags = w.TME_LEAVE,
                            .hwndTrack = self.hwnd,
                        };
                        _ = w.TrackMouseEvent(&tme);
                        self.tracking_leave = true;
                    }
                    return inputMessage(self, msg, wp, lp);
                },
                w.WM_MOUSELEAVE => {
                    showPointer(self);
                    self.tracking_leave = false;
                    return inputMessage(self, msg, wp, lp);
                },
                w.WM_MOUSEWHEEL, w.WM_MOUSEHWHEEL => {
                    showPointer(self);
                    // Wheel positions are in screen coordinates.
                    var p = w.pointOf(lp);
                    _ = w.ScreenToClient(self.hwnd, &p);
                    self.ctx.input.pointer = .{
                        .x = @as(f32, @floatFromInt(p.x)) / self.ctx.scale,
                        .y = @as(f32, @floatFromInt(p.y)) / self.ctx.scale,
                    };
                    return inputMessage(self, msg, wp, lp);
                },
                ime_api.char => {
                    const in = &self.ctx.input;
                    if (self.translator.apply(in, w.WM_CHAR, wp, lp, .{})) {
                        in.ime_commit = in.text();
                        self.frame();
                    }
                    return 0;
                },
                w.WM_SYSCHAR => {
                    const c = &self.ctx;
                    const mods = currentMods();
                    if (c.input.preedit != null) return null;
                    if (!mods.alt_gr and (c.focus == 0 or c.focus != c.meta_owner or
                        c.modal_scope != std.math.maxInt(u32)))
                    {
                        return null;
                    }
                    if (!self.translator.apply(&c.input, msg, wp, lp, mods)) return null;
                    self.frame();
                    return 0;
                },
                w.WM_KEYDOWN, w.WM_SYSKEYDOWN, w.WM_CHAR, w.WM_CAPTURECHANGED => return inputMessage(self, msg, wp, lp),
                else => return null,
            }
        }

        /// Restore normal pointer selection on focus loss or pointer activity.
        pub fn showPointer(self: *Window) void {
            self.ctx.pointer_hidden_owner = 0;
            if (self.pointer_hidden) syncPointer(self);
        }

        fn syncPointer(self: *Window) void {
            var pt: w.POINT = undefined;
            if (w.GetCursorPos(&pt) == 0 or WindowFromPoint(pt) != self.hwnd or
                w.ScreenToClient(self.hwnd, &pt) == 0)
            {
                return;
            }
            var client: w.RECT = undefined;
            if (w.GetClientRect(self.hwnd, &client) == 0 or pt.x < client.left or
                pt.y < client.top or pt.x >= client.right or pt.y >= client.bottom)
            {
                return;
            }
            const scale = self.ctx.scale;
            setPointer(self, .{
                .x = @as(f32, @floatFromInt(pt.x)) / scale,
                .y = @as(f32, @floatFromInt(pt.y)) / scale,
            });
        }

        fn setPointer(self: *Window, p: types.Point) void {
            var cursor: intent.Cursor = .arrow;
            self.pointer_hidden = false;
            var hits = std.mem.reverseIterator(self.ctx.hits.items);
            while (hits.next()) |hit| if (hit.rect.contains(p)) {
                cursor = hit.cursor;
                self.pointer_hidden = self.ctx.pointer_hidden_owner == hit.id;
                break;
            };
            _ = w.SetCursor(if (self.pointer_hidden) null else self.cursors[@backingInt(cursor)]);
        }

        fn inputMessage(self: *Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
            const c = &self.ctx;
            self.translator.alt_keydown = c.focus == 0 or c.focus != c.meta_owner;
            if (!self.translator.apply(&self.ctx.input, msg, wp, lp, currentMods())) return null;
            self.frame();
            return 0;
        }
    };
}

fn currentMods() input.Mods {
    const down = struct {
        fn f(vk: i32) bool {
            return w.GetKeyState(vk) < 0;
        }
    }.f;
    return .{
        .shift = down(w.VK_SHIFT),
        .ctrl = down(w.VK_CONTROL),
        .alt = down(w.VK_MENU),
        .super = down(w.VK_LWIN) or down(w.VK_RWIN),
        .alt_gr = down(w.VK_RMENU) and down(w.VK_CONTROL),
    };
}

fn cursorId(c: intent.Cursor) usize {
    return switch (c) {
        .arrow => w.IDC_ARROW,
        .hand => w.IDC_HAND,
        .text => w.IDC_IBEAM,
        .resize_ew => w.IDC_SIZEWE,
        .resize_ns => w.IDC_SIZENS,
    };
}
