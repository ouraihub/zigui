//! Composer model and reasoning settings. The caller owns configuration and catalogs.
const std = @import("std");
const ui = @import("zigui_ui");
const events = @import("autocode_agent_events");
const Locale = @import("autocode_i18n").Locale;
const catalog = @import("catalog.zig");
const permissions = @import("permissions.zig");
const Row = catalog.Row;
const same = catalog.same;
const agent_icons = @import("../presentation/agent_icons.zig");
const backendLabel = @import("../presentation/labels.zig").backendLabel;
const eql = std.mem.eql;

pub const Props = catalog.Props;

pub const Intent = union(enum) {
    pick: ?events.ModelChoice,
    effort: ?events.Effort,
    permission: events.OmpPermission,
    favorite: events.ModelChoice,
    refresh,
};

pub const State = struct {
    query: ui.EditBuffer,
    highlight: ?ui.Id = null,
    open: bool = false,
    visible: bool = false,
    only_favorites: bool = false,
    permissions_open: bool = false,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .query = .init(allocator) };
    }

    pub fn deinit(s: *State) void {
        s.query.deinit();
    }
};

const picker_width = 286;
const picker_pad = permissions.padding;
const picker_gap = permissions.gap;
const search_pad = 4;
const caption_height = 20;

/// Emit once per frame in the composer's action row, including while disabled.
/// Keep a State per picker; changing conversation/source may close it by setting `open = false`.
/// Props are borrowed for the call. Consume each returned intent immediately and copy any
/// ModelChoice strings you retain. `pick = null` restores the engine/source default;
/// `effort = null` restores the engine's reasoning default. Favorites are caller-scoped to
/// the source and the intent toggles one exact identity. No intent modifies the draft.
/// A native OMP open requests refresh once if idle or failed. Picking does not close the card.
pub fn draw(c: *ui.Context, s: *State, p: Props) ?Intent {
    const l = p.locale;
    const th = c.theme;
    const m = th.controls;
    const line = c.text.lineHeight(.{ .size = th.font_size });
    const row_h = @max(line, m.icon_size) + 6;
    const source = p.managed;
    const native = source == null and p.backend == .omp;
    const selected = catalog.selectedRow(p);
    const title = if (p.backend == .embedded and source == null)
        tr(l, "Source unavailable", "来源不可用")
    else if (selected) |r| r.label else if (p.selection) |choice|
        if (choice.provider) |provider|
            format(c, "{s}: {s}/{s}", .{ tr(l, "Unavailable", "不可用"), provider, choice.id })
        else
            format(c, "{s}: {s}", .{ tr(l, "Unavailable", "不可用"), choice.id })
    else
        tr(l, "Engine default", "引擎默认");
    if (p.disabled) s.open = false;
    const anchor = trigger(c, p, s.open, title);
    if (anchor.clicked and !p.disabled) s.open = !s.open;
    if (!s.visible or !s.open or p.backend != .omp) s.permissions_open = false;
    const permission_footer = row_h + m.stroke + 2 * picker_gap;

    const title_label = tr(l, "Model picker", "模型选择");
    const effort_height = if (p.backend == .omp and selected != null and selected.?.efforts & 0x7f != 0) line + picker_gap + @max(24, m.toggle_height) + m.inset + caption_height else 0;
    const mask = if (p.backend == .omp and selected != null) selected.?.efforts & 0x7f else 0;
    const status = if (native) switch (p.native) {
        .idle, .loading => tr(l, "Loading models…", "正在加载模型…"),
        .failed => tr(l, "Could not load models", "无法加载模型"),
        .ready => null,
    } else null;
    const chrome = 2 * picker_pad + 2 * picker_gap + row_h + line + 2 * search_pad +
        (if (mask != 0) effort_height + picker_gap else 0) +
        (if (status != null) line + picker_gap else 0) + permission_footer;
    var rows: std.ArrayList(Row) = if (s.open and !s.permissions_open)
        catalog.matchingRows(c.alloc(), p, s.query.text(), s.only_favorites)
    else
        .empty;
    const permission_row_h = line + c.text.lineHeight(.{ .size = th.font_size * 0.85 }) + 10;
    const height = @min(c.size.h, if (s.permissions_open)
        permissions.height(c, p, row_h, permission_row_h)
    else
        chrome + row_h * @as(f32, @floatFromInt(std.math.clamp(rows.items.len, 1, if (p.compact) @as(usize, 3) else 5))));
    const width = @min(c.size.w, picker_width);
    const list_height = @max(0, height - chrome);
    const popup = ui.menuAboveEnd(c, "chat-model-popup", &s.open, anchor.id, .{ .w = width, .h = height }) orelse {
        s.visible = false;
        if (p.disabled and c.focus == anchor.id) c.setFocus(0);
        return null;
    };
    defer {
        popup.end();
        s.visible = s.open;
    }
    const first = !s.visible;
    var intent: ?Intent = if (first and native and (p.native == .idle or p.native == .failed)) .refresh else null;
    popup.setName(title_label);
    _ = popup.panel.p(picker_pad).gap(picker_gap);
    if (s.permissions_open) {
        const action = permissions.page(c, p, height, row_h, permission_row_h) orelse return null;
        s.permissions_open = false;
        c.setFocus(0);
        c.changed = true;
        return switch (action) {
            .back => null,
            .pick => |mode| .{ .permission = mode },
        };
    }
    const tab_before = s.only_favorites;
    const tabs = ui.div(c).row().gap(m.inset);
    if (tab(c, "favorites", tr(l, "Favorites", "收藏"), s.only_favorites, row_h)) s.only_favorites = true;
    const models_label = if (native) tr(l, "Native", "原生") else backendLabel(l, p.backend);
    if (tab(c, "models", models_label, !s.only_favorites, row_h)) s.only_favorites = false;
    tabs.end();
    const search = tr(l, "Search models", "搜索模型");
    const field = ui.textField(c, search, &s.query, .{
        .key = "chat-model-search",
        .placeholder = search,
        .report_navigation = true,
        .padding = search_pad,
    });
    if (c.focus == 0) c.setFocus(field.id);
    defer {
        if (!c.focusWithin(popup.panel.id())) c.setFocus(field.id);
    }
    if (status) |label| ui.text(c, label, .{ .color = th.muted, .truncate = true });

    if (field.changed or tab_before != s.only_favorites) {
        rows = catalog.matchingRows(c.alloc(), p, s.query.text(), s.only_favorites);
        c.changed = true;
    }
    const rail_width = @max(0, width - 2 * picker_pad);
    if (p.compact and mask != 0) if (reasoning(c, l, mask, p.effort, rail_width)) |change| {
        intent = change;
    };
    const count = rows.items.len;
    if (count == 0) {
        s.highlight = null;
        const empty = ui.div(c).wFull().h(list_height).justifyCenter().clip();
        ui.text(c, tr(l, "No matching models", "没有匹配的模型"), .{ .color = th.muted });
        empty.end();
        if (!p.compact and mask != 0) if (reasoning(c, l, mask, p.effort, rail_width)) |change| {
            intent = change;
        };
        permissionFooter(c, s, p, row_h);
        return intent;
    }
    var previous: ?usize = null;
    var current: ?usize = null;
    for (rows.items, 0..) |r, i| {
        if (!first and previous == null and s.highlight == r.key()) previous = i;
        if (same(r.choice, p.selection)) current = i;
        if (previous != null and current != null) break;
    }
    var index = previous orelse current orelse 0;
    if (!field.composing) {
        if (field.navigation) |direction| index = switch (direction) {
            .up => if (index == 0) count - 1 else index - 1,
            .down => if (index + 1 == count) 0 else index + 1,
        };
        if (field.submitted) intent = .{ .pick = rows.items[index].choice };
    }
    s.highlight = rows.items[index].key();
    const reveal = first or field.changed or field.navigation != null or tab_before != s.only_favorites or previous == null;
    const list = ui.virtualListReveal(c, "chat-model-results", count, row_h, list_height, if (reveal) index else null);
    for (list.first..list.stop) |i| {
        const r = rows.items[i];
        if (drawRow(c, p, r, row_h, i == index)) |action| {
            if (action == .pick) s.highlight = r.key();
            intent = action;
        }
    }
    list.end();
    if (!p.compact and mask != 0) if (reasoning(c, l, mask, p.effort, rail_width)) |change| {
        intent = change;
    };
    permissionFooter(c, s, p, row_h);
    return intent;
}

