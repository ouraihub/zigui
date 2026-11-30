//! The lower dock renders a borrowed shell transcript and reports launch and command intents.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;

pub const TerminalPane = struct {
    pub const Status = enum { idle, starting, failed, running, exited };
    status: Status = .idle,
    text: []const u8 = "",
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
            ui.text(c, if (self.status == .running) "cmd.exe" else locale.text(.terminal), .{
                .truncate = true,
            });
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
            const visible: usize = @intFromFloat(@max(1, (height - 100) / (th.font_size * 1.4)));
            const text = tailLines(self.text, visible);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const row = ui.div(c).wFull().h(th.font_size * 1.4).shrink(0).clip();
                defer row.end();
                ui.text(c, line, .{ .mono = true, .truncate = true });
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
