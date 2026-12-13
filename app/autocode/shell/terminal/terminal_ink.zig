//! Terminal contrast policy. Keep the hue and saturation of adjustable ink.
const std = @import("std");
const ui = @import("zigui_ui");
const blocks = @import("terminal_blocks.zig");
const vt = @import("autocode_terminal_contract");

pub const Cache = struct {
    previous: ?struct { pair: [2]ui.Color, ink: ui.Color } = null,

    pub fn foreground(c: *Cache, cell: vt.Cell, colors: [2]ui.Color, minimum: f32) ui.Color {
        const source = if (cell.reverse) cell.bg else cell.fg;
        if (minimum <= 0 or source.isExact() or blocks.decorative(cell.chars[0])) return colors[0];
        if (c.previous) |old| if (std.meta.eql(old.pair, colors)) return old.ink;
        const result = adjust(colors[0], colors[1], minimum);
        c.previous = .{ .pair = colors, .ink = result };
        return result;
    }
};

fn adjust(fg: ui.Color, bg: ui.Color, minimum: f32) ui.Color {
    const bg_y = ui.contrast.luminance(bg);
    if (contrast(fg, bg_y) >= minimum) return fg;
    const black = ui.Color.black.withAlpha(fg.a);
    const white = ui.Color.white.withAlpha(fg.a);
    // Prefer the higher-contrast polarity, and search for the smallest lightness change.
    const end = if (contrast(black, bg_y) >= contrast(white, bg_y)) black else white;
    if (contrast(end, bg_y) < minimum) return end;
    const l = (@max(fg.r, fg.g, fg.b) + @min(fg.r, fg.g, fg.b)) / 2;
    const neutral: ui.Color = .{ .r = l, .g = l, .b = l, .a = fg.a };
    const peak = mix(neutral, fg, 0.5 / @max(0.0001, @min(l, 1 - l)));
    var low: f32 = 0;
    var high: f32 = 1;
    var result = end;
    for (0..10) |_| {
        const t = (low + high) / 2;
        const level = l + (end.r - l) * t;
        const ink = if (level <= 0.5) mix(black, peak, level * 2) else mix(white, peak, (1 - level) * 2);
        if (contrast(ink, bg_y) >= minimum) {
            result = ink;
            high = t;
        } else low = t;
    }
    return result;
}

fn contrast(fg: ui.Color, bg_y: f32) f32 {
    return ui.contrast.fromLuminances(ui.contrast.luminance(fg), bg_y);
}

fn mix(a: ui.Color, b: ui.Color, t: f32) ui.Color {
    return .{ .r = a.r + (b.r - a.r) * t, .g = a.g + (b.g - a.g) * t, .b = a.b + (b.b - a.b) * t, .a = a.a };
}
