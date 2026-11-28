//! Interactive scroll and popup examples for the desktop demo.
const std = @import("std");
const ui = @import("zigui_ui");

pub const Demo = struct {
    io: std.Io,
    open: bool = false,
    toast: ui.Toast = .{},

    pub fn view(self: *Demo, c: *ui.Context) void {
        const gap = c.theme.controls.gap;
        const panel = ui.div(c).wFull().p(gap).gap(gap);
        defer panel.end();
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        const ms: u64 = @intCast(@max(0, now));
        if (ui.button(c, "Open dialog", .{}).clicked) self.open = true;
        {
            const list = ui.virtualList(c, "100,000 rows", 100_000, 24, 120);
            defer list.end();
            for (list.first..list.stop) |i| {
                c.keyInt(i);
                const row = ui.div(c).h(24).px(gap).justifyCenter();
                defer row.end();
                ui.textf(c, .{}, "Row {d}", .{i + 1});
            }
        }
        if (ui.dialog(c, "Example dialog", &self.open, .{ .w = 280, .h = 108 })) |p| {
            defer p.end();
            ui.text(c, "Click outside or press Escape to dismiss.", .{ .wrap = true });
            if (ui.button(c, "Confirm", .{ .variant = .primary }).clicked) {
                self.toast.show("Confirmed", ms, 1500);
                p.dismiss();
            }
        }
        self.toast.view(c, ms);
    }
};
