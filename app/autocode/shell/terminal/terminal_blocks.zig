//! Block elements use the terminal grid, not the font's ink bounds.
const ui = @import("zigui_ui");

pub fn decorative(cp: u21) bool {
    return switch (cp) {
        0x2500...0x25ff, 0x1fb00...0x1fb3b, 0xe0b0...0xe0ca, 0xe0cc...0xe0d7 => true,
        else => false,
    };
}

pub fn draw(cv: *ui.Canvas, cp: u21, cell: ui.Rect, ink: ui.Color) bool {
    switch (cp) {
        0x2591...0x2593 => cv.rect(cell, ink.withAlpha(ink.a * @as(f32, @floatFromInt(cp - 0x2590)) / 4), 0),
        0x2580 => fill(cv, cell, ink, 0, 0, 8, 12),
        0x2581...0x2588 => {
            const height = (cp - 0x2580) * 3;
            fill(cv, cell, ink, 0, 24 - height, 8, height);
        },
        0x2589...0x258f => fill(cv, cell, ink, 0, 0, 0x2590 - cp, 24),
        0x2590 => fill(cv, cell, ink, 4, 0, 4, 24),
        0x2594 => fill(cv, cell, ink, 0, 0, 8, 3),
        0x2595 => fill(cv, cell, ink, 7, 0, 1, 24),
        0x2596...0x259f => {
            const masks = [_]u8{ 4, 8, 1, 13, 9, 7, 11, 2, 6, 14 };
            tiles(cv, cell, ink, masks[cp - 0x2596], 2);
        },
        0x1fb00...0x1fb3b => {
            const n = cp - 0x1fb00;
            tiles(cv, cell, ink, @intCast(n + 1 + @as(u21, @intFromBool(n >= 20)) + @as(u21, @intFromBool(n >= 40))), 3);
        },
        else => return false,
    }
    return true;
}

fn tiles(cv: *ui.Canvas, cell: ui.Rect, ink: ui.Color, mask: u8, rows: u21) void {
    const h = 24 / rows;
    for (0..rows) |row| {
        const y: u21 = @as(u21, @intCast(row)) * h;
        switch ((mask >> @as(u3, @intCast(row * 2))) & 3) {
            1 => fill(cv, cell, ink, 0, y, 4, h),
            2 => fill(cv, cell, ink, 4, y, 4, h),
            3 => fill(cv, cell, ink, 0, y, 8, h),
            else => {},
        }
    }
}

fn fill(cv: *ui.Canvas, cell: ui.Rect, ink: ui.Color, x: u21, y: u21, width: u21, height: u21) void {
    const dx = cell.w / 8;
    const dy = cell.h / 24;
    cv.rect(.{
        .x = cell.x + dx * @as(f32, @floatFromInt(x)),
        .y = cell.y + dy * @as(f32, @floatFromInt(y)),
        .w = dx * @as(f32, @floatFromInt(width)),
        .h = dy * @as(f32, @floatFromInt(height)),
    }, ink, 0);
}
