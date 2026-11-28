//! Helpers for layout tests: build a tree in a window of a given size, find boxes by name,
//! compare rectangles. The fake text system: a character is half the font size wide (CJK a
//! whole size), a line 1.25 sizes high. Font size 10 throughout.
const std = @import("std");
const ui = @import("zigui_ui");
const testing = std.testing;

pub const Rect = ui.Rect;

/// Builds `f`'s tree in a `w`×`h` window.
pub fn layoutOf(w: f32, h: f32, comptime f: fn (*ui.Context) void) !Scene {
    const t = try ui.Tester.init(testing.allocator, .{ .size = .{ .w = w, .h = h } });
    var s: Scene = .{ .t = t };
    s.t.ctx.theme.font_size = 10;
    const V = struct {
        fn view(_: *const u8, c: *ui.Context) void {
            f(c);
        }
    };
    s.t.frame(ui.View.init(&no_state, V.view));
    return s;
}

const no_state: u8 = 0;

pub const Scene = struct {
    t: ui.Tester,

    pub fn deinit(s: *Scene) void {
        s.t.deinit();
    }

    pub fn rect(s: *Scene, name: []const u8) !Rect {
        return s.t.find(name);
    }
};

pub fn expectRect(want: Rect, got: Rect) !void {
    const eq = std.math.approxEqAbs;
    if (eq(f32, want.x, got.x, 0.01) and eq(f32, want.y, got.y, 0.01) and
        eq(f32, want.w, got.w, 0.01) and eq(f32, want.h, got.h, 0.01)) return;
    std.debug.print("want {any}\n got {any}\n", .{ want, got });
    return error.TestExpectedEqual;
}

/// A named fixed-size box.
pub fn box(c: *ui.Context, name: []const u8, w: f32, h: f32) void {
    const d = ui.div(c).size(w, h);
    c.node(d.index).name = name;
    d.end();
}

pub fn named(c: *ui.Context, d: ui.Div, name: []const u8) ui.Div {
    c.node(d.index).name = name;
    return d;
}
