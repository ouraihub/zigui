//! Text field acceptance panel for editing, password masking and Windows IME.
const std = @import("std");
const ui = @import("zigui_ui");

pub const Probe = struct {
    line: ui.EditBuffer,
    notes: ui.EditBuffer,
    password: ui.EditBuffer,
    sent: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Probe {
        return .{ .line = .init(gpa), .notes = .init(gpa), .password = .init(gpa) };
    }

    pub fn deinit(self: *Probe) void {
        self.password.deinit();
        self.notes.deinit();
        self.line.deinit();
    }

    pub fn view(self: *Probe, c: *ui.Context) void {
        const gap = c.theme.controls.gap;
        const panel = ui.div(c).column().wFull().p(gap).gap(gap);
        defer panel.end();
        ui.text(c, "微软拼音：输入、选字；Enter / Ctrl+Enter 发送", .{});
        const line = ui.textField(c, "IME input", &self.line, .{});
        var failed = line.failure != null;
        if (line.submitted and self.line.text().len != 0) {
            // Clearing a valid buffer needs no allocation, but keep failure visible.
            if (self.line.setText("")) |_| {
                self.sent += 1;
                c.changed = true;
            } else |_| {
                failed = true;
            }
        }
        ui.textf(c, .{ .color = c.theme.muted }, "已发送：{d}", .{self.sent});
        ui.text(c, "多行：Enter 换行，Ctrl+Z 撤销", .{});
        const notes = ui.textField(c, "Notes", &self.notes, .{ .rows = 3 });
        ui.text(c, "密码：不显示原文，不复制或剪切", .{});
        const password = ui.textField(c, "Password", &self.password, .{ .password = true });
        if (failed or notes.failure != null or password.failure != null) {
            ui.text(c, "编辑失败", .{ .color = c.theme.muted });
        }
    }
};
