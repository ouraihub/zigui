//! Rust-style primary remote action and its keyboard-accessible companion menu.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const remote = @import("autocode_project_contract").git_remote;
const tr = @import("../settings/settings_content.zig").localized;

pub const Action = enum {
    fetch,
    fetch_from,
    pull,
    pull_from,
    rebase,
    push,
    push_to,
    force,
    publish,
    republish,

    fn label(self: Action, locale: Locale) []const u8 {
        return switch (self) {
            .fetch => tr(locale, "Fetch", "获取"),
            .fetch_from => tr(locale, "Fetch From", "从指定远程仓库获取"),
            .pull => tr(locale, "Pull", "拉取"),
            .pull_from => tr(locale, "Pull From", "从指定远程仓库拉取"),
            .rebase => tr(locale, "Pull (Rebase)", "拉取（变基）"),
            .push => tr(locale, "Push", "推送"),
            .push_to => tr(locale, "Push To", "推送到"),
            .force => tr(locale, "Force Push", "强制推送"),
            .publish => tr(locale, "Publish", "发布"),
            .republish => tr(locale, "Republish", "重新发布"),
        };
    }
};

fn primary(plan: *const remote.Plan) Action {
    if (plan.branch == null) return .fetch;
    return switch (plan.tracking) {
        .unknown => .fetch,
        .unpublished => .publish,
        .gone => .republish,
        .tracked => |counts| if (counts.behind != 0) .pull else if (counts.ahead.len != 0) .push else .fetch,
    };
}

fn caption(c: *ui.Context, action: Action, locale: Locale, tracking: remote.Tracking) []const u8 {
    const label = action.label(locale);
    if (tracking != .tracked or (action != .pull and action != .push)) return label;
    const counts = tracking.tracked;
    return (if (counts.behind == 0)
        c.alloc().print("↑{d} {s}", .{ counts.ahead.len, label })
    else if (counts.ahead.len == 0)
        c.alloc().print("↓{d} {s}", .{ counts.behind, label })
    else
        c.alloc().print("↓{d} ↑{d} {s}", .{ counts.behind, counts.ahead.len, label })) catch @panic("Git remote caption");
}

pub fn draw(c: *ui.Context, locale: Locale, plan: *const remote.Plan, open: *bool, height: f32) ?Action {
    const action = primary(plan);
    const group = ui.div(c).row().itemsCenter().shrink(0).gap(c.theme.controls.stroke);
    const main = ui.button(c, caption(c, action, locale, plan.tracking), .{ .key = "git-remote-primary", .accessible_name = action.label(locale), .height = height, .pad_x = c.theme.controls.inset });
    const toggle = ui.iconButton(c, "git-remote-menu-toggle", tr(locale, "Remote Actions", "远程操作"), .chevron_down, .{ .size = height, .selected = open.* });
    group.end();
    if (toggle.clicked) {
        open.* = !open.*;
        c.changed = true;
    }
    const gap = c.theme.controls.gap;
    const actions = [_]Action{ .fetch, .fetch_from, .pull, .pull_from, .rebase, .push, .push_to, .force };
    const popup_h = @as(f32, @floatFromInt(actions.len)) * height + 2 * gap + c.theme.controls.stroke;
    if (ui.menuAboveEnd(c, "git-remote-menu", open, toggle.id, .{ .w = 255, .h = popup_h })) |popup| {
        defer popup.end();
        popup.setName(tr(locale, "Remote Actions Menu", "远程操作菜单"));
        const area = ui.scrollArea(c, "git-remote-menu-actions", @max(0, @min(c.size.h, popup_h) - 2 * gap));
        defer area.end();
        for (actions) |item| {
            if (item == .push) ui.divider(c);
            const disabled = plan.branch == null and item != .fetch and item != .fetch_from;
            if (ui.button(c, item.label(locale), .{ .key = @tagName(item), .variant = .ghost, .height = height, .disabled = disabled }).clicked) {
                popup.dismiss();
                return item;
            }
        }
    }
    return if (main.clicked) action else null;
}
