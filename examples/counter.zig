//! The counter example: the view `snapshot` renders and `demo` opens in a window.
const ui = @import("zigui_ui");

pub const Counter = struct {
    n: i64 = 0,
    dark: bool = false,

    pub fn view(s: *Counter, c: *ui.Context) void {
        c.theme = if (s.dark) .dark else .light;
        const col = ui.div(c).column().sizeFull().center().gap(12).bg(c.theme.background);
        defer col.end();
        ui.textf(c, .{ .size = 24, .weight = .bold }, "{d}", .{s.n});
        const row = ui.div(c).row().gap(8);
        defer row.end();
        if (ui.button(c, "Decrement", .{}).clicked) s.n -= 1;
        if (ui.button(c, "Increment", .{ .variant = .primary }).clicked) s.n += 1;
        _ = ui.checkbox(c, "Dark", &s.dark);
    }
};
