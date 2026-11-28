//! The read-only preview's language service controls. I/O and decisions live in the host.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;

const Notice = enum { unavailable, no_definition, outside, failed, changed };
pub const View = struct {
    pub const Position = struct { line: u32, character: u32 };
    pub const NoticeType = Notice;

    status: enum { hidden, idle, preparing, approval, starting, ready, denied, failed } = .hidden,
    intent: ?enum { prepare, approve, decline, stop } = null,
    definition: ?Position = null,
    notice: ?Notice = null,
    details: []const u8 = "",
    diagnostics: []const u8 = "",
    target: ?Position = null,
    reveal: ?usize = null,

    pub fn draw(self: *View, c: *ui.Context, locale: Locale) f32 {
        if (self.status == .hidden) return 0;
        const m = c.theme.controls;
        const h = c.text.lineHeight(.{ .size = c.theme.font_size }) + 2 * m.button_pad_y;
        {
            const bar = ui.div(c).row().wFull().h(h).gap(m.gap).itemsCenter().clip();
            defer bar.end();
            switch (self.status) {
                .idle, .failed => {
                    if (ui.button(c, locale.text(.lsp_start), .{}).clicked) self.intent = .prepare;
                },
                .approval => {
                    if (ui.button(c, locale.text(.lsp_allow), .{}).clicked) self.intent = .approve;
                    if (ui.button(c, locale.text(.lsp_deny), .{}).clicked) self.intent = .decline;
                },
                .starting, .ready => {
                    if (ui.button(c, locale.text(.lsp_stop), .{}).clicked) self.intent = .stop;
                    ui.text(c, locale.text(if (self.status == .ready) .lsp_ready else .lsp_starting), .{ .truncate = true });
                },
                .preparing => ui.text(c, locale.text(.lsp_preparing), .{ .truncate = true }),
                .denied => ui.text(c, locale.text(.lsp_denied), .{ .truncate = true }),
                .hidden => unreachable,
            }
        }
        var used = h + m.gap;
        if (self.status == .approval) {
            const height = h * 4;
            const area = ui.scrollArea(c, "lsp-approval", height);
            defer area.end();
            ui.text(c, locale.text(.lsp_trust), .{ .wrap = true });
            ui.text(c, self.details, .{ .wrap = true });
            return used + height + m.gap;
        }
        const message = if (self.notice) |notice| locale.text(switch (notice) {
            .unavailable => .lsp_unavailable,
            .no_definition => .lsp_no_definition,
            .outside => .lsp_outside,
            .failed => .lsp_failed,
            .changed => .lsp_changed,
        }) else if (self.diagnostics.len != 0) self.diagnostics else if (self.status == .ready)
            locale.text(.lsp_definition_hint)
        else
            "";
        if (message.len != 0) {
            ui.text(c, message, .{ .color = c.theme.muted, .truncate = true });
            used += h + m.gap;
        }
        return used;
    }

    pub fn sourceRow(self: *View, c: *ui.Context, row: ui.Div, line: []const u8, index: usize, size: f32) void {
        if (self.target) |target| if (target.line == index) {
            _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);
        };
        if (self.status != .ready or line.len == 0 or line.len > 4096) return;
        const hit = row.interact(.{ .name = line, .cursor = .arrow, .focusable = false });
        if (!hit.clicked or !c.input.ctrl_down) return;
        const rect = c.rectOf(row.id()) orelse return;
        const x = c.input.pointer.x - rect.x;
        const style: ui.text_system.TextStyle = .{ .mono = true, .size = size };
        var lo: usize = 0;
        var hi = line.len;
        while (lo < hi) {
            var mid = lo + (hi - lo) / 2;
            while (mid > lo and line[mid] & 0xc0 == 0x80) mid -= 1;
            if (c.text.width(line[0..mid], style) > x) {
                hi = mid;
            } else {
                lo = mid + (std.unicode.utf8ByteSequenceLength(line[mid]) catch 1);
            }
        }
        const offset = if (lo == 0) 0 else blk: {
            var p = lo - 1;
            while (p != 0 and line[p] & 0xc0 == 0x80) p -= 1;
            break :blk p;
        };
        const column = std.unicode.calcUtf16LeLen(line[0..offset]) catch return;
        self.definition = .{ .line = @intCast(index), .character = @intCast(column) };
    }
};
