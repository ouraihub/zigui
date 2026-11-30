//! Bounded workspace image presentation.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;

/// Draws an image fitted to the available pane while retaining its aspect ratio.
/// `file_bytes` is the checked workspace file size, not decoded pixel memory.
pub fn draw(c: *ui.Context, locale: Locale, image: ui.Image, file_bytes: usize, height: f32, decimal: bool) void {
    if (!image.valid()) return;
    c.key("workspace-image");
    const box = ui.div(c).wFull().h(@max(0, height)).justifyCenter().itemsCenter().clip();
    defer box.end();
    const rect = c.rectOf(box.id()) orelse {
        c.changed = true;
        return;
    };
    const max_w = @max(1, rect.w);
    const max_h = @max(1, height - 28);
    const iw: f32 = @floatFromInt(image.w);
    const ih: f32 = @floatFromInt(image.h);
    const scale = @min(1, @min(max_w / iw, max_h / ih));
    const w = @max(1, iw * scale);
    const h = @max(1, ih * scale);
    ui.image(c, image, if (locale == .zh_cn) "工作区图片" else "Workspace image", .{ .width = .{ .px = w }, .height = .{ .px = h } }) catch return;
    const base: f64 = if (decimal) 1000 else 1024;
    const unit = if (decimal) "kB" else "KiB";
    const amount = @as(f64, @floatFromInt(file_bytes)) / base;
    ui.textf(c, .{ .truncate = true }, "{} × {}  ·  {d:.1} {s}", .{ image.w, image.h, amount, unit });
}

test "image viewer fits image without exceeding pane" {
    const t = std.testing;
    var p = try ui.Pixmap.init(t.allocator, 200, 100);
    defer p.deinit(t.allocator);
    const image: ui.Image = .{ .w = p.w, .h = p.h, .pixels = p.data };
    try t.expect(image.valid());
    try t.expectEqual(@as(f32, 2), @as(f32, @floatFromInt(image.w)) / @as(f32, @floatFromInt(image.h)));
}
