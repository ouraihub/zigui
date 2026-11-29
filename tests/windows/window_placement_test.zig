//! Hidden Win32 windows verify owner-relative placement against actual monitor geometry.
const std = @import("std");
const ui = @import("zigui_ui");
const t = std.testing;
const Window = ui.platform.Window;

const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const MonitorInfo = extern struct {
    size: u32 = @sizeOf(MonitorInfo),
    monitor: Rect = undefined,
    work: Rect = undefined,
    flags: u32 = undefined,
};
extern "user32" fn GetWindowRect(*anyopaque, *Rect) callconv(.winapi) i32;
extern "user32" fn MonitorFromWindow(*anyopaque, u32) callconv(.winapi) ?*anyopaque;
extern "user32" fn GetMonitorInfoW(*anyopaque, *MonitorInfo) callconv(.winapi) i32;
extern "user32" fn GetDpiForWindow(*anyopaque) callconv(.winapi) u32;
extern "user32" fn SetWindowPos(
    *anyopaque,
    ?*anyopaque,
    i32,
    i32,
    i32,
    i32,
    u32,
) callconv(.winapi) i32;

fn draw(_: *const u8, _: *ui.Context) void {}

fn bounds(window: *const Window) !Rect {
    var rect: Rect = undefined;
    try t.expect(GetWindowRect(window.hwnd, &rect) != 0);
    return rect;
}

test "owned window centers, clamps position, and shrinks oversized requests" {
    var fake = try ui.FakeText.init(t.allocator);
    defer fake.deinit();
    const state: u8 = 0;
    const view = ui.View.init(&state, draw);
    var parent: Window = undefined;
    try parent.init(t.allocator, fake.system(), view, .{ .visible = false, .gpu = null });
    defer parent.deinit();
    const monitor = MonitorFromWindow(parent.hwnd, 2) orelse return error.NoMonitor;
    var info: MonitorInfo = .{};
    try t.expect(GetMonitorInfoW(monitor, &info) != 0);
    const work = info.work;
    const width = work.right - work.left;
    const height = work.bottom - work.top;

    for ([_]enum { centered, edge, oversized }{ .centered, .edge, .oversized }) |scenario| {
        const x = if (scenario == .edge) work.right - @divTrunc(width, 4) else work.left + @divTrunc(width, 4);
        const y = if (scenario == .edge) work.bottom - @divTrunc(height, 4) else work.top + @divTrunc(height, 4);
        try t.expect(SetWindowPos(
            parent.hwnd,
            null,
            x,
            y,
            @divTrunc(width, 3),
            @divTrunc(height, 3),
            0x14, // SWP_NOZORDER | SWP_NOACTIVATE
        ) != 0);
        const parent_rect = try bounds(&parent);
        const scale = parent.ctx.scale;
        const pw: f32 = @floatFromInt(width);
        const ph: f32 = @floatFromInt(height);
        var child: Window = undefined;
        try child.init(t.allocator, fake.system(), view, .{
            .size = switch (scenario) {
                .centered => .{ .w = pw / (scale * 2), .h = ph / (scale * 3) },
                .edge => .{ .w = pw / (scale * 2), .h = ph / (scale * 2) },
                .oversized => .{ .w = (pw + 100) / scale, .h = (ph + 100) / scale },
            },
            .visible = false,
            .frameless = true,
            .owner = &parent,
            .center_on_owner = true,
            .gpu = null,
        });
        defer child.deinit();
        const rect = try bounds(&child);
        try t.expectEqual(monitor, MonitorFromWindow(child.hwnd, 2).?);
        try t.expectEqual(GetDpiForWindow(parent.hwnd), GetDpiForWindow(child.hwnd));
        try t.expect(rect.left >= work.left and rect.top >= work.top);
        try t.expect(rect.right <= work.right and rect.bottom <= work.bottom);
        switch (scenario) {
            .centered => {
                try t.expect(@abs(parent_rect.left + parent_rect.right - rect.left - rect.right) <= 1);
                try t.expect(@abs(parent_rect.top + parent_rect.bottom - rect.top - rect.bottom) <= 1);
            },
            .edge => {
                try t.expectEqual(work.right, rect.right);
                try t.expectEqual(work.bottom, rect.bottom);
            },
            .oversized => try t.expectEqual(work, rect),
        }
    }
}
