//! Project Git decorations independently of diagnostic scrollbar marks.
const std = @import("std");
const ui = @import("zigui_ui");
const E = @import("autocode_settings_contract").editor;
const Mark = @import("autocode_project_contract").GitMark;
const Viewport = ui.TextFieldOptions.Viewport;

pub fn project(c: *ui.Context, opts: *Viewport, prefs: *const E.Settings, marks: []const Mark, due: u64, font_size: f32) void {
    if (marks.len == 0 or prefs.flag(.git_disable_git, null) or !prefs.flag(.git_enable_diff, null)) return;
    const gutter = prefs.choice(enum { tracked_files, hide }, .git_git_gutter, null) == .tracked_files;
    const scrollbar = prefs.flag(.scrollbar_git_diff, null) and opts.scroll != null;
    if (!gutter and !scrollbar) return;
    if (c.time_ms < due) {
        const wait: u32 = @intCast(@min(due - c.time_ms, std.math.maxInt(u32)));
        c.frame_after_ms = @min(c.frame_after_ms orelse wait, wait);
        return;
    }
    const staged_hollow = prefs.choice(enum { staged_hollow, unstaged_hollow }, .git_hunk_style, null) == .staged_hollow;
    const projected = c.alloc().alloc(Viewport.Marker, marks.len) catch return;
    for (projected, marks) |*out, mark| out.* = .{
        .line = mark.line,
        .color = switch (mark.kind) {
            .added => .hex(0x41a467),
            .modified => c.theme.focus,
            .deleted => .hex(0xd35b5b),
        },
        .hollow = mark.staged == staged_hollow,
    };
    if (gutter) {
        opts.gutter_marks = projected;
        opts.gutter_mark_width = if (prefs.get(.gutter_git_gutter_width, null).?.choice == 1)
            prefs.number(.git_gutter_custom_width, null)
        else
            @max(3, font_size / 4);
    }
    if (scrollbar) {
        const earlier = opts.scroll.?.markers;
        if (earlier.len == 0) {
            opts.scroll.?.markers = projected;
        } else {
            const all = c.alloc().alloc(Viewport.Marker, earlier.len + projected.len) catch return;
            @memcpy(all[0..earlier.len], earlier);
            @memcpy(all[earlier.len..], projected);
            std.mem.sortUnstable(Viewport.Marker, all, {}, struct {
                fn less(_: void, a: Viewport.Marker, b: Viewport.Marker) bool {
                    return a.line < b.line;
                }
            }.less);
            opts.scroll.?.markers = all;
        }
    }
}