fn permissionFooter(c: *ui.Context, s: *State, p: Props, height: f32) void {
    if (!permissions.footer(c, p, height)) return;
    s.permissions_open = true;
    c.setFocus(0);
    c.changed = true;
}

fn trigger(c: *ui.Context, p: Props, open: bool, label: []const u8) ui.input.Interaction {
    const th = c.theme;
    const m = th.controls;
    c.key("chat-model-trigger");
    // The popup and its drag rail follow this right edge, not the summary's text width.
    const b = ui.div(c).row().w(@min(248, c.size.w * 0.45)).h(32).shrink(1).itemsCenter().gap(6)
        .px(6).rounded(th.radius).clip();
    defer b.end();
    const model = if (p.backend == .embedded and p.managed != null)
        format(c, "{s} · {s} / {s}", .{ backendLabel(p.locale, p.backend), p.managed.?.name, label })
    else
        format(c, "{s} · {s}", .{ backendLabel(p.locale, p.backend), label });
    const effort = if (p.backend == .omp and p.effort != null) effortLabel(p.locale, p.effort) else null;
    const summary = if (effort) |suffix| format(c, "{s} {s}", .{ model, suffix }) else model;
    const it = b.interact(.{ .name = summary, .focusable = !p.disabled, .cursor = if (p.disabled) .arrow else .hand });
    c.node(b.index).semantic = .{ .button = .{ .disabled = p.disabled, .selected = open } };
    if (open or it.pressed) _ = b.bg(th.surface_pressed) else if (it.hovered and !p.disabled) _ = b.bg(th.surface_hover);
    if (it.focused and !p.disabled) _ = b.border(th.focus, m.focus_width);
    agent_icons.draw(c, p.icons.cache, p.backend);
    ui.text(c, model, .{ .size = th.font_size * 0.875, .truncate = true, .color = if (p.disabled) th.muted else th.text });
    if (effort) |suffix| ui.text(c, suffix, .{ .size = th.font_size * 0.875, .color = th.muted });
    ui.iconColor(c, .chevron_down, null, th.muted);
    return it;
}

