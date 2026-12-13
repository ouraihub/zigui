//! Virtualized read-only source rows and their one-shot reveal requests.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const language_service = @import("../editor/language_service.zig");
const highlights = @import("../editor/highlight_preview.zig");
const Target = @import("workspace_navigation.zig").Target;
const Language = @import("autocode_language_contract").State;

/// A frame-only view over the host's source bytes and syntax projection.
pub const Source = struct {
    path: []const u8,
    lines: []const []const u8,
    bytes: []const u8,
    spans: []const settings.HighlightSpan,
    syntax: *const settings.SyntaxPalette,
    face: settings.Typeface,
    emphasize_definitions: bool,
    line_numbers: bool,
    fade: f32,
};

/// Draw non-empty source lines. Definition reveals take priority over source marks.
pub fn draw(
    c: *ui.Context,
    source: Source,
    prefs: *const settings.editor.Settings,
    viewport: f32,
    lsp: *Language,
    mark: ?*Target,
) void {
    const face = source.face;
    const style: ui.text_system.TextStyle = .{
        .mono = true,
        .size = face.size,
        .font = face.font,
        .weight = face.weight,
    };
    const row_h = @max(1, face.size * face.line_height);
    const lines = source.lines;
    c.key(source.path);
    const slot = ui.div(c).wFull();
    defer slot.end();
    const nav_reveal: ?ui.ListReveal = if (mark != null and mark.?.reveal) .{
        .index = mark.?.line,
        .alignment = if (mark.?.center) .center else .minimum,
    } else null;
    const reveal: ?ui.ListReveal = if (lsp.reveal) |index| .{
        .index = index,
        .alignment = prefs.choice(ui.ListReveal.Alignment, .go_to_definition_scroll_strategy, null),
    } else nav_reveal;
    const list = ui.virtualListScroll(c, "workspace-preview", lines.len, row_h, viewport, reveal);
    defer list.end();
    if (list.stop != 0) {
        if (lsp.reveal == null) {
            if (mark) |target| target.reveal = false;
        } else {
            lsp.reveal = null;
            if (nav_reveal != null) c.changed = true;
        }
    }
    const fade = std.math.clamp(source.fade, 0, 1);
    const ranges = if (fade > 0 and lsp.status == .ready and list.first < list.stop)
        highlights.resolveRanges(c.alloc(), lines, lsp.unnecessary)
    else
        &.{};
    const number_width = if (source.line_numbers) blk: {
        var digits: usize = 1;
        var count = lines.len;
        while (count >= 10) : (count /= 10) digits += 1;
        const minimum: usize = @intFromFloat(prefs.number(.gutter_min_line_number_digits, null));
        break :blk c.text.width("0", style) * @as(f32, @floatFromInt(@max(digits, minimum) + 2));
    } else 0;
    for (list.first..list.stop) |index| {
        c.keyInt(index);
        const row = ui.div(c).row().wFull().h(row_h).shrink(0).clip();
        defer row.end();
        if (number_width > 0) {
            const gutter = ui.div(c).w(number_width).hFull().row().itemsCenter()
                .justifyEnd().px(c.theme.controls.gap).shrink(0).clip();
            ui.textf(c, .{
                .mono = true,
                .size = style.size,
                .font = style.font,
                .weight = style.weight,
                .color = c.theme.muted,
            }, "{d}", .{index + 1});
            gutter.end();
        }
        const source_row = ui.div(c).hFull().w(0).grow(1).clip();
        defer source_row.end();
        const line = lines[index];
        language_service.sourceRow(lsp, c, source_row, line, index, style);
        const faded = if (line.len <= highlights.max_line_bytes)
            highlights.fadedRow(c.alloc(), line.len, index, ranges)
        else
            &.{};
        const offset = @intFromPtr(line.ptr) -| @intFromPtr(source.bytes.ptr);
        const has_source = offset <= source.bytes.len and line.len <= source.bytes.len - offset and
            @intFromPtr(line.ptr) >= @intFromPtr(source.bytes.ptr);
        const colored = highlights.draw(
            c,
            source.syntax,
            line,
            offset,
            if (has_source) source.spans else &.{},
            style,
            row_h,
            faded,
            fade,
            source.emphasize_definitions,
        );
        if (colored) {
            c.node(source_row.index).name = line;
            c.node(source_row.index).semantic = .text;
        } else ui.text(c, line, .{
            .mono = true,
            .size = style.size,
            .font = style.font,
            .weight = style.weight,
            .truncate = true,
        });
        if (mark) |target| if (target.line == index) {
            _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);
            const x = c.text.width(line[0..target.start], style);
            const width = @max(2, c.text.width(line[target.start..target.end], style));
            ui.div(c).absolute(x, row_h - 2).size(width, 2).bg(c.theme.focus).end();
        };
    }
}
