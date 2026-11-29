//! Confirmation-only UI for a prepared package removal. The caller owns the plan and runs it.
const ui = @import("zigui_ui");

pub const Labels = struct { title: []const u8, warning: []const u8, cancel: []const u8, confirm: []const u8 };
pub const Decision = enum { cancel, confirm };

/// Call while closed as well to restore focus. Details borrow the caller's prepared plan.
pub fn draw(c: *ui.Context, key: []const u8, open: *bool, details: []const u8, labels: Labels) ?Decision {
    const was_open = open.*;
    const popup = ui.dialog(c, key, open, .{ .w = @min(600, @max(0, c.size.w - 24)), .h = @min(320, @max(0, c.size.h - 24)) }) orelse return if (was_open and !open.*) .cancel else null;
    popup.setName(labels.title);
    _ = popup.panel.p(12).gap(8);
    ui.text(c, labels.title, .{ .weight = .semibold, .wrap = true });
    {
        const body = ui.div(c).wFull().h(0).grow(1).scrollY().gap(8);
        defer body.end();
        ui.text(c, labels.warning, .{ .wrap = true });
        ui.text(c, details, .{ .size = 12, .mono = true, .wrap = true });
    }
    var decision: ?Decision = null;
    {
        const footer = ui.div(c).row().wFull().shrink(0).gap(8).justifyEnd();
        defer footer.end();
        if (ui.button(c, labels.cancel, .{ .key = "cancel" }).clicked) decision = .cancel;
        if (ui.button(c, labels.confirm, .{ .key = "confirm" }).clicked) decision = .confirm;
    }
    if (decision != null) popup.dismiss();
    if (open.* and !c.focusWithin(popup.panel.id())) c.setFocus(c.preferredFocusWithin(popup.panel.id()) orelse 0);
    popup.end();
    return decision orelse if (!open.*) .cancel else null;
}