fn tab(c: *ui.Context, key: []const u8, label: []const u8, selected: bool, height: f32) bool {
    const th = c.theme;
    c.key(key);
    const box = ui.div(c).row().h(height).px(th.controls.gap).center().rounded(th.radius);
    defer box.end();
    const hit = box.interact(.{ .name = label });
    c.node(box.index).semantic = .{ .button = .{ .selected = selected } };
    if (selected) _ = box.bg(th.accent) else if (hit.hovered) _ = box.bg(th.surface_hover);
    if (hit.focused) _ = box.border(th.focus, th.controls.focus_width);
    ui.text(c, label, .{ .color = if (selected) th.accent_text else th.text });
    return hit.clicked;
}

fn drawRow(c: *ui.Context, p: Props, r: Row, height: f32, highlight: bool) ?Intent {
    const th = c.theme;
    const m = th.controls;
    const selected = same(p.selection, r.choice);
    c.keyInt(r.key());
    const row = ui.div(c).row().wFull().h(height).shrink(0).itemsCenter().rounded(th.radius);
    defer row.end();
    if (highlight or selected) _ = row.bg(th.tab_selected_background orelse th.surface_pressed);
    const clicked = blk: {
        const b = ui.div(c).row().wFull().h(height).px(m.gap).gap(m.inset)
            .itemsCenter().rounded(th.radius).clip();
        defer b.end();
        const label = copy(c, r.label);
        const name = if (r.choice) |choice|
            if (choice.provider) |provider| format(c, "{s} ({s}/{s})", .{ label, provider, choice.id }) else format(c, "{s} ({s})", .{ label, choice.id })
        else
            label;
        const it = b.interact(.{ .name = name });
        c.node(b.index).semantic = .{ .button = .{ .selected = selected } };
        if (it.focused) _ = b.border(th.focus, m.focus_width);
        if (it.hovered) _ = b.bg(th.surface_hover);
        const text_box = ui.div(c).wFull().clip();
        ui.text(c, label, .{ .truncate = true });
        text_box.end();
        if (r.choice) |choice| {
            const detail_label = if (choice.provider) |provider|
                copy(c, provider)
            else if (!eql(u8, r.label, choice.id))
                copy(c, choice.id)
            else
                null;
            if (detail_label) |detail_text| {
                const detail = ui.div(c).maxW(98).clip();
                ui.text(c, detail_text, .{ .size = th.font_size * 0.86, .truncate = true, .color = th.muted });
                detail.end();
            }
        }
        if (selected) ui.icon(c, .check, null);
        break :blk it.clicked;
    };
    if (r.choice) |choice| {
        const starred = catalog.favorite(p, choice);
        c.key("favorite");
        const star = ui.div(c).size(height, height).center().rounded(th.radius);
        defer star.end();
        const label = if (starred) tr(p.locale, "Remove favorite", "取消收藏") else tr(p.locale, "Add favorite", "添加收藏");
        const name = if (choice.provider) |provider|
            format(c, "{s}: {s} ({s}/{s})", .{ label, r.label, provider, choice.id })
        else
            format(c, "{s}: {s} ({s})", .{ label, r.label, choice.id });
        const it = star.interact(.{ .name = name });
        c.node(star.index).semantic = .{ .button = .{ .selected = starred } };
        if (it.hovered) _ = star.bg(th.surface_hover);
        if (it.focused) _ = star.border(th.focus, m.focus_width);
        ui.text(c, if (starred) "★" else "☆", .{ .color = if (starred) th.accent else th.muted });
        if (it.clicked) return .{ .favorite = choice };
    }
    return if (clicked) .{ .pick = r.choice } else null;
}

