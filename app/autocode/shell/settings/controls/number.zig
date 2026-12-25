//! Shared numeric editor; only the owning settings page stores a live draft.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const localized = i18n.localized;
const Page = @import("../settings_page.zig").Page;
const rows = @import("rows.zig");

pub fn stepper(
    self: *Page,
    c: *ui.Context,
    locale: i18n.Locale,
    key: []const u8,
    name: []const u8,
    value: f32,
    step: f32,
    min: f32,
    max: f32,
    comptime fmt: []const u8,
) ?f32 {
    const m = c.theme.controls;
    const milliseconds = comptime std.mem.eql(u8, fmt, "{d:.0}ms");
    c.key(key);
    const control = ui.div(c).row().itemsCenter().shrink(0).rounded(c.theme.radius)
        .bg(c.theme.surface).border(c.theme.border, m.stroke);
    defer control.end();
    const h = rows.control_height;
    const decrease = frameFormat(c, "{s}{s}", .{ localized(locale, "Decrease ", "减小"), name });
    const increase = frameFormat(c, "{s}{s}", .{ localized(locale, "Increase ", "增大"), name });
    const minus = ui.iconButton(c, "decrease", decrease, .minus, .{
        .size = h,
        .disabled = value <= min,
    });
    ui.div(c).w(m.stroke).h(h).bg(c.theme.border).end();
    const field = ui.div(c).w(62).h(h).center();
    const edit_name = frameFormat(c, "{s}{s}", .{ localized(locale, "Edit ", "编辑"), name });
    var edited: ?f32 = null;
    const draft = if (self.terminal_number) |*draft|
        if (std.mem.eql(u8, draft.key, key)) draft else null
    else
        null;
    if (draft) |current| {
        const edit = ui.textField(c, edit_name, &current.buffer, .{
            .key = "number",
            .inset = true,
            .padding = 2,
        });
        const focused = c.focus == edit.id;
        if (edit.submitted) {
            const entered = std.mem.trim(u8, current.buffer.text(), " \t");
            const raw = if (milliseconds and std.mem.endsWith(u8, entered, "ms"))
                std.mem.trimEnd(u8, entered[0 .. entered.len - 2], " \t")
            else
                entered;
            const n = std.fmt.parseFloat(f32, raw) catch std.math.nan(f32);
            const integer = milliseconds or comptime std.mem.eql(u8, fmt, "{d:.0}");
            if (n >= min and n <= max and (!integer or n == @trunc(n))) edited = n;
        }
        if (edited != null or !focused or (!edit.composing and c.input.keyPressed(.escape, .{}))) {
            current.buffer.deinit();
            self.terminal_number = null;
            c.changed = true;
        }
    } else {
        const shown = frameFormat(c, fmt, .{value});
        if (ui.button(c, shown, .{
            .key = "number",
            .accessible_name = edit_name,
            .variant = .ghost,
            .height = h,
            .pad_x = 0,
            .truncate = true,
        }).clicked) {
            if (self.terminal_number) |*other| other.buffer.deinit();
            self.terminal_number = .{ .key = key, .buffer = .init(c.gpa) };
            self.terminal_number.?.buffer.setText(shown) catch
                @panic("terminal settings: out of memory");
        }
    }
    field.end();
    ui.div(c).w(m.stroke).h(h).bg(c.theme.border).end();
    const plus = ui.iconButton(c, "increase", increase, .plus, .{
        .size = h,
        .disabled = value >= max,
    });
    if (minus.clicked) return @max(min, value - step);
    if (plus.clicked) return @min(max, value + step);
    return edited;
}

pub fn frameFormat(c: *ui.Context, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(c.alloc(), format, args) catch
        @panic("terminal settings: out of memory");
}
