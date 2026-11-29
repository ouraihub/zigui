//! Draws already evaluated source highlights. No grammar or package handling in the view.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const Span = settings.HighlightSpan;
const Palette = settings.SyntaxPalette;

/// Draws a row if any evaluated span overlaps it; otherwise the caller draws plain text.
pub fn draw(
    c: *ui.Context,
    palette: *const Palette,
    line: []const u8,
    offset: usize,
    spans: []const Span,
    size: f32,
    height: f32,
) bool {
    if (spans.len == 0 or line.len == 0 or line.len > 4096) return false;
    var lo: usize = 0;
    var hi = spans.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (spans[mid].end <= offset) lo = mid + 1 else hi = mid;
    }
    const limit = offset + line.len;
    if (lo == spans.len or spans[lo].start >= limit) return false;
    const canvas = ui.canvas(c, .{ .width = .fill, .height = .{ .px = height } });
    const style: ui.text_system.TextStyle = .{ .mono = true, .size = size };
    var x: f32 = 0;
    var at: usize = 0;
    for (spans[lo..]) |span| {
        if (span.start >= limit) break;
        const start = @max(span.start, offset) - offset;
        const end = @min(span.end, limit) - offset;
        run(canvas, &x, line[at..start], style, c.theme.text);
        var capture_style = style;
        if (std.mem.eql(u8, span.scope, "function.definition")) capture_style.weight = .semibold;
        const ink = palette.color(span.scope) orelse c.theme.text;
        run(canvas, &x, line[start..end], capture_style, ink);
        at = end;
    }
    run(canvas, &x, line[at..], style, c.theme.text);
    return true;
}

fn run(canvas: *ui.Canvas, x: *f32, text: []const u8, style: ui.text_system.TextStyle, ink: ui.Color) void {
    if (text.len == 0) return;
    canvas.text(.{ .x = x.* }, text, style, ink);
    x.* += canvas.textWidth(text, style);
}