fn reasoning(c: *ui.Context, l: Locale, mask: u8, effort: ?events.Effort, width: f32) ?Intent {
    var values: [8]?events.Effort = undefined;
    values[0] = null;
    var count: usize = 1;
    var index: usize = 0;
    for (0..7) |i| {
        if ((mask & (@as(u8, 1) << @as(u3, @intCast(i)))) == 0) continue;
        const e: events.Effort = @fromBackingInt(@intCast(i));
        if (effort == e) index = count;
        values[count] = e;
        count += 1;
    }
    const name = if (index == 0 and effort != null) tr(l, "Unavailable", "不可用") else effortLabel(l, values[index]);
    const title = tr(l, "Reasoning", "推理强度");
    const label = format(c, "{s}: {s}", .{ title, name });
    var stops: [8][]const u8 = undefined;
    for (values[0..count], stops[0..count]) |value, *stop| {
        stop.* = if (l != .zh_cn and value == .xhigh) "X-high" else effortLabel(l, value);
    }
    const group = ui.div(c).wFull().gap(picker_gap);
    defer group.end();
    ui.text(c, if (index == 0 and effort != null) label else title, .{ .color = c.theme.muted, .truncate = true });
    const changed = ui.discreteSlider(c, "chat-model-effort", label, &index, .{
        .width = width,
        .icon = .bolt,
        .stops = stops[0..count],
        .caption_height = caption_height,
    });
    return if (changed and effort != values[index]) .{ .effort = values[index] } else null;
}

fn effortLabel(l: Locale, effort: ?events.Effort) []const u8 {
    return switch (effort orelse return tr(l, "Default", "默认")) {
        .off => tr(l, "Off", "关闭"),
        .minimal => tr(l, "Minimal", "最低"),
        .low => tr(l, "Low", "低"),
        .medium => tr(l, "Medium", "中"),
        .high => tr(l, "High", "高"),
        .xhigh => tr(l, "Extra high", "很高"),
        .max => tr(l, "Max", "最高"),
    };
}

fn tr(l: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (l == .zh_cn) zh else en;
}

fn format(c: *ui.Context, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(c.alloc(), fmt, args) catch @panic("model picker: out of memory");
}

fn copy(c: *ui.Context, bytes: []const u8) []const u8 {
    return c.alloc().dupe(u8, bytes) catch @panic("model picker: out of memory");
}

