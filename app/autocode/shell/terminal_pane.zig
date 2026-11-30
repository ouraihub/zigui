//! The lower dock renders a borrowed shell transcript and reports launch and command intents.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;

pub const TerminalPane = struct {
    pub const Status = enum { idle, starting, failed, running, exited };
    status: Status = .idle,
    text: []const u8 = "",
    /// Host-owned label for the running or exited shell.
    shell_name: []const u8 = "cmd.exe",
    font_size: ?f32 = null,
    font: ui.text_system.Font = .{},
    command: ui.EditBuffer,
    focus_input: bool = false,
    command_requested: bool = false,
    send_failed: bool = false,

    pub fn init(gpa: std.mem.Allocator) TerminalPane {
        return .{ .command = .init(gpa) };
    }

    /// Releases the command field and its undo history.
    pub fn deinit(self: *TerminalPane) void {
        self.command.deinit();
    }

    /// Returns true when the user asks to hide the dock; hiding does not exit the shell.
    pub fn view(self: *TerminalPane, c: *ui.Context, locale: Locale, height: f32) bool {
        const th = c.theme;
        const font_size = self.font_size orelse th.font_size;
        const line_height = c.text.lineHeight(.{ .size = font_size, .mono = true, .font = self.font });
        c.key("terminal-dock");
        const pane = ui.div(c).wFull().h(height).shrink(0).clip()
            .bg(th.content_background orelse th.background);
        defer pane.end();
        c.node(pane.index).name = locale.text(.terminal_pane);
        c.node(pane.index).semantic = .group;
        const hidden = blk: {
            const bar = ui.div(c).row().wFull().h(32).px(th.controls.inset)
                .shrink(0).itemsCenter().gap(th.controls.inset)
                .bg(th.title_background orelse th.surface);
            defer bar.end();
            const tab = ui.div(c).row().itemsCenter().gap(th.controls.gap).px(th.controls.gap)
                .h(24).rounded(th.radius).bg(th.tab_selected_background orelse th.surface);
            ui.icon(c, .terminal, null);
            const title = if (self.status == .running or self.status == .exited)
                c.alloc().dupe(u8, self.shell_name) catch @panic("terminal title: out of memory")
            else
                locale.text(.terminal);
            ui.text(c, title, .{ .truncate = true });
            tab.end();
            ui.spacer(c);
            break :blk ui.iconButton(c, "hide", locale.text(.close_terminal), .close, .{
                .size = 26,
            }).clicked;
        };
        ui.divider(c);
        if (self.status == .running or self.status == .exited) {
            const transcript = ui.div(c).wFull().h(0).grow(1).clip().p(th.controls.gap);
            // Show the most recent lines even when the output exceeds the viewport.
            const reserved = if (self.status == .running)
                32 + th.controls.stroke + 4 * th.controls.gap + 2 * th.controls.inset + line_height +
                    (if (self.send_failed) c.text.lineHeight(.{ .size = th.font_size }) else 0)
            else
                100;
            const visible: usize = @intFromFloat(@max(1, (height - reserved) / line_height));
            const text = tailLines(self.text, visible);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const row = ui.div(c).wFull().h(line_height).shrink(0).clip();
                defer row.end();
                ui.text(c, line, .{ .size = font_size, .mono = true, .font = self.font, .truncate = true });
            }
            transcript.end();
        }
        if (self.status == .running) {
            const inputs = ui.div(c).wFull().px(th.controls.gap).py(th.controls.inset).shrink(0);
            defer inputs.end();
            if (self.send_failed) ui.text(c, locale.text(.terminal_send_failed), .{ .color = th.muted });
            const label = locale.text(.terminal_input);
            const input = ui.textField(c, locale.text(.run_command), &self.command, .{
                .key = "terminal-command",
                .placeholder = label,
                .font_size = font_size,
                .mono = true,
                .font = self.font,
            });
            if (self.focus_input and !hidden) {
                self.focus_input = false;
                c.setFocus(input.id);
            }
            if (input.submitted and self.command.text().len != 0) self.command_requested = true;
        } else {
            const actions = ui.div(c).wFull().p(th.controls.gap).itemsStart().gap(th.controls.inset);
            defer actions.end();
            const message: @import("autocode_i18n").Message = switch (self.status) {
                .idle, .starting => .terminal_starting,
                .failed => .terminal_start_failed,
                .exited => .terminal_closed,
                .running => unreachable,
            };
            ui.text(c, locale.text(message), .{ .color = th.muted, .wrap = true });
            if ((self.status == .failed or self.status == .exited) and
                ui.button(c, locale.text(.restart_terminal), .{ .key = "start" }).clicked)
            {
                self.status = .starting;
                self.focus_input = true;
            }
        }
        return hidden;
    }
};

fn tailLines(src: []const u8, limit: usize) []const u8 {
    var remaining = limit;
    var i = src.len;
    while (i > 0) {
        i -= 1;
        if (src[i] == '\n') {
            remaining -= 1;
            if (remaining == 0) return src[i + 1 ..];
        }
    }
    return src;
}

test "terminal renders the projected shell name and font size" {
    const t = std.testing;
    const View = struct {
        fn draw(pane: *TerminalPane, c: *ui.Context) void {
            _ = pane.view(c, .en, 280);
        }
    };
    var pane = TerminalPane.init(t.allocator);
    defer pane.deinit();
    pane.status = .running;
    pane.shell_name = "pwsh.exe";
    pane.font_size = 22;
    pane.font = .{ .family = "Cascadia Mono", .fallbacks = &.{"Segoe UI Symbol"} };
    pane.text = "hello from the terminal";
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 300 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&pane, View.draw));
    try tester.expectText("pwsh.exe");
    for ([_][]const u8{ pane.text, Locale.en.text(.terminal_input) }) |label| {
        const node = try tester.node(label);
        try t.expectEqual(@as(f32, 22), node.content.text.style.size);
        try t.expect(node.content.text.style.mono);
        try t.expectEqualStrings("Cascadia Mono", node.content.text.style.font.family.?);
        try t.expectEqualStrings("Segoe UI Symbol", node.content.text.style.font.fallbacks[0]);
    }
    const view = ui.View.init(&pane, View.draw);
    try tester.click(Locale.en.text(.run_command));
    tester.typeText("unsent command");
    pane.font = .{ .family = "Consolas", .fallbacks = &.{"Segoe UI Emoji"} };
    tester.frame(view);
    const field = try tester.node(Locale.en.text(.run_command));
    try t.expectEqual(field.id, tester.ctx.focus);
    try t.expectEqualStrings("unsent command", field.semantic.textbox.value.?);
    try t.expectEqualStrings("Consolas", (try tester.node(pane.text)).content.text.style.font.family.?);
    for (tester.ctx.nodes.items) |node| {
        if (node.content != .canvas) continue;
        for (node.content.canvas.shapes.items) |shape| {
            if (shape != .text or !std.mem.eql(u8, shape.text.str, "unsent command")) continue;
            try t.expectEqualStrings("Consolas", shape.text.style.font.family.?);
            try t.expectEqualStrings("Segoe UI Emoji", shape.text.style.font.fallbacks[0]);
            return;
        }
    }
    return error.MissingTerminalInput;
}
