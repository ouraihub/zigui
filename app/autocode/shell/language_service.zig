//! Show authorization and actionable notices; the controller starts servers automatically.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;

const State = @import("autocode_language_contract").State;

/// Server status and first-use approval belong in the workbench footer.
pub fn drawStatus(self: *State, c: *ui.Context, locale: Locale) void {
    if (self.status == .hidden) return;
    if (self.status == .approval) {
        const label = if (locale == .zh_cn) "授权语言服务器…" else "Authorize Language Server…";
        const trigger = ui.iconButton(c, "lsp-approval", label, .server, .{ .size = 24 });
        ui.tooltip(c, trigger.id, label);
        const state = c.useState(struct { open: bool = false }, trigger.id);
        const open = &state.open;
        if (trigger.clicked) open.* = !open.*;
        const height = @min(230, c.size.h * 0.65);
        const gap = c.theme.controls.gap;
        const popup = ui.menuAboveEnd(c, "lsp-approval-details", open, trigger.id, .{ .w = 420, .h = height }) orelse return;
        defer popup.end();
        {
            const area = ui.scrollArea(c, "lsp-fingerprint", @max(0, height - 28 - 3 * gap));
            defer area.end();
            ui.text(c, locale.text(.lsp_trust), .{ .wrap = true });
            ui.text(c, self.details, .{ .wrap = true });
        }
        const actions = ui.div(c).row().gap(gap).itemsCenter();
        defer actions.end();
        if (ui.button(c, locale.text(.lsp_allow), .{ .height = 28 }).clicked) self.intent = .approve;
        if (ui.button(c, locale.text(.lsp_deny), .{ .height = 28 }).clicked) self.intent = .decline;
        if (self.intent != null) popup.dismiss();
        return;
    }
    const message = if (self.notice) |notice| locale.text(switch (notice) {
        .unavailable => .lsp_unavailable,
        .no_definition => .lsp_no_definition,
        .outside => .lsp_outside,
        .failed => .lsp_failed,
        .changed => .lsp_changed,
    }) else if (self.status == .denied) locale.text(.lsp_denied) else self.diagnostics;
    if (message.len != 0) ui.text(c, message, .{ .size = c.theme.font_size * 0.78, .color = c.theme.muted, .truncate = true });
}

pub fn sourceRow(self: *State, c: *ui.Context, row: ui.Div, line: []const u8, index: usize, style: ui.text_system.TextStyle) void {
    if (self.target) |target| if (target.line == index) {
        _ = row.bg(c.theme.tab_selected_background orelse c.theme.surface_pressed);
    };
    if (self.status != .ready or line.len == 0 or line.len > 4096) return;
    const hit = row.interact(.{ .name = line, .cursor = .arrow, .focusable = false });
    if (!hit.clicked or !c.input.ctrl_down) return;
    const rect = c.rectOf(row.id()) orelse return;
    const x = c.input.pointer.x - rect.x;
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

test "language server authorization in the footer requires a separate allow action" {
    const t = std.testing;
    const Scene = struct {
        state: State = .{ .status = .ready },

        fn view(self: *@This(), c: *ui.Context) void {
            drawStatus(&self.state, c, .en);
        }
    };
    var scene: Scene = .{};
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&scene, Scene.view);
    tester.frame(view);
    try t.expect(!tester.has("Authorize Language Server…"));
    scene.state = .{ .status = .approval, .details = "zls.exe — test fingerprint" };
    tester.frame(view);
    try t.expect(!tester.has("Trust and allow"));
    try tester.click("Authorize Language Server…");
    try tester.expectText("zls.exe — test fingerprint");
    try tester.click("Trust and allow");
    try t.expect(scene.state.intent == .approve);
}