test "composer picker scopes dismissal and keeps exact identities with duplicate labels" {
    const t = std.testing;
    const Harness = struct {
        state: State,
        props: Props = .{ .locale = .en, .backend = .omp },
        action: ?Intent = null,
        refreshes: usize = 0,
        underlying_clicks: usize = 0,

        fn view(h: *@This(), c: *ui.Context) void {
            const outer = ui.div(c).sizeFull().p(12).itemsEnd();
            defer outer.end();
            if (ui.button(c, "Underlying", .{}).clicked) h.underlying_clicks += 1;
            ui.spacer(c);
            const actions = ui.div(c).row().wFull().itemsCenter();
            defer actions.end();
            if (draw(c, &h.state, h.props)) |action| {
                h.action = action;
                if (action == .refresh) h.refreshes += 1;
                if (action == .pick) h.props.selection = action.pick;
                if (action == .effort) h.props.effort = action.effort;
                if (action == .permission) h.props.permission = action.permission;
                c.changed = true;
            }
        }
    };
    var h: Harness = .{ .state = .init(t.allocator) };
    defer h.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 720, .h = 580 } });
    defer tester.deinit();
    const view = ui.View.init(&h, Harness.view);
    tester.frame(view);
    try tester.click("OMP · Engine default");
    try t.expectEqual(@as(usize, 1), h.refreshes);
    tester.frame(view);
    try t.expectEqual(@as(usize, 1), h.refreshes);

    h.props.native = .{ .ready = &.{
        .{ .id = "model", .provider = "first", .label = "Shared" },
        .{ .id = "model", .provider = "second", .label = "Shared", .efforts = 0b1000010 },
    } };
    tester.frame(view);
    const unfiltered = try tester.find("Model picker");
    tester.typeText("sEcOnD");
    const filtered = try tester.find("Model picker");
    try t.expect(filtered.h < unfiltered.h);
    try t.expectApproxEqAbs(unfiltered.y + unfiltered.h, filtered.y + filtered.h, 0.5);
    tester.key(.enter, .{});
    try t.expect(h.action.? == .pick and same(h.action.?.pick, .{ .id = "model", .provider = "second" }));
    try t.expect(h.state.open);
    try tester.expectText("Reasoning: Default");
    const effort_popup = try tester.find("Model picker");
    try tester.click("Reasoning: Default");
    tester.key(.end, .{});
    try t.expect(h.action.? == .effort and h.action.?.effort.? == .max);
    try t.expectEqual(effort_popup, try tester.find("Model picker"));
    // The button must paint its caption, not just expose the accessible name.
    const caption = tester.ctx.node((try tester.node("Minimal")).first_child).content.text;
    try t.expectEqualStrings("Minimal", caption.str[caption.lines[0].start..caption.lines[0].end]);
    try t.expect(!caption.lines[0].ellipsis);
    try tester.click("Minimal");
    try t.expectEqual(events.Effort.minimal, h.props.effort.?);
    try t.expectEqual(effort_popup, try tester.find("Model picker"));
    try tester.click("Default");
    try t.expectEqual(@as(?events.Effort, null), h.props.effort);
    try t.expectEqual(effort_popup, try tester.find("Model picker"));
    const rail = try tester.find("Reasoning: Default");
    tester.ctx.input.pointer_down = true;
    tester.ctx.input.pressed = true;
    tester.moveTo(.{ .x = rail.x + 1, .y = rail.center().y });
    tester.moveTo(rail.center());
    try t.expectEqual(events.Effort.minimal, h.props.effort.?);
    try t.expectEqual(rail, try tester.find("Reasoning: Minimal"));
    tester.ctx.input.pointer_down = false;
    tester.ctx.input.released = true;
    tester.moveTo(rail.center());
    try t.expectEqual(events.Effort.minimal, h.props.effort.?);
    try tester.click("Default");
    try tester.click("Add favorite: Shared (second/model)");
    try t.expect(h.action.? == .favorite and same(h.action.?.favorite, h.props.selection));
    h.props.favorites = &.{.{ .id = "model", .provider = "second" }};
    try h.state.query.setText("");
    tester.frame(view);
    try tester.click("Favorites");
    try tester.expectText("Remove favorite: Shared (second/model)");
    try t.expect(!tester.has("Add favorite: Shared (first/model)"));
    try tester.click("Permissions");
    try tester.expectText("Back to models");
    try tester.expectText("Skip tool approval. Not sandboxed.");
    try t.expect(!tester.has("Search models"));
    tester.key(.escape, .{});
    try tester.expectText("Search models");
    try tester.click("Permissions");
    try tester.click("Accept edits");
    try t.expectEqual(events.OmpPermission.accept_edits, h.props.permission);
    try t.expect(h.state.open);
    try tester.expectText("Remove favorite: Shared (second/model)");
    try tester.click("Permissions");
    try t.expect((try tester.node("Accept edits")).semantic.button.selected orelse false);
    try tester.expectText("Ask");
    try tester.expectText("Auto");
    try tester.click("Full access");
    try t.expectEqual(.full_access, h.props.permission);
    try tester.expectText("Full access");
    for ([_]bool{ false, true }) |deny| {
        h.props.permission_locked = !deny;
        h.props.deny_requests = deny;
        tester.frame(view);
        try tester.click("Permissions");
        try tester.expectText(if (deny) "Chat policy is set to Deny" else "Trust the project to change permissions");
        const option = (try tester.node("Ask")).semantic.button;
        try t.expect(option.disabled and !(option.selected orelse false));
        h.action = null;
        try tester.click("Ask");
        try t.expect(h.action == null and h.state.permissions_open);
        try tester.click("Back to models");
    }
    h.props.deny_requests = false;
    try tester.click("Underlying");
    try t.expect(!h.state.open);
    try t.expectEqual(@as(usize, 0), h.underlying_clicks);
    try t.expectEqual((try tester.node("OMP · Shared")).id, tester.ctx.focus);
    tester.key(.enter, .{});
    try t.expect(h.state.open);
    tester.key(.escape, .{});
    try t.expect(!h.state.open);
    h.props.native = .{ .ready = &.{} };
    tester.frame(view);
    try tester.expectText("OMP · Unavailable: second/model");
}

test {
    _ = catalog;
}
